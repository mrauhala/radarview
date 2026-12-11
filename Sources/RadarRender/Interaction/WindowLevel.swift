import Foundation
import RadarModel

/// Window/level: drag to re-range a colour scale (medical-imaging style). Horizontal motion changes the
/// span (width), vertical motion the centre (level). Works on the scale's transformed axis, so RHOHV's
/// −log10(1 − ρ) axis feels as even as dBZ.
public enum WindowLevel {
    /// Pixels of horizontal drag that double (or halve) the span.
    public static let pixelsPerDoubling = 220.0
    /// Fraction of the span the centre moves per pixel of vertical drag.
    public static let centrePerPixel = 1.0 / 400.0
    /// Narrowest span, as a fraction of the default span.
    public static let minimumSpanFraction = 0.02
    /// Where a dragged range may go (data units): as far as set_view_state's colour_range reaches, so it round-trips.
    public static let limits = -1000.0...1000.0

    /// The range after dragging by `delta` pixels (x right, y down) from `start`.
    /// Right widens, left narrows; up raises the centre, down lowers it.
    public static func range(from start: ClosedRange<Double>, delta: SIMD2<Double>, transform: ValueTransform,
                             defaultRange: ClosedRange<Double>) -> ClosedRange<Double> {
        let t0 = transform.apply(start.lowerBound), t1 = transform.apply(start.upperBound)
        let d0 = transform.apply(defaultRange.lowerBound), d1 = transform.apply(defaultRange.upperBound)
        let defaultSpan = max(1e-9, d1 - d0)
        var span = (t1 - t0) * pow(2, delta.x / pixelsPerDoubling)
        span = min(max(span, defaultSpan * minimumSpanFraction), defaultSpan * 50)
        let centre = (t0 + t1) / 2 - delta.y * centrePerPixel * (t1 - t0)
        var lower = transform.invert(centre - span / 2)
        var upper = transform.invert(centre + span / 2)
        if transform == .oneMinusLog {
            // The axis ends at ρ = 1 (−log10 saturates at 0.999); keep the window on the valid side.
            upper = min(upper, 1)
            lower = min(lower, upper - 1e-6)
        }
        // Kept within `limits`: moved back (its width kept), cut only when wider than the limits.
        if lower < limits.lowerBound { upper = min(upper + limits.lowerBound - lower, limits.upperBound); lower = limits.lowerBound }
        if upper > limits.upperBound { lower = max(lower - (upper - limits.upperBound), limits.lowerBound); upper = limits.upperBound }
        if !(lower < upper) { upper = lower + 1e-6 }
        lower = rounded(lower, span: upper - lower)
        upper = rounded(upper, span: upper - lower)
        return lower...upper
    }

    /// Rounds a range end to a step that keeps colour-bar ticks tidy (about 1/200 of the span).
    static func rounded(_ v: Double, span: Double) -> Double {
        guard span > 0, span.isFinite else { return v }
        let step = pow(10, floor(log10(span / 200)))
        return (v / step).rounded() * step
    }

    /// Whether window/level applies to a scale (categorical classes have no continuous axis).
    public static func isAdjustable(_ scale: ColorScale) -> Bool { !scale.isCategorical }
}

extension ValueTransform {
    /// Inverse of `apply`.
    public func invert(_ t: Double) -> Double {
        switch self {
        case .linear: t
        case .oneMinusLog: 1 - pow(10, -t)
        }
    }
}

/// Named reflectivity ranges (View ▸ Range, ⌥1…⌥3).
public struct RangePreset: Hashable, Sendable {
    public var name: String
    public var range: ClosedRange<Double>

    public static let standard = RangePreset(name: "Standard", range: -15...75)
    public static let snow = RangePreset(name: "Snow / winter", range: -10...40)
    public static let clearAir = RangePreset(name: "Clear air", range: -25...20)
    public static let reflectivity: [RangePreset] = [.standard, .snow, .clearAir]
}

/// Colour ranges are shared by every viewport showing the same kind of quantity, so linked views stay
/// comparable: all reflectivities (DBZH, TH, DBZV, …) share one range, each other family one, and unknown
/// quantities one per name.
public struct ScaleGroup: Hashable, Sendable, Codable {
    public var key: String

    public init(_ quantity: Quantity) {
        let family = QuantityFamily(quantity)
        key = family == .other ? "other:" + quantity.name : String(describing: family)
    }

    public static let reflectivity = ScaleGroup(.dbzh)
}
