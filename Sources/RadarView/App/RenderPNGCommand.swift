import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// `RadarView --render-png out.png … file.h5`: one frame of a layout through the same model and renderer
/// as the window, written as PNG. Several files load as a time series (the newest is shown).
enum RenderPNGCommand {
    static func run(_ options: CommandLineOptions) -> Int32 {
        var options = options
        guard let output = options.renderPNG else { return 2 }
        guard !options.files.isEmpty || options.openEvent != nil else {  // MARK: Live (M4): or an event
            printError("--render-png needs an input file")
            return 2
        }
        do {
            let context = try RenderContext()
            let renderer = try Renderer(context: context, uiScale: options.scale)
            do {
                // As the window loads it: what the first frame needs, then the fine tier of place names.
                let t0 = ContinuousClock.now
                let basemap = try BasemapBridge.load(includingFinePlaces: false)
                let t1 = ContinuousClock.now
                try renderer.setBasemap(polylines: basemap.polylines, labels: basemap.labels)
                let t2 = ContinuousClock.now
                let all = BasemapBridge.allLabels()
                let t3 = ContinuousClock.now
                try renderer.setBasemapLabels(all)
                let t4 = ContinuousClock.now
                renderer.setBasemapDetail(options.coarseBasemap ? nil : basemap.detail)
                if options.measure {
                    let vertices = basemap.polylines.reduce(0) { $0 + $1.vertices.count }
                    print(String(format: "basemap: read %.0f ms, renderer setup %.0f ms (%d vertices, %d places)",
                                 t0.duration(to: t1).milliseconds, t1.duration(to: t2).milliseconds, vertices, basemap.labels.count))
                    print(String(format: "basemap fine tier (the window: after the first frame): read and prepare %.0f ms, "
                                 + "renderer %.1f ms (%d places in all)",
                                 t2.duration(to: t3).milliseconds, t3.duration(to: t4).milliseconds, all.count))
                }
                if options.measure, let detail = basemap.detail { detail.levelSummary.forEach { print("basemap detail \($0)") } }
            } catch {
                printError("warning: basemap not loaded: \(error)")
            }

            let model = ViewerModel(context: context, persists: false)
            model.analysis.synchronous = true
            model.hailMaps.synchronous = true
            model.rotationTracks.synchronous = true
            let size = SIMD2(Double(options.size.x), Double(options.size.y))
            model.setDrawable(size: size, scale: options.scale)
            if options.conventionalPalettes { model.togglePalettes() }
            if options.spokes { model.toggleSpokes() }
            model.applyProtocol(options.layout ?? 1)

            var readMs = 0.0, wrapMs = 0.0
            var newest: RadarVolume?
            // MARK: Live (M4)
            if let event = options.openEvent { newest = try HeadlessEventLoader.add(event, to: model, context: context) }
            // IRIS RAW files of one volume (same stamp, site and task family) are read together as one volume.
            for reference in VolumeReference.localVolumes(options.files) {
                let t0 = ContinuousClock.now
                let volume = reference.isMultiPart
                    ? try ODIMReader.readMerged(urls: reference.allParts.map(\.url), nominalTime: reference.nominalTime).volume
                    : try ODIMReader.read(url: reference.url)
                let t1 = ContinuousClock.now
                let gpu = try GPUVolume.upload(volume, context: context)
                let t2 = ContinuousClock.now
                readMs = t0.duration(to: t1).milliseconds
                wrapMs = t1.duration(to: t2).milliseconds
                model.add(LoadedVolume(key: reference.isMultiPart ? reference.id : reference.url.path, reference: reference, gpu: gpu,
                                       timings: LoadTimings(download: nil, read: readMs, upload: wrapMs), attribution: nil),
                          select: false)
                newest = volume
            }
            // A time series shows its newest volume, whatever the order of the arguments (several radars: the first
            // radar's, or the one nearest --time). Default sections are placed for that volume, as in the window.
            if let t = options.multi.time,
               let nearest = model.timeline.min(by: { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }) {
                model.showVolume(key: nearest.key)
            } else if !model.timeline.isEmpty {
                model.showVolume(at: model.timeline.count - 1)
            }
            // The environment first (synchronously): the analysis takes its freezing level, motions and first guess.
            applyEnvironmentOptions(options, model: model)
            // Derived moments of every volume (in the window this runs in the background, the shown volume first).
            let analysisTime = applyAnalysisOptions(options, model: model)
            guard let volume = model.current?.volume ?? newest else { return 1 }
            printSummary(volume)
            printRadars(model)
            printAnalysis(model, wall: analysisTime)
            if options.environment != nil, options.cellThreshold != nil { printColumnPOH(model, maps: options.hailMaps, probes: options.hailProbes, renderer: renderer,
                                                                                               size: min(options.size.x, options.size.y)) }
            else if options.hailMaps != nil { print("hail maps: none written (--hail-maps needs --environment and --cells)") }

            let focus = min(options.focus, model.viewports.count) - 1
            model.focus(focus)
            guard applyMultiRadarOptions(&options, model: model, focus: focus) else { return 1 }
            if let quantity = options.quantity {
                guard volume.quantities.contains(quantity) else {
                    let names = PolarSampler.orderedQuantities(Array(volume.quantities)).map(\.name).joined(separator: " ")
                    printError("\(quantity.name) is not in the volume; available: \(names)")
                    return 1
                }
                model.selectQuantity([quantity], viewport: focus)
            }
            if let sweep = options.sweep {
                let carrying = model.elevationOrder(focus)
                guard carrying.contains(sweep) else {
                    printError("sweep \(sweep) is not a PPI sweep of \(model.viewports[focus].quantity?.name ?? "?"); "
                               + "sweeps: \(carrying.map(String.init).joined(separator: " "))")
                    return 1
                }
                model.applySweep(sweep, viewport: focus)
            }
            if let compare = options.compareSweeps {
                guard focus == 0 else {
                    printError("--compare-sweeps compares the first viewport (leave out --focus)")
                    return 1
                }
                if let q = compare.quantity, !volume.quantities.contains(q) {
                    printError("\(q.name) is not in the volume")
                    return 1
                }
                model.compareSweeps(step: compare.step, quantity: compare.quantity)
            }
            if options.smoothing { model.toggleSmoothing() }
            if let preset = options.rangePreset { model.applyRangePreset(preset) }
            if !options.colourRanges.isEmpty {
                for (quantity, range) in options.colourRanges { model.rangeOverrides[ScaleGroup(quantity)] = range }
                model.rebuildDerived()
            }
            func applyZoom() {
                guard let km = options.zoomKilometres else { return }
                let site = options.centre ?? GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
                let r = model.rect(focus)
                model.setCamera(Camera(centre: site, metresPerPixel: km * 1000 / Double(min(r.width, r.height))), viewport: focus)
            }
            applyZoom()
            if let point = options.cursor {
                model.pin(point, viewport: focus)
                if options.loupe, let camera = model.viewports[focus].camera {
                    model.showLoupe(viewport: focus, pixel: camera.pixel(for: point, centrePixel: model.centrePixel(focus)))
                }
            }
            applyVolumeOptions(options, model: model, focus: focus, volume: volume)
            // A viewport turned into a plan view by --plan gets the zoom too.
            if options.plan != nil { applyZoom() }
            applyCellAndCaliperOptions(options, model: model, focus: focus)
            applyOverlayOptions(options, model: model)
            if let f = options.view3D.pick, let v = model.volume3DViewports.first {
                let r = model.rect(v)
                model.pin(viewport: v, pixel: SIMD2(Double(r.minX) + f.x * Double(r.width), Double(r.minY) + f.y * Double(r.height)))
                if model.pinned == nil { print("3D pick: the ray hits nothing") }
            }
            model.interacting = false
            var scene = model.makeScene()
            scene.credit = ExportCredit.make(data: model.current?.attribution, width: Double(options.size.x), scale: options.scale,
                                             overlays: model.overlayCredits, mapCredit: model.mapCredit(),  // MARK: Live (M4)
                                             notes: [model.lowConfidenceSummary()].compactMap { $0 })
            scene.creditViewport = model.lowConfidenceCreditViewport()
            renderer.loadBasemapDetail(for: scene)
            let t3 = ContinuousClock.now
            let image = try renderer.renderImage(scene, width: options.size.x, height: options.size.y)
            let t4 = ContinuousClock.now
            try writePNG(image, to: output)
            print(String(format: "read %.0f ms, GPU wrap %.1f ms, first frame %.0f ms (incl. pipeline warm-up)",
                         readMs, wrapMs, t3.duration(to: t4).milliseconds))
            let detail = renderer.basemapDetailStatistics
            if detail.tiles > 0 {
                let levels = renderer.basemapDetailLevels.sorted { $0.key < $1.key }.map { "L\($0.value)" }.joined(separator: ", ")
                print("basemap detail: \(levels): \(detail.tiles) tiles, \(detail.vertices) vertices (\(detail.vertices * 32 / 1024) KB)")
            }
            for (i, d) in model.derived.enumerated() {
                var line = "\(viewportLetter(i)): \(d.title.trimmingCharacters(in: .whitespaces))"
                if let scale = d.scale {
                    line += " — \(scale.name), \(Self.number(scale.range.lowerBound))…\(Self.number(scale.range.upperBound)) \(scale.units)"
                }
                if d.lowConfidenceDimmed { line += " — \(ViewerModel.lowConfidenceNote)" }
                if let message = d.message { line += " — \(message)" }
                if let frame = model.hailFrame(i) { line += " — " + frame.summary }
                if let summary = model.rotationSummary(i) { line += " — " + summary }
                print(line)
            }
            if let dimming = model.lowConfidenceSummary() { print(dimming) }
            if let report = model.probe() {
                let c = report.cursor
                print(String(format: "probe at %.4f, %.4f", c.point.latitude, c.point.longitude)
                      + (c.height.map { String(format: ", %.2f km", $0 / 1000) } ?? ""))
                for line in report.lines { print("  \(line.letter) \(line.quantity): \(line.value) · \(line.context)") }
                for line in report.differences { print("  " + line) }
                for line in report.column { print("    " + line) }
                for line in report.station { print("    station: " + line) }
                if report.lines.isEmpty, let s = report.sample {
                    // One viewport: the gate under the cursor, every quantity of its sweep.
                    print("  " + s.values.map { "\($0.quantity.name) \(Presentation.gateText($0))" }.joined(separator: " · "))
                }
            }
            if options.measure {
                let ms = try renderer.measureGPUTime(scene, width: options.size.x, height: options.size.y, frames: 60)
                print(String(format: "GPU %.3f ms/frame idle (%d×%d, %@, %d viewports)", ms, options.size.x, options.size.y,
                             model.layout.title, scene.viewports.count))
                let annotations = scene.viewports.reduce(0) { $0 + $1.annotations.count }
                if annotations > 0 {
                    // The analysis overlays: drawn from precomputed outlines; nothing is analysed on the frame path.
                    var bare = scene
                    for i in bare.viewports.indices { bare.viewports[i].annotations = [] }
                    let without = try renderer.measureGPUTime(bare, width: options.size.x, height: options.size.y, frames: 60)
                    func sceneMs(_ body: () -> Void) -> Double {
                        let start = ContinuousClock.now
                        for _ in 0..<200 { body() }
                        return start.duration(to: .now).milliseconds / 200
                    }
                    let shown = model.analysis.settings.cellsShown
                    let withCells = sceneMs { _ = model.makeScene() }
                    model.analysis.settings.cellsShown = false
                    let withoutCells = sceneMs { _ = model.makeScene() }
                    model.analysis.settings.cellsShown = shown
                    print(String(format: "GPU %.3f ms/frame without the %d analysis annotations (+%.3f ms with them); CPU scene build %.3f ms with cells, %.3f ms without",
                                 without, annotations, ms - without, withCells, withoutCells))
                }
                if model.hasVolumeViews {
                    // Dragging: the map pans and every section line moves each frame (MAX panels recomputed coarsely,
                    // heavy views at half resolution); looping: full resolution, new data each frame.
                    let drag = try renderer.measureFrameTimes(width: options.size.x, height: options.size.y, frames: 60) { n in
                        model.pan(viewport: 0, byPixels: SIMD2(n % 2 == 0 ? 3 : -3, 2))
                        for i in model.sectionViewports {
                            if let p = model.sectionParameters(i) {
                                model.setSection(p.offset(by: n % 2 == 0 ? 400 : -400), viewport: i)
                            }
                        }
                        model.interacting = true
                        return model.makeScene()
                    }
                    model.interacting = false
                    print(String(format: "GPU %.3f ms/frame while dragging (p95 %.3f, max %.3f; CPU encode %.3f ms)",
                                 drag.mean, drag.p95, drag.max, drag.cpuMean))
                    // Settling: the full-resolution image a heavy view draws once 0.25 s after the last change,
                    // forced every frame here by a one-pixel pan.
                    let settle = try renderer.measureFrameTimes(width: options.size.x, height: options.size.y, frames: 30) { n in
                        model.pan(viewport: 0, byPixels: SIMD2(n % 2 == 0 ? 1 : -1, 0))
                        model.interacting = false
                        return model.makeScene()
                    }
                    print(String(format: "GPU %.3f ms/frame settling at full resolution after a change (p95 %.3f, max %.3f; CPU encode %.3f ms)",
                                 settle.mean, settle.p95, settle.max, settle.cpuMean))
                }
                if renderer.basemapDetailStatistics.tiles > 0 {
                    // Zooming in tenfold and back out while panning: levels change and tiles load in the background
                    // (the frame path only looks up what is resident).
                    let before = renderer.basemapDetailStatistics.loads
                    let size = SIMD2(Double(options.size.x), Double(options.size.y))
                    let sweep = try renderer.measureFrameTimes(width: options.size.x, height: options.size.y, frames: 100) { n in
                        let factor = n < 60 ? 1.04 : 1 / 1.04
                        model.zoom(viewport: 0, by: factor, aboutPixel: size / 2)
                        model.pan(viewport: 0, byPixels: SIMD2(12, 4))
                        model.interacting = true
                        return model.makeScene()
                    }
                    model.interacting = false
                    let after = renderer.basemapDetailStatistics
                    print(String(format: "GPU %.3f ms/frame zooming 10× in and out across detail levels (p95 %.3f, max %.3f; CPU encode %.3f ms, max %.3f ms); %d tiles loaded meanwhile, %d resident (%d vertices)",
                                 sweep.mean, sweep.p95, sweep.max, sweep.cpuMean, sweep.cpuMax, after.loads - before, after.tiles, after.vertices))
                }
                if let v3 = model.volume3DViewports.first {
                    try measure3D(model: model, renderer: renderer, viewport: v3, size: options.size)
                }
                let samplers = context.volumeSamplers.count + context.compositeSamplers.count
                print(String(format: "volume views: %d samplers cached; panel tables, images at rest, 3D bricks and images %.1f MB", samplers,
                             Double(renderer.volumeViewBytes) / 1_048_576))
                let planes = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
                print(String(format: "memory: %d volumes, %.0f MB of planes (shared by CPU and GPU), process footprint %.0f MB",
                             model.volumes.count, Double(planes) / 1_048_576, Double(Self.footprint()) / 1_048_576))
            }
            try writePanels(options, model: model)
            print(output.path)
            return 0
        } catch {
            printError("error: \(error)")
            return 1
        }
    }

    /// 3D view timings: full-resolution accumulation frames (each a full ray march), orbiting at half resolution,
    /// and stepping a playing loop (bricks of the next steps prepared after each frame); brick memory and build times.
    private static func measure3D(model: ViewerModel, renderer: Renderer, viewport v3: Int, size: SIMD2<Int>) throws {
        func row(_ name: String, _ t: FrameTimeStatistics) {
            print(String(format: "3D %@: GPU %.3f ms/frame (p95 %.3f, max %.3f; CPU encode %.3f ms)", name, t.mean, t.p95, t.max, t.cpuMean))
        }
        // Still camera, new image every frame: what each of the 8 accumulation frames costs.
        let idle = try renderer.measureFrameTimes(width: size.x, height: size.y, frames: 40) { n in
            model.rotate3D(viewport: v3, degrees: n % 2 == 0 ? 0.01 : -0.01)
            model.interacting = false
            return model.makeScene()
        }
        row("idle, accumulating at full resolution", idle)
        let orbit = try renderer.measureFrameTimes(width: size.x, height: size.y, frames: 60) { n in
            model.orbit3D(viewport: v3, byPixels: SIMD2(n % 2 == 0 ? 4 : -4, 1))
            model.interacting = true
            return model.makeScene()
        }
        model.interacting = false
        row("orbiting (half resolution)", orbit)
        let loop = model.loopIndices
        if loop.count > 1 {
            model.togglePlay()
            // First pass builds every brick (each step prepares the next after its frame); then steady stepping.
            var k = 0
            for _ in 0..<(loop.count + 2) {
                model.showVolume(at: loop.lowerBound + k % loop.count)
                k += 1
                let scene = model.makeScene()
                _ = try renderer.measureFrameTimes(width: size.x, height: size.y, frames: 1) { _ in scene }
            }
            let stepping = try renderer.measureFrameTimes(width: size.x, height: size.y, frames: 3 * loop.count) { _ in
                model.showVolume(at: loop.lowerBound + k % loop.count)
                k += 1
                return model.makeScene()
            }
            model.stopPlaying()
            row("time loop of \(loop.count) stepping every frame (half resolution)", stepping)
        }
        let s = renderer.volume3DStatistics
        let builds = s.buildMilliseconds.sorted()
        let dims = s.dimensions.map { "\($0.x)×\($0.y)×\($0.z)" } ?? "?"
        print(String(format: "3D bricks: %d × %@, %.0f MB (with macro cells, visibility, shadow); images %.0f MB; build GPU ms median %.1f, max %.1f",
                     s.bricks, dims, Double(s.brickBytes) / 1_048_576, Double(s.imageBytes) / 1_048_576,
                     builds.isEmpty ? .nan : builds[builds.count / 2], builds.last ?? .nan))
    }

    /// Which radar each viewport shows, the composite settings, radar visibility and weights (M6).
    private static func applyMultiRadarOptions(_ options: inout CommandLineOptions, model: ViewerModel, focus: Int) -> Bool {
        let m = options.multi
        func known(_ id: String) -> Bool {
            guard model.radars.contains(where: { $0.id == id }) else {
                printError("radar \(id) is not loaded; radars: \(model.radars.map(\.id).joined(separator: " "))")
                return false
            }
            return true
        }
        var settings = model.compositeSettings
        if let method = m.composite { settings.method = method }
        if let minutes = m.tolerance { settings.tolerance = minutes * 60 }
        settings.dualDoppler = settings.dualDoppler || m.dualDoppler
        model.compositeSettings = settings
        if let visible = m.visible {
            for id in visible { guard known(id) else { return false } }
            for r in model.radars { model.setRadarVisible(r.id, visible.contains(r.id)) }
        }
        for (id, w) in m.weights {
            guard known(id) else { return false }
            model.setRadarWeight(id, w)
        }
        if let d = m.diagnostic {
            let parts = d.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts[0] {
            case "value": model.setCompositeDiagnostic(0)
            case "source": model.setCompositeDiagnostic(1)
            case "beam", "beamheight", "height": model.setCompositeDiagnostic(2)
            case "coverage", "count": model.setCompositeDiagnostic(3)
            case "difference", "diff":
                if parts.count > 1 {
                    let ids = parts[1].split(separator: ",").map(String.init)
                    guard ids.count == 2, known(ids[0]), known(ids[1]),
                          let a = model.radars.firstIndex(where: { $0.id == ids[0] }),
                          let b = model.radars.firstIndex(where: { $0.id == ids[1] }) else { return false }
                    model.compositeSettings.diagnostic = .difference(a, b)
                    model.rebuildDerived()
                } else {
                    model.setCompositeDiagnostic(4)
                }
            default:
                printError("--diagnostic expects value|source|beam|coverage|difference[:a,b]")
                return false
            }
        }
        if let list = m.viewportRadars {
            for (i, entry) in list.enumerated() where model.viewports.indices.contains(i) && entry != "-" {
                if entry == "composite" {
                    model.setRadar(model.viewports[i].radar, composite: true, viewport: i, notifying: false)
                } else {
                    guard known(entry) else { return false }
                    model.setRadar(entry, composite: false, viewport: i, notifying: false)
                }
            }
        }
        if let id = m.radar {
            guard known(id) else { return false }
            model.setRadar(id, composite: false, viewport: focus, notifying: false)
        }
        // The method; and the composite in the focused viewport unless the layout already shows one (⌘9).
        if m.composite != nil, !model.viewports.contains(where: \.composite) {
            model.setRadar(model.viewports[focus].radar, composite: true, viewport: focus, notifying: false)
        }
        if let (a, b, beyond) = m.sectionRadars {
            guard known(a), known(b), let ra = model.radars.first(where: { $0.id == a }),
                  let rb = model.radars.first(where: { $0.id == b }) else { return false }
            let ab = Sphere.distanceAndBearing(from: ra.location, to: rb.location)
            let ba = Sphere.distanceAndBearing(from: rb.location, to: ra.location)
            // From `beyond` behind A to `beyond` past B.
            options.section = (Sphere.destination(from: ra.location, bearing: ab.bearing + 180, distance: beyond),
                               Sphere.destination(from: rb.location, bearing: ba.bearing + 180, distance: beyond))
        }
        model.rebuildDerived()
        if m.printState, let data = try? JSONEncoder().encode(model.radarSessionState), let text = String(data: data, encoding: .utf8) {
            print("session state: \(text)")
        }
        return true
    }

    /// The session's radars: volumes, the time shown and its offset from the focused viewport's.
    private static func printRadars(_ model: ViewerModel) {
        guard model.isMultiRadar else { return }
        let reference = model.current?.time
        for (n, r) in model.radars.enumerated() {
            let count = model.volumes.count { $0.siteID == r.id }
            var line = String(format: "radar %d %@ (%@) %.4f, %.4f: %d volume%@", n, r.id, r.name, r.latitude, r.longitude, count,
                              count == 1 ? "" : "s")
            if let reference, let v = model.nearestVolume(site: r.id, to: reference) {
                line += ", nearest " + Presentation.utcTime(v.time) + String(format: " (%+.0f min)", v.time.timeIntervalSince(reference) / 60)
            }
            print(line)
        }
    }

    /// Section line, CAPPI height, MAX layer, modes and sweep sets of the layout's volume views.
    private static func applyVolumeOptions(_ options: CommandLineOptions, model: ViewerModel, focus: Int, volume: RadarVolume) {
        if let product = options.planHail {
            model.showHailMap(product, viewport: focus)
        } else if let layer = options.planRotation {
            model.showRotationTrack(RotationTrackParameters(layer: layer), viewport: focus)
        } else if let plan = options.plan {
            model.showContent(plan, viewport: focus)
        }
        if let q = options.volumeQuantity {
            for i in model.viewports.indices where model.viewports[i].content.kind.isVolumeView {
                model.selectQuantity([q], viewport: i)
            }
            if options.section == nil, options.sectionAzimuth == nil { model.placeSections() }
        }
        let site = volume.site
        for i in model.viewports.indices {
            switch model.viewports[i].content {
            case .verticalSection(var p):
                if let (a, b) = options.section {
                    p = p.with(start: a, end: b)
                } else if let radial = options.sectionAzimuth {
                    let reach = volume.sweeps.map { BeamGeometry.standard.groundDistance(range: $0.maxRange, elevation: $0.elevation) }
                        .max() ?? 250_000
                    let line = VerticalSectionParameters.radial(site: site, azimuth: radial.azimuth, range: radial.range ?? reach)
                    p = p.with(start: line.start, end: line.end)
                }
                if let mode = options.mode { p.mode = mode }
                if let slab = options.slab {
                    p.slabHalfWidth = slab.halfWidth
                    if let op = slab.operator { p.slabOperator = op }
                }
                if let top = options.sectionTop { p.top = top }
                if options.autoHeight { p.autoHeight = true }
                if options.noBeamLines { p.beamCentreLines = false }
                if let sweeps = options.sweeps { p.selection = sweeps }
                model.setSection(p, viewport: i, interactive: false)
            case .cappi(var p):
                if let h = options.cappiHeight { p.height = h }
                if let mode = options.mode { p.mode = mode }
                if let sweeps = options.sweeps { p.selection = sweeps }
                model.updateContent(.cappi(p), viewport: i)
            case .max(var p):
                if let layer = options.maxLayer {
                    p.bottom = layer.lowerBound
                    p.top = layer.upperBound
                }
                if let op = options.maxOperator { p.operator = op }
                if options.noPanels { p.sidePanels = false }
                if let mode = options.mode { p.panelMode = mode }
                if let sweeps = options.sweeps { p.selection = sweeps }
                model.updateContent(.max(p), viewport: i)
            case .hail, .rotationTrack, .hodograph:
                break
            case .echoTop, .vil:
                if let sweeps = options.sweeps {
                    var content = model.viewports[i].content
                    content.sweepSelection = sweeps
                    model.updateContent(content, viewport: i)
                }
            case .volume3D(var p):
                let o = options.view3D
                guard o.isSet || options.mode != nil else { break }
                // A composite's 3D frame is centred on the session (the region still names a geographic point).
                let siteGeo = model.site3D(i) ?? GeoPoint(latitude: site.latitude, longitude: site.longitude)
                if let mode = options.mode { p.sampling = mode }
                if o.fullRegion { p.region = nil }
                if let r = o.region {
                    p.region = VolumeRegion(centre: Volume3DGeometry.local(r.centre, site: siteGeo), halfSize: r.halfSize, bottom: 0, top: r.top)
                }
                if let preset = o.preset {
                    model.updateContent(.volume3D(p), viewport: i)
                    model.apply3DPreset(preset, viewport: i)
                    if let applied = model.volume3DParameters(i) { p = applied }
                }
                if let mode = o.mode { p.mode = mode }
                if let e = o.exaggeration { p.exaggeration = e }
                if o.high { p.quality = .high }
                if o.cones { p.showsSweepCones = true }
                if o.noShadow { p.showsShadow = false }
                if let f = o.floor { p.floor = f }
                if let c = o.ceiling { p.ceiling = c }
                if o.sectionClip { p.sectionClip = true }
                if let f = o.fusion {
                    p.fusion = f == "height" ? .height : .quantity(Quantity(f))
                    if o.mode == nil { p.mode = .isosurface }
                }
                model.updateContent(.volume3D(p), viewport: i)
                if let g = model.geometry3D(i) {
                    if let c = o.camera {
                        var camera = OrbitCamera.framing(g.region, exaggeration: g.exaggeration, azimuth: c.azimuth, elevation: c.elevation,
                                                         aspect: g.aspect)
                        if let d = c.distance { camera.distance = d }
                        p.camera = camera
                    } else if let canonical = o.canonical {
                        p.camera = g.camera.viewing(canonical, region: g.region, exaggeration: g.exaggeration, aspect: g.aspect)
                    }
                    if let clip = o.clip {
                        let centre = SIMD3(g.region.centre.x, g.region.centre.y, 0)
                        p.clipPlane = ClipPlane3D.vertical(through: centre, facing: clip.azimuth).moved(by: clip.offset)
                        p.clipEnabled = true
                    }
                }
                model.updateContent(.volume3D(p), viewport: i)
            case .ppi:
                break
            }
        }
    }

    /// Velocity mode, storm motion and cell options; then every volume is analysed now. Returns the wall time (ms).
    private static func applyAnalysisOptions(_ options: CommandLineOptions, model: ViewerModel) -> Double {
        var settings = AnalysisSettings()
        settings.dealiased = !options.rawVelocity
        if let motion = options.motion { settings.motion = motion }
        if let t = options.cellThreshold {
            settings.cellsShown = true
            settings.cellThreshold = t
        }
        settings.likeWithLike = !options.noLikeWithLike
        settings.followCell = options.followCell
        settings.cellPanel = options.cellPanel != nil
        for item in options.analysisSettings {
            switch item {
            case "no-chain": settings.chainVolumes = false
            case "dim": settings.dimLowConfidence = true
            case "fixed-velocity": settings.adaptiveVelocityRange = false
            case "shear-mask=on": settings.shearMask = .on
            case "shear-mask=off": settings.shearMask = .off
            case "shear-mask=auto": settings.shearMask = .automatic
            case "shear-kernel=standard": settings.shearKernel = .standard
            case "shear-kernel=fine": settings.shearKernel = .fine
            case "dealias-first-guess=off": settings.dealiasFirstGuess = .off
            case "dealias-first-guess=fallback": settings.dealiasFirstGuess = .fallback
            case "dealias-first-guess=override": settings.dealiasFirstGuess = .override
            default:
                if item.hasPrefix("freezing-level="), let h = CommandLineOptions.freezingLevelMetres(String(item.dropFirst(15))) {
                    model.analysis.userFreezingLevel = h
                }
            }
        }
        model.analysis.settings = settings
        let start = ContinuousClock.now
        model.analysis.runAllNow()
        if model.analysis.cellsWanted {
            model.analysis.runCellsNow(model.volumes, site: model.current.map { AnalysisStore.siteID($0.volume) })
        }
        let wall = start.duration(to: .now).milliseconds
        // Viewports re-resolve their quantities against the analysed volumes (dealiased velocity first).
        for i in model.viewports.indices { model.resolve(i, like: model.currentSweep(i)) }
        model.rebuildDerived()
        return wall
    }

    /// Per-volume analysis timings, the shown volume's dealiasing, and the cells.
    private static func printAnalysis(_ model: ViewerModel, wall: Double) {
        let analyses = model.volumes.compactMap { model.analysis.analysis($0.key) }
        guard !analyses.isEmpty else { return }
        func stat(_ name: String, _ values: [Double]) -> String {
            let sorted = values.sorted()
            return String(format: "%@ median %.0f / max %.0f ms", name, sorted[sorted.count / 2], sorted.last ?? 0)
        }
        print("analysis of \(analyses.count) volumes in \(String(format: "%.0f", wall)) ms (off the frame path): "
              + [stat("dealias", analyses.map(\.timings.dealias)), stat("VAD", analyses.map(\.timings.vad)),
                 stat("SRV", analyses.map(\.timings.stormRelative)), stat("LLSD", analyses.map(\.timings.shear)),
                 stat("TH−DBZH", analyses.map(\.timings.clutter)), stat("GPU wrap", analyses.map(\.timings.augment)),
                 stat("total", analyses.map(\.timings.total))].joined(separator: ", "))
        if let current = model.current, let a = model.analysis.analysis(current.key) {
            print("storm motion: \(a.motionTitle)")
            for line in model.dealiasDetails(current.key) { print("  " + line) }
            if model.environment.cases.isEmpty == false || model.analysis.userFreezingLevel != nil {
                for line in model.freezingLevelLines(current.key) { print("  " + line) }
            }
        }
        if let cells = model.analysis.cells {
            print(String(format: "cells ≥ %.0f dBZ%@: %d frames (%d segmented in %.0f ms), %d tracks (tracking %.1f ms)%@",
                         cells.threshold, cells.likeWithLike ? " like with like" : "", cells.frames.count, cells.segmentedFrames,
                         cells.segmentationMilliseconds, cells.tracking.tracks.count, cells.trackingMilliseconds,
                         cells.commonElevations.isEmpty ? "" : "; common sweeps " + cells.commonElevations.map { Presentation.elevation($0) }.joined(separator: " ")))
        }
    }

    /// Cell selection and follow, and couplet calipers on the focused PPI.
    private static func applyCellAndCaliperOptions(_ options: CommandLineOptions, model: ViewerModel, focus: Int) {
        if let choice = options.selectCell {
            let rows = model.cellRows()
            let id = choice == "top" ? rows.first?.trackID : Int(choice)
            if let id { model.selectTrack(id) } else { printError("--select-cell: no such cell (\(rows.count) cells in this volume)") }
        }
        if model.analysis.cellsWanted {
            let rows = model.cellRows()
            print("cells now (by VIL, " + CellSegmentation.rankingTieBreaks + "): id  rank  maxZ  Zht km  ET45 km  VIL  VILD  POH  HHI  MESH  Vrot  motion  centroid"
                  + "  (ET45: beam top; POH, VILD: " + ColumnProducts.hailEchoTopReferenceShort + "; ? poorly constrained, + lower bound)")
            for r in rows.prefix(10) {
                print("  " + CellPanel.columns.map { CellPanel.text($0.id, r).trimmingCharacters(in: .whitespaces) }.joined(separator: "  ")
                      + String(format: "  %.3f,%.3f", r.centroid.latitude, r.centroid.longitude))
            }
            if let t = model.selectedTrend() {
                print("trend of cell \(t.trackID): " + t.points.map { p in
                    String(format: "%@ %.0f dBZ/%.1f km/VIL %.0f (%d sweeps)", AnalysisCharts.hhmm.string(from: p.time), p.maxReflectivity,
                           p.maxLocation.height / 1000, p.vil, p.scanElevations.count)
                }.joined(separator: "; "))
            }
        }
        for (a, b) in options.calipers {
            model.measureCaliper(viewport: focus, from: a, to: b)
            if let r = model.analysis.calipers.last {
                print("caliper " + ViewerModel.caliperLines(r).joined(separator: " | "))
            }
        }
    }

    /// Place-name density, the observer annotation, the lightning overlay and the station plots (fetched here,
    /// synchronously).
    private static func applyOverlayOptions(_ options: CommandLineOptions, model: ViewerModel) {
        if let labels = options.labels { model.placeLabels = labels }
        if let (point, label) = options.observer {
            let spec = ObserverSpec(label: label, bearings: options.observerRays?.bearings ?? [],
                                    length: (options.observerRays?.km ?? 50) * 1000, radii: options.observerRings.map { $0 * 1000 })
            model.placeObserver(spec, at: point)
        }
        if let minutes = options.lightningMinutes {
            model.lightning.windowMinutes = minutes > 0 ? minutes : nil
            model.lightning.ageColours = options.lightningAge
            model.lightning.shown = true
            let start = ContinuousClock.now
            if let request = model.lightningRequest() {
                if let source = LightningSources.best(for: request.box), source.coverage(of: request.box).hasData {
                    do {
                        let data = try HeadlessLightning.fetch(source, request)
                        model.installLightning(data, request: request, fetchedAt: Date())
                        print(String(format: "lightning: %d strokes in %@ (%.0f ms; window %@)", data.strokes.count, "\(request.box)",
                                     start.duration(to: .now).milliseconds, LightningPlanner.window(model.lightningWindowMinutes)))
                    } catch {
                        printError("lightning: \(error.localizedDescription)")
                        model.lightning.status = .failed(error.localizedDescription)
                    }
                } else {
                    model.lightning.status = .noCoverage("No lightning coverage here")
                    print("lightning: no coverage for \(request.box)")
                }
            }
            for i in model.viewports.indices {
                if let layer = model.lightningLayer(i) { print("lightning \(viewportLetter(i)): \(layer.legend)") }
            }
        }
        applyStationOptions(options, model: model)
        model.notify(.scene)
    }

    /// The probe panel's text as panel lines: the cursor, a line per viewport, the differences.
    static func probePanelLines(_ report: ProbeReport) -> [PanelLine] {
        let c = report.cursor
        var header = String(format: "Cursor %.4f° %.4f°", c.point.latitude, c.point.longitude)
        if let h = c.height { header += String(format: " · %.2f km ASL", h / 1000) }
        if let t = c.time { header += " · " + Presentation.utcTime(t) }
        var lines = [PanelLine(header, style: .heading)]
        lines += report.lines.map { PanelLine("\($0.letter)  \($0.quantity)  \($0.value)  \($0.context)", style: $0.hasValue ? .row : .detail) }
        lines += report.differences.map { PanelLine($0, style: .row) }
        if report.lines.isEmpty, let s = report.sample {
            lines.append(PanelLine(s.values.map { "\($0.quantity.name) \(Presentation.gateText($0))" }.joined(separator: " · ")))
        }
        return lines
    }

    /// The side panels as images.
    private static func writePanels(_ options: CommandLineOptions, model: ViewerModel) throws {
        if let url = options.cellPanel {
            let rows = model.cellRows(), trend = model.selectedTrend()
            // The table's title is followed by the freezing level and −20 °C height its hail columns use.
            let width: CGFloat = 430
            let levels = AnalysisCharts.cellTableLevels(model.cellPanelLevels(), width: width)
            let extra = AnalysisCharts.cellTableLevelHeight * CGFloat(levels.count)
            try AnalysisCharts.writeImage(size: CGSize(width: width, height: 620 + extra), to: url) { ctx, rect in
                let split = rect.minY + 220 + extra
                AnalysisCharts.drawCellTable(ctx, rect: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: split - rect.minY),
                                             rows: rows, selected: model.analysis.settings.selectedTrack, levels: levels)
                AnalysisCharts.drawTrend(ctx, rect: CGRect(x: rect.minX, y: split, width: rect.width, height: rect.maxY - split), trend: trend)
            }
            print(url.path)
        }
        if let url = options.vadPanel {
            let series = model.vadSeries()
            let a = model.analysis.analysis(model.current?.key)
            try AnalysisCharts.writeImage(size: CGSize(width: 520, height: 330), to: url) { ctx, rect in
                AnalysisCharts.drawVAD(ctx, rect: rect, series: series.profiles, current: series.current, siteHeight: series.siteHeight,
                                       motion: a?.motion, motionTitle: a.map { "storm motion " + $0.motionTitle } ?? "")
            }
            print(url.path)
        }
        if let url = options.probePanel {
            let lines = model.probe().map(probePanelLines) ?? [PanelLine("Probe: no cursor (--cursor lat,lon)", style: .detail)]
            let width: CGFloat = 640
            let wrapped = AnalysisCharts.wrappedPanelLines(lines, width: width - 20)
            try AnalysisCharts.writeImage(size: CGSize(width: width, height: 16 + 15 * CGFloat(wrapped.count)), to: url) { ctx, rect in
                AnalysisCharts.drawPanelLines(ctx, rect: rect, lines: wrapped)
            }
            print(url.path)
        }
        if let url = options.dealiasPanel {
            let key = model.viewports[safe: model.focused]?.volumeKey ?? model.current?.key
            let width: CGFloat = 780
            let lines = AnalysisCharts.wrappedPanelLines(model.dealiasPanelLines(key),
                                                         width: width - 20)
            try AnalysisCharts.writeImage(size: CGSize(width: width, height: 34 + 15 * CGFloat(lines.count)), to: url) { ctx, rect in
                AnalysisCharts.drawPanelLines(ctx, rect: rect, lines: lines)
            }
            print(url.path)
        }
        if let url = options.environmentPanel {
            try writeEnvironmentPanel(model, to: url)
            print(url.path)
        }
        if let url = options.qvpPanel, let current = model.current {
            let profile = try? QuasiVerticalProfile.compute(volume: current.volume)
            try AnalysisCharts.writeImage(size: CGSize(width: 430, height: 360), to: url) { ctx, rect in
                AnalysisCharts.drawQVP(ctx, rect: rect, profile: profile, siteHeight: current.volume.site.height, note: nil)
            }
            print(url.path)
        }
    }

    /// The process's physical memory footprint (what Activity Monitor shows as Memory), bytes.
    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func printSummary(_ volume: RadarVolume) {
        print("\(volume.site.id) \(volume.site.name) \(Presentation.utcDateTime(volume.nominalTime)), \(volume.sweeps.count) sweeps")
        for (i, s) in volume.sweeps.enumerated() {
            let ni = s.nyquistVelocity.map { String(format: " NI %.1f", $0) } ?? ""
            let names = PolarSampler.orderedQuantities(Array(s.moments.keys)).map(\.name).joined(separator: ",")
            let birdbath = SweepMatching.isBirdbath(s) ? "  (birdbath: not a PPI)" : ""
            print(String(format: "  %2d  %5.2f°  %4d×%4d  %4.0f m  %3.0f km%@  %@%@",
                         i, s.elevation, s.rayCount, s.binCount, s.rangeStep, s.maxRange / 1000, ni, names, birdbath))
        }
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    /// A number for the log without floating-point noise: at most two decimals, trailing zeros dropped
    /// (−7.59525 → −7.6 for |v| ≥ 5; 0.2 stays 0.2; 75.0 → 75).
    static func number(_ v: Double) -> String {
        guard v.isFinite else { return "\(v)" }
        var text = String(format: abs(v) >= 5 ? "%.1f" : "%.2f", v)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }
}

/// The lightning fetch of `--render-png`: the main thread waits for it (the request runs on another thread).
enum HeadlessLightning {
    nonisolated static func fetch(_ source: any LightningSource, _ request: LightningRequest, timeout: TimeInterval = 120) throws -> LightningData {
        final class Box: @unchecked Sendable { var result: Result<LightningData, any Error>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await source.strokes(in: request.box, during: request.interval)) } catch { box.result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let result = box.result else {
            throw ObservationDataError.invalidRequest("Lightning fetch timed out after \(Int(timeout)) s")
        }
        return try result.get()
    }
}
