import Foundation
import simd

/// Dual-Doppler geometry of a radar pair. Two radars' radial velocities determine the horizontal wind only
/// where their beams cross at a useful angle; by convention 30°–150° (beyond that the 2 × 2 system is
/// ill-conditioned: the error of the cross-beam component grows as 1 / sin β). The region is the classic pair
/// of lobes either side of the baseline: inside the two circles through both radars on which the crossing angle
/// is 30° (radius d / (2 sin 30°) = d), outside the lens around the baseline where it exceeds 150°.
public enum DualDoppler {
    /// Beam crossing angle (degrees, 0…180) at `point` of radars at `a` and `b` (great-circle bearings).
    public static func crossingAngle(at point: GeoPoint, a: GeoPoint, b: GeoPoint) -> Double {
        let ba = Sphere.distanceAndBearing(from: point, to: a).bearing
        let bb = Sphere.distanceAndBearing(from: point, to: b).bearing
        var d = abs(ba - bb).truncatingRemainder(dividingBy: 360)
        if d > 180 { d = 360 - d }
        return d
    }

    /// Outlines of the dual-Doppler lobes as map lines: the arcs where the crossing angle is `minimum` (outer
    /// lobe boundaries) and `maximum` (the baseline lens), kept where both radars reach (`reach` m), plus the
    /// baseline. Computed on a sphere: the circles are sampled in an azimuthal-equidistant frame around the
    /// baseline's midpoint and kept on the arc where the true crossing angle is the level (not its supplement).
    public static func lobes(a: GeoPoint, b: GeoPoint, minimum: Double = 30, maximum: Double = 150, reach: Double,
                             color: RGBA8, label: String) -> [MapAnnotation] {
        let mid = Sphere.geoPoint(Sphere.unitVector(a) + Sphere.unitVector(b))
        let pa = Volume3DGeometry.local(a, site: mid), pb = Volume3DGeometry.local(b, site: mid)
        let d = simd_length(pb - pa)
        guard d > 1_000 else { return [] }
        let axis = (pb - pa) / d
        let normal = SIMD2(-axis.y, axis.x)
        var result: [MapAnnotation] = []
        for level in [minimum, maximum] {
            let beta = level * .pi / 180
            let radius = d / (2 * sin(beta))
            let offset = (d / 2) / tan(beta)
            for side in [1.0, -1.0] {
                let centre = normal * (side * offset)
                var run: [GeoPoint] = []
                func flush() {
                    if run.count >= 2 { result.append(MapAnnotation(points: run, color: color, width: 1.6)) }
                    run.removeAll()
                }
                let steps = 720
                for i in 0...steps {
                    let t = Double(i) / Double(steps) * 2 * .pi
                    let q = centre + radius * SIMD2(cos(t), sin(t))
                    let point = Volume3DGeometry.geoPoint(q, site: mid)
                    let angle = crossingAngle(at: point, a: a, b: b)
                    let inReach = Sphere.distanceAndBearing(from: point, to: a).distance <= reach
                        && Sphere.distanceAndBearing(from: point, to: b).distance <= reach
                    // On the circle the angle is the level on one arc and its supplement on the other.
                    if abs(angle - level) < abs(angle - (180 - level)), inReach { run.append(point) } else { flush() }
                }
                flush()
            }
        }
        result.append(MapAnnotation(points: [a, b], color: color.withAlpha(150), width: 1.0))
        // On the perpendicular bisector just outside the baseline lens (inside the lobe, near its own baseline so
        // a network's labels stay by their pairs), within both radars' reach.
        let inside = sqrt(max(0, (0.9 * reach) * (0.9 * reach) - d * d / 4))
        let labelPoint = Volume3DGeometry.geoPoint(normal * min(0.3 * d, inside), site: mid)
        result.append(MapAnnotation(color: color, width: 0, label: [label], labelPoint: labelPoint))
        return result
    }
}
