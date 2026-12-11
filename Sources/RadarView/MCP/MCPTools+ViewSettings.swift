import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender

// MARK: MCP (M7)

/// The rest of the view document: `settings` in each viewport and at the top level of get_view_state and
/// set_view_state hold, in raw units, every setting of the view the named parts leave out or round (a section's
/// automatic height and slab operator, the VIL cap, 3D floor, ceiling, clip and opacity window, per-viewport times,
/// composite options, panels, calipers, the storm motion with its label…). They are checked here rather than in the
/// schema, to keep tools/list small. With them a saved event's view comes back as it was saved
/// (`SavedViewRoundTripTests.everyViewSettingRoundTrips` holds the view model to that).
extension MCPToolbox {
    /// The schema entries (in set_view_state's schema; the viewport's without a description, to keep tools/list small).
    static let settingsSchema: JSONValue = ["type": "object", "description": "As get_view_state gives it"]
    static let viewportSettingsSchema: JSONValue = ["type": "object"]

    // MARK: Words

    static let samplingWords: [(String, VolumeSamplingMode)] = [("beam", .beam), ("nearest", .nearest), ("interpolated", .interpolated)]
    static let operatorWords: [(String, VolumeOperator)] = [("max", .max), ("mean", .mean), ("min", .min)]
    static let echoTopWords: [(String, EchoTopOutput)] = [("height", .height), ("uncertainty", .uncertainty)]
    static let methodWords: [(String, CompositeMethod)] = [("max", .max), ("nearest", .nearest), ("lowest_beam", .lowestBeam), ("mean", .mean)]
    static let firstGuessWords: [(String, EnvironmentFirstGuess)] = [("off", .off), ("fallback", .fallback), ("override", .override)]
    static let modeWords: [(String, Volume3DMode)] = Volume3DMode.allCases.map { ($0.rawValue, $0) }
    static let qualityWords: [(String, BrickQuality)] = BrickQuality.allCases.map { ($0.rawValue, $0) }

    static func word<T: Equatable>(_ value: T, _ table: [(String, T)]) -> JSONValue { .string(table.first { $0.1 == value }?.0) }

    static func sweepsJSON(_ s: SweepSelection) -> JSONValue {
        switch s {
        case .all: "all"
        case .coarseGates: "low_prf"
        case .fineGates: "doppler"
        case .sweeps(let set): .array(set.sorted().map { .int($0) })
        }
    }

    static func diagnosticJSON(_ d: CompositeDiagnostic) -> JSONValue {
        switch d {
        case .value: "value"
        case .source: "source"
        case .beamHeight: "beam_height"
        case .coverage: "coverage"
        case .difference(let a, let b): .array([.int(a), .int(b)])
        }
    }

    // MARK: Reading

    /// Viewport `i`'s settings (get_view_state `viewports[i].settings`).
    func viewportSettings(_ i: Int) -> JSONValue {
        let state = model.viewports[i]
        var o: [String: JSONValue] = [
            "quantities": .array(state.quantities.map { .string($0.name) }),
            "radar": .string(state.radar),
            "section_bearing_deg": .rounded(state.sectionBearing, 6),
        ]
        if let loaded = model.loaded(i) { o["time"] = Self.iso(loaded.time) }
        if let camera = state.camera {
            let r = model.rect(i)
            o["camera"] = ["lat": .rounded(camera.centre.latitude, 7), "lon": .rounded(camera.centre.longitude, 7),
                           "range_m": .rounded(camera.metresPerPixel * Double(min(r.width, r.height)) / 2, 3)]
        }
        func point(_ p: GeoPoint) -> JSONValue { [.rounded(p.latitude, 7), .rounded(p.longitude, 7)] }
        switch state.content {
        case .ppi, .hodograph:
            break
        case .verticalSection(let p):
            o["section"] = [
                "start": point(p.start), "end": point(p.end), "bottom_m": .rounded(p.bottom, 3), "top_m": .rounded(p.top, 3),
                "auto_height": .bool(p.autoHeight), "slab_m": .rounded(p.slabHalfWidth, 3), "slab_operator": Self.word(p.slabOperator, Self.operatorWords),
                "mode": Self.word(p.mode, Self.samplingWords), "beam_lines": .bool(p.beamCentreLines), "sweeps": Self.sweepsJSON(p.selection),
            ]
        case .cappi(let p):
            o["cappi"] = ["height_m": .rounded(p.height, 3), "pseudo": .bool(p.pseudo), "mode": Self.word(p.mode, Self.samplingWords),
                          "sweeps": Self.sweepsJSON(p.selection)]
        case .max(let p):
            o["max"] = ["bottom_m": .rounded(p.bottom, 3), "top_m": .rounded(p.top, 3), "operator": Self.word(p.operator, Self.operatorWords),
                        "side_panels": .bool(p.sidePanels), "panel_mode": Self.word(p.panelMode, Self.samplingWords),
                        "sweeps": Self.sweepsJSON(p.selection)]
        case .echoTop(let p):
            o["echo_top"] = ["threshold_dbz": .rounded(p.threshold, 4), "output": Self.word(p.output, Self.echoTopWords),
                             "sweeps": Self.sweepsJSON(p.selection)]
        case .vil(let p):
            o["vil"] = ["cap_dbz": .rounded(p.cap, 4), "sweeps": Self.sweepsJSON(p.selection)]
        case .hail(let p):
            o["hail"] = ["product": .string(p.product.rawValue)]
        case .volume3D(let p):
            var v: [String: JSONValue] = [
                "mode": Self.word(p.mode, Self.modeWords), "preset": .string(p.preset), "quality": Self.word(p.quality, Self.qualityWords),
                "sampling": Self.word(p.sampling, Self.samplingWords), "exaggeration": .rounded(p.exaggeration, 6),
                "floor_m": .rounded(p.floor, 3), "ceiling_m": .rounded(p.ceiling, 3), "clip_on": .bool(p.clipEnabled),
                "section_clip": .bool(p.sectionClip), "opacity_shift": .rounded(p.opacityShift, 6), "opacity_gain": .rounded(p.opacityGain, 6),
                "shadow": .bool(p.showsShadow), "cones": .bool(p.showsSweepCones),
            ]
            switch p.fusion {
            case .none: v["fusion"] = "none"
            case .height: v["fusion"] = "height"
            case .quantity(let q): v["fusion"] = .string(q.name)
            }
            v["region"] = p.region.map { r in
                ["x_m": .rounded(r.centre.x, 3), "y_m": .rounded(r.centre.y, 3), "half_m": .rounded(r.halfSize, 3),
                 "bottom_m": .rounded(r.bottom, 3), "top_m": .rounded(r.top, 3)]
            } ?? .null
            v["camera"] = p.camera.map { c in
                ["target_m": [.rounded(c.target.x, 3), .rounded(c.target.y, 3), .rounded(c.target.z, 3)],
                 "azimuth_deg": .rounded(c.azimuth, 6), "elevation_deg": .rounded(c.elevation, 6), "distance_m": .rounded(c.distance, 3)]
            } ?? .null
            v["clip"] = p.clipPlane.map { c in
                ["point_m": [.rounded(c.point.x, 3), .rounded(c.point.y, 3), .rounded(c.point.z, 3)],
                 "normal": [.rounded(c.normal.x, 9), .rounded(c.normal.y, 9), .rounded(c.normal.z, 9)]]
            } ?? .null
            o["volume3d"] = .object(v)
        }
        return .object(o)
    }

    /// The window's settings (get_view_state `settings`).
    func viewSettings() -> JSONValue {
        let a = model.analysis.settings
        let c = model.compositeSettings
        var o: [String: JSONValue] = [
            "protocol": .int(model.protocolNumber),
            "colours_locked": .bool(model.coloursLocked),
            "sections_follow_cursor": .bool(model.sectionsFollowCursor),
            "loop_length": .int(model.loopRange.length),
            "freezing_level_m": .rounded(model.userFreezingLevel, 3),
            "composite": ["method": Self.word(c.method, Self.methodWords), "diagnostic": Self.diagnosticJSON(c.diagnostic),
                          "tolerance_s": .rounded(c.tolerance, 3), "dual_doppler": .bool(c.dualDoppler),
                          "range_scale_m": .rounded(c.weighting.rangeScale, 3), "height_scale_m": .rounded(c.weighting.heightScale, 3),
                          "undetect_dbz": .rounded(c.weighting.undetectValue, 3)],
            "radars": .array(model.radars.map { ["id": .string($0.id), "visible": .bool($0.visible), "weight": .rounded($0.weight, 6)] }),
            "cells": ["like_with_like": .bool(a.likeWithLike), "follow": .bool(a.followCell), "track": .int(a.selectedTrack)],
            "panels": ["cells": .bool(a.cellPanel), "vad": .bool(a.vadPanel), "qvp": .bool(a.qvpPanel), "dealias": .bool(a.dealiasPanel),
                       "environment": .bool(model.environment.preferences.panel)],
            "first_guess": Self.word(a.dealiasFirstGuess, Self.firstGuessWords),
            "calipers": .array(a.calipers.map { r in
                ["volume": .string(r.volumeKey), "sweep": .int(r.sweepIndex), "from": [.rounded(r.from.latitude, 7), .rounded(r.from.longitude, 7)],
                 "to": r.to.map { [.rounded($0.latitude, 7), .rounded($0.longitude, 7)] } ?? .null, "quantity": .string(r.quantity?.name)]
            }),
        ]
        if case .fixed(let u, let v, let label) = a.motion {
            o["storm_motion"] = ["u_ms": .rounded(u, 6), "v_ms": .rounded(v, 6), "label": .string(label)]
        }
        if let pinned = model.pinned {
            o["cursor"] = ["lat": .rounded(pinned.cursor.point.latitude, 7), "lon": .rounded(pinned.cursor.point.longitude, 7),
                           "height_m": .rounded(pinned.cursor.height, 3), "time": Self.iso(pinned.cursor.time), "viewport": .int(pinned.viewport)]
        }
        return .object(o)
    }

    // MARK: Writing

    /// The per-viewport times of `doc` (`viewports[].settings.time`), before anything else of the viewports: a time
    /// step can place sections and cameras again.
    func applyViewportTimes(_ doc: JSONValue) throws -> [String] {
        var notes: [String] = []
        for item in doc["viewports"]?.arrayValue ?? [] {
            guard let raw = item["settings"]?["time"], raw != .null else { continue }
            let i = item["index"]?.intValue ?? model.focused
            guard model.viewports.indices.contains(i) else { continue }
            guard let text = raw.stringValue, let t = try parseTime(text, name: "settings.time") else {
                throw ToolFailure("viewports[\(i)].settings.time must be a UTC time.")
            }
            let site = item["radar"]?.stringValue ?? model.radarID(i)
            guard let v = site.flatMap({ model.nearestVolume(site: $0, to: t) }) else {
                notes.append("Viewport \(i): no volume of \(site ?? "its radar") near \(ISOTime.string(t)); its time not applied.")
                continue
            }
            if model.viewports[i].volumeKey != v.key { model.setTime(v.key, source: i) }
            if abs(v.time.timeIntervalSince(t)) > 300 { notes.append("Viewport \(i): nearest volume to \(ISOTime.string(t)) is \(ISOTime.string(v.time)).") }
        }
        return notes
    }

    /// `viewports[i].settings` (after the named parts of the viewport). A value that cannot be used (out of range,
    /// wrong type) is left out with a note and the rest applies; so does a part that is all or nothing (a camera, a
    /// 3D box) when something in it is missing or wrong.
    func applyViewportSettings(_ value: JSONValue, viewport i: Int) throws -> [String] {
        var r = try SettingsReader(value, path: "viewports[\(i)].settings")
        _ = r.value("time")  // applied first (applyViewportTimes)
        let quantities = r.strings("quantities", maxCount: 12, maxLength: 20)
        let radar = r.nullableString("radar", maxLength: 40)
        let bearing = r.nullableNumber("section_bearing_deg", -360...720)
        let rect = model.rect(i)
        let camera = r.part("camera") { g in
            let lat = try g.required("lat", -90...90), lon = try g.required("lon", -180...180)
            let range = try g.required("range_m", Self.cameraRanges)
            let scale = range / max(1, Double(min(rect.width, rect.height)) / 2)
            return Camera(centre: GeoPoint(latitude: lat, longitude: lon),
                          metresPerPixel: min(max(scale, Camera.scaleLimits.lowerBound), Camera.scaleLimits.upperBound))
        }
        var content = model.viewports[i].content
        var notes: [String] = []
        let kindKey = Self.settingsKey(content.kind)
        for key in ["section", "cappi", "max", "echo_top", "vil", "hail", "volume3d"] where key != kindKey && r.has(key) {
            _ = r.value(key)
            notes.append("Viewport \(i) shows \(Self.contentName(content)), so settings.\(key) was not applied.")
        }
        if r.has(kindKey), let read = r.part(kindKey, { c in Self.readContent(&c, into: content) }) { content = read }
        notes += r.finish()
        // Apply.
        if let radar, radar != model.viewports[i].radar {
            if let id = radar, !radarIDs.contains(id) {
                notes.append("Viewport \(i): radar \(id) is not loaded; not applied.")
            } else {
                model.setRadar(radar, composite: model.viewports[i].composite, viewport: i)
            }
        }
        if content != model.viewports[i].content { model.updateContent(content, viewport: i) }
        if let quantities, !quantities.isEmpty {
            let chain = quantities.map { Quantity($0.uppercased()) }
            if chain != model.viewports[i].quantities {
                let sweep = model.currentSweep(i)
                let shown = model.viewports[i].quantity
                model.viewports[i].quantities = chain
                model.resolve(i, like: sweep)
                if let shown, model.viewports[i].quantity != shown, chain.contains(shown) { model.viewports[i].quantity = shown }
                model.rebuildDerived(i)
            }
        }
        if let bearing { model.viewports[i].sectionBearing = bearing }
        if let camera { model.viewports[i].camera = camera }  // this viewport's own (linked ones get theirs)
        model.notify(.all)
        return notes
    }

    /// `camera.range_m` (centre to the nearest edge): every zoom `Camera.scaleLimits` allows, at any viewport size.
    static let cameraRanges = 0.001...1e8
    /// The freezing level (m MSL): what the ⌥F form takes (−0.5 … 8 km).
    static let freezingLevels = -500.0...8000.0
    /// A fixed storm motion's components (m/s): the form takes up to 80 m/s, a cell's track can give more.
    static let stormMotionComponents = -200.0...200.0

    static func settingsKey(_ kind: ViewportContentKind) -> String {
        switch kind {
        case .ppi: "ppi"
        case .verticalSection: "section"
        case .cappi: "cappi"
        case .max: "max"
        case .echoTop: "echo_top"
        case .vil: "vil"
        case .hail: "hail"
        case .volume3D: "volume3d"
        case .hodograph: "hodograph"
        }
    }

    /// The content's parameters with the settings' values; a value that cannot be used keeps the current one (noted).
    static func readContent(_ r: inout SettingsReader, into content: ViewportContent) -> ViewportContent {
        let km30 = 0.0...30_000.0
        func point(_ key: String) -> GeoPoint? {
            guard let p = r.numbers(key, count: 2) else { return nil }
            guard (-90...90).contains(p[0]), (-180...180).contains(p[1]) else {
                r.refuse(key, "a latitude, longitude")
                return nil
            }
            return GeoPoint(latitude: p[0], longitude: p[1])
        }
        /// bottom_m and top_m as a pair: both left out when the top would not be above the bottom.
        func layer(_ bottom: Double, _ top: Double) -> (Double, Double) {
            let b = r.number("bottom_m", km30), t = r.number("top_m", km30)
            guard b != nil || t != nil else { return (bottom, top) }
            guard (t ?? top) > (b ?? bottom) else {
                r.notes.append("\(r.path): top_m must be above bottom_m; top_m and bottom_m not applied.")
                return (bottom, top)
            }
            return (b ?? bottom, t ?? top)
        }
        switch content {
        case .ppi, .hodograph:
            return content
        case .verticalSection(var p):
            if let s = point("start") { p.start = s }
            if let e = point("end") { p.end = e }
            (p.bottom, p.top) = layer(p.bottom, p.top)
            if let a = r.bool("auto_height") { p.autoHeight = a }
            if let s = r.number("slab_m", 0...ViewerModel.slabSteps.last!) { p.slabHalfWidth = s }
            if let o = r.word("slab_operator", operatorWords) { p.slabOperator = o }
            if let m = r.word("mode", samplingWords) { p.mode = m }
            if let b = r.bool("beam_lines") { p.beamCentreLines = b }
            if let s = r.sweeps("sweeps") { p.selection = s }
            return .verticalSection(p)
        case .cappi(var p):
            if let h = r.number("height_m", km30) { p.height = h }
            if let b = r.bool("pseudo") { p.pseudo = b }
            if let m = r.word("mode", samplingWords) { p.mode = m }
            if let s = r.sweeps("sweeps") { p.selection = s }
            return .cappi(p)
        case .max(var p):
            (p.bottom, p.top) = layer(p.bottom, p.top)
            if let o = r.word("operator", operatorWords) { p.operator = o }
            if let b = r.bool("side_panels") { p.sidePanels = b }
            if let m = r.word("panel_mode", samplingWords) { p.panelMode = m }
            if let s = r.sweeps("sweeps") { p.selection = s }
            return .max(p)
        case .echoTop(var p):
            if let t = r.number("threshold_dbz", -10...80) { p.threshold = t }
            if let o = r.word("output", echoTopWords) { p.output = o }
            if let s = r.sweeps("sweeps") { p.selection = s }
            return .echoTop(p)
        case .vil(var p):
            if let c = r.number("cap_dbz", 30...80) { p.cap = c }
            if let s = r.sweeps("sweeps") { p.selection = s }
            return .vil(p)
        case .hail(var p):
            if let w = r.word("product", HailProduct.allCases.map { ($0.rawValue, $0) }) { p.product = w }
            return .hail(p)
        case .volume3D(var p):
            if let m = r.word("mode", modeWords) { p.mode = m }
            if let preset = r.nullableString("preset", maxLength: 20) {
                if let id = preset, !presetNames.contains(id) {
                    r.refuse("preset", "one of " + presetNames.joined(separator: ", "))
                } else {
                    p.preset = preset
                }
            }
            if let q = r.word("quality", qualityWords) { p.quality = q }
            if let s = r.word("sampling", samplingWords) { p.sampling = s }
            if let e = r.nullableNumber("exaggeration", ViewerModel.exaggerationRange) { p.exaggeration = e }
            if let f = r.nullableNumber("floor_m", ViewerModel.floorCeilingRange) { p.floor = f }
            if let c = r.nullableNumber("ceiling_m", ViewerModel.floorCeilingRange) { p.ceiling = c }
            if let b = r.bool("clip_on") { p.clipEnabled = b }
            if let b = r.bool("section_clip") { p.sectionClip = b }
            if let s = r.number("opacity_shift", ViewerModel.opacityShiftRange) { p.opacityShift = s }
            if let g = r.number("opacity_gain", 0.05...20) { p.opacityGain = g }
            if let b = r.bool("shadow") { p.showsShadow = b }
            if let b = r.bool("cones") { p.showsSweepCones = b }
            if let f = r.string("fusion", maxLength: 20) {
                switch f {
                case "none": p.fusion = .none
                case "height": p.fusion = .height
                case _ where f.wholeMatch(of: /[A-Za-z0-9_]{1,20}/) != nil: p.fusion = .quantity(Quantity(f.uppercased()))
                default: r.refuse("fusion", "none, height or a quantity")
                }
            }
            // Local metres from the radar: as far as dragging the box on a zoomed-out map, or zooming the camera out
            // about a point off its target, takes them.
            let far = -2e7...2e7
            if let region = r.nullablePart("region", { g in
                let region = VolumeRegion(centre: SIMD2(try g.required("x_m", far), try g.required("y_m", far)),
                                          halfSize: try g.required("half_m", 1000...ViewerModel.regionHalfSizes.upperBound),
                                          bottom: try g.required("bottom_m", -1000...30_000), top: try g.required("top_m", 0...40_000))
                guard region.top > region.bottom else { throw ToolFailure("\(g.path).top_m must be above bottom_m") }
                return region
            }) {
                p.region = region
            }
            if let camera = r.nullablePart("camera", { g in
                let t = try g.requiredNumbers("target_m", count: 3, far)
                return OrbitCamera(target: SIMD3(t[0], t[1], t[2]), azimuth: try g.required("azimuth_deg", -720...720),
                                   elevation: try g.required("elevation_deg", -90...90), distance: try g.required("distance_m", 1...1e8))
            }) {
                p.camera = camera
            }
            if let clip = r.nullablePart("clip", { g in
                let pt = try g.requiredNumbers("point_m", count: 3, far), n = try g.requiredNumbers("normal", count: 3, -1...1)
                guard n.contains(where: { $0 != 0 }) else { throw ToolFailure("\(g.path).normal must not be zero") }
                return ClipPlane3D(point: SIMD3(pt[0], pt[1], pt[2]), normal: SIMD3(n[0], n[1], n[2]))
            }) {
                p.clipPlane = clip
            }
            return .volume3D(p)
        }
    }

    /// The top-level `settings` (applied last). As in a viewport's: a value that cannot be used is left out with a
    /// note, a part that is all or nothing (the storm motion, the cursor, one caliper) likewise, and the rest applies.
    func applyViewSettings(_ value: JSONValue) throws -> [String] {
        var r = try SettingsReader(value, path: "settings")
        let protocolNumber = r.nullableInteger("protocol", 1...9)
        let locked = r.bool("colours_locked")
        let follow = r.bool("sections_follow_cursor")
        let loop = r.nullableInteger("loop_length", 2...100_000)
        let freezing = r.nullableNumber("freezing_level_m", Self.freezingLevels)
        let radarCount = model.radars.count
        let composite = r.part("composite") { [model] g in
            var c = model.compositeSettings
            if let m = g.word("method", Self.methodWords) { c.method = m }
            if case .array(let pair)? = g.value("diagnostic") {
                // Indices of loaded radars: 1e19, −1, 0.5 or NaN are refused, never converted.
                if pair.count == 2, let a = SettingsReader.integer(pair[0], 0...max(0, radarCount - 1)),
                   let b = SettingsReader.integer(pair[1], 0...max(0, radarCount - 1)), a != b {
                    c.diagnostic = .difference(a, b)
                } else {
                    g.refuse("diagnostic", "two different indices of loaded radars (0…\(max(0, radarCount - 1)))")
                }
            } else if let w = g.word("diagnostic", [("value", CompositeDiagnostic.value), ("source", .source),
                                                     ("beam_height", .beamHeight), ("coverage", .coverage)]) {
                c.diagnostic = w
            }
            if let t = g.number("tolerance_s", 0...7200) { c.tolerance = t }
            if let b = g.bool("dual_doppler") { c.dualDoppler = b }
            if let s = g.number("range_scale_m", 1000...2_000_000) { c.weighting.rangeScale = s }
            if let s = g.number("height_scale_m", 10...100_000) { c.weighting.heightScale = s }
            if let u = g.number("undetect_dbz", -100...20) { c.weighting.undetectValue = u }
            return c
        }
        var radarSettings: [(id: String, visible: Bool?, weight: Double?)] = []
        for (n, item) in (r.array("radars", maxCount: 16) ?? []).enumerated() {
            let read = SettingsReader.read(item, path: "settings.radars[\(n)]", into: &r.notes) { g in
                guard let id = g.string("id", maxLength: 40) else { throw ToolFailure("\(g.path).id is missing") }
                return (id: id, visible: g.bool("visible"), weight: g.number("weight", 0.05...10))
            }
            if let read { radarSettings.append(read) }
        }
        let cells = r.part("cells") { g in
            (like: g.bool("like_with_like"), follow: g.bool("follow"), track: g.nullableInteger("track", 0...Int(Int32.max)))
        }
        let panels = r.part("panels") { g -> [String: Bool] in
            var panels: [String: Bool] = [:]
            for key in ["cells", "vad", "qvp", "dealias", "environment"] { if let b = g.bool(key) { panels[key] = b } }
            return panels
        } ?? [:]
        let firstGuess = r.word("first_guess", Self.firstGuessWords)
        let calipers = r.array("calipers", maxCount: 20).map { items in
            items.enumerated().compactMap { n, item in
                SettingsReader.read(item, path: "settings.calipers[\(n)]", into: &r.notes) { g in
                    guard let key = g.string("volume", maxLength: 2048) else { throw ToolFailure("\(g.path).volume is missing") }
                    let sweep = try g.requiredInteger("sweep", 0...60)
                    let from = try g.requiredNumbers("from", count: 2, -180...180)
                    let to = g.value("to") == nil || g.object["to"] == .null ? nil : try g.requiredNumbers("to", count: 2, -180...180)
                    let quantity = g.nullableString("quantity", maxLength: 20) ?? nil
                    for p in [from, to].compactMap({ $0 }) where !(-90...90).contains(p[0]) {
                        throw ToolFailure("\(g.path): not a latitude, longitude")
                    }
                    return CaliperRequest(volumeKey: key, sweepIndex: sweep, from: LatLon(latitude: from[0], longitude: from[1]),
                                          to: to.map { LatLon(latitude: $0[0], longitude: $0[1]) }, quantity: quantity.map { Quantity($0.uppercased()) })
                }
            }
        }
        let motion = r.part("storm_motion") { g -> StormMotion in
            let u = try g.required("u_ms", Self.stormMotionComponents), v = try g.required("v_ms", Self.stormMotionComponents)
            let label = g.string("label", maxLength: 80) ?? "saved view"
            guard !label.unicodeScalars.contains(where: SavedEvent.isUnsafeScalar) else { throw ToolFailure("\(g.path).label has control characters") }
            return .fixed(u: u, v: v, label: label)
        }
        let cursor = r.part("cursor") { g -> (point: GeoPoint, height: Double?, time: Date?, viewport: Int) in
            let lat = try g.required("lat", -90...90), lon = try g.required("lon", -180...180)
            let height = g.nullableNumber("height_m", -1000...40_000) ?? nil
            var time: Date?
            if let text = g.nullableString("time", maxLength: 40) ?? nil {
                guard let t = SavedEvent.parseTime(text) else { throw ToolFailure("\(g.path).time must be a UTC time") }
                time = t
            }
            let viewport = try g.requiredInteger("viewport", 0...3)
            return (GeoPoint(latitude: lat, longitude: lon), height, time, viewport)
        }
        var notes = r.finish()

        // Apply.
        if let locked, locked != model.coloursLocked { model.toggleColourLock() }
        if let follow, follow != model.sectionsFollowCursor {
            let bearings = model.viewports.map(\.sectionBearing)
            model.toggleSectionsFollowCursor()
            for i in model.viewports.indices { model.viewports[i].sectionBearing = bearings[i] }
        }
        if let loop { model.loopRange.length = loop }
        if let freezing, freezing != model.userFreezingLevel { model.setFreezingLevel(freezing) }
        if let composite, composite != model.compositeSettings {
            model.compositeSettings = composite
            model.setCompositeMethod(composite.method)  // persists, rebuilds and says so
        }
        for s in radarSettings {
            guard let radar = model.radars.first(where: { $0.id == s.id }) else {
                notes.append("settings.radars: \(s.id) is not loaded; not applied.")
                continue
            }
            if let v = s.visible, v != radar.visible { model.setRadarVisible(s.id, v) }
            if let w = s.weight, w != radar.weight { model.setRadarWeight(s.id, w) }
        }
        if let like = cells?.like, like != model.analysis.settings.likeWithLike { model.toggleLikeWithLike() }
        if let track = cells?.track, track != model.analysis.settings.selectedTrack { model.selectTrack(track) }
        if let f = cells?.follow, f != model.analysis.settings.followCell { model.toggleFollowCell() }
        if let b = panels["cells"], b != model.analysis.settings.cellPanel { model.toggleCellPanel() }
        if let b = panels["dealias"], b != model.analysis.settings.dealiasPanel { model.toggleDealiasPanel() }
        if let b = panels["vad"] { model.analysis.settings.vadPanel = b }
        if let b = panels["qvp"] { model.analysis.settings.qvpPanel = b }
        if let b = panels["environment"], b != model.environment.preferences.panel { model.toggleEnvironmentPanel() }
        if let firstGuess, firstGuess != model.analysis.settings.dealiasFirstGuess { model.setDealiasFirstGuess(firstGuess) }
        if let calipers, calipers != model.analysis.settings.calipers {
            let missing = calipers.filter { c in !model.volumes.contains { $0.key == c.volumeKey } }.count
            if missing > 0 { notes.append("\(missing) caliper(s) belong to volumes that are not loaded; they are kept but not drawn.") }
            model.analysis.settings.calipers = calipers
            let volumes = model.volumes
            model.analysis.remeasureCalipers { key in volumes.first { $0.key == key }?.volume }
        }
        if let motion, motion != model.analysis.settings.motion { model.setStormMotion(motion) }
        if let cursor {
            if let (c, viewport) = model.pinned, viewport == cursor.viewport, abs(c.point.latitude - cursor.point.latitude) <= 1e-7,
               abs(c.point.longitude - cursor.point.longitude) <= 1e-7, Self.same(c.height, cursor.height, within: 1e-3),
               Self.same(c.time?.timeIntervalSince1970, cursor.time?.timeIntervalSince1970, within: 1) {
                // Pinned so already (to get_view_state's precision), also where the layout no longer has that viewport.
            } else if model.viewports.indices.contains(cursor.viewport) {
                model.pinned = (Cursor4D(point: cursor.point, height: cursor.height, time: cursor.time), cursor.viewport)
            } else {
                notes.append("settings.cursor: viewport \(cursor.viewport) is not in the layout; not applied.")
            }
        }
        if let protocolNumber { model.protocolNumber = protocolNumber }
        model.saveAnalysisSettings()
        model.rebuildDerived()
        model.notify(.all)
        return notes
    }

    // MARK: floor_dbz

    /// `volume3d.floor_dbz`: the lowest value the 3D view shows (DVR: the first value drawn with visible opacity;
    /// isosurfaces: the lowest surface), by moving the opacity ramp (the 3D window/level's shift). nil for MIP.
    static func visibleFloor(_ p: Volume3DParameters, quantity: Quantity?) -> Double? {
        guard let quantity else { return nil }
        return Volume3DAutomatic.visibilityThreshold(p, quantity: quantity)
    }

    /// Both nil, or both within `tolerance`.
    static func same(_ a: Double?, _ b: Double?, within tolerance: Double) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a - b) <= tolerance
    }

    /// The opacity shift that makes `floor` the lowest value shown (nil: MIP or nothing visible).
    static func opacityShift(showingFrom floor: Double, _ p: Volume3DParameters, quantity: Quantity?) -> Double? {
        var unshifted = p
        unshifted.opacityShift = 0
        guard let base = visibleFloor(unshifted, quantity: quantity) else { return nil }
        return min(max(floor - base, ViewerModel.opacityShiftRange.lowerBound), ViewerModel.opacityShiftRange.upperBound)
    }
}

/// Reads one settings object: typed, range-checked values. A value it cannot use (wrong type, out of range, not a
/// whole number where one is needed) is left out with a note and the rest of the object still applies; keys it does
/// not know become notes too (a newer RadarView's settings). Nothing here throws but a part that is all or nothing
/// (`required`), and `part` turns that into a note.
struct SettingsReader {
    let object: [String: JSONValue]
    let path: String
    private var used: Set<String> = []
    var notes: [String] = []

    init(_ value: JSONValue, path: String) throws {
        guard case .object(let o) = value else { throw ToolFailure("\(path) must be an object") }
        guard o.count <= 64 else { throw ToolFailure("\(path) has too many entries") }
        object = o
        self.path = path
    }

    func has(_ key: String) -> Bool { object[key] != nil }

    mutating func value(_ key: String) -> JSONValue? {
        used.insert(key)
        return object[key]
    }

    /// Leaves `key` out, with a note saying what it must be.
    mutating func refuse(_ key: String, _ what: String) {
        notes.append("\(path).\(key) must be \(what); not applied.")
    }

    private mutating func refused<T>(_ key: String, _ what: String) -> T? {
        refuse(key, what)
        return nil
    }

    static func describe(_ range: ClosedRange<Double>) -> String { "a number in \(range.lowerBound)…\(range.upperBound)" }
    static func describe(_ range: ClosedRange<Int>) -> String { "a whole number in \(range.lowerBound)…\(range.upperBound)" }

    /// A finite number in `range`.
    static func number(_ value: JSONValue, _ range: ClosedRange<Double>) -> Double? {
        guard let n = value.doubleValue, n.isFinite, range.contains(n) else { return nil }
        return n
    }

    /// A whole number in `range`: 1e19, 2.5 and NaN are refused, never converted (`Int(_:)` traps on them).
    static func integer(_ value: JSONValue, _ range: ClosedRange<Int>) -> Int? {
        guard let d = value.doubleValue, let n = Int(exactly: d), range.contains(n) else { return nil }
        return n
    }

    mutating func bool(_ key: String) -> Bool? {
        guard let v = value(key) else { return nil }
        guard let b = v.boolValue else { return refused(key, "true or false") }
        return b
    }

    mutating func number(_ key: String, _ range: ClosedRange<Double>) -> Double? {
        guard let v = value(key) else { return nil }
        guard let n = Self.number(v, range) else { return refused(key, Self.describe(range)) }
        return n
    }

    mutating func integer(_ key: String, _ range: ClosedRange<Int>) -> Int? {
        guard let v = value(key) else { return nil }
        guard let n = Self.integer(v, range) else { return refused(key, Self.describe(range)) }
        return n
    }

    /// nil: absent or refused; .some(nil): null.
    mutating func nullableNumber(_ key: String, _ range: ClosedRange<Double>) -> Double?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return number(key, range).map { .some($0) }
    }

    /// nil: absent or refused; .some(nil): null.
    mutating func nullableInteger(_ key: String, _ range: ClosedRange<Int>) -> Int?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return integer(key, range).map { .some($0) }
    }

    /// In a part that is all or nothing: missing or unusable, the part is left out (see `part`).
    mutating func required(_ key: String, _ range: ClosedRange<Double>) throws -> Double {
        guard let v = value(key) else { throw ToolFailure("\(path).\(key) is missing") }
        guard let n = Self.number(v, range) else { throw ToolFailure("\(path).\(key) must be \(Self.describe(range))") }
        return n
    }

    mutating func requiredInteger(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
        guard let v = value(key) else { throw ToolFailure("\(path).\(key) is missing") }
        guard let n = Self.integer(v, range) else { throw ToolFailure("\(path).\(key) must be \(Self.describe(range))") }
        return n
    }

    /// Exactly `count` numbers in `range`.
    mutating func requiredNumbers(_ key: String, count: Int, _ range: ClosedRange<Double>) throws -> [Double] {
        guard let v = value(key) else { throw ToolFailure("\(path).\(key) is missing") }
        guard let items = v.arrayValue, items.count == count else { throw ToolFailure("\(path).\(key) must be \(count) numbers") }
        let numbers = items.compactMap { Self.number($0, range) }
        guard numbers.count == count else { throw ToolFailure("\(path).\(key) must be \(count) numbers in \(range.lowerBound)…\(range.upperBound)") }
        return numbers
    }

    mutating func string(_ key: String, maxLength: Int) -> String? {
        guard let v = value(key) else { return nil }
        guard let s = v.stringValue, s.count <= maxLength, !s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return refused(key, "a string of at most \(maxLength) characters")
        }
        return s
    }

    /// nil: absent or refused; .some(nil): null.
    mutating func nullableString(_ key: String, maxLength: Int) -> String?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return string(key, maxLength: maxLength).map { .some($0) }
    }

    mutating func word<T>(_ key: String, _ table: [(String, T)]) -> T? {
        guard let v = value(key) else { return nil }
        guard let s = v.stringValue, let hit = table.first(where: { $0.0 == s }) else {
            return refused(key, "one of " + table.map(\.0).joined(separator: ", "))
        }
        return hit.1
    }

    /// Exactly `count` finite numbers.
    mutating func numbers(_ key: String, count: Int) -> [Double]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue, items.count == count else { return refused(key, "\(count) numbers") }
        let numbers = items.compactMap(\.doubleValue).filter(\.isFinite)
        guard numbers.count == count else { return refused(key, "\(count) numbers") }
        return numbers
    }

    mutating func strings(_ key: String, maxCount: Int, maxLength: Int) -> [String]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue, items.count <= maxCount else { return refused(key, "a list of at most \(maxCount) names") }
        let names = items.compactMap { item -> String? in
            guard let s = item.stringValue, (1...maxLength).contains(s.count), s.wholeMatch(of: /[A-Za-z0-9_]+/) != nil else { return nil }
            return s
        }
        guard names.count == items.count else { return refused(key, "a list of quantity names") }
        return names
    }

    mutating func array(_ key: String, maxCount: Int) -> [JSONValue]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue, items.count <= maxCount else { return refused(key, "a list of at most \(maxCount) items") }
        return items
    }

    /// A part that is all or nothing (a camera, a 3D box, the storm motion), read by `read`: when something in it is
    /// missing or unusable (`read` throws) the whole part is left out with a note. Its own notes are kept.
    mutating func part<T>(_ key: String, _ read: (inout SettingsReader) throws -> T) -> T? {
        guard let v = value(key) else { return nil }
        return Self.read(v, path: "\(path).\(key)", into: &notes, read)
    }

    /// nil: absent or left out; .some(nil): null.
    mutating func nullablePart<T>(_ key: String, _ read: (inout SettingsReader) throws -> T) -> T?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return part(key, read).map { .some($0) }
    }

    /// `value` read by `read` as the settings object at `path`; nil, with a note in `notes`, when it cannot be.
    static func read<T>(_ value: JSONValue, path: String, into notes: inout [String], _ read: (inout SettingsReader) throws -> T) -> T? {
        do {
            var reader = try SettingsReader(value, path: path)
            let result = try read(&reader)
            notes += reader.finish()
            return result
        } catch {
            let reason = (error as? ToolFailure)?.message ?? "\(path) could not be read"
            notes.append(reason + "; \(path) not applied.")
            return nil
        }
    }

    /// `all`, `low_prf`, `doppler` or a list of sweep indices.
    mutating func sweeps(_ key: String) -> SweepSelection? {
        guard let v = value(key) else { return nil }
        switch v {
        case .string("all"): return .all
        case .string("low_prf"): return .coarseGates
        case .string("doppler"): return .fineGates
        case .array(let items):
            let n = items.compactMap { Self.integer($0, 0...60) }
            guard n.count == items.count, items.count <= 60 else { return refused(key, "a list of sweep indices") }
            return .sweeps(Set(n))
        default:
            return refused(key, "all, low_prf, doppler or a list of sweep indices")
        }
    }

    /// The notes for keys nobody read (with the notes gathered so far).
    func finish() -> [String] {
        let unknown = Set(object.keys).subtracting(used).sorted()
        return notes + (unknown.isEmpty ? [] : ["\(path): " + unknown.joined(separator: ", ") + " not known to this RadarView; not applied."])
    }
}
