import Foundation
import RadarModel

/// An isosurface level and its opacity.
public struct IsoLevel: Hashable, Sendable {
    public var value: Double
    public var opacity: Double

    public init(_ value: Double, opacity: Double) {
        self.value = value
        self.opacity = opacity
    }
}

/// A named transfer function for one quantity family: the colour is always the quantity's 2D colour scale;
/// the preset gives the opacity curve (piecewise linear in the value, constant beyond its ends), the
/// isosurface levels and the mode it starts in.
public struct TransferPreset: Hashable, Sendable {
    public var id: String
    public var name: String
    public var mode: Volume3DMode
    /// (value, opacity per reference length) knots, ascending in value.
    public var opacity: [SIMD2<Double>]
    public var levels: [IsoLevel]
    /// Suggested floor (m MSL), e.g. the 0 °C height under ZDR columns.
    public var floor: Double?
    /// Suggested colour range (the reflectivity Snow range for the winter preset).
    public var range: ClosedRange<Double>?
    /// Shown only inside echo at least this strong (dBZ, from the volume's reflectivity): dual-pol fields are
    /// noise in clear air.
    public var echoMask: Double?

    public init(id: String, name: String, mode: Volume3DMode, opacity: [SIMD2<Double>], levels: [IsoLevel] = [],
                floor: Double? = nil, range: ClosedRange<Double>? = nil, echoMask: Double? = nil) {
        self.echoMask = echoMask
        self.id = id
        self.name = name
        self.mode = mode
        self.opacity = opacity
        self.levels = levels
        self.floor = floor
        self.range = range
    }

    /// Opacity at `value` with the window applied (ramp moved by `shift`, widened by `gain` about its centre).
    public func opacity(at value: Double, shift: Double = 0, gain: Double = 1) -> Double {
        guard let first = opacity.first, let last = opacity.last else { return 0 }
        let centre = (first.x + last.x) / 2
        let g = max(0.05, gain)
        // Invert the window: the knot at x moves to centre + (x − centre)·g + shift.
        let v = centre + (value - centre - shift) / g
        if v <= first.x { return first.y }
        if v >= last.x { return last.y }
        for i in 1..<opacity.count where v <= opacity[i].x {
            let a = opacity[i - 1], b = opacity[i]
            let f = b.x > a.x ? (v - a.x) / (b.x - a.x) : 1
            return a.y + (b.y - a.y) * f
        }
        return last.y
    }

    /// Isosurface levels with the window applied, ascending, at most four.
    public func windowedLevels(shift: Double = 0, gain: Double = 1) -> [IsoLevel] {
        guard let first = opacity.first, let last = opacity.last else { return Array(levels.prefix(4)) }
        let centre = levels.isEmpty ? (first.x + last.x) / 2 : levels.map(\.value).reduce(0, +) / Double(levels.count)
        return levels.prefix(4).map { IsoLevel(centre + ($0.value - centre) * max(0.05, gain) + shift, opacity: $0.opacity) }
            .sorted { $0.value < $1.value }
    }

    // MARK: Catalogue

    /// Reflectivity.
    public static let cores = TransferPreset(
        id: "cores", name: "Cores", mode: .dvr,
        opacity: [SIMD2(27, 0), SIMD2(32, 0.015), SIMD2(40, 0.05), SIMD2(48, 0.18), SIMD2(55, 0.85), SIMD2(62, 1)])
    public static let shellAndCores = TransferPreset(
        id: "shell", name: "Shell + cores", mode: .isosurface,
        opacity: [SIMD2(27, 0), SIMD2(32, 0.015), SIMD2(40, 0.05), SIMD2(48, 0.18), SIMD2(55, 0.85), SIMD2(62, 1)],
        levels: [IsoLevel(30, opacity: 0.22), IsoLevel(45, opacity: 0.55), IsoLevel(55, opacity: 1)])
    public static let hail = TransferPreset(
        id: "hail", name: "Hail", mode: .dvr,
        opacity: [SIMD2(45, 0), SIMD2(50, 0.06), SIMD2(56, 0.1), SIMD2(59, 0.25), SIMD2(60, 1)],
        levels: [IsoLevel(50, opacity: 0.25), IsoLevel(60, opacity: 1)])
    public static let winter = TransferPreset(
        id: "winter", name: "Winter / shallow", mode: .dvr,
        opacity: [SIMD2(-5, 0), SIMD2(0, 0.02), SIMD2(10, 0.08), SIMD2(20, 0.3), SIMD2(30, 0.7)],
        levels: [IsoLevel(5, opacity: 0.3), IsoLevel(15, opacity: 0.6), IsoLevel(25, opacity: 1)],
        range: -10...40)
    public static let faint = TransferPreset(
        id: "faint", name: "Everything faint", mode: .dvr,
        opacity: [SIMD2(-10, 0), SIMD2(0, 0.006), SIMD2(30, 0.02), SIMD2(50, 0.06), SIMD2(65, 0.15)],
        levels: [IsoLevel(10, opacity: 0.15), IsoLevel(30, opacity: 0.4), IsoLevel(50, opacity: 1)])

    /// Differential reflectivity: columns of ≥ 1 dB above the 0 °C level (assumed 3 km; set the floor), inside
    /// echo of at least 25 dBZ.
    public static let zdrColumns = TransferPreset(
        id: "columns", name: "Columns", mode: .isosurface,
        opacity: [SIMD2(0.5, 0), SIMD2(1, 0.25), SIMD2(2, 0.6), SIMD2(3, 1)],
        levels: [IsoLevel(1, opacity: 0.45), IsoLevel(2, opacity: 1)], floor: 3_000, echoMask: 25)
    public static let zdrAll = TransferPreset(
        id: "zdr", name: "Positive ZDR", mode: .dvr,
        opacity: [SIMD2(0, 0), SIMD2(1, 0.03), SIMD2(3, 0.25), SIMD2(5, 0.8)],
        levels: [IsoLevel(1, opacity: 0.3), IsoLevel(3, opacity: 1)], echoMask: 15)

    /// Correlation coefficient: low values in echo.
    public static let lowCorrelation = TransferPreset(
        id: "lowrho", name: "Low correlation", mode: .mip,
        opacity: [SIMD2(0.7, 0.8), SIMD2(0.85, 0.5), SIMD2(0.9, 0.12), SIMD2(0.93, 0)],
        levels: [IsoLevel(0.9, opacity: 0.4), IsoLevel(0.8, opacity: 1)], echoMask: 20)

    /// Any other quantity: a faint ramp over the colour scale.
    public static func ramp(range: ClosedRange<Double>) -> TransferPreset {
        let span = range.upperBound - range.lowerBound
        return TransferPreset(id: "ramp", name: "Ramp", mode: .dvr,
                              opacity: [SIMD2(range.lowerBound + 0.2 * span, 0), SIMD2(range.upperBound, 0.35)],
                              levels: [IsoLevel(range.lowerBound + 0.5 * span, opacity: 0.5), IsoLevel(range.lowerBound + 0.8 * span, opacity: 1)])
    }

    /// The presets of a quantity's family, in cycling order.
    public static func presets(for quantity: Quantity) -> [TransferPreset] {
        switch QuantityFamily(quantity) {
        case .reflectivity: [cores, shellAndCores, hail, winter, faint]
        case .differentialReflectivity: [zdrColumns, zdrAll]
        case .correlation: [lowCorrelation]
        default:
            [ramp(range: ColorScales.scale(for: quantity).range)]
        }
    }

    public static func preset(id: String?, for quantity: Quantity) -> TransferPreset {
        let all = presets(for: quantity)
        return all.first { $0.id == id } ?? all[0]
    }

    /// The opacity table over a colour scale's axis (`BrickCode.opacityEntries` entries from the scale's lower
    /// to upper end, on its transformed axis), as the shaders read it.
    public func opacityTable(scale: ColorScale, shift: Double = 0, gain: Double = 1) -> [Float] {
        let n = BrickCode.opacityEntries
        let t0 = scale.transform.apply(scale.range.lowerBound), t1 = scale.transform.apply(scale.range.upperBound)
        return (0..<n).map { i in
            let t = t0 + (t1 - t0) * Double(i) / Double(n - 1)
            return Float(min(1, max(0, opacity(at: scale.transform.invert(t), shift: shift, gain: gain))))
        }
    }
}

/// CPU evaluation of the table the shaders use (for picking).
struct OpacityLookup {
    let table: [Float]
    let scale: ColorScale
    let t0: Double, span: Double

    init(table: [Float], scale: ColorScale) {
        self.table = table
        self.scale = scale
        t0 = scale.transform.apply(scale.range.lowerBound)
        span = scale.transform.apply(scale.range.upperBound) - t0
    }

    func opacity(_ value: Double) -> Double {
        guard table.count >= 2, span != 0 else { return 0 }
        let x = min(1, max(0, (scale.transform.apply(value) - t0) / span)) * Double(table.count - 1)
        let i = min(Int(x), table.count - 2)
        return Double(table[i]) + (Double(table[i + 1]) - Double(table[i])) * (x - Double(i))
    }
}
