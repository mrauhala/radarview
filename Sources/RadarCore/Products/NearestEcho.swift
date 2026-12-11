import Foundation
import RadarModel

/// The echo nearest to a point: per volume, the distance and bearing from the point to the nearest gate at or above a
/// reflectivity on one sweep (column_history's `nearest_echo_dbz`). Point targets (ships, masts: `PointTargetFilter`)
/// are passed over. Distances are to gate centres, so they are as precise as the gates: half a gate length along the
/// beam and half the ray's width across it (`rayWidth`, about 1 km at 60 km).
public enum NearestEcho {
    public struct Result: Sendable {
        public var sweepIndex: Int
        public var elevation: Double
        public var gateLength: Double
        /// Ground distance (m) from the point to the gate centre and the bearing from the point to it (° from north).
        public var distance: Double
        public var bearing: Double
        public var value: Double
        public var location: LatLon
        /// Beam-centre height of the gate, m MSL.
        public var height: Double
        /// The ray's width across the beam at the gate (m).
        public var rayWidth: Double
        /// Point targets at or above the threshold nearer than this gate (left out).
        public var pointTargetsNearer: Int

        /// The point may lie within the gate (no farther than its corners): echo at the point, as far as gates tell.
        public var isAtPoint: Bool { distance <= hypot(gateLength, rayWidth) / 2 }
    }

    /// The sweep searched: the one nearest `elevation` (a long-gate one, ≥ 400 m, where two share it), else the lowest
    /// long-gate sweep, else the lowest sweep; only PPI sweeps carrying `quantity`, not terrain-following ones.
    public static func sweep(_ volume: RadarVolume, quantity: Quantity = .dbzh, elevation: Double? = nil) -> Int? {
        let candidates = volume.sweeps.indices.filter { i in
            let s = volume.sweeps[i]
            return s.elevation < 88 && !s.isTerrainFollowing && s.moments[quantity] != nil
        }
        let long = { (i: Int) in volume.sweeps[i].rangeStep >= PointTargetFilter.longGate }
        if let elevation {
            let nearest = candidates.map { abs(volume.sweeps[$0].elevation - elevation) }.min()
            let same = candidates.filter { abs(volume.sweeps[$0].elevation - elevation) <= (nearest ?? 0) + 0.01 }
            return same.first(where: long) ?? same.first
        }
        let ordered = candidates.sorted { (volume.sweeps[$0].elevation, $0) < (volume.sweeps[$1].elevation, $1) }
        return ordered.first(where: long) ?? ordered.first
    }

    /// The gate at or above `threshold` on sweep `s` nearest to `point`, point targets left out (DBZH); nil when the
    /// sweep has none.
    public static func search(volume: RadarVolume, sweep s: Int, point: LatLon, threshold: Double, quantity: Quantity = .dbzh,
                              beam: BeamGeometry = .standard, pointTargets: Bool = true) -> Result? {
        guard volume.sweeps.indices.contains(s), let moment = volume.sweeps[s].moments[quantity] else { return nil }
        let sweep = volume.sweeps[s]
        let site = LatLon(volume.site)
        let c = site.planeCoordinates(of: point)
        let geometry = SweepGeometry(sweep)
        let filter = pointTargets && quantity == .dbzh ? PointTargetFilter(volume: volume, quantity: quantity, beam: beam) : nil
        let rays = min(moment.plane.rays, geometry.azimuthCenter.count), bins = moment.plane.bins
        let ground = (0..<bins).map { beam.groundDistance(range: geometry.rangeCenter(bin: $0), elevation: sweep.elevation) }
        var best: (d2: Double, ray: Int, bin: Int, value: Double)?
        var leftOut: [Double] = []
        for ray in 0..<rays {
            let az = geometry.azimuthCenter[ray] * .pi / 180
            let sinA = sin(az), cosA = cos(az)
            for bin in 0..<bins {
                guard let v = moment.encoding.value(moment.plane[ray, bin]), v >= threshold else { continue }
                let dx = ground[bin] * sinA - c.x, dy = ground[bin] * cosA - c.y
                let d2 = dx * dx + dy * dy
                guard d2 < best?.d2 ?? .infinity else { continue }
                if let filter, filter.reason(sweepIndex: s, geometry: geometry, ray: ray, bin: bin, value: v) != nil {
                    leftOut.append(d2)
                    continue
                }
                best = (d2, ray, bin, v)
            }
        }
        guard let best else { return nil }
        let location = site.destination(azimuth: geometry.azimuthCenter[best.ray], distance: ground[best.bin])
        let polar = point.distanceAndAzimuth(to: location)
        let range = geometry.rangeCenter(bin: best.bin)
        return Result(sweepIndex: s, elevation: sweep.elevation, gateLength: geometry.rangeStep, distance: polar.distance,
                      bearing: polar.azimuth, value: best.value, location: location,
                      height: beam.heightAboveAntenna(range: range, elevation: sweep.elevation) + volume.site.height,
                      rayWidth: range * geometry.azimuthWidth[best.ray] * .pi / 180,
                      pointTargetsNearer: leftOut.count { $0 < best.d2 })
    }
}
