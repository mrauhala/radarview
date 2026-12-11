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
        case .ppi:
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
                notes.append("Viewport \(i): no volume of \(site ?? "its radar") near \(ISOTime.string(t)).")
                continue
            }
            if model.viewports[i].volumeKey != v.key { model.setTime(v.key, source: i) }
            if abs(v.time.timeIntervalSince(t)) > 300 { notes.append("Viewport \(i): nearest volume to \(ISOTime.string(t)) is \(ISOTime.string(v.time)).") }
        }
        return notes
    }

    /// `viewports[i].settings` (after the named parts of the viewport): everything in it is checked before anything
    /// changes.
    func applyViewportSettings(_ value: JSONValue, viewport i: Int) throws -> [String] {
        var r = try SettingsReader(value, path: "viewports[\(i)].settings")
        _ = r.value("time")  // applied first (applyViewportTimes)
        let quantities = try r.strings("quantities", maxCount: 12, maxLength: 20)
        let radar = try r.nullableString("radar", maxLength: 40)
        let bearing = try r.nullableNumber("section_bearing_deg", -360...720)
        var camera: Camera?
        if r.has("camera") {
            var g = try r.object("camera")
            let lat = try g.required("lat", -90...90), lon = try g.required("lon", -180...180), range = try g.required("range_m", 10...3_000_000)
            r.notes += g.finish()
            let rect = model.rect(i)
            camera = Camera(centre: GeoPoint(latitude: lat, longitude: lon), metresPerPixel: range / max(1, Double(min(rect.width, rect.height)) / 2))
        }
        var content = model.viewports[i].content
        var notes: [String] = []
        let kindKey = Self.settingsKey(content.kind)
        for key in ["section", "cappi", "max", "echo_top", "vil", "hail", "volume3d"] where key != kindKey && r.has(key) {
            _ = r.value(key)
            notes.append("Viewport \(i) shows \(Self.contentName(content)), so settings.\(key) was not applied.")
        }
        if r.has(kindKey) {
            var c = try r.object(kindKey)
            content = try Self.readContent(&c, into: content)
            notes += c.finish()
        }
        notes += r.finish()
        // Apply.
        if let radar, radar != model.viewports[i].radar {
            if let id = radar, !radarIDs.contains(id) {
                notes.append("Viewport \(i): radar \(id) is not loaded.")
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
        }
    }

    /// The content's parameters with the settings' values (all checked; nothing applied on an error).
    static func readContent(_ r: inout SettingsReader, into content: ViewportContent) throws -> ViewportContent {
        let km30 = 0.0...30_000.0
        func point(_ key: String) throws -> GeoPoint? {
            guard let p = try r.numbers(key, count: 2) else { return nil }
            guard (-90...90).contains(p[0]), (-180...180).contains(p[1]) else { throw ToolFailure("\(r.path).\(key): not a latitude, longitude.") }
            return GeoPoint(latitude: p[0], longitude: p[1])
        }
        switch content {
        case .ppi:
            return content
        case .verticalSection(var p):
            if let s = try point("start") { p.start = s }
            if let e = try point("end") { p.end = e }
            if let b = try r.number("bottom_m", km30) { p.bottom = b }
            if let t = try r.number("top_m", km30) { p.top = t }
            guard p.top > p.bottom else { throw ToolFailure("\(r.path): top_m must be above bottom_m.") }
            if let a = try r.bool("auto_height") { p.autoHeight = a }
            if let s = try r.number("slab_m", 0...20_000) { p.slabHalfWidth = s }
            if let o = try r.word("slab_operator", operatorWords) { p.slabOperator = o }
            if let m = try r.word("mode", samplingWords) { p.mode = m }
            if let b = try r.bool("beam_lines") { p.beamCentreLines = b }
            if let s = try r.sweeps("sweeps") { p.selection = s }
            return .verticalSection(p)
        case .cappi(var p):
            if let h = try r.number("height_m", km30) { p.height = h }
            if let b = try r.bool("pseudo") { p.pseudo = b }
            if let m = try r.word("mode", samplingWords) { p.mode = m }
            if let s = try r.sweeps("sweeps") { p.selection = s }
            return .cappi(p)
        case .max(var p):
            if let b = try r.number("bottom_m", km30) { p.bottom = b }
            if let t = try r.number("top_m", km30) { p.top = t }
            guard p.top > p.bottom else { throw ToolFailure("\(r.path): top_m must be above bottom_m.") }
            if let o = try r.word("operator", operatorWords) { p.operator = o }
            if let b = try r.bool("side_panels") { p.sidePanels = b }
            if let m = try r.word("panel_mode", samplingWords) { p.panelMode = m }
            if let s = try r.sweeps("sweeps") { p.selection = s }
            return .max(p)
        case .echoTop(var p):
            if let t = try r.number("threshold_dbz", -10...80) { p.threshold = t }
            if let o = try r.word("output", echoTopWords) { p.output = o }
            if let s = try r.sweeps("sweeps") { p.selection = s }
            return .echoTop(p)
        case .vil(var p):
            if let c = try r.number("cap_dbz", 30...80) { p.cap = c }
            if let s = try r.sweeps("sweeps") { p.selection = s }
            return .vil(p)
        case .hail(var p):
            if let w = try r.word("product", HailProduct.allCases.map { ($0.rawValue, $0) }) { p.product = w }
            return .hail(p)
        case .volume3D(var p):
            if let m = try r.word("mode", modeWords) { p.mode = m }
            if let preset = try r.nullableString("preset", maxLength: 20) {
                if let id = preset, !presetNames.contains(id) { throw ToolFailure("\(r.path).preset: unknown preset \(id).") }
                p.preset = preset
            }
            if let q = try r.word("quality", qualityWords) { p.quality = q }
            if let s = try r.word("sampling", samplingWords) { p.sampling = s }
            if let e = try r.nullableNumber("exaggeration", 1...20) { p.exaggeration = e }
            if let f = try r.nullableNumber("floor_m", -1000...30_000) { p.floor = f }
            if let c = try r.nullableNumber("ceiling_m", -1000...30_000) { p.ceiling = c }
            if let b = try r.bool("clip_on") { p.clipEnabled = b }
            if let b = try r.bool("section_clip") { p.sectionClip = b }
            if let s = try r.number("opacity_shift", -100...100) { p.opacityShift = s }
            if let g = try r.number("opacity_gain", 0.05...20) { p.opacityGain = g }
            if let b = try r.bool("shadow") { p.showsShadow = b }
            if let b = try r.bool("cones") { p.showsSweepCones = b }
            if let f = try r.string("fusion", maxLength: 20) {
                switch f {
                case "none": p.fusion = .none
                case "height": p.fusion = .height
                default:
                    guard f.wholeMatch(of: /[A-Za-z0-9_]{1,20}/) != nil else { throw ToolFailure("\(r.path).fusion: not a quantity.") }
                    p.fusion = .quantity(Quantity(f.uppercased()))
                }
            }
            let far = -2_000_000.0...2_000_000.0
            if r.has("region") {
                if var g = try r.nullableObject("region") {
                    let region = VolumeRegion(centre: SIMD2(try g.required("x_m", far), try g.required("y_m", far)),
                                              halfSize: try g.required("half_m", 1000...1_000_000),
                                              bottom: try g.required("bottom_m", -1000...30_000), top: try g.required("top_m", 0...40_000))
                    guard region.top > region.bottom else { throw ToolFailure("\(r.path).region: top_m must be above bottom_m.") }
                    _ = g.finish()
                    p.region = region
                } else {
                    p.region = nil
                }
            }
            if r.has("camera") {
                if var g = try r.nullableObject("camera") {
                    guard let t = try g.numbers("target_m", count: 3), t.allSatisfy({ far.contains($0) }) else {
                        throw ToolFailure("\(r.path).camera.target_m: three numbers (m) expected.")
                    }
                    p.camera = OrbitCamera(target: SIMD3(t[0], t[1], t[2]), azimuth: try g.required("azimuth_deg", -720...720),
                                           elevation: try g.required("elevation_deg", -90...90), distance: try g.required("distance_m", 1...10_000_000))
                    _ = g.finish()
                } else {
                    p.camera = nil
                }
            }
            if r.has("clip") {
                if var g = try r.nullableObject("clip") {
                    guard let pt = try g.numbers("point_m", count: 3), pt.allSatisfy({ far.contains($0) }),
                          let n = try g.numbers("normal", count: 3), n.allSatisfy({ (-1.0...1.0).contains($0) }), n.contains(where: { $0 != 0 }) else {
                        throw ToolFailure("\(r.path).clip: point_m and normal (three numbers each) expected.")
                    }
                    p.clipPlane = ClipPlane3D(point: SIMD3(pt[0], pt[1], pt[2]), normal: SIMD3(n[0], n[1], n[2]))
                    _ = g.finish()
                } else {
                    p.clipPlane = nil
                }
            }
            return .volume3D(p)
        }
    }

    /// The top-level `settings` (applied last): everything in it is checked before anything changes.
    func applyViewSettings(_ value: JSONValue) throws -> [String] {
        var r = try SettingsReader(value, path: "settings")
        let protocolNumber = try r.nullableNumber("protocol", 1...9).map { $0.map { Int($0) } }
        let locked = try r.bool("colours_locked")
        let follow = try r.bool("sections_follow_cursor")
        let loop = try r.nullableNumber("loop_length", 2...1000).map { $0.map { Int($0) } }
        let freezing = try r.nullableNumber("freezing_level_m", 0...8000)
        var composite: CompositeSettings?
        if r.has("composite") {
            var g = try r.object("composite")
            var c = model.compositeSettings
            if let m = try g.word("method", Self.methodWords) { c.method = m }
            if g.has("diagnostic") {
                if let pair = try g.numbers("diagnostic", count: 2, quiet: true) {
                    let a = Int(pair[0]), b = Int(pair[1])
                    guard model.radars.indices.contains(a), model.radars.indices.contains(b), a != b else {
                        throw ToolFailure("settings.composite.diagnostic: radars \(a) and \(b) are not both loaded.")
                    }
                    c.diagnostic = .difference(a, b)
                } else if let w = try g.word("diagnostic", [("value", CompositeDiagnostic.value), ("source", .source),
                                                            ("beam_height", .beamHeight), ("coverage", .coverage)]) {
                    c.diagnostic = w
                }
            }
            if let t = try g.number("tolerance_s", 0...7200) { c.tolerance = t }
            if let b = try g.bool("dual_doppler") { c.dualDoppler = b }
            if let s = try g.number("range_scale_m", 1000...2_000_000) { c.weighting.rangeScale = s }
            if let s = try g.number("height_scale_m", 10...100_000) { c.weighting.heightScale = s }
            if let u = try g.number("undetect_dbz", -100...20) { c.weighting.undetectValue = u }
            r.notes += g.finish()
            composite = c
        }
        var radarSettings: [(id: String, visible: Bool?, weight: Double?)] = []
        for (n, item) in (try r.array("radars", maxCount: 16) ?? []).enumerated() {
            var g = try SettingsReader(item, path: "settings.radars[\(n)]")
            guard let id = try g.string("id", maxLength: 40) else { throw ToolFailure("settings.radars[\(n)].id is missing.") }
            radarSettings.append((id, try g.bool("visible"), try g.number("weight", 0.05...10)))
            r.notes += g.finish()
        }
        var cells: (like: Bool?, follow: Bool?, track: Int??) = (nil, nil, nil)
        if r.has("cells") {
            var g = try r.object("cells")
            cells = (try g.bool("like_with_like"), try g.bool("follow"), try g.nullableNumber("track", 0...1_000_000).map { $0.map { Int($0) } })
            r.notes += g.finish()
        }
        var panels: [String: Bool] = [:]
        if r.has("panels") {
            var g = try r.object("panels")
            for key in ["cells", "vad", "qvp", "dealias", "environment"] { if let b = try g.bool(key) { panels[key] = b } }
            r.notes += g.finish()
        }
        let firstGuess = try r.word("first_guess", Self.firstGuessWords)
        var calipers: [CaliperRequest]?
        if let items = try r.array("calipers", maxCount: 20) {
            calipers = try items.enumerated().map { n, item in
                var g = try SettingsReader(item, path: "settings.calipers[\(n)]")
                guard let key = try g.string("volume", maxLength: 2048), let sweep = try g.number("sweep", 0...60),
                      let from = try g.numbers("from", count: 2) else { throw ToolFailure("settings.calipers[\(n)]: volume, sweep and from are needed.") }
                var to: [Double]?
                if let raw = g.value("to"), raw != .null { to = try g.numbers("to", count: 2) }
                let quantity = try g.nullableString("quantity", maxLength: 20) ?? nil
                r.notes += g.finish()
                for p in [from, to].compactMap({ $0 }) where !(-90...90).contains(p[0]) || !(-180...180).contains(p[1]) {
                    throw ToolFailure("settings.calipers[\(n)]: not a latitude, longitude.")
                }
                return CaliperRequest(volumeKey: key, sweepIndex: Int(sweep), from: LatLon(latitude: from[0], longitude: from[1]),
                                      to: to.map { LatLon(latitude: $0[0], longitude: $0[1]) }, quantity: quantity.map { Quantity($0.uppercased()) })
            }
        }
        var motion: StormMotion?
        if r.has("storm_motion") {
            var g = try r.object("storm_motion")
            let u = try g.required("u_ms", -100...100), v = try g.required("v_ms", -100...100)
            let label = try g.string("label", maxLength: 80) ?? "saved view"
            guard !label.unicodeScalars.contains(where: SavedEvent.isUnsafeScalar) else { throw ToolFailure("settings.storm_motion.label: control characters.") }
            r.notes += g.finish()
            motion = .fixed(u: u, v: v, label: label)
        }
        var cursor: (point: GeoPoint, height: Double?, time: Date?, viewport: Int)?
        if r.has("cursor") {
            var g = try r.object("cursor")
            let lat = try g.required("lat", -90...90), lon = try g.required("lon", -180...180)
            let height = try g.nullableNumber("height_m", -1000...40_000) ?? nil
            let time = try g.nullableString("time", maxLength: 40).flatMap { $0 }.map { text in
                guard let t = SavedEvent.parseTime(text) else { throw ToolFailure("settings.cursor.time must be a UTC time.") }
                return t
            }
            let viewport = Int(try g.required("viewport", 0...3))
            r.notes += g.finish()
            cursor = (GeoPoint(latitude: lat, longitude: lon), height, time, viewport)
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
                notes.append("settings.radars: \(s.id) is not loaded.")
                continue
            }
            if let v = s.visible, v != radar.visible { model.setRadarVisible(s.id, v) }
            if let w = s.weight, w != radar.weight { model.setRadarWeight(s.id, w) }
        }
        if let like = cells.like, like != model.analysis.settings.likeWithLike { model.toggleLikeWithLike() }
        if let track = cells.track, track != model.analysis.settings.selectedTrack { model.selectTrack(track) }
        if let f = cells.follow, f != model.analysis.settings.followCell { model.toggleFollowCell() }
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
            if model.viewports.indices.contains(cursor.viewport) {
                model.pinned = (Cursor4D(point: cursor.point, height: cursor.height, time: cursor.time), cursor.viewport)
            } else {
                notes.append("settings.cursor: viewport \(cursor.viewport) is not in the layout.")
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

    /// The opacity shift that makes `floor` the lowest value shown (nil: MIP or nothing visible).
    static func opacityShift(showingFrom floor: Double, _ p: Volume3DParameters, quantity: Quantity?) -> Double? {
        var unshifted = p
        unshifted.opacityShift = 0
        guard let base = visibleFloor(unshifted, quantity: quantity) else { return nil }
        return max(-100, min(100, floor - base))
    }
}

/// Reads one settings object: typed, range-checked values; keys it does not know become notes (a newer
/// RadarView's settings), never errors.
struct SettingsReader {
    let object: [String: JSONValue]
    let path: String
    private var used: Set<String> = []
    var notes: [String] = []

    init(_ value: JSONValue, path: String) throws {
        guard case .object(let o) = value else { throw ToolFailure("\(path) must be an object.") }
        guard o.count <= 64 else { throw ToolFailure("\(path) has too many entries.") }
        object = o
        self.path = path
    }

    func has(_ key: String) -> Bool { object[key] != nil }

    mutating func value(_ key: String) -> JSONValue? {
        used.insert(key)
        return object[key]
    }

    private func fail(_ key: String, _ what: String) -> ToolFailure { ToolFailure("\(path).\(key) must be \(what).") }

    mutating func bool(_ key: String) throws -> Bool? {
        guard let v = value(key) else { return nil }
        guard let b = v.boolValue else { throw fail(key, "true or false") }
        return b
    }

    mutating func number(_ key: String, _ range: ClosedRange<Double>) throws -> Double? {
        guard let v = value(key) else { return nil }
        guard let n = v.doubleValue, n.isFinite, range.contains(n) else { throw fail(key, "a number in \(range.lowerBound)…\(range.upperBound)") }
        return n
    }

    mutating func required(_ key: String, _ range: ClosedRange<Double>) throws -> Double {
        guard let n = try number(key, range) else { throw ToolFailure("\(path).\(key) is missing.") }
        return n
    }

    /// nil: absent; .some(nil): null.
    mutating func nullableNumber(_ key: String, _ range: ClosedRange<Double>) throws -> Double?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return .some(try number(key, range))
    }

    mutating func string(_ key: String, maxLength: Int) throws -> String? {
        guard let v = value(key) else { return nil }
        guard let s = v.stringValue, s.count <= maxLength, !s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw fail(key, "a string of at most \(maxLength) characters")
        }
        return s
    }

    mutating func nullableString(_ key: String, maxLength: Int) throws -> String?? {
        guard let v = value(key) else { return nil }
        if v == .null { return .some(nil) }
        return .some(try string(key, maxLength: maxLength))
    }

    mutating func word<T>(_ key: String, _ table: [(String, T)]) throws -> T? {
        guard let v = value(key) else { return nil }
        guard let s = v.stringValue, let hit = table.first(where: { $0.0 == s }) else {
            throw fail(key, "one of " + table.map(\.0).joined(separator: ", "))
        }
        return hit.1
    }

    /// Exactly `count` numbers; `quiet`: nil (not an error) when the value is not an array.
    mutating func numbers(_ key: String, count: Int, quiet: Bool = false) throws -> [Double]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue else {
            if quiet { return nil }
            throw fail(key, "\(count) numbers")
        }
        let numbers = items.compactMap(\.doubleValue).filter(\.isFinite)
        guard items.count == count, numbers.count == count else { throw fail(key, "\(count) numbers") }
        return numbers
    }

    mutating func strings(_ key: String, maxCount: Int, maxLength: Int) throws -> [String]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue, items.count <= maxCount else { throw fail(key, "a list of at most \(maxCount) names") }
        return try items.map { item in
            guard let s = item.stringValue, (1...maxLength).contains(s.count), s.wholeMatch(of: /[A-Za-z0-9_]+/) != nil else {
                throw fail(key, "a list of quantity names")
            }
            return s
        }
    }

    mutating func array(_ key: String, maxCount: Int) throws -> [JSONValue]? {
        guard let v = value(key) else { return nil }
        guard let items = v.arrayValue, items.count <= maxCount else { throw fail(key, "a list of at most \(maxCount) items") }
        return items
    }

    mutating func object(_ key: String) throws -> SettingsReader {
        guard let v = value(key) else { throw ToolFailure("\(path).\(key) is missing.") }
        return try SettingsReader(v, path: "\(path).\(key)")
    }

    /// nil: null (or absent).
    mutating func nullableObject(_ key: String) throws -> SettingsReader? {
        guard let v = value(key), v != .null else { return nil }
        return try SettingsReader(v, path: "\(path).\(key)")
    }

    /// `all`, `low_prf`, `doppler` or a list of sweep indices.
    mutating func sweeps(_ key: String) throws -> SweepSelection? {
        guard let v = value(key) else { return nil }
        switch v {
        case .string("all"): return .all
        case .string("low_prf"): return .coarseGates
        case .string("doppler"): return .fineGates
        case .array(let items):
            let n = items.compactMap(\.intValue)
            guard n.count == items.count, items.count <= 60, n.allSatisfy({ (0...60).contains($0) }) else { throw fail(key, "a list of sweep indices") }
            return .sweeps(Set(n))
        default:
            throw fail(key, "all, low_prf, doppler or a list of sweep indices")
        }
    }

    /// The notes for keys nobody read (with the notes gathered so far).
    func finish() -> [String] {
        let unknown = Set(object.keys).subtracting(used).sorted()
        return notes + (unknown.isEmpty ? [] : ["\(path): " + unknown.joined(separator: ", ") + " not known to this RadarView; left out."])
    }
}
