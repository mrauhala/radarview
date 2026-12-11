import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// The wind-shift front of the station overlay: the plane wave fitted to the boundary passages in the fetched
/// observations (`BoundaryDetector`, as `surface_obs` gives it), drawn in plan views at its position for each view's
/// data time with a motion arrow and its summary. On and off with the overlay; nothing when no front was fitted, when
/// its reliability is low (over the overlay's area, a few hundred km, three or so scattered passages line up by
/// chance; `surface_obs` still reports such fits), or when the time is more than 30 min outside its passages.
enum StationFrontDrawing {
    static let color = RGBA8(hex: 0xd9a6ff)

    /// The line, arrow and label of `front` at `time` (empty outside its span). The arrow starts on the line's
    /// centre and is as long as the front moves in 30 min (at least a quarter of the line's half-length and at most
    /// 60 % of it). The label is a readout panel (the dark band, laid out with the other labels: place names and
    /// station plots give way to it, and it keeps clear of the legends and the colour bar) hanging from the arrow's
    /// tip on the side away from the line (below it when the front moves south, above when north); the ends of the
    /// line and its centre are the fallbacks when the tip is out of view.
    static func annotations(_ front: BoundaryFront, at time: Date) -> [MapAnnotation] {
        guard let line = front.line(at: time) else { return [] }
        func point(_ p: LatLon) -> GeoPoint { GeoPoint(latitude: p.latitude, longitude: p.longitude) }
        let centre = point(line.centre), a = point(line.ends.0), b = point(line.ends.1)
        let half = front.halfLength + 10_000
        // From the centre out to both ends (`a` toward −90°, `b` toward +90° of the motion).
        let points = (0...8).map { k in
            let offset = half * Double(k - 4) / 4
            return offset == 0 ? centre : Sphere.destination(from: centre, bearing: front.motionToward + (offset < 0 ? -90 : 90),
                                                             distance: abs(offset))
        }
        let length = min(0.6 * half, max(0.25 * half, front.speed * 1800))
        let tip = Sphere.destination(from: centre, bearing: front.motionToward, distance: length)
        let east = a.longitude >= b.longitude ? a : b
        let head = [Sphere.destination(from: tip, bearing: front.motionToward + 155, distance: 0.3 * length), tip,
                    Sphere.destination(from: tip, bearing: front.motionToward - 155, distance: 0.3 * length)]
        return [MapAnnotation(points: points, color: color, width: 2.2),
                MapAnnotation(points: [centre, tip], color: color, width: 1.8),
                MapAnnotation(points: head, color: color, width: 1.8),
                MapAnnotation(color: color, width: 0, label: [front.summary], labelPoint: tip,
                              labelAbove: cos(front.motionToward * .pi / 180) > 0, labelPanel: true,
                              labelCandidates: [tip, east, east == a ? b : a, centre])]
    }
}

extension ViewerModel {
    /// The front of the station overlay's observations, fitted once per fetch (`stations.generation`) over the
    /// whole fetched span; nil when there is none of moderate or high reliability.
    var stationFront: BoundaryFront? {
        guard let data = stations.data else { return nil }
        if let cache = stationFrontCache, cache.generation == stations.generation { return cache.front }
        let front = data.boundaries(window: data.interval).front.flatMap { $0.reliability >= .moderate ? $0 : nil }
        stationFrontCache = (stations.generation, front)
        return front
    }

    /// Plan viewport `i`'s front annotations at its data time (the time its station plots are matched to).
    func stationFrontAnnotations(_ i: Int) -> [MapAnnotation] {
        guard stations.shown, let front = stationFront,
              let time = derived[safe: i]?.dataTime ?? loaded(i)?.time else { return [] }
        return StationFrontDrawing.annotations(front, at: time)
    }
}
