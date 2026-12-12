import AppKit
import Foundation
import RadarData
import RadarModel
import RadarRender
import Synchronization

// "Open event": a place or radar and a UTC range → the volumes of the right radar, as one named command
// with plain parameters (`EventRequest`). The window, the browser's event entry, `--open-event` at launch
// and `--render-png --open-event` all end in `EventPlanner`.

extension ViewerWindowController {
    /// Opens `source,site,start,end` (the `--open-event` form; several radars: `fiuta+finur`, or every radar of
    /// the source within N km of a place: `Oulu~250km`); errors go to the status bar.
    func openEvent(text: String) {
        guard MultiRadarEvent.isMultiple(text) else {
            do {
                openEvent(try EventRequest.parse(text))
            } catch {
                model.note(RadarErrorText.describe(error), isError: true)
            }
            return
        }
        Task { [weak self] in
            do {
                let texts = try await MultiRadarEvent.expand(text)
                self?.model.note("Event: \(texts.count) radars (\(texts.compactMap { MultiRadarEvent.site(of: $0) }.joined(separator: ", ")))",
                                 duration: 8)
                let requests = try texts.map { try EventRequest.parse($0) }
                // The radars together, before each is resolved: a storm motion set by hand for another event is cleared once.
                if let first = requests.first {
                    self?.model.stormMotionForEvent(EventScope(sites: texts.compactMap { MultiRadarEvent.site(of: $0) },
                                                               start: requests.map(\.start).min() ?? first.start,
                                                               end: requests.map(\.end).max() ?? first.end))
                }
                for r in requests { self?.openEvent(r) }
            } catch {
                self?.model.note(RadarErrorText.describe(error), isError: true)
            }
        }
    }

    func openEvent(_ request: EventRequest) {
        SavedEventOptions.remember(request)
        loader.loadEvent(request)
    }

    /// ⌘.: stops every load in flight (downloads stop, partial files are discarded).
    func cancelLoads() {
        let count = loader.cancelAll()
        model.note(count == 0 ? "Nothing is loading" : "Cancelled \(count) load\(count == 1 ? "" : "s")")
    }

    /// ⌘E: asks for an event and opens it.
    func showEventEntry() {
        let alert = NSAlert()
        alert.messageText = "Open Event"
        alert.informativeText = """
            Source, radar or place, start and end in UTC, separated by commas. The source may be "any" (nearest radar; \
            national services first) and may carry options: dwd:basic+precip, dmi:fullrange. Several radars: \
            fiuta+finur, or every radar of the source within N km: Oulu~250km. Times: 2021-06-21T11:30Z, \
            202106211130, 11:50 (same day), now-2h. Retention: FMI from 2007; DMI 180 days; SMHI 24 h; DWD 48 h; \
            MeteoGate ~2 days, single-site archives from January 2026.
            """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.stringValue = EventEntryHistory.last ?? "fmi,fiuta,2021-06-21T11:30Z,11:50"
        field.placeholderString = "source,site or place,start,end"
        // Saved events: a second section below the line (choosing one opens it instead of the line).
        let saved = SavedEventPicker(field: field)
        alert.accessoryView = saved.view
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let name = saved.chosen {
            openSavedEvent(named: name)
            return
        }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        EventEntryHistory.last = text
        openEvent(text: text)
    }
}

enum EventEntryHistory {
    static var last: String? {
        get { UserDefaults.standard.string(forKey: "lastEvent") }
        set { UserDefaults.standard.set(newValue, forKey: "lastEvent") }
    }
}

/// Event loading without a window (`--render-png --open-event`): blocks the calling thread until every
/// volume is fetched, merged and wrapped for the GPU, so it must not be called where that work would need
/// the main actor (it does not).
enum HeadlessEventLoader {
    struct Volume: Sendable {
        var reference: VolumeReference
        var gpu: GPUVolume
        var parts: PartsSummary?
        var milliseconds: Double
    }

    struct Result: Sendable {
        var plan: String
        var notes: [String]
        var volumes: [Volume]
        var failures: [String]
        var attribution: String?
    }

    /// Loads the event into `model` (for `--render-png`), printing what was resolved and loaded; returns the
    /// newest volume. Several radars (`fiuta+finur`, `Oulu~250km`) load one after the other.
    static func add(_ text: String, to model: ViewerModel, context: RenderContext) throws -> RadarVolume? {
        if MultiRadarEvent.isMultiple(text) {
            let texts = try MultiRadarEvent.expandBlocking(text)
            print("event: \(texts.count) radars: \(texts.compactMap { MultiRadarEvent.site(of: $0) }.joined(separator: " "))")
            var newest: RadarVolume?
            var failures: [String] = []
            for t in texts {
                do {
                    newest = try add(t, to: model, context: context) ?? newest
                } catch {
                    failures.append("\(MultiRadarEvent.site(of: t) ?? t): \(RadarErrorText.describe(error))")
                    print("  not loaded: \(failures.last!)")
                }
            }
            guard newest != nil else { throw EventError.noVolumes("could be loaded: " + failures.joined(separator: "; ")) }
            return model.volumes.last?.volume
        }
        let result = try load(text, context: context)
        print("event: \(result.plan): \(result.volumes.count) volume\(result.volumes.count == 1 ? "" : "s")")
        for note in result.notes { print("  note: \(note)") }
        for failure in result.failures { print("  not loaded: \(failure)") }
        for volume in result.volumes {
            let v = volume.gpu.volume
            var line = String(format: "  %@ %@ via %@: %d sweeps, %@ (%.0f ms)", volume.reference.siteID,
                              Presentation.utcDateTime(volume.reference.nominalTime), volume.reference.sourceID, v.sweeps.count,
                              v.quantities.map(\.name).sorted().joined(separator: "/"), volume.milliseconds)
            if let parts = volume.parts {
                line += " · " + parts.shortText
                if !parts.missing.isEmpty { line += " · missing " + parts.missingText }
                if !parts.issues.isEmpty { line += " · \(parts.issues.count) merge issues" }
            }
            print(line)
            model.add(LoadedVolume(key: volume.reference.id, reference: volume.reference, gpu: volume.gpu,
                                   timings: LoadTimings(download: nil, read: volume.milliseconds, upload: 0),
                                   attribution: SourceAttribution.text(for: volume.reference) ?? result.attribution,
                                   parts: volume.parts),
                      select: false)
        }
        if let attribution = result.attribution { print("  attribution: \(attribution)") }
        guard !result.volumes.isEmpty else {
            throw EventError.noVolumes("could be loaded: " + result.failures.joined(separator: "; "))
        }
        return model.volumes.last?.volume
    }

    static func load(_ text: String, context: RenderContext, timeout: TimeInterval = 600) throws -> Result {
        let request = try EventRequest.parse(text)
        let outcome = Mutex<Swift.Result<Result, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { done.signal() }
            do {
                let plan = try await EventPlanner.plan(request)
                let listing = try await EventPlanner.references(for: plan)
                var volumes: [Volume] = []
                var failures: [String] = []
                for reference in listing.references {
                    let t0 = ContinuousClock.now
                    do {
                        if reference.isMultiPart {
                            let assembled = try await VolumeLoader.assemble(reference, context: context, progress: nil)
                            volumes.append(Volume(reference: reference, gpu: assembled.volume, parts: assembled.parts,
                                                  milliseconds: t0.duration(to: .now).milliseconds))
                        } else {
                            let fetched = try await VolumeLoader.fetch(reference, progress: nil)
                            let decoded = try await VolumeLoader.decode(url: fetched.url, quantities: nil, context: context,
                                                                        siteID: VolumeLoader.sourceSiteID(reference))
                            volumes.append(Volume(reference: reference, gpu: decoded.volume, parts: nil,
                                                  milliseconds: t0.duration(to: .now).milliseconds))
                        }
                    } catch {
                        failures.append("\(reference.url.lastPathComponent): \(RadarErrorText.describe(error))")
                    }
                }
                let attribution = listing.references.first.flatMap { SourceAttribution.text(for: $0) } ?? plan.source.attribution
                let result = Result(plan: "\(plan.resolution), \(SourceCatalog.shortName(plan.source.id)), "
                                    + "\(ISOTime.string(plan.interval.start))–\(ISOTime.string(plan.interval.end))",
                                    notes: listing.notes, volumes: volumes, failures: failures, attribution: attribution)
                outcome.withLock { $0 = .success(result) }
            } catch let error as EventError {
                outcome.withLock { $0 = .failure(error) }
            } catch {
                outcome.withLock { $0 = .failure(EventCommandError(message: RadarErrorText.describe(error))) }
            }
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            throw EventError.noVolumes("loaded within \(Int(timeout)) s (timed out)")
        }
        guard let result = outcome.withLock({ $0 }) else { throw CancellationError() }
        return try result.get()
    }
}

/// Events of several radars (M6): the site field names several radars (`fiuta+finur+fikuo`) or every radar of the
/// source within a distance of a place, radar or point (`Oulu~250km`, `fiuta~200`, `64.8 25.5~300km`). Each radar
/// becomes its own `source,site,start,end` event. Nonisolated: the headless path expands while the main thread waits.
nonisolated enum MultiRadarEvent {
    static func fields(_ text: String) -> [String] {
        text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func isMultiple(_ text: String) -> Bool {
        let f = fields(text)
        return f.count == 4 && (f[1].contains("+") || f[1].contains("~"))
    }

    static func site(of text: String) -> String? {
        let f = fields(text)
        return f.count > 1 ? f[1] : nil
    }

    /// The single-radar events of `text`.
    static func expand(_ text: String) async throws -> [String] {
        let f = fields(text)
        guard f.count == 4 else { return [text] }
        func event(_ site: String) -> String { [f[0], site, f[2], f[3]].joined(separator: ",") }
        if f[1].contains("+") {
            return f[1].split(separator: "+").map { event($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
        }
        guard f[1].contains("~") else { return [text] }
        let parts = f[1].split(separator: "~", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let place = parts[0]
        let digits = parts.count > 1 ? parts[1].lowercased().replacingOccurrences(of: "km", with: "") : ""
        guard let km = Double(digits.trimmingCharacters(in: .whitespaces)), km > 0, km <= 2_000 else {
            throw EventError.malformed("expected place~N km (e.g. Oulu~250km)")
        }
        // The source and the nearest radar, as a one-radar event would resolve them.
        let request = try EventRequest.parse(event(place))
        let plan = try await EventPlanner.plan(request)
        // MARK: MCP (M7): the place the planner resolved (namesakes judged by radar coverage), else the radar.
        let centre = plan.point.map { ($0.latitude, $0.longitude) } ?? (plan.site.latitude, plan.site.longitude)
        let sites = try await plan.source.sites()
            .map { ($0, SiteSearch.distance(latitude: centre.0, longitude: centre.1, toLatitude: $0.latitude, longitude: $0.longitude)) }
            .filter { $0.1 <= km * 1000 }
            .sorted { $0.1 < $1.1 }
        guard !sites.isEmpty else { throw EventError.noRadarNearby(place, kilometres: Int(km)) }
        let source = f[0].isEmpty || f[0].lowercased().hasPrefix("any") ? plan.source.id : f[0]
        return sites.prefix(CompositeLayer.maxMembers).map { [source, $0.0.id, f[2], f[3]].joined(separator: ",") }
    }

    /// `expand` for the headless path (blocks the calling thread; never the main actor's work).
    static func expandBlocking(_ text: String) throws -> [String] {
        let outcome = Mutex<Swift.Result<[String], any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do {
                let texts = try await expand(text)
                outcome.withLock { $0 = .success(texts) }
            } catch {
                outcome.withLock { $0 = .failure(error) }
            }
        }
        done.wait()
        guard let result = outcome.withLock({ $0 }) else { throw CancellationError() }
        return try result.get()
    }
}

/// A listing or network failure while planning an event, as one readable line.
struct EventCommandError: Error, LocalizedError, CustomStringConvertible {
    var message: String
    var description: String { message }
    var errorDescription: String? { message }
}

/// ISO 8601 in UTC ("2021-06-21T11:30:00Z"), usable off the main actor.
enum ISOTime {
    nonisolated static func string(_ date: Date) -> String { date.formatted(.iso8601) }
}

/// The credit line of exported images: the data attribution and the map credit on one line, in shorter
/// wording when the full line would not fit the image.
enum ExportCredit {
    /// Conservative label-font advance per character, points.
    static let pointsPerCharacter = 5.3

    /// `overlays`: the credits of drawn overlays ("Lightning: FMI open data (CC BY 4.0)"), kept beside the data's.
    /// `mapCredit`: the map's credit for the view (`ViewerModel.mapCredit`); the full `Basemap.attribution` by default.
    /// `notes`: what the image shows that its title strips may drop ("Low-confidence … dimmed"), first.
    static func make(data: String?, width: Double, scale: Double, overlays: [String] = [],
                     mapCredit: String = Basemap.attribution, notes: [String] = []) -> String {
        let lead = notes.filter { !$0.isEmpty }.map { $0 + " · " }.joined()
        let map = "Map " + mapCredit
        let data = ([data].compactMap { $0 } + overlays).filter { !$0.isEmpty }.joined(separator: " · ")
        guard !data.isEmpty else { return lead + mapCredit }
        let fits = { (text: String) in Double(text.count) * pointsPerCharacter * scale + 20 * scale <= width }
        let full = lead + data + " · " + map
        if fits(full) { return full }
        // Shorter wording; the data credit is kept even when the line still runs past the edge.
        return lead + data.replacingOccurrences(of: "Contains data from ", with: "")
            .replacingOccurrences(of: "EUMETNET MeteoGate Open Radar Data (OPERA)", with: "MeteoGate (OPERA)") + " · " + map
    }
}
