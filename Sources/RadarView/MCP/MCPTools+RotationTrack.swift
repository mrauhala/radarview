import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender

/// Rotation tracks in the MCP results: a view's track summarised in `get_view_state` (its window, the strongest point
/// and when it was reached, the swaths over the colour scale's weak end), and the track at a point in `probe`.
extension MCPToolbox {
    /// Swaths are listed at or beyond this magnitude (m/s/km): the weak end of the colour scale, below which the map
    /// shows only the grey veil.
    static var rotationSwathThreshold: Double { VolumeColorScales.rotationRange.lowerBound }

    /// Viewport `i`'s rotation track (`get_view_state` viewports[].rotation_track).
    func rotationTrackJSON(_ i: Int) -> JSONValue {
        guard case .rotationTrack(let p) = model.viewports[safe: i]?.content else { return .null }
        var o: [String: JSONValue] = [
            "layer": .string(p.layer.title + " above the radar antenna"), "sense": .string(p.sense.rawValue), "units": "m/s/km",
            "echo_mask_dbz": RotationTrackStore.options.reflectivityMask.map { .rounded($0, 1) } ?? .null,
        ]
        guard let state = model.rotationTrackState(i), let loaded = model.loaded(i) else {
            o["message"] = .string(model.derived[safe: i]?.message ?? "no volume")
            return .object(o)
        }
        let site = LatLon(loaded.volume.site)
        func place(_ x: Double, _ y: Double) -> [String: JSONValue] {
            let at = site.point(x: x, y: y)
            return ["lat": .rounded(at.latitude, 4), "lon": .rounded(at.longitude, 4), "range_km": .rounded((x * x + y * y).squareRoot() / 1000, 1)]
        }
        o["window"] = [
            "first": Self.iso(state.window.first?.time), "last": Self.iso(state.window.last?.time),
            "volumes": .int(state.frames.count), "in_window": .int(state.window.count), "pending": .int(state.pending),
            "left_out": .array(state.leftOut.prefix(10).map { ["time": Self.iso($0.time), "reason": .string($0.reason)] }),
            "not_dealiased": .int(state.notDealiased),
        ]
        guard let track = state.track else {
            if let message = model.derived[safe: i]?.message { o["message"] = .string(message) }
            return .object(o)
        }
        let sense = ViewerModel.coreSense(p.sense)
        if let peak = track.peak(sense) {
            o["max"] = .object(["value": .rounded(Double(peak.value), 1), "time": Self.iso(peak.time)].merging(place(peak.x, peak.y)) { a, _ in a })
        }
        // The shown volume's own strongest point in the layer.
        if let frame = state.current?.frame, let l = frame.layer(ViewerModel.coreLayer(p.layer)) {
            let g = frame.grid
            let best = (0..<g.count).filter { l.value(sense, at: $0).isFinite }
                .max { sense == .cyclonic ? l.cyclonic[$0] < l.cyclonic[$1] : l.anticyclonic[$0] > l.anticyclonic[$1] }
            if let best {
                o["this_volume_max"] = .object(["value": .rounded(Double(l.value(sense, at: best)), 1), "time": Self.iso(frame.time)]
                    .merging(place(g.x(column: best % g.nx), g.y(row: best / g.nx))) { a, _ in a })
            }
        }
        let threshold = Self.rotationSwathThreshold
        let swaths = track.swaths(sense, threshold: threshold)
        o["swath_threshold"] = .rounded(sense == .cyclonic ? threshold : -threshold, 1)
        o["swath_count"] = .int(swaths.count)
        o["swaths"] = .array(swaths.prefix(8).map { s in
            .object([
                "peak": .rounded(Double(s.peak.value), 1), "peak_time": Self.iso(s.peak.time),
                "from": .object(["time": Self.iso(s.first.time)].merging(place(s.first.x, s.first.y)) { a, _ in a }),
                "to": .object(["time": Self.iso(s.last.time)].merging(place(s.last.x, s.last.y)) { a, _ in a }),
                "length_km": .rounded(s.length / 1000, 1), "area_km2": .rounded(s.area, 0),
            ].merging(place(s.peak.x, s.peak.y)) { a, _ in a })
        })
        return .object(o)
    }

    /// The rotation tracks shown, at `point` (`probe` rotation_track): per view the accumulated value of both senses
    /// and when each was reached, the shown volume's own value, or why there is none.
    func rotationTracksAt(_ point: LatLon) -> JSONValue? {
        let views = model.rotationViewports
        guard !views.isEmpty else { return nil }
        let items: [JSONValue] = views.compactMap { i in
            guard case .rotationTrack(let p) = model.viewports[i].content else { return nil }
            var o: [String: JSONValue] = ["viewport": .int(i), "layer": .string(p.layer.title)]
            guard let state = model.rotationTrackState(i), let track = state.track, let layer = state.layer else {
                o["state"] = .string(model.derived[safe: i]?.message ?? "computing")
                return .object(o)
            }
            o["window"] = .string(ViewerModel.rotationWindowText(state))
            guard let q = layer.grid.index(at: point.geoPoint) else {
                o["state"] = "outside the grid"
                return .object(o)
            }
            switch track.coverage(at: q) {
            case .notSampled: o["state"] = "not sampled"
            case .sampled: o["state"] = "sampled, no shear value"
            case .shear:
                o["state"] = "shear"
                for (name, s) in [("cyclonic", RotationTrack.Sense.cyclonic), ("anticyclonic", .anticyclonic)] {
                    let v = track.value(s, at: q)
                    guard v.isFinite else { continue }
                    o[name] = ["value": .rounded(Double(v), 1), "time": Self.iso(track.time(s, at: q))]
                }
                o["sampled_volumes"] = .int(Int(track.sampledFrames[q]))
            }
            o["this_volume"] = .string(ViewerModel.currentValueText(state.current, point: q, grid: track.grid,
                                                                    sense: ViewerModel.coreSense(p.sense), layer: p.layer))
            return .object(o)
        }
        return .array(items)
    }
}
