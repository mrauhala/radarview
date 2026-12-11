import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender

extension MCPToolbox {
    /// True when a `section.through` asks for a cell's core (`cell`, or `radius_km` around lat/lon).
    static func throughCell(_ through: JSONValue?) -> Bool {
        guard let through else { return false }
        return through["cell"] != nil || through["radius_km"] != nil
    }

    /// The view document with every `section.through` that names a cell's core (`cell`: a track id as list_cells
    /// gives it; or `radius_km`: the core nearest lat/lon within it) replaced by the line's start and end
    /// (`CellSectionLine`: from `section.start`, the observer, else the radar, through the core and past it), and
    /// the notes saying what was used. The cells are list_cells' at 35 dBZ (same track ids).
    func resolveSectionThrough(_ doc: JSONValue, context: ToolContext) async throws -> (doc: JSONValue, notes: [String]) {
        guard case .object(var o) = doc, let items = o["viewports"]?.arrayValue,
              items.contains(where: { Self.throughCell($0["section"]?["through"]) }) else { return (doc, []) }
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
            let run = try await cellRun(radar: radar, threshold: 35, freezingKm: model.userFreezingLevel.map { $0 / 1000 }, context: context)
            // The volume the viewport will show: the document's time, the viewport's own, else the one shown now.
            let asked = try (item["settings"]?["time"]?.stringValue ?? doc["time"]?.stringValue).flatMap { try parseTime($0, name: "time") }
            let key = asked.flatMap { model.nearestVolume(site: radar, to: $0)?.key } ?? model.viewports[safe: i]?.volumeKey
                ?? volumes(of: radar).last?.key
            guard let key, let shown = run.keys.firstIndex(of: key) else { throw ToolFailure("The shown volume of \(radar) has no cells yet; retry.") }
            var frame = shown
            var index: Int?
            var label: String
            if let id = through["cell"]?.intValue {
                guard let track = run.tracking.tracks.first(where: { $0.id == id }), !track.points.isEmpty else {
                    throw ToolFailure("Track \(id) does not exist at 35 dBZ (ids from list_cells at its default threshold).")
                }
                label = "track \(id)"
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
                    throw ToolFailure("section.through.radius_km needs lat and lon (the point near the core).")
                }
                let point = LatLon(latitude: lat, longitude: lon), radius = (through["radius_km"]?.doubleValue ?? 10) * 1000
                let cores = run.frames[shown].indices.compactMap { c -> (Int, Double)? in
                    let cell = run.frames[shown][c]
                    let at = cell.core()?.location.position ?? cell.maxLocation.position
                    let d = point.distanceAndAzimuth(to: at).distance
                    return d <= radius ? (c, d) : nil
                }
                guard let nearest = cores.min(by: { $0.1 < $1.1 }) else {
                    throw ToolFailure(String(format: "No cell core ≥ 35 dBZ within %.0f km of %.3f, %.3f at %@.", radius / 1000, lat, lon,
                                             ISOTime.string(run.times[shown])))
                }
                index = nearest.0
                label = run.tracking.trackIDs[safe: shown]?[safe: nearest.0].map { "track \($0)" } ?? "the cell"
                label += String(format: " (core %.1f km from the point asked%@)", nearest.1 / 1000,
                                cores.count > 1 ? ", the nearest of \(cores.count) within \(Int(radius / 1000)) km" : "")
            }
            guard let index, let cell = run.frames[safe: frame]?[safe: index] else { throw ToolFailure("That cell was not segmented; retry.") }
            let observer = section["start"].flatMap { s in
                s["lat"]?.doubleValue.flatMap { lat in s["lon"]?.doubleValue.map { GeoPoint(latitude: lat, longitude: $0) } }
            }
            let line = CellSectionLine.through(cell, site: run.site, observer: observer, length: (through["length_km"]?.doubleValue).map { $0 * 1000 })
            section["through"] = nil
            section["start"] = ["lat": .rounded(line.start.latitude, 4), "lon": .rounded(line.start.longitude, 4)]
            section["end"] = ["lat": .rounded(line.end.latitude, 4), "lon": .rounded(line.end.longitude, 4)]
            it["section"] = .object(section)
            resolved.append(.object(it))
            let length = Sphere.distanceAndBearing(from: line.start, to: line.end).distance
            notes.append(String(format: "Viewport %d: section through %@ at %@: %@; %@, bearing %.0f°, from %.4f, %.4f to %.4f, %.4f (%.0f km). ",
                                i, label, ISOTime.string(run.times[frame]), line.coreText,
                                line.fromRadar ? (observer == nil ? "along the radial from \(radar)" : "from \(radar) (start is at the core)")
                                    : "from start (the observer)",
                                line.bearing, line.start.latitude, line.start.longitude, line.end.latitude, line.end.longitude, length / 1000)
                         + StormCell.coreRule + String(format: " (cell maximum %.1f dBZ).", cell.maxReflectivity))
        }
        o["viewports"] = .array(resolved)
        return (.object(o), notes)
    }
}
