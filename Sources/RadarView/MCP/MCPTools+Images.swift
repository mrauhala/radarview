import CoreGraphics
import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import UniformTypeIdentifiers

// MARK: MCP (M7)

extension MCPToolbox {
    static let disclaimer = "RadarView · radar analysis for decision support, not a warning product"

    func imageTools() -> [MCPTool] {
        let size = { (d: String, def: Int, max: Int) in Schema.integer(d, minimum: 240, maximum: max, default: def) }
        return [
            tool("render_image", "Render the view as an image",
                 """
                 Renders the current view (optionally changed first by a view document, which then stays) as an \
                 image: every viewport with its title strip and colour bar, plus a caption with the radar, the full \
                 UTC date and time, the colour range of each viewport, the data, lightning and map credits and a \
                 not-a-warning-product note (RadarView is decision support, not a warning product). With \
                 overlays.lightning or stations on, it waits for their data first. The image is returned for you to look at \
                 (scaled to inline_max_px) and saved full size in the RadarView output folder; the result lists the \
                 colour ranges used. Waits for dealiasing of the shown volumes first, so velocity is the dealiased field.
                 """,
                 input: Schema.object([
                    "view": Self.viewArgument,
                    "layout": Schema.string("Layout to use (same as view.layout, applied first)", enum: Self.layoutNames),
                    "width": size("Image width in pixels", 1600, 3200), "height": size("Image height in pixels (caption included)", 1200, 3200),
                    "format": Schema.string("File format", enum: ["png", "jpeg"], default: "png"),
                    "filename": Schema.string("File name in the output folder (letters, digits, - _ .); default from radar and time",
                                              pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", maxLength: 100),
                    "inline": Schema.boolean("Return the image in the result", default: true),
                    "inline_max_px": Schema.integer("Longer side of the returned copy", minimum: 256, maximum: 2000, default: 1280),
                    "wait_for_analysis": Schema.boolean("Wait for dealiasing of the shown volumes", default: true),
                 ]),
                 annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false)) { box, args, ctx in
                try await box.renderImage(args, ctx)
            },
            tool("render_animation", "Render a loop",
                 """
                 Renders the view at every loaded time between start and end into a GIF or MP4 in the output folder \
                 and returns a contact sheet of the frames with their UTC times to look at. Frames carry the \
                 render_image caption (decision support, not a warning product). aspect (16:9 by default side by \
                 side, else 4:3) or frame_size; viewport renders one viewport alone. Velocity colours stay one range \
                 for the whole loop (the robust maximum of the frames' adaptive ranges) unless colour_range is set.
                 """,
                 input: Schema.object([
                    "view": Self.viewArgument,
                    "layout": Schema.string("Layout to use (same as view.layout, applied first)", enum: Self.layoutNames),
                    "start": Schema.time("First time."), "end": Schema.time("Last time."),
                    "radar": Schema.string("Radar whose times are stepped", maxLength: 40),
                    "fps": Schema.number("Frames per second", minimum: 0.5, maximum: 15, default: 3),
                    "format": Schema.string("Animation format", enum: ["gif", "mp4"], default: "gif"),
                    "width": size("Frame width (default 1280 for 16:9, else 960)", 960, 1600),
                    "height": size("Frame height, caption included (default from aspect)", 720, 1600),
                    "aspect": Schema.string("Frame aspect (width:height, caption included) when height is not given",
                                            enum: ["16:9", "3:2", "4:3", "1:1"]),
                    "frame_size": Schema.string("Frame size as WIDTHxHEIGHT, e.g. 1280x720 (overrides width/height/aspect)",
                                                pattern: "^[0-9]{3,4}x[0-9]{3,4}$", maxLength: 9),
                    "viewport": Schema.integer("Render only this viewport (index) of the layout, full frame", minimum: 0, maximum: 3),
                    "columns": Schema.integer("Contact-sheet columns (default 2–4 by frame count)", minimum: 1, maximum: 6),
                    "thumbnail_width": Schema.integer("Contact-sheet tile width in pixels", minimum: 240, maximum: 900, default: 560),
                    "max_frames": Schema.integer("At most this many frames (thinned evenly)", minimum: 2, maximum: 72, default: 36),
                    "filename": Schema.string("File name in the output folder", pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", maxLength: 100),
                    "wait_for_analysis": Schema.boolean("Wait for dealiasing of every frame", default: true),
                 ]),
                 annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false)) { box, args, ctx in
                try await box.renderAnimation(args, ctx)
            },
        ]
    }

    /// The `view` argument of the render tools: the set_view_state document, validated in the handler (its full
    /// schema is listed once, under set_view_state, to keep the tool list small).
    static let viewArgument: JSONValue = [
        "type": "object",
        "description": "A view document as accepted by set_view_state (e.g. {\"protocol\":2,\"time\":\"2009-06-28T14:45Z\"}), applied before rendering; the change stays.",
    ]

    /// Applies the `layout` and `view` arguments (the view document validated against the view schema).
    /// A view that asks for a quantity the analysis makes (VRADDH, SRV, VCONF, VFOLD, shear) needs that analysis
    /// first: waits for the volumes at the view's time (else the one shown) when one of them lacks a quantity asked for.
    func waitForViewAnalysis(_ view: JSONValue?, context: ToolContext) async throws {
        guard let view else { return }
        let wanted = (view["viewports"]?.arrayValue ?? []).compactMap { $0["quantity"]?.stringValue?.uppercased() }
            .filter { $0 != "VELOCITY" && $0 != "REFLECTIVITY" }.map { Quantity($0) }
        guard !wanted.isEmpty else { return }
        let candidates: [LoadedVolume]
        if let time = try parseTime(view["time"]?.stringValue, name: "view.time") {
            // The nearest volume of each radar.
            candidates = Dictionary(grouping: model.volumes, by: \.siteID).values.compactMap { vs in
                vs.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
            }
        } else {
            candidates = model.current.map { [$0] } ?? []
        }
        let missing = candidates.filter { v in wanted.contains { !v.volume.quantities.contains($0) } && model.analysis.analysis(v.key) == nil }
        guard !missing.isEmpty else { return }
        await context.progress(0.05, of: 1, "Waiting for the analysis (dealiasing) of \(missing.count) volume(s)")
        try await waitForAnalysis(missing.map(\.key), context: context, releasingGate: true)
    }

    /// "0.5° 500 m".
    static func sweepText(_ s: Sweep) -> String {
        Presentation.elevation(s.elevation) + String(format: " %.0f m", s.rangeStep)
    }

    func applyViewArgument(_ args: MCPArguments, context: ToolContext) async throws -> [String] {
        var view = args["view"] ?? [:]
        if let layout = args.string("layout"), case .object(var o) = view, o["layout"] == nil, o["protocol"] == nil {
            o["layout"] = .string(layout)
            view = .object(o)
        }
        guard view.objectValue?.isEmpty == false else { return [] }
        let problems = SchemaValidator.validate(view, against: Self.viewSchema, path: "view")
        guard problems.isEmpty else { throw ToolFailure("The view document is not valid: " + problems.joined(separator: "; ") + ".") }
        let (resolved, notes) = try await resolveSectionThrough(view, context: context)
        return try notes + applyView(resolved)
    }

    // MARK: Rendering

    /// The keys of the volumes on screen, and of the volumes a rotation track's window accumulates.
    var shownKeys: [String] {
        Array(Set(model.viewports.indices.compactMap { model.loaded($0)?.key } + model.rotationWindowKeys))
    }

    /// Renders the model's view at `width × height` without changing what the window shows: the drawable size and
    /// map extents are swapped in for this frame only and restored before returning.
    func renderScene(width: Int, height: Int) async throws -> CGImage {
        await host.prepareRender()
        await settleHailMaps()
        await settleRotationTracks()
        let m = model
        let oldSize = m.drawableSize
        let oldRects = m.viewportRects
        let oldCameras = m.viewports.map(\.camera)
        m.drawableSize = SIMD2(Double(width), Double(height))
        let newRects = m.viewportRects
        for i in m.viewports.indices {
            if let c = oldCameras[safe: i] ?? nil, let a = oldRects[safe: i], let b = newRects[safe: i] {
                m.viewports[i].camera = ViewerModel.keepingExtent(c, from: a, to: b)
            }
        }
        defer {
            m.drawableSize = oldSize
            for i in m.viewports.indices where i < oldCameras.count { m.viewports[i].camera = oldCameras[i] }
            m.rebuildDerived()
            m.notify(.scene)
        }
        m.interacting = false
        m.rebuildDerived()
        var scene = m.makeScene()
        // The caption band carries the data and map attribution (the in-scene credit would overlap viewports).
        scene.credit = nil
        host.renderer.loadBasemapDetail(for: scene)
        let image = try host.renderer.renderImage(scene, width: width, height: height)
        // One note per viewport and reason, naming at most 4 labels.
        var groups: [(viewport: Int, reason: String, labels: [String])] = []
        for l in host.renderer.labelsLeftOut {
            if let k = groups.firstIndex(where: { $0.viewport == l.viewport && $0.reason == l.reason }) {
                groups[k].labels.append(l.label)
            } else {
                groups.append((l.viewport, l.reason, [l.label]))
            }
        }
        labelsLeftOut = groups.map { g in
            let names = g.labels.prefix(4).map { "\"\($0)\"" }.joined(separator: ", ") + (g.labels.count > 4 ? " and \(g.labels.count - 4) more" : "")
            return "Viewport \(["A", "B", "C", "D"][safe: g.viewport] ?? "\(g.viewport)"): label\(g.labels.count == 1 ? "" : "s") \(names) "
                + "left out (\(g.reason))."
        }
        return image
    }

    /// Waits (at most 2 min) for the hail maps on screen, computed in the background (`ViewerModel.hailMapsSettled`).
    func settleHailMaps() async {
        let deadline = Date().addingTimeInterval(120)
        model.scheduleHailMaps()
        while !model.hailMapsSettled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            model.scheduleHailMaps()
        }
    }

    /// Waits (at most 2 min) for the frames of the rotation tracks on screen (`ViewerModel.rotationTracksSettled`); their
    /// volumes' analysis is waited for before (`shownKeys`), with its own limit and message.
    func settleRotationTracks() async {
        let deadline = Date().addingTimeInterval(120)
        model.scheduleRotationTracks()
        while !model.rotationTracksSettled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            model.scheduleRotationTracks()
        }
        if !model.rotationViewports.isEmpty { model.rebuildDerived() }
    }

    func attribution() -> String? {
        let pairs = Array(Set(model.viewports.indices.compactMap { model.loaded($0) }.map { "\($0.reference.sourceID)|\($0.siteID)" }))
            .sorted().map { s -> (sourceID: String, siteID: String) in
                let parts = s.split(separator: "|", maxSplits: 1).map(String.init)
                return (parts[0], parts.count > 1 ? parts[1] : "")
            }
        return SourceAttribution.combined(pairs) ?? model.current?.attribution
    }

    /// "Data: … · Lightning: FMI open data (CC BY 4.0) · Map: …": the data credit, the credits of the map overlays
    /// shown (`ViewerModel.overlayCredits`: lightning, stations) and the map's.
    func creditLine() -> String {
        ([attribution().map { $0.hasPrefix("Data: ") ? $0 : "Data: " + $0 }] + model.overlayCredits.map { Optional($0) }
            + ["Map: " + model.mapCredit()])
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// The caption of an image `width` pixels wide: radar and full time, what each viewport shows, colour ranges,
    /// credits and the disclaimer; lines too long for the width are broken between their parts.
    func captionLines(width: Int) -> [(text: String, bold: Bool)] {
        MCPImaging.wrap(captionLines(), width: width, scale: MCPImaging.captionScale(width: width))
    }

    /// The caption's lines before wrapping.
    func captionLines() -> [(text: String, bold: Bool)] {
        // Titles that depend on the camera (the shear kernel at the view centre's range) as the image is drawn.
        model.refreshTitles()
        var head = "RadarView"
        if let v = model.current {
            let names = Set(model.viewports.indices.compactMap { model.loaded($0)?.volume.site }).map { "\($0.name) (\($0.id))" }.sorted()
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
            head = names.joined(separator: " + ") + " · " + f.string(from: v.time)
        }
        // The titles carry their viewport letter already.
        let titles = model.derived.map { $0.title.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var lines: [(String, Bool)] = [(head, true)]
        if !titles.isEmpty { lines.append((titles.joined(separator: "  |  "), false)) }
        let ranges = colourRangeTexts()
        if !ranges.isEmpty { lines.append(("Colours: " + ranges.joined(separator: "  |  "), false)) }
        if let dimming = model.lowConfidenceSummary() { lines.append((dimming, false)) }
        lines.append((creditLine(), false))
        lines.append((Self.disclaimer, false))
        return lines
    }

    /// Waits for the lightning overlay's fetch when it is on, so a render includes the strokes (the window's
    /// overlay fetches in the background). Notes when the area has no coverage or the fetch failed.
    func settleLightning(_ context: ToolContext?) async -> [String] {
        guard model.lightning.shown else { return [] }
        model.refreshLightning()
        if model.lightning.task != nil {
            await context?.progress(0.2, of: 1, "Fetching lightning (FMI open data)")
            // A fetch replaced meanwhile (the loaded span grew) is waited for too.
            for _ in 0..<3 where model.lightning.task != nil { await model.lightningSettled() }
        }
        switch model.lightning.status {
        case .noCoverage(let why):
            return ["Lightning: no coverage here (\(why)); no strokes are drawn, which does not mean no lightning."]
        case .failed(let why):
            return ["Lightning could not be fetched (\(why)); the image has no strokes."]
        default:
            return []
        }
    }

    /// Waits for the station overlay's fetch when it is on (as `settleLightning`). Notes when the area has no
    /// stations or the fetch failed.
    func settleStations(_ context: ToolContext?) async -> [String] {
        guard model.stations.shown else { return [] }
        model.refreshStations()
        if model.stations.task != nil {
            await context?.progress(0.2, of: 1, "Fetching station observations (FMI open data)")
            for _ in 0..<3 where model.stations.task != nil { await model.stationsSettled() }
        }
        switch model.stations.status {
        case .noCoverage(let why): return ["Stations: no observations here (\(why)); no station plots are drawn."]
        case .failed(let why): return ["Station observations could not be fetched (\(why)); the image has no station plots."]
        default: return []
        }
    }

    /// Viewports that show nothing useful (missing quantity, no data, analysis pending), as notes for the caller.
    func viewportProblems() -> [String] {
        model.derived.indices.compactMap { i in
            guard let message = model.derived[i].message, !message.isEmpty else { return nil }
            let letter = ["A", "B", "C", "D"][safe: i] ?? "\(i)"
            return "Viewport \(letter) (index \(i)): \(message)."
        }
    }

    /// The view at `width × height` (caption included).
    func renderCaptioned(width: Int, height: Int) async throws -> CGImage {
        await settleHailMaps()   // the caption describes the maps drawn
        await settleRotationTracks()
        let scale = MCPImaging.captionScale(width: width)
        let lines = captionLines(width: width)
        let band = MCPImaging.bandHeight(lines: lines.count, scale: scale)
        guard height - band >= 120 else { throw ToolFailure("The image is too small for the caption; use a height of at least \(band + 120).") }
        let scene = try await renderScene(width: width, height: height - band)
        return try MCPImaging.captioned(scene, lines: lines, scale: scale)
    }

    func defaultStem() -> String {
        guard let v = model.current else { return "radarview" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmm"
        let quantities = model.viewports.compactMap(\.quantity?.name)
        var names: [String] = []
        for q in quantities where !names.contains(q) { names.append(q) }
        return "\(v.siteID)-\(f.string(from: v.time))Z-" + names.prefix(4).joined(separator: "-")
    }

    func outputURL(filename: String?, stem: String, extension ext: String, allowed: [String]) throws -> URL {
        try output.prepare()
        if let filename {
            let name = (filename as NSString).pathExtension.isEmpty ? filename + "." + ext : filename
            return try output.file(named: name, extensions: allowed)
        }
        return try output.uniqueFile(stem: stem, extension: ext)
    }

    // MARK: render_image

    func renderImage(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        try await waitForLoad(.time(try parseTime(args["view"]?["time"]?.stringValue, name: "view.time")), context: context)
        try await waitForViewAnalysis(args["view"], context: context)
        var notes = try await applyViewArgument(args, context: context)
        try requireData()
        if args.bool("wait_for_analysis") ?? true { try await waitForAnalysis(shownKeys, context: context) }
        notes += await settleLightning(context)
        notes += await settleStations(context)
        let width = args.int("width") ?? 1600, height = args.int("height") ?? 1200
        let format = args.string("format") ?? "png"
        let type: UTType = format == "jpeg" ? .jpeg : .png
        let url = try outputURL(filename: args.string("filename"), stem: defaultStem(), extension: format == "jpeg" ? "jpg" : "png",
                                allowed: format == "jpeg" ? ["jpg", "jpeg"] : ["png"])
        await context.progress(0.3, of: 1, "Rendering \(width)×\(height)")
        let image = try await renderCaptioned(width: width, height: height)
        notes += labelsLeftOut
        notes += viewportProblems()
        let data = try MCPImaging.encode(image, type: type)
        try data.write(to: url, options: .atomic)
        var content: [ContentBlock] = []
        var inlineInfo: JSONValue = .null
        if args.bool("inline") ?? true {
            let small = try MCPImaging.downscaled(image, maxSide: args.int("inline_max_px") ?? 1280)
            let png = try MCPImaging.encode(small, type: .png)
            let (bytes, mime) = png.count <= 900_000 ? (png, "image/png") : (try MCPImaging.encode(small, type: .jpeg, quality: 0.82), "image/jpeg")
            content.append(.image(bytes, mimeType: mime))
            inlineInfo = ["width": .int(small.width), "height": .int(small.height), "mime_type": .string(mime)]
        }
        content.append(.resourceLink(uri: url.absoluteString, name: url.lastPathComponent, description: "Full-size render",
                                     mimeType: type.preferredMIMEType))
        let result: JSONValue = [
            "path": .string(url.path), "width": .int(image.width), "height": .int(image.height), "format": .string(format),
            "bytes": .int(data.count), "time": Self.iso(model.current?.time), "inline": inlineInfo,
            "viewports": .array(model.derived.map { .string($0.title.trimmingCharacters(in: .whitespaces)) }),
            "colour_ranges": .array(model.viewports.indices.map { colourRangeJSON($0) ?? .null }),
            "low_confidence": model.lowConfidenceSummary().map { .string($0) } ?? .null,
            "annotations": .int(model.userAnnotations.count),
            "lightning": model.lightning.shown ? .string(model.lightningStatusText ?? "on") : .null,
            "stations": model.stations.shown ? .string(model.stationStatusText ?? "on") : .null,
            "credits": .string(creditLine()),
            "notes": .array(notes.map { .string($0) }),
        ]
        let ranges = colourRangeTexts()
        let summary = "Rendered \(image.width)×\(image.height) \(format.uppercased()) of \(model.current.map { ISOTime.string($0.time) } ?? "?"); saved to \(url.path)."
            + (ranges.isEmpty ? "" : " Colours: " + ranges.joined(separator: "; ") + ".")
            + (notes.isEmpty ? "" : " Notes: " + notes.joined(separator: " "))
        return ToolResult(content: [.text(summary + "\n\n" + result.prettyText)] + content, structured: ToolResult.withSummary(summary, result))
    }

    // MARK: render_animation

    /// Frame size of a loop: frame_size, else width and height, the missing one from aspect (16:9 for side-by-side
    /// layouts, else 4:3). Even numbers (H.264), 240…1600.
    static func frameSize(_ args: MCPArguments, layout: ViewportLayout) throws -> (width: Int, height: Int) {
        func even(_ v: Double) -> Int { max(240, min(1600, Int((v / 2).rounded()) * 2)) }
        if let s = args.string("frame_size") {
            let parts = s.split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, (240...1600).contains(parts[0]), (240...1600).contains(parts[1]) else {
                throw ToolFailure("frame_size must be WIDTHxHEIGHT with each 240…1600, e.g. 1280x720.")
            }
            return (even(Double(parts[0])), even(Double(parts[1])))
        }
        let ratios: [String: Double] = ["16:9": 16.0 / 9, "3:2": 1.5, "4:3": 4.0 / 3, "1:1": 1]
        let wide = layout == .oneByTwo
        let aspect = args.string("aspect").flatMap { ratios[$0] } ?? (wide ? 16.0 / 9 : 4.0 / 3)
        let width = args.int("width") ?? (aspect >= 1.7 ? 1280 : 960)
        let height = args.int("height") ?? Int((Double(width) / aspect).rounded())
        return (even(Double(width)), even(Double(height)))
    }

    func renderAnimation(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let start = try parseTime(args.string("start"), name: "start")
        let end = try parseTime(args.string("end"), name: "end", relativeTo: start)
        try await waitForLoad(.range(start, end), context: context)
        try await waitForViewAnalysis(args["view"], context: context)
        if args.bool("wait_for_analysis") ?? true {
            // Every frame's volume, and the other radars' volumes shown with them, need their analysis (waited for
            // before the view changes, so other calls may run meanwhile).
            try await waitForAnalysis(model.volumes.map(\.key), context: context, releasingGate: true)
        }
        var notes = try await applyViewArgument(args, context: context)
        let radar = try radar(args.string("radar"))
        var frames = volumes(of: radar).filter { v in (start.map { v.time >= $0.addingTimeInterval(-60) } ?? true)
            && (end.map { v.time <= $0.addingTimeInterval(60) } ?? true) }
        guard frames.count >= 2 else {
            throw ToolFailure("Fewer than 2 loaded volumes of \(radar) in that range (loaded: \(timeSpan(volumes(of: radar)))).")
        }
        let maxFrames = args.int("max_frames") ?? 36
        if frames.count > maxFrames {
            let step = Double(frames.count - 1) / Double(maxFrames - 1)
            frames = (0..<maxFrames).map { frames[Int((Double($0) * step).rounded())] }
            notes.append("Thinned to \(maxFrames) frames.")
        }
        let format = args.string("format") ?? "gif"
        let fps = args.double("fps") ?? 3
        // One viewport on its own: the layout becomes single with that viewport for the loop, then comes back.
        let saved = (layout: model.layout, protocolNumber: model.protocolNumber, viewports: model.viewports, focused: model.focused)
        var single = false
        if let v = args.int("viewport") {
            guard model.viewports.indices.contains(v) else {
                throw ToolFailure("viewport \(v) does not exist; the layout has \(model.viewports.count).")
            }
            if model.viewports.count > 1 {
                let oldRect = model.rect(v)
                var state = model.viewports[v]
                model.layout = .single
                model.protocolNumber = nil
                state.camera = state.camera.map { ViewerModel.keepingExtent($0, from: oldRect, to: model.rect(0)) }
                model.viewports = [state]
                model.focused = 0
                model.rebuildDerived()
                single = true
            }
        }
        defer {
            if single {
                model.layout = saved.layout
                model.protocolNumber = saved.protocolNumber
                model.viewports = saved.viewports
                model.focused = saved.focused
                model.rebuildDerived()
                model.notify(.all)
            }
        }
        let (width, height) = try Self.frameSize(args, layout: model.layout)
        let url = try outputURL(filename: args.string("filename"),
                                stem: defaultStem().split(separator: "Z-", maxSplits: 1).first.map(String.init).map { $0 + "Z-loop" } ?? "radarview-loop",
                                extension: format, allowed: [format])
        if args.bool("wait_for_analysis") ?? true {
            // Volumes whose analysis the view change restarted (a new storm motion, mask or chaining setting).
            try await waitForAnalysis(model.volumes.map(\.key), context: context)
        }
        // One velocity colour range for the whole loop: the adaptive range follows each frame's field, so a colour
        // would mean another speed from frame to frame. Unless colour_range is set, every frame uses the robust
        // maximum of the frames' adaptive ranges (`VelocityRange.loopLimit`; the window does the same while a loop
        // plays).
        let frameKeys = frames.map(\.key)
        model.renderLoopKeys = frameKeys
        model.rebuildDerived()
        defer {
            model.renderLoopKeys = nil
            model.rebuildDerived()
            model.notify(.scene)
        }
        var loopRanges: [JSONValue] = []
        for i in model.viewports.indices {
            guard let q = model.viewports[i].quantity, QuantityFamily(q) == .velocity else { continue }
            let letter = ["A", "B", "C", "D"][safe: i] ?? "\(i)"
            if let set = model.rangeOverrides[ScaleGroup(q)] {
                notes.append(String(format: "Viewport %@ %@: your colour range %.1f…%.1f m/s is used in every frame.", letter, q.name,
                                    set.lowerBound, set.upperBound))
                continue
            }
            let limits = model.adaptiveVelocityLimits(i, over: frameKeys)
            guard let fixed = VelocityRange.loopLimit(limits), let low = limits.min(), let high = limits.max() else { continue }
            loopRanges.append(["viewport": .int(i), "quantity": .string(q.name), "min": .number(-fixed), "max": .number(fixed),
                               "frame_ranges_ms": [.number(low), .number(high)], "frames": .int(limits.count)])
            notes.append(String(format: "Viewport %@ %@: colours fixed at ±%.0f m/s for the whole loop (robust maximum of the frames' "
                                + "adaptive ranges, which span ±%.0f…±%.0f m/s); set colour_range to choose another.", letter, q.name,
                                fixed, low, high))
        }
        let originalKey = model.current?.key
        var images: [CGImage] = []
        var tiles: [(image: CGImage, label: String)] = []
        let tileStride = max(1, Int((Double(frames.count) / 12).rounded(.up)))
        let hhmm = DateFormatter()
        hhmm.locale = Locale(identifier: "en_US_POSIX")
        hhmm.timeZone = TimeZone(identifier: "UTC")
        hhmm.dateFormat = "HH:mm'Z'"
        let captionScale = MCPImaging.captionScale(width: width)
        defer { if let originalKey { model.showVolume(key: originalKey) } }
        // Each PPI's sweep as the view set it (elevation and gate length): frames that show another are noted.
        let asked: [Int: Sweep] = Dictionary(uniqueKeysWithValues: model.viewports.indices.compactMap { i in
            model.viewports[i].content.kind == .ppi ? model.currentSweep(i).map { (i, $0) } : nil
        })
        var otherSweep: [Int: [String]] = [:]
        for (n, frame) in frames.enumerated() {
            try context.checkCancellation()
            await context.progress(Double(n), of: Double(frames.count), "Frame \(n + 1) of \(frames.count): \(ISOTime.string(frame.time))")
            model.showVolume(key: frame.key)
            for note in await settleLightning(nil) where !notes.contains(note) { notes.append(note) }
            for note in await settleStations(nil) where !notes.contains(note) { notes.append(note) }
            let image = try await renderCaptioned(width: width, height: height)
            images.append(image)
            for note in labelsLeftOut where !notes.contains(note) { notes.append(note) }
            for problem in viewportProblems() where !notes.contains(problem) { notes.append(problem) }
            for (i, want) in asked {
                guard let shown = model.currentSweep(i) else { continue }
                if abs(shown.elevation - want.elevation) > 0.05 || shown.rangeStep != want.rangeStep {
                    otherSweep[i, default: []].append(hhmm.string(from: frame.time) + " " + Self.sweepText(shown))
                }
            }
            if n % tileStride == 0 || n == frames.count - 1, tiles.count < 12 {
                // The frame without its caption band (the sheet has its own footer).
                let band = MCPImaging.bandHeight(lines: captionLines(width: width).count, scale: captionScale)
                let map = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: max(1, image.height - band))) ?? image
                let what = model.viewports.indices.compactMap { i -> String? in
                    guard let q = model.viewports[i].quantity else { return nil }
                    let e = model.currentSweep(i).map { Presentation.elevation($0.elevation) } ?? ""
                    return [q.name, e].filter { !$0.isEmpty }.joined(separator: " ")
                }
                tiles.append((map, hhmm.string(from: frame.time) + "  " + what.joined(separator: " | ")))
            }
            await Task.yield()
        }
        for (i, list) in otherSweep.sorted(by: { $0.key < $1.key }) {
            guard let want = asked[i] else { continue }
            notes.append("Viewport \(["A", "B", "C", "D"][safe: i] ?? "\(i)"): \(list.count) of \(frames.count) frames have no "
                         + "\(Self.sweepText(want)) sweep with \(model.viewports[safe: i]?.quantity?.name ?? "the quantity") and show the nearest: "
                         + list.prefix(4).joined(separator: ", ") + (list.count > 4 ? " …" : "") + ".")
        }
        await context.progress(Double(frames.count), of: Double(frames.count), "Encoding \(format.uppercased())")
        try context.checkCancellation()
        switch format {
        case "mp4":
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("radarview-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await MCPImaging.mp4(images, fps: fps, to: temp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: url)
            }
        default:
            try MCPImaging.gif(images, fps: fps).write(to: url, options: .atomic)
        }
        let columns = args.int("columns") ?? (tiles.count <= 4 ? 2 : tiles.count <= 9 ? 3 : 4)
        let tileWidth = args.int("thumbnail_width") ?? 560
        var footer: [(text: String, bold: Bool)] = [
            ("\(radar) · \(ISOTime.string(frames[0].time)) – \(ISOTime.string(frames[frames.count - 1].time)) · \(frames.count) frames at \(fps) fps", true),
        ]
        let ranges = colourRangeTexts()
        if !ranges.isEmpty { footer.append(("Colours: " + ranges.joined(separator: "  |  "), false)) }
        if let dimming = model.lowConfidenceSummary() { footer.append((dimming, false)) }
        footer += [(creditLine(), false), (Self.disclaimer, false)]
        let sheet = try MCPImaging.contactSheet(tiles, columns: columns, maxWidth: 4 + columns * (tileWidth + 4), footer: footer)
        let sheetURL = try output.uniqueFile(stem: url.deletingPathExtension().lastPathComponent + "-sheet", extension: "png")
        let sheetData = try MCPImaging.encode(sheet, type: .png)
        try sheetData.write(to: sheetURL, options: .atomic)
        // The returned copy: at most 2000 px wide (the saved sheet is full size).
        let shown = sheet.width > 2000 ? try MCPImaging.downscaled(sheet, maxSide: 2000) : sheet
        let shownPNG = shown === sheet ? sheetData : try MCPImaging.encode(shown, type: .png)
        let inline = shownPNG.count <= 900_000 ? (shownPNG, "image/png") : (try MCPImaging.encode(shown, type: .jpeg, quality: 0.85), "image/jpeg")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        let result: JSONValue = [
            "path": .string(url.path), "format": .string(format), "frames": .int(frames.count), "fps": .number(fps),
            "width": .int(images.first?.width ?? width), "height": .int(images.first?.height ?? height), "bytes": .int(size),
            "times": .array(frames.map { Self.iso($0.time) }), "contact_sheet": .string(sheetURL.path),
            "contact_sheet_size": [.int(sheet.width), .int(sheet.height)], "columns": .int(columns),
            "single_viewport": args.int("viewport").map { .int($0) } ?? .null,
            "colour_ranges": .array(ranges.map { .string($0) }),
            "loop_colour_ranges": .array(loopRanges),
            "low_confidence": model.lowConfidenceSummary().map { .string($0) } ?? .null,
            "credits": .string(creditLine()),
            "notes": .array(notes.map { .string($0) }),
        ]
        let summary = "Rendered a \(frames.count)-frame \(format.uppercased()) loop of \(radar) (\(ISOTime.string(frames[0].time)) – "
            + "\(ISOTime.string(frames[frames.count - 1].time))) to \(url.path). The contact sheet below shows \(tiles.count) of the frames."
            + (loopRanges.isEmpty ? "" : " Velocity colours are one range for every frame: "
               + loopRanges.compactMap { r in r["max"]?.doubleValue.map { String(format: "±%.0f m/s", $0) } }.joined(separator: ", ")
               + " (robust maximum of the frames' adaptive ranges).")
        return ToolResult(content: [.text(summary + "\n\n" + result.prettyText), .image(inline.0, mimeType: inline.1),
                                    .resourceLink(uri: url.absoluteString, name: url.lastPathComponent, description: "Animation",
                                                  mimeType: format == "mp4" ? "video/mp4" : "image/gif")],
                          structured: ToolResult.withSummary(summary, result))
    }
}
