import Foundation
import RadarData
import RadarModel
import RadarRender

/// `RadarView --live-demo SOURCE,SITE,SECONDS [OUTDIR] [LAYOUT]`: live mode without a window, through the
/// same `LiveSession` and `ViewerModel` as the app. Logs every update (snapshot generations, changed sweeps,
/// sources and ages, completed volumes joining the timeline), renders a PNG after each one, then stops and
/// checks that no network transfer is left running. At most 180 s. SOURCE may carry DWD options
/// (`dwd:basic`, `dwd:basic+noprecip`). Layout: a hanging protocol number (default 2, dual-pol 2 × 2).
enum LiveDemoCommand {
    static let maximumSeconds = 180.0

    final class Run {
        var done = false
        var status: Int32 = 1
        var renders = 0
        let start = Date()
    }

    static func run(_ arguments: [String]) -> Int32 {
        let fields = arguments.first?.split(separator: ",").map(String.init) ?? []
        guard fields.count == 3, let seconds = Double(fields[2]), seconds > 0 else {
            RenderPNGCommand.printError("RadarView: --live-demo SOURCE,SITE,SECONDS [OUTDIR] [LAYOUT] (at most 180 s)")
            return 2
        }
        let sourceToken = fields[0].lowercased().split(separator: ":", maxSplits: 1).map(String.init)
        let sourceID = sourceToken[0]
        let options = Set(sourceToken.count > 1 ? sourceToken[1].split(separator: "+").map(String.init) : [])
        let siteID = fields[1].lowercased()
        let duration = min(seconds, maximumSeconds)
        let directory = URL(fileURLWithPath: arguments.count > 1 ? arguments[1]
                            : FileManager.default.temporaryDirectory.appendingPathComponent("radarview-live-\(siteID)").path,
                            isDirectory: true)
        let layout = arguments.count > 2 ? Int(arguments[2]) ?? 2 : 2
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let context = try RenderContext()
            let renderer = try Renderer(context: context, uiScale: 1.5)
            if let basemap = try? BasemapBridge.load() {
                try renderer.setBasemap(polylines: basemap.polylines, labels: basemap.labels)
                renderer.setBasemapDetail(basemap.detail)
            }
            let model = ViewerModel(context: context, persists: false)
            let size = SIMD2(1600, 1200)
            model.setDrawable(size: SIMD2(Double(size.x), Double(size.y)), scale: 1.5)
            model.applyProtocol(layout)
            let run = Run()
            print("live demo \(sourceID) \(siteID) for \(Int(duration)) s → \(directory.path)")

            func elapsed() -> String { String(format: "%6.1f s", Date().timeIntervalSince(run.start)) }

            func render(_ label: String) {
                run.renders += 1
                let url = directory.appendingPathComponent(String(format: "live-%03d.png", run.renders))
                do {
                    var scene = model.makeScene()
                    scene.credit = ExportCredit.make(data: model.current?.attribution, width: Double(size.x), scale: 1.5,
                                                     overlays: model.overlayCredits, mapCredit: model.mapCredit())
                    renderer.loadBasemapDetail(for: scene)
                    let image = try renderer.renderImage(scene, width: size.x, height: size.y)
                    try writePNG(image, to: url)
                    let titles = model.derived.indices.map { i -> String in
                        let d = model.derived[i]
                        let sweep = model.viewports[i].sweepIndex.map { " [sweep \($0)]" } ?? ""
                        return "\(d.title.trimmingCharacters(in: .whitespaces)) — \(d.detail)\(d.badge.map { " — " + $0.text } ?? "")"
                            + sweep + (d.message.map { " — " + $0 } ?? "")
                    }
                    print("\(elapsed())   PNG \(url.lastPathComponent) after \(label)")
                    for t in titles { print("             \(t)") }
                } catch {
                    print("\(elapsed())   PNG failed: \(error)")
                }
            }

            Task {
                do {
                    guard let source = RadarSources.source(id: sourceID) else { throw EventError.unknownSource(sourceID) }
                    guard let site = try await source.sites().first(where: { $0.id == siteID }) else {
                        throw RadarDataError.unknownSite(source: sourceID, siteID: siteID)
                    }
                    var dwd = LivePreferences.dwdConfiguration(products: options.contains("noprecip") ? [.volume] : [.volume, .precip])
                    if options.contains("basic") { dwd.moments = DWDMomentSet.basic.moments }
                    if options.contains("specialist") { dwd.moments = DWDMomentSet.specialist.moments }
                    if options.contains("complete") { dwd.moments = DWDMomentSet.complete.moments }
                    let plan = try LiveFeedPlan.make(sourceID: sourceID, site: site, dwdConfiguration: dwd)
                    print("feeds: " + plan.entries.map { "\($0.title) (\($0.detail))" }.joined(separator: "; "))
                    let session = LiveSession(plan: plan, model: model, capacity: 12)
                    var lastStatus = ""
                    session.onChange = {
                        let status = session.connectionSummary
                        if status != lastStatus {
                            lastStatus = status
                            print("\(elapsed())   status: \(status)")
                        }
                    }
                    session.onUpdate = { update in
                        switch update {
                        case .snapshot(let snapshot):
                            let now = Date()
                            let changed = snapshot.changedSweeps.compactMap { snapshot.sweeps[safe: $0] }.map {
                                String(format: "%.1f°/%@ %@ %@", $0.elevation, Presentation.gate($0.gateLength),
                                       SourceCatalog.shortName($0.sourceID), $0.quantities.map(\.name).joined(separator: ","))
                            }
                            let ages = snapshot.ageRange(now: now).map {
                                "ages \(Presentation.age(from: now.addingTimeInterval(-$0.lowerBound), to: now))–"
                                    + "\(Presentation.age(from: now.addingTimeInterval(-$0.upperBound), to: now))"
                            } ?? ""
                            let sources = Dictionary(grouping: snapshot.sweeps, by: \.sourceID).map { "\($0.key) \($0.value.count)" }
                                .sorted().joined(separator: ", ")
                            let pending = snapshot.rows(now: now, staleAfter: session.staleAfter, dualPolExpected: plan.dualPolExpected)
                                .filter(\.awaitingDualPol).count
                            print("\(elapsed()) snapshot #\(snapshot.generation): \(snapshot.sweeps.count) sweeps (\(sources)), \(ages)"
                                  + (pending > 0 ? ", \(pending) awaiting dual-pol" : "")
                                  + "; changed: \(changed.isEmpty ? "status only" : changed.joined(separator: "; "))")
                            render("snapshot #\(snapshot.generation)")
                        case .completed(let key, let reference, let replaced):
                            print("\(elapsed()) timeline: \(replaced ? "replaced" : "appended") \(key) from \(reference.sourceID) "
                                  + "(\(reference.allParts.count) file(s)); timeline \(model.volumes.map { $0.key.hasPrefix("live/") ? String($0.key.split(separator: "/").last ?? "") : $0.key }.joined(separator: " "))")
                            render("completed \(Presentation.utcDateTime(reference.nominalTime))")
                        }
                    }
                    session.start()
                    try await Task.sleep(for: .seconds(duration))
                    session.stop()
                    print("\(elapsed()) stopped; session log:")
                    for line in session.log {
                        print("   \(Presentation.utcTime(line.time)) \(line.isError ? "!" : " ") \(line.text)")
                    }
                    // Nothing may keep downloading or listening once live mode is off.
                    try await Task.sleep(for: .seconds(3))
                    let tasks = await RadarHTTP.session.allTasks
                    let running = tasks.filter { $0.state == .running }
                    print("idle check 3 s after stop: \(running.count) running network task(s)"
                          + (running.isEmpty ? "" : ": " + running.compactMap { $0.originalRequest?.url?.absoluteString }.joined(separator: ", ")))
                    print("rendered \(run.renders) PNG(s); timeline \(model.volumes.count) volume(s)")
                    run.status = running.isEmpty && run.renders > 0 ? 0 : 1
                } catch {
                    print("live demo failed: \(RadarErrorText.describe(error))")
                    run.status = 1
                }
                run.done = true
            }
            while !run.done {
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
            }
            return run.status
        } catch {
            RenderPNGCommand.printError("live demo: \(error)")
            return 1
        }
    }
}
