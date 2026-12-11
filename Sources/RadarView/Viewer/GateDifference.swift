import Foundation
import RadarModel
import RadarRender

/// B − A over one point: two gates of a radar, on two sweeps (elevations) or two moments. The probe panel's difference
/// line (`ViewerModel.probeDifferences`, View ▸ Compare Sweeps) and the MCP `probe` tool's `difference` are both made
/// here, so they say the same.
///
/// The panel shows B − A whenever both are values in one unit, and says what else differs (beam heights, scan times,
/// radars). `notComparable` is stricter, for a caller that gets the number without the picture: also the half-power
/// beams must overlap or touch over the point, and the gates must be scanned at most `maximumTimeApart` apart.
struct GateDifference {
    /// One gate: its quantity and value over the point, and where and when it was scanned.
    struct Side {
        var quantity: Quantity
        /// The gate's state; nil: the sweep does not carry the quantity.
        var state: GateState?
        var value: Double?
        var elevation: Double?
        /// Beam centre, bottom and top over the point (m above sea level).
        var beamCentre: Double?
        var beamBottom: Double?
        var beamTop: Double?
        /// The sweep's start (the volume's time when the sweep has none).
        var time: Date
        var site: String

        /// A number to subtract.
        var number: Double? { state == .value ? value.flatMap { $0.isFinite ? $0 : nil } : nil }
    }

    /// Scans further apart than this are not compared: a storm moving at 15 m/s goes 4.5 km in 5 min.
    static let maximumTimeApart: TimeInterval = 300
    /// Beams whose half-power edges are further apart than this (m) over the point do not overlap or touch.
    static let beamGapTolerance = 25.0
    /// The rule `notComparable` applies, for a caller.
    static let rule = "B − A is given when both gates have a value in the same unit (not hydrometeor classes or fold numbers), "
        + "their half-power beams overlap or touch over the point, and they were scanned at most 5 min apart (a storm at "
        + "15 m/s moves 4.5 km in 5 min); otherwise not_comparable says why and both values stay listed."

    var a: Side
    var b: Side
    /// The unit both share; nil for categories, or when the units differ.
    let units: String?
    /// B − A when both are values in one unit, whatever the heights and times (what the panel shows).
    let raw: Double?
    /// Why B − A is not a like-for-like difference; nil when it is.
    let notComparable: String?

    init(a: Side, b: Side) {
        self.a = a
        self.b = b
        let ua = Self.units(a.quantity), ub = Self.units(b.quantity)
        let units = ua != nil && ua == ub ? ua : nil
        self.units = units
        if units != nil, let x = a.number, let y = b.number { raw = y - x } else { raw = nil }
        notComparable = Self.reason(a, b, units: units)
    }

    /// The unit a difference is in: none for categories (hydrometeor classes, fold numbers) and unknown quantities.
    static func units(_ q: Quantity) -> String? {
        switch QuantityFamily(q) {
        case .hydroClass, .foldNumber, .other: nil
        default: ColorScales.scale(for: q).units
        }
    }

    /// The panel's description of B − A: "+8.5 m/s · VRADDH 0.9° − 0.5° · beam centres 0.83 and 0.65 km ASL · scanned
    /// 20:09:00Z and 20:08:28Z" (heights when 10 m or more apart, times when 30 s or more, "different radars").
    /// Nil without a difference in one unit.
    var parts: [String]? {
        guard let raw else { return nil }
        let text = Presentation.value(raw, quantity: b.quantity)
        var parts = [(raw > 0 ? "+" : "") + text]
        let qa = a.quantity.name, qb = b.quantity.name
        let ea = a.elevation.map(Presentation.elevation) ?? "", eb = b.elevation.map(Presentation.elevation) ?? ""
        parts.append(qa == qb ? "\(qb) \(eb) − \(ea)" : "\(qb) \(eb) − \(qa) \(ea)")
        if let ha = a.beamCentre, let hb = b.beamCentre, abs(ha - hb) >= 10 {
            parts.append(String(format: "beam centres %.2f and %.2f km ASL", hb / 1000, ha / 1000))
        }
        if abs(a.time.timeIntervalSince(b.time)) >= 30 {
            parts.append("scanned " + Presentation.utcTime(b.time) + " and " + Presentation.utcTime(a.time))
        }
        if a.site != b.site { parts.append("different radars") }
        return parts
    }

    /// The first reason that applies: units, then a missing value, then the beams, then the times.
    private static func reason(_ a: Side, _ b: Side, units: String?) -> String? {
        guard units != nil else {
            let ua = Self.units(a.quantity), ub = Self.units(b.quantity)
            if ua == nil || ub == nil {
                return "\((ua == nil ? a : b).quantity.name) is a category (or an unknown quantity): no difference"
            }
            return "different units (\(a.quantity.name) \(ua ?? ""), \(b.quantity.name) \(ub ?? ""))"
        }
        for (letter, side) in [("A", a), ("B", b)] where side.number == nil {
            let what = "\(side.quantity.name)" + (side.elevation.map { " " + Presentation.elevation($0) } ?? "")
            return "\(letter) (\(what)) has no value here: " + Self.stateWord(side.state)
        }
        if let a0 = a.beamBottom, let a1 = a.beamTop, let b0 = b.beamBottom, let b1 = b.beamTop {
            let gap = max(b0 - a1, a0 - b1)
            if gap > beamGapTolerance {
                return String(format: "the half-power beams do not overlap over the point (A %.2f–%.2f, B %.2f–%.2f km ASL): "
                              + "B − A would compare two layers, not the same air", a0 / 1000, a1 / 1000, b0 / 1000, b1 / 1000)
            }
        }
        let apart = abs(a.time.timeIntervalSince(b.time))
        if apart > maximumTimeApart {
            return String(format: "scanned %.1f min apart (more than %.0f min: a storm at 15 m/s moves %.1f km in that time)",
                          apart / 60, maximumTimeApart / 60, 15 * apart / 1000)
        }
        return nil
    }

    static func stateWord(_ state: GateState?) -> String {
        switch state {
        case nil: "the sweep does not carry it"
        case .value?: "no usable number"
        case .undetect?: "no echo"
        case .nodata?, .noRay?: "no data"
        case .rangeFolded?: "range folded"
        case .outside?: "outside the sweep"
        }
    }
}
