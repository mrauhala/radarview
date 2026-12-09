import Foundation
import simd

/// A geographic position in degrees (WGS84 latitude/longitude, treated on a sphere).
public struct GeoPoint: Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Spherical-earth helpers in double precision. Unit vectors are earth-centred (x towards 0°E on the
/// equator, y towards 90°E, z towards the north pole).
public enum Sphere {
    /// Mean earth radius used for the map projection and ground distances (metres).
    public static let radius: Double = 6_371_000

    @inlinable public static func unitVector(_ p: GeoPoint) -> SIMD3<Double> {
        let lat = p.latitude * .pi / 180, lon = p.longitude * .pi / 180
        return SIMD3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
    }

    @inlinable public static func geoPoint(_ v: SIMD3<Double>) -> GeoPoint {
        let n = simd_normalize(v)
        return GeoPoint(latitude: atan2(n.z, (n.x * n.x + n.y * n.y).squareRoot()) * 180 / .pi,
                        longitude: atan2(n.y, n.x) * 180 / .pi)
    }

    /// Great-circle distance (metres) and initial bearing (degrees clockwise from north, 0..<360) from `a` to `b`.
    public static func distanceAndBearing(from a: GeoPoint, to b: GeoPoint) -> (distance: Double, bearing: Double) {
        let local = LocalFrame(origin: a).local(unitVector(b))
        let h = (local.x * local.x + local.y * local.y).squareRoot()
        let angle = atan2(h, local.z)
        var bearing = atan2(local.x, local.y) * 180 / .pi
        if bearing < 0 { bearing += 360 }
        return (angle * radius, bearing)
    }

    /// The point `distance` metres from `origin` along the great circle with initial `bearing` (degrees).
    public static func destination(from origin: GeoPoint, bearing: Double, distance: Double) -> GeoPoint {
        let c = distance / radius
        let b = bearing * .pi / 180
        let local = SIMD3(sin(c) * sin(b), sin(c) * cos(b), cos(c))
        return geoPoint(LocalFrame(origin: origin).world(local))
    }
}

/// East-north-up frame at a point on the unit sphere.
public struct LocalFrame: Sendable {
    public let origin: GeoPoint
    public let east: SIMD3<Double>
    public let north: SIMD3<Double>
    public let up: SIMD3<Double>

    public init(origin: GeoPoint) {
        self.origin = origin
        let lat = origin.latitude * .pi / 180, lon = origin.longitude * .pi / 180
        east = SIMD3(-sin(lon), cos(lon), 0)
        north = SIMD3(-sin(lat) * cos(lon), -sin(lat) * sin(lon), cos(lat))
        up = SIMD3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
    }

    /// Components of an earth-centred vector in this frame (x east, y north, z up).
    @inlinable public func local(_ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(simd_dot(east, v), simd_dot(north, v), simd_dot(up, v))
    }

    /// Earth-centred vector from components in this frame.
    @inlinable public func world(_ v: SIMD3<Double>) -> SIMD3<Double> {
        east * v.x + north * v.y + up * v.z
    }

    /// Rotation taking components in `self` to components in `other` (columns: own axes seen from `other`).
    public func rotation(to other: LocalFrame) -> simd_double3x3 {
        simd_double3x3(columns: (other.local(east), other.local(north), other.local(up)))
    }
}

/// Splits a double-precision vector into a float pair whose sum carries ~48 bits.
@inlinable func splitDouble(_ v: SIMD3<Double>) -> (hi: SIMD3<Float>, lo: SIMD3<Float>) {
    let hi = SIMD3<Float>(v)
    let lo = SIMD3<Float>(v - SIMD3<Double>(hi))
    return (hi, lo)
}
