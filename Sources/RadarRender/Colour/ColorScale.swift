import Foundation

/// How a physical value is transformed before it is placed on the colour axis.
public enum ValueTransform: Int32, Sendable, Hashable {
    case linear = 0
    /// `−log10(1 − v)`: 0.9 → 1, 0.99 → 2, 0.999 → 3. Spreads out correlation coefficients near 1.
    case oneMinusLog = 1

    /// Largest value the transform accepts before it saturates (keeps `−log10(1 − v)` finite).
    static let oneMinusLogCeiling = 0.999

    public func apply(_ v: Double) -> Double {
        switch self {
        case .linear: v
        case .oneMinusLog: -log10(max(1 - v, 1 - ValueTransform.oneMinusLogCeiling))
        }
    }
}

/// How the LUT is read.
public enum LUTInterpolation: Int32, Sendable, Hashable {
    /// Linear interpolation between neighbouring LUT entries.
    case continuous = 0
    /// Each LUT entry is a band of equal width on the (transformed) value axis.
    case stepped = 1
}

/// One class of a categorical quantity.
public struct ColorCategory: Hashable, Sendable {
    public var value: Int
    public var label: String
    public var color: RGBA8
    public init(value: Int, label: String, color: RGBA8) {
        self.value = value; self.label = label; self.color = color
    }
}

/// A complete mapping from a quantity's physical values to colours.
///
/// The LUT spans `range` (after `transform`); values outside use `below`/`above`, or wrap when `isCyclic`.
/// The range is adjustable at runtime (`withRange`); the LUT and its GPU row stay the same.
public struct ColorScale: Hashable, Sendable {
    /// Display name, e.g. "ChaseSpectral" or "Stepped 5 dB (conventional)".
    public var name: String
    /// Identity of the LUT contents (the GPU palette row is cached under this key).
    public var lutKey: String
    public var lut: [RGBA8]
    public var interpolation: LUTInterpolation
    public var transform: ValueTransform
    /// Physical value range covered by the LUT.
    public var range: ClosedRange<Double>
    public var below: RGBA8
    public var above: RGBA8
    public var units: String
    public var isCyclic: Bool
    public var isCategorical: Bool
    /// Display smoothing is allowed (never for velocity-like, cyclic or categorical quantities).
    public var allowsSmoothing: Bool
    /// Classes for a categorical legend; empty for continuous scales.
    public var categories: [ColorCategory]
    /// Tick values for the colour bar (physical units), inside `range`.
    public var ticks: [Double]

    public init(name: String, lutKey: String? = nil, lut: [RGBA8], interpolation: LUTInterpolation,
                transform: ValueTransform = .linear, range: ClosedRange<Double>,
                below: RGBA8, above: RGBA8, units: String, isCyclic: Bool = false,
                isCategorical: Bool = false, allowsSmoothing: Bool, categories: [ColorCategory] = [],
                ticks: [Double]? = nil) {
        precondition(lut.count >= 2 && lut.count <= ColorScale.maxLUTCount)
        self.name = name
        self.lutKey = lutKey ?? name
        self.lut = lut
        self.interpolation = interpolation
        self.transform = transform
        self.range = range
        self.below = below
        self.above = above
        self.units = units
        self.isCyclic = isCyclic
        self.isCategorical = isCategorical
        self.allowsSmoothing = allowsSmoothing
        self.categories = categories
        self.ticks = ticks ?? ColorScale.niceTicks(range)
    }

    /// Width of the GPU palette atlas; no LUT may be longer.
    public static let maxLUTCount = 1024
    /// Number of entries continuous maps are resampled to.
    public static let continuousLUTCount = 1024

    /// Position of `value` on the colour axis: 0 at `range.lowerBound`, 1 at `range.upperBound`.
    public func position(of value: Double) -> Double {
        let t0 = transform.apply(range.lowerBound), t1 = transform.apply(range.upperBound)
        let span = t1 - t0
        guard span != 0 else { return 0 }
        return (transform.apply(value) - t0) / span
    }

    /// Exactly what the shader does: value → colour, including the extend colours.
    public func color(for value: Double) -> RGBA8 {
        var t = position(of: value)
        if isCyclic {
            t -= floor(t)
        } else {
            if t < 0 { return below }
            if t > 1 { return above }
        }
        return colorAt(position: t)
    }

    /// Colour at a position in [0, 1] along the LUT (no extend handling).
    public func colorAt(position t: Double) -> RGBA8 {
        let n = lut.count
        switch interpolation {
        case .stepped:
            return lut[max(0, min(n - 1, Int(floor(t * Double(n)))))]
        case .continuous:
            let x = max(0, min(1, t)) * Double(n - 1)
            let i = min(Int(x), n - 2)
            return RGBA8.mix(lut[i], lut[i + 1], x - Double(i))
        }
    }

    /// The same scale over a different physical range (window/level). The ticks include both ends, so the colour
    /// bar states the range set.
    public func withRange(_ newRange: ClosedRange<Double>) -> ColorScale {
        var copy = self
        copy.range = newRange
        copy.ticks = isCategorical ? ticks : ColorScale.ticksWithEnds(newRange)
        return copy
    }

    /// `niceTicks(range)` with both ends of the range added; round ticks within 10 % of the span of an end are
    /// dropped so the end labels do not collide with them.
    public static func ticksWithEnds(_ range: ClosedRange<Double>, target: Int = 8) -> [Double] {
        let span = range.upperBound - range.lowerBound
        guard span > 0, span.isFinite else { return [range.lowerBound] }
        let inner = niceTicks(range, target: target).filter {
            $0 - range.lowerBound > 0.1 * span && range.upperBound - $0 > 0.1 * span
        }
        return [range.lowerBound] + inner + [range.upperBound]
    }

    /// Round tick values (1, 2, 2.5 or 5 × 10ⁿ) covering `range`, about `target` of them.
    public static func niceTicks(_ range: ClosedRange<Double>, target: Int = 8) -> [Double] {
        let span = range.upperBound - range.lowerBound
        guard span > 0, span.isFinite else { return [range.lowerBound] }
        let rough = span / Double(max(1, target))
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1.0, 2.0, 2.5, 5.0, 10.0].map { $0 * magnitude }.first { $0 >= rough } ?? 10 * magnitude
        var ticks: [Double] = []
        var v = ceil(range.lowerBound / step - 1e-9) * step
        while v <= range.upperBound + step * 1e-9 {
            ticks.append(abs(v) < step * 1e-9 ? 0 : v)
            v += step
        }
        return ticks
    }
}
