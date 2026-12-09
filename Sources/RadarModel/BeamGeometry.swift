import Foundation

/// Beam propagation under the effective-earth-radius model (Doviak & Zrnić), default k = 4/3.
/// All distances in metres, angles in degrees.
public struct BeamGeometry: Sendable, Hashable {
    public static let earthRadius: Double = 6_371_000
    public static let standard = BeamGeometry()

    /// Effective earth radius, `k * earthRadius`.
    public var effectiveRadius: Double

    public init(k: Double = 4.0 / 3.0, earthRadius: Double = BeamGeometry.earthRadius) {
        effectiveRadius = k * earthRadius
    }

    /// Height of the beam centre above the antenna at slant range `range`.
    @inlinable public func heightAboveAntenna(range: Double, elevation: Double) -> Double {
        let sinE = sin(elevation * .pi / 180)
        let R = effectiveRadius
        return (range * range + R * R + 2 * range * R * sinE).squareRoot() - R
    }

    /// Great-circle ground distance from the radar to the point below the beam at slant range `range`.
    @inlinable public func groundDistance(range: Double, elevation: Double) -> Double {
        let cosE = cos(elevation * .pi / 180)
        let R = effectiveRadius
        let h = heightAboveAntenna(range: range, elevation: elevation)
        return R * asin(min(1, range * cosE / (R + h)))
    }

    /// Inverse of `groundDistance`: slant range at which a beam at `elevation` is above ground distance `s`.
    /// Returns `nil` where the beam never reaches that distance (elevation near 90°).
    @inlinable public func slantRange(groundDistance s: Double, elevation: Double) -> Double? {
        let R = effectiveRadius
        let phi = s / R
        let denominator = cos(phi + elevation * .pi / 180)
        guard denominator > 1e-9 else { return nil }
        return R * sin(phi) / denominator
    }

    /// Half-power beam diameter at slant range `range` for a beam `beamWidth` degrees wide.
    @inlinable public func beamDiameter(range: Double, beamWidth: Double) -> Double {
        2 * range * tan(beamWidth * .pi / 360)
    }
}
