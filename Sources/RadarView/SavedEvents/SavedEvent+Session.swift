import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender

// The link between a saved event and the viewer: what is loaded becomes the event's data, the view becomes a
// `set_view_state` document (the representation `get_view_state` / `set_view_state` already use), and opening
// applies that document again, part by part.

extension SavedEvent {
    /// One loaded volume, as much as a saved event needs (the window passes `LoadedVolume`s through `init(_:)`).
    struct Loaded {
        var sourceID: String
        var siteID: String
        var siteName: String
        var time: Date
        var label: String
        /// The file(s) of a local volume (empty for downloaded data).
        var files: [URL]
    }

    /// The saved event of what is loaded: downloaded volumes grouped by source (radars in loading order, options
    /// from the volumes' labels or the options the event was opened with), local files by path, and the span of
    /// the volumes' nominal times. Nil when nothing is loaded.
    static func capture(_ volumes: [Loaded], name: String, note: String = "", view: JSONValue?, saved: Date = Date(),
                        options: [String: [String]] = [:]) -> SavedEvent? {
        guard let first = volumes.min(by: { $0.time < $1.time }), let last = volumes.max(by: { $0.time < $1.time }) else { return nil }
        var groups: [Radars] = []
        var files: [String] = []
        for v in volumes {
            if v.sourceID == "local" || v.sourceID.isEmpty || !v.files.isEmpty {
                for url in v.files where !files.contains(url.standardizedFileURL.path) { files.append(url.standardizedFileURL.path) }
                continue
            }
            let site = v.siteID
            if let i = groups.firstIndex(where: { $0.source == v.sourceID }) {
                if !groups[i].sites.contains(site) { groups[i].sites.append(site) }
            } else {
                groups.append(Radars(source: v.sourceID, sites: [site]))
            }
        }
        for i in groups.indices {
            let source = groups[i].source
            let labels = Set(volumes.filter { $0.sourceID == source }.map(\.label))
            var opts = groups[i].sites.compactMap { options["\(source)/\($0)"] }.first ?? []
            if source == "dmi", labels.count == 1, let label = labels.first {
                opts.removeAll { $0 == "fullrange" || $0 == "doppler" }
                if label == "fullRange" { opts.append("fullrange") } else if label == "doppler" { opts.append("doppler") }
            }
            if source == "dwd", labels == ["precip"], !opts.contains("precip"), !opts.contains("pcp") { opts.append("precip") }
            groups[i].options = opts.filter { $0.wholeMatch(of: /[a-z0-9]{1,24}/) != nil }.prefix(8).map { $0 }
        }
        return SavedEvent(name: name, note: note, saved: Date(timeIntervalSince1970: saved.timeIntervalSince1970.rounded(.down)),
                          start: first.time, end: last.time, radars: groups, files: Array(files.prefix(maximumFiles)), view: view,
                          writer: "RadarView \(RadarViewVersion.current)")
    }

    /// "Kuopio 2009-06-28 14:30–15:00", "Utajärvi + Nurmes 2021-06-22 13:30–14:30", "Kuopio + 2 radars …".
    static func defaultName(_ volumes: [Loaded]) -> String {
        guard let first = volumes.min(by: { $0.time < $1.time }), let last = volumes.max(by: { $0.time < $1.time }) else { return "Event" }
        var names: [String] = []
        for v in volumes {
            let name = cleanName(v.siteName.isEmpty ? v.siteID : v.siteName)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        let place = switch names.count {
        case 0: "Event"
        case 1: names[0]
        case 2: names[0] + " + " + names[1]
        default: names[0] + " + \(names.count - 1) radars"
        }
        let text = cleanName(String(place.prefix(60)) + " " + span(first.time, last.time))
        return String(text.unicodeScalars.filter { !isUnsafeScalar($0) }.map(Character.init).prefix(maximumNameLength))
    }
}

extension SavedEvent.Loaded {
    init(_ volume: LoadedVolume) {
        let reference = volume.reference
        let local = reference.sourceID == "local" || reference.sourceID.isEmpty
        self.init(sourceID: local ? "local" : reference.sourceID,
                  siteID: reference.siteID.isEmpty ? volume.siteID : reference.siteID,
                  siteName: volume.volume.site.name, time: volume.time, label: reference.label,
                  files: local ? (reference.isMultiPart ? reference.allParts.map(\.url) : [reference.url]).filter(\.isFileURL) : [])
    }
}

/// The options events were opened with, per "source/site" (DWD's moment set, DMI's scan type), so that saving what
/// they loaded keeps them. Kept for the run of the app only.
enum SavedEventOptions {
    static var bySite: [String: [String]] = [:]

    static func remember(_ request: EventRequest) {
        guard let source = request.source, !request.options.isEmpty else { return }
        bySite["\(source)/\(request.place.lowercased())"] = request.options.map { $0.lowercased() }
    }
}

// MARK: The view

extension MCPToolbox {
    /// The view as a `set_view_state` document that restores it: `get_view_state` without what is only reported
    /// (titles, per-viewport times, statuses), colour ranges as items, annotations replacing any there, the
    /// freezing level and storm motion as settings. Parts that do not pass the view schema are left out, so the
    /// result always does.
    func savedView() -> JSONValue {
        let state = viewState()
        var doc: [String: JSONValue] = [:]
        if let p = state["protocol"]?.intValue { doc["protocol"] = .int(p) } else if let l = state["layout"]?.stringValue { doc["layout"] = .string(l) }
        if let links = state["links"] {
            doc["links"] = ["elevation": links["elevation"] ?? false, "camera": links["camera"] ?? false, "time": links["time"] ?? false]
        }
        if let time = state["time"], time != .null { doc["time"] = time }
        doc["focused"] = state["focused"]
        doc["viewports"] = .array((state["viewports"]?.arrayValue ?? []).map(Self.restorableViewport))
        if let cursor = state["cursor"], cursor != .null {
            doc["cursor"] = ["lat": cursor["lat"] ?? .null, "lon": cursor["lon"] ?? .null]
        } else {
            doc["cursor"] = ["clear": true]
        }
        doc["colour_range"] = .array(model.rangeOverrides.sorted { $0.key.key < $1.key.key }.compactMap { group, range in
            Self.quantity(ofScaleGroup: group).map { ["quantity": .string($0.name), "min": .rounded(range.lowerBound, 3), "max": .rounded(range.upperBound, 3)] }
        }.prefix(8).map { $0 })
        doc["annotations"] = ["clear": true, "add": state["annotations"] ?? []]
        if let o = state["overlays"] {
            var overlays: [String: JSONValue] = [:]
            for key in ["rings", "spokes", "smoothing", "palettes", "labels", "cells", "cell_threshold_dbz", "isotherms"] { overlays[key] = o[key] }
            if let range = o["reflectivity_range"]?.stringValue, range != "custom" { overlays["reflectivity_range"] = .string(range) }
            if let l = o["lightning"] {
                overlays["lightning"] = ["on": l["on"] ?? false, "age_colours": l["age_colours"] ?? false,
                                         "window_minutes": l["window"]?.stringValue == "set" ? (l["window_minutes"] ?? 0) : 0]
            }
            if let s = o["stations"] {
                var stations: [String: JSONValue] = ["on": s["on"] ?? false]
                if let t = s["tolerance_minutes"], t != .null { stations["tolerance_minutes"] = t }
                overlays["stations"] = .object(stations)
            }
            doc["overlays"] = .object(overlays.filter { $0.value != .null })
        }
        if let v = state["velocity"] { doc["velocity"] = v }
        if let km = state["analysis"]?["freezing_level_km"], km != .null {
            doc["analysis"] = ["freezing_level_km": km]
        } else {
            doc["analysis"] = ["freezing_level_estimate": true]
        }
        switch state["storm_motion"] {
        case .string("vad")?: doc["storm_motion"] = ["vad": true]
        case .object(let m)?:
            if let model = m["model"] {
                doc["storm_motion"] = ["model": model]
            } else if let from = m["from_deg"], let speed = m["speed_ms"] {
                doc["storm_motion"] = ["from_deg": from, "speed_ms": speed]
            }
        default: break
        }
        // Everything else, exactly (raw units; null is meaningful there: automatic, none, whichever radar).
        doc["settings"] = state["settings"]
        return Self.prunedView(.object(doc.filter { $0.value != .null })).document
    }

    /// One viewport of `get_view_state` as a `set_view_state` item.
    static func restorableViewport(_ v: JSONValue) -> JSONValue {
        var o: [String: JSONValue] = [:]
        for key in ["index", "content", "composite", "sweep", "elevation"] { o[key] = v[key] }
        if let radar = v["radar"], radar != .null { o["radar"] = radar }
        if let q = v["quantity"], q != .null { o["quantity"] = q } else if let q = v["requested_quantity"] { o["quantity"] = q }
        if let c = v["camera"] { o["camera"] = ["lat": c["lat"] ?? .null, "lon": c["lon"] ?? .null, "range_km": c["range_km"] ?? .null] }
        if let s = v["section"] {
            o["section"] = ["start": s["start"] ?? .null, "end": s["end"] ?? .null, "top_km": s["top_km"] ?? .null,
                            "bottom_km": s["bottom_km"] ?? .null, "mode": s["mode"] ?? .null, "slab_km": s["slab_km"] ?? .null]
        }
        if let c = v["cappi"] { o["cappi"] = ["height_km": c["height_km"] ?? .null] }
        if let m = v["max"] { o["max"] = ["bottom_km": m["bottom_km"] ?? .null, "top_km": m["top_km"] ?? .null, "operator": m["operator"] ?? .null] }
        if let e = v["echo_top"] { o["echo_top"] = ["threshold_dbz": e["threshold_dbz"] ?? .null] }
        if let d = v["volume3d"] {
            var p: [String: JSONValue] = ["mode": d["mode"] ?? .null, "preset": d["preset"] ?? .null, "quality": d["quality"] ?? .null]
            if d["full_coverage"]?.boolValue == true {
                p["full_coverage"] = true
            } else if let r = d["region"] {
                p["region"] = r
            }
            if let c = d["camera"] { p["camera"] = c }
            if let e = d["exaggeration"] { p["exaggeration"] = e }
            o["volume3d"] = .object(p)
        }
        var item = stripNulls(o)
        item["settings"] = v["settings"]
        return .object(item.filter { $0.value != .null })
    }

    private static func stripNulls(_ o: [String: JSONValue]) -> [String: JSONValue] {
        o.compactMapValues { value in
            if value == .null { return nil }
            if case .object(let inner) = value { return .object(stripNulls(inner)) }
            return value
        }
    }

    /// A quantity whose colour range is `group`'s (the view document names ranges by quantity).
    static func quantity(ofScaleGroup group: ScaleGroup) -> Quantity? {
        if group.key.hasPrefix("other:") { return Quantity(String(group.key.dropFirst(6))) }
        let candidates = ["DBZH", "VRADH", "WRADH", "ZDR", "RHOHV", "KDP", "PHIDP", "SNRH", "SQIH", "LDR", "ASHR", "VCONF", "CCORH"]
        return candidates.map { Quantity($0) }.first { ScaleGroup($0) == group }
    }

    /// A note on a part of a view that was not applied (refused, not valid here, or not fitting the loaded data).
    /// Every such note says "not applied": the settings reader's, set_view_state's and the saved view's own.
    nonisolated static func isRefusal(_ note: String) -> Bool { note.contains("not applied") }

    /// `doc` with every part the view schema refuses left out (a whole top-level field, one field of a viewport,
    /// one annotation or colour range), and the names of what was left out.
    static func prunedView(_ doc: JSONValue) -> (document: JSONValue, dropped: [String]) {
        guard case .object(var o) = doc else { return ([:], ["the view is not an object"]) }
        var dropped: [String] = []
        func valid(_ part: JSONValue) -> Bool { SchemaValidator.validate(part, against: viewSchema, path: "view").isEmpty }
        for key in o.keys.sorted() {
            guard let value = o[key], !valid([key: value]) else { continue }
            var repaired: JSONValue?
            switch (key, value) {
            case ("viewports", .array(let items)):
                var kept: [JSONValue] = []
                for item in items.prefix(4) {
                    guard case .object(var fields) = item, let index = fields["index"], valid(["viewports": [["index": index]]]) else {
                        dropped.append("a viewport")
                        continue
                    }
                    for (field, v) in fields where field != "index" && !valid(["viewports": [["index": index, field: v]]]) {
                        fields[field] = nil
                        dropped.append("viewport \(index.intValue ?? 0) \(field)")
                    }
                    kept.append(.object(fields))
                }
                repaired = .array(kept)
            case ("colour_range", .array(let items)):
                let kept = items.filter { valid(["colour_range": $0]) }
                if kept.count < items.count { dropped.append("\(items.count - kept.count) colour range(s)") }
                repaired = .array(Array(kept.prefix(8)))
            case ("annotations", .object(var fields)):
                if let add = fields["add"]?.arrayValue {
                    let kept = add.filter { valid(["annotations": ["add": [$0]]]) }
                    if kept.count < add.count { dropped.append("\(add.count - kept.count) annotation(s)") }
                    fields["add"] = .array(Array(kept.prefix(60)))
                }
                repaired = .object(fields)
            case (_, .object(var fields)):
                for (field, v) in fields where !valid([key: [field: v]]) {
                    fields[field] = nil
                    dropped.append("\(key).\(field)")
                }
                repaired = .object(fields)
            default:
                break
            }
            if let repaired, valid([key: repaired]) {
                o[key] = repaired
            } else {
                o[key] = nil
                dropped.append(key)
            }
        }
        return (.object(o), dropped)
    }

    /// Applies a saved view part by part (layout and links, time, each viewport's content and radar, its sweep —
    /// the elevation when that sweep no longer fits —, then its camera, section and other settings, then cursor,
    /// overlays, analysis settings, colour ranges, annotations, storm motion and focus): a part that no longer
    /// fits the loaded data is skipped with a note instead of stopping the rest. Colour ranges become exactly the
    /// saved ones. Returns the notes; those for a part not applied say so (`isRefusal`).
    func applySavedView(_ raw: JSONValue) -> [String] {
        guard !model.volumes.isEmpty else { return ["Nothing is loaded, so the saved view was not applied."] }
        let (doc, dropped) = Self.prunedView(raw)
        var notes: [String] = dropped.isEmpty ? [] : ["Not valid in this RadarView, so not applied: "
                                                      + dropped.prefix(6).joined(separator: ", ") + (dropped.count > 6 ? ", …" : "") + "."]
        func apply(_ part: JSONValue, _ what: String) -> Bool {
            do {
                notes += try applyView(part)
                return true
            } catch {
                notes.append("\(what) not applied: \(error.localizedDescription)")
                return false
            }
        }
        var layout: [String: JSONValue] = [:]
        for key in ["protocol", "layout", "links"] { layout[key] = doc[key] }
        if !layout.isEmpty { _ = apply(.object(layout), "Layout") }
        if let time = doc["time"] { _ = apply(["time": time], "Time") }
        let items = (doc["viewports"]?.arrayValue ?? []).filter { $0["index"]?.intValue != nil }
        func name(_ item: JSONValue) -> String { "Viewport \(["A", "B", "C", "D"][safe: item["index"]?.intValue ?? 0] ?? "?")" }
        // What each viewport shows, then its own time (a time step may place sections and cameras again), its sweep,
        // and the rest.
        for item in items {
            var identity: [String: JSONValue] = ["index": item["index"] ?? 0]
            for key in ["content", "radar", "composite", "quantity"] { identity[key] = item[key] }
            _ = apply(["viewports": [.object(identity)]], name(item))
        }
        for item in items {
            if let time = item["settings"]?["time"], time != .null {
                _ = apply(["viewports": [["index": item["index"] ?? 0, "settings": ["time": time]]]], name(item))
            }
        }
        for item in items {
            let index = item["index"] ?? 0
            if let sweep = item["sweep"] {
                let ok = (try? applyView(["viewports": [["index": index, "sweep": sweep]]])) != nil
                if !ok, let elevation = item["elevation"] {
                    _ = apply(["viewports": [["index": index, "elevation": elevation]]], name(item))
                } else if !ok {
                    notes.append("\(name(item)): sweep \(sweep.intValue ?? 0) is not in the loaded volume; not applied.")
                }
            } else if let elevation = item["elevation"] {
                _ = apply(["viewports": [["index": index, "elevation": elevation]]], name(item))
            }
        }
        for item in items {
            let index = item["index"] ?? 0
            for key in ["camera", "section", "cappi", "max", "echo_top", "volume3d"] {
                if let value = item[key] { _ = apply(["viewports": [["index": index, key: value]]], name(item)) }
            }
        }
        for item in items {
            if let value = item["settings"] { _ = apply(["viewports": [["index": item["index"] ?? 0, "settings": value]]], name(item)) }
        }
        if doc["colour_range"] != nil {
            model.rangeOverrides.removeAll()
            model.rebuildDerived()
        }
        for key in ["cursor", "overlays", "velocity", "analysis", "colour_range", "annotations"] {
            guard let value = doc[key] else { continue }
            // A pin saved with its settings comes back exactly from them below (also with no map view to pin through).
            if key == "cursor", value["clear"] == nil, doc["settings"]?["cursor"] != nil { continue }
            _ = apply([key: value], key.replacingOccurrences(of: "_", with: " ").capitalized)
        }
        if let m = doc["storm_motion"] {
            if m["from_deg"] != nil, doc["settings"]?["storm_motion"] != nil {
                // The fixed motion with its label comes exactly from settings below.
            } else if let from = m["from_deg"]?.doubleValue, let speed = m["speed_ms"]?.doubleValue {
                let w = WindVector(speed: speed, directionFrom: from)
                model.setStormMotion(.fixed(u: w.u, v: w.v, label: "saved event"))
            } else {
                _ = apply(["storm_motion": m], "Storm motion")
            }
        }
        if let settings = doc["settings"] { _ = apply(["settings": settings], "Settings") }
        if let focused = doc["focused"] { _ = apply(["focused": focused], "Focus") }
        model.interacting = false
        return notes
    }

    /// The saved event of the session (data and view) under `name`; nil when nothing is loaded.
    func savedEvent(named name: String, note: String = "") -> SavedEvent? {
        SavedEvent.capture(model.volumes.map(SavedEvent.Loaded.init), name: name, note: note, view: savedView(),
                           options: SavedEventOptions.bySite)
    }

    /// "Kuopio 2009-06-28 14:30–15:00" for what is loaded.
    func defaultSavedEventName() -> String {
        SavedEvent.defaultName(model.volumes.map(SavedEvent.Loaded.init))
    }
}
