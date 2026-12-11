import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender

/// A section line through a cell, as `MCPToolbox.cellSection` resolved it.
struct CellSectionChoice {
    var line: CellSectionLine
    /// "track 3", "track 3 (core 1.2 km from the point asked, the nearest of 2 within 10 km)".
    var label: String
    var trackID: Int?
    /// The volume whose cell the line goes through (another than the one asked when the track is not there).
    var time: Date
    /// Where the line was asked to start (nil: the radar).
    var observer: GeoPoint?
    var notes: [String]
}

extension MCPToolbox {
    /// True when a `through` names a cell (`cell`, or `radius_km` around lat/lon).
    static func throughCell(_ through: JSONValue?) -> Bool {
        guard let through else { return false }
        return through["cell"] != nil || through["radius_km"] != nil
    }

    /// The `through` properties that name a cell, shared by the section viewport and cross_section_data.
    static let cellThroughProperties: [String: JSONValue] = [
        "cell": Schema.integer("Track id (list_cells)", minimum: 0),
        "radius_km": Schema.number("Cell nearest lat/lon, within", minimum: 1, maximum: 100),
        "aim": Schema.string("max: the cell's maximum (default); top: its tallest strong echo", enum: CellSectionAim.allCases.map(\.rawValue)),
    ]

    /// `through.aim` (default max); refused without `cell` or `radius_km`, which it applies to.
    static func cellSectionAim(_ through: JSONValue?, name: String) throws -> CellSectionAim {
        guard let raw = through?["aim"] else { return .max }
        guard throughCell(through) else { throw ToolFailure("\(name).aim applies to \(name).cell or \(name).radius_km.") }
        guard let aim = raw.stringValue.flatMap(CellSectionAim.init(rawValue:)) else { throw ToolFailure("\(name).aim is max or top.") }
        return aim
    }

    /// The line through the cell that `through` names (`cell`: a track id as list_cells gives it; `radius_km`: the
    /// cell whose aimed point is nearest lat/lon within it; `aim`: its maximum or its tallest strong echo) in volume
    /// `key` of `radar`, from `observer` (nil: the radar). The cells are list_cells' at 35 dBZ (same track ids). The
    /// one resolver for the section viewport (`resolveSectionThrough`) and cross_section_data.
    func cellSection(_ through: JSONValue, name: String, radar: String, key: String, observer: GeoPoint?,
                     context: ToolContext) async throws -> CellSectionChoice {
        let aim = try Self.cellSectionAim(through, name: name)
        let run = try await cellRun(radar: radar, threshold: 35, freezingKm: model.userFreezingLevel.map { $0 / 1000 }, context: context)
        guard let shown = run.keys.firstIndex(of: key) else { throw ToolFailure("The shown volume of \(radar) has no cells yet; retry.") }
        var frame = shown
        var index: Int?
        var label: String
        var trackID: Int?
        var notes: [String] = []
        if let id = through["cell"]?.intValue {
            guard let track = run.tracking.tracks.first(where: { $0.id == id }), !track.points.isEmpty else {
                throw ToolFailure("Track \(id) does not exist at 35 dBZ (ids from list_cells at its default threshold).")
            }
            label = "track \(id)"
            trackID = id
            if let c = run.tracking.trackIDs[safe: shown]?.firstIndex(of: id) {
                index = c
            } else {
                // Not at the shown time: its point nearest in time.
                let t = run.times[shown]
                let p = track.points.min { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }!
                frame = p.frame
                index = p.cellIndex
                notes.append("Track \(id) is not present at \(ISOTime.string(t)) (it spans \(ISOTime.string(track.start))–"
                             + "\(ISOTime.string(track.end))): the section goes through its core at \(ISOTime.string(p.time)).")
            }
        } else {
            guard let lat = through["lat"]?.doubleValue, let lon = through["lon"]?.doubleValue else {
                throw ToolFailure("\(name).radius_km needs lat and lon (the point near the cell).")
            }
            let point = LatLon(latitude: lat, longitude: lon), radius = (through["radius_km"]?.doubleValue ?? 10) * 1000
            let near = run.frames[shown].indices.compactMap { c -> (Int, Double)? in
                let d = point.distanceAndAzimuth(to: CellSectionLine.aimed(run.frames[shown][c], aim: aim).point.position).distance
                return d <= radius ? (c, d) : nil
            }
            guard let nearest = near.min(by: { $0.1 < $1.1 }) else {
                throw ToolFailure(String(format: "No cell ≥ 35 dBZ with its %@ within %.0f km of %.3f, %.3f at %@.", aim == .max ? "maximum" : "top",
                                         radius / 1000, lat, lon, ISOTime.string(run.times[shown])))
            }
            index = nearest.0
            trackID = run.tracking.trackIDs[safe: shown]?[safe: nearest.0]
            label = trackID.map { "track \($0)" } ?? "the cell"
            label += String(format: " (%@ %.1f km from the point asked%@)", aim == .max ? "maximum" : "top", nearest.1 / 1000,
                            near.count > 1 ? ", the nearest of \(near.count) within \(Int(radius / 1000)) km" : "")
        }
        guard let index, let cell = run.frames[safe: frame]?[safe: index] else { throw ToolFailure("That cell was not segmented; retry.") }
        let line = CellSectionLine.through(cell, site: run.site, observer: observer, length: (through["length_km"]?.doubleValue).map { $0 * 1000 },
                                           aim: aim)
        return CellSectionChoice(line: line, label: label, trackID: trackID, time: run.times[frame], observer: observer, notes: notes)
    }

    /// The point a cell section aimed at, for results.
    static func aimedJSON(_ choice: CellSectionChoice) -> JSONValue {
        let line = choice.line
        var o: [String: JSONValue] = [
            "aim": .string(line.aim.rawValue), "track_id": .int(choice.trackID), "time": .string(ISOTime.string(choice.time)),
            "lat": .rounded(line.core.latitude, 4), "lon": .rounded(line.core.longitude, 4), "dbz": .rounded(line.value, 1),
            "height_km_msl": .rounded(line.height / 1000, 2), "cell_max_dbz": .rounded(line.cellMaximum, 1),
            "elevation_deg": line.coreMaximum.map { .rounded($0.elevation, 2) } ?? .null,
            "gate_m": line.coreMaximum.map { .rounded($0.gateLength, 0) } ?? .null,
            "from": .string(line.fromRadar ? "radar" : "observer"), "rule": .string(line.aim.rule),
        ]
        if line.pointTarget { o["point_target"] = true }
        return .object(o)
    }

    /// The view document with every `section.through` that names a cell replaced by the line's start and end
    /// (`cellSection`: from `section.start`, the observer, else the radar, through the cell and past it), and the
    /// notes saying what was used.
    func resolveSectionThrough(_ doc: JSONValue, context: ToolContext) async throws -> (doc: JSONValue, notes: [String]) {
        guard case .object(var o) = doc, let items = o["viewports"]?.arrayValue else { return (doc, []) }
        for item in items { _ = try Self.cellSectionAim(item["section"]?["through"], name: "section.through") }
        guard items.contains(where: { Self.throughCell($0["section"]?["through"]) }) else { return (doc, []) }
        var notes: [String] = []
        var resolved: [JSONValue] = []
        for item in items {
            guard case .object(var it) = item, case .object(var section)? = it["section"], let through = section["through"],
                  Self.throughCell(through) else {
                resolved.append(item)
                continue
            }
            let i = item["index"]?.intValue ?? model.focused
            let radar = try radar(item["radar"]?.stringValue ?? model.radarID(i))
            // The volume the viewport will show: the document's time, the viewport's own, else the one shown now.
            let asked = try (item["settings"]?["time"]?.stringValue ?? doc["time"]?.stringValue).flatMap { try parseTime($0, name: "time") }
            let key = asked.flatMap { model.nearestVolume(site: radar, to: $0)?.key } ?? model.viewports[safe: i]?.volumeKey
                ?? volumes(of: radar).last?.key
            guard let key else { throw ToolFailure("No volume of \(radar) is loaded.") }
            let observer = section["start"].flatMap { s in
                s["lat"]?.doubleValue.flatMap { lat in s["lon"]?.doubleValue.map { GeoPoint(latitude: lat, longitude: $0) } }
            }
            let choice = try await cellSection(through, name: "section.through", radar: radar, key: key, observer: observer, context: context)
            let line = choice.line
            section["through"] = nil
            section["start"] = ["lat": .rounded(line.start.latitude, 4), "lon": .rounded(line.start.longitude, 4)]
            section["end"] = ["lat": .rounded(line.end.latitude, 4), "lon": .rounded(line.end.longitude, 4)]
            it["section"] = .object(section)
            resolved.append(.object(it))
            notes += choice.notes
            notes.append(String(format: "Viewport %d: section through %@ at %@: %@; %@, bearing %.0f°, from %.4f, %.4f to %.4f, %.4f (%.0f km). ",
                                i, choice.label, ISOTime.string(choice.time), line.coreText, Self.lineOrigin(line, observer: choice.observer, radar: radar),
                                line.bearing, line.start.latitude, line.start.longitude, line.end.latitude, line.end.longitude,
                                Sphere.distanceAndBearing(from: line.start, to: line.end).distance / 1000) + line.aim.rule + ".")
        }
        o["viewports"] = .array(resolved)
        return (.object(o), notes)
    }

    static func lineOrigin(_ line: CellSectionLine, observer: GeoPoint?, radar: String) -> String {
        line.fromRadar ? (observer == nil ? "along the radial from \(radar)" : "from \(radar) (start is at the core)") : "from start (the observer)"
    }
}
