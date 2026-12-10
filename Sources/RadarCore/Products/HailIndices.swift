import Foundation

// Hail diagnostics that need the heights of the 0 °C and −20 °C levels, and how far the beams resolve them.
//
// Definitions (checked against the papers, December 2026):
//
// - Witt, A., M. D. Eilts, G. J. Stumpf, J. T. Johnson, E. D. Mitchell and K. W. Thomas, 1998: An enhanced hail
//   detection algorithm for the WSR-88D. Wea. Forecasting 13, 286–303.
//   Eq. (1) hail kinetic energy flux Ė = 5·10⁻⁶ · 10^(0.084 Z) · W(Z) J m⁻² s⁻¹, W(Z) = 0 for Z ≤ Z_L = 40 dBZ,
//   (Z − Z_L)/(Z_U − Z_L) between, 1 for Z ≥ Z_U = 50 dBZ. Eq. (2) temperature weight W_T(H) = 0 for H ≤ H0,
//   (H − H0)/(H−20 − H0) between, 1 for H ≥ H−20 (heights above radar level; only differences enter here).
//   Eq. (3) severe hail index SHI = 0.1 ∫ from H0 to the top W_T(H) Ė dH, J m⁻¹ s⁻¹; in the algorithm a sum over
//   the cell's components with layer depths ΔH_i = (H_{i+1} − H_{i−1})/2, ΔH_N = H_N − H_{N−1} at the top,
//   ΔH_1 = H_2 − H_1 at the bottom, or (H_1 + H_2)/2 − H0 when the lowest component is above H0; not computed
//   with fewer than two components. Eq. (4) warning threshold WT = 57.5 H0 − 121 J m⁻¹ s⁻¹ with H0 in km above
//   radar level, at least 20. Eq. (5) POSH = 29 ln(SHI/WT) + 50 %, clipped to 0–100 (the algorithm rounds to
//   10 %). Eq. (6) MEHS ("MESH") = 2.54 · SHI^0.5 mm, fitted so that about 75 % of the reported sizes were
//   smaller (65 % in the independent test, 8 % above 60 mm).
// - Stumpf, G. J., T. M. Smith and J. Hocker, 2004: New hail diagnostic parameters derived by integrating
//   multiple radars and multiple sensors. 22nd Conf. on Severe Local Storms, Hyannis, AMS, P7.8: the same
//   equations integrated per grid column (0 and −20 °C heights from a model, bilinear to the grid), and the grids
//   "reflectivity at the −20 °C level" and "height of the 50 dBZ echo above the −20 °C level".
//
// RadarView integrates each column over the tilts that cover it, as Stumpf et al. do on their grid; Witt's
// algorithm integrates the maximum reflectivity of each 2D component of a cell, which a tilted core can make
// larger. The relations come from US S-band radars and US hail reports (POSH over-forecast outside the southern
// Plains); they are not calibrated for C band or Europe.

/// Witt et al. (1998) severe hail index, maximum expected hail size and probability of severe hail.
public enum SevereHail {
    /// Eq. (1): Z_L and Z_U, dBZ.
    public static let lowerReflectivity = 40.0
    public static let upperReflectivity = 50.0

    /// Eq. (1): the hail kinetic energy flux Ė (J m⁻² s⁻¹) of reflectivity `dbz`; 0 for no echo.
    @inlinable public static func kineticEnergyFlux(dbz: Double) -> Double {
        guard dbz > lowerReflectivity else { return 0 }
        let w = dbz >= upperReflectivity ? 1 : (dbz - lowerReflectivity) / (upperReflectivity - lowerReflectivity)
        return 5e-6 * pow(10, 0.084 * dbz) * w
    }

    /// Eq. (2): the temperature weight at `height`, with the 0 °C and −20 °C heights (same reference). A −20 °C
    /// height at or below the 0 °C height makes it a step at H0.
    @inlinable public static func temperatureWeight(height: Double, freezingLevel h0: Double, minus20 hm20: Double) -> Double {
        if height <= h0 { return 0 }
        if height >= hm20 { return 1 }
        return (height - h0) / (hm20 - h0)
    }

    /// Eq. (6): MESH (mm) of an SHI (J m⁻¹ s⁻¹).
    @inlinable public static func mesh(shi: Double) -> Double { shi > 0 ? 2.54 * shi.squareRoot() : 0 }

    /// Eq. (4): the warning threshold WT (J m⁻¹ s⁻¹) for a 0 °C height `aboveRadar` metres above the radar.
    @inlinable public static func warningThreshold(freezingLevelAboveRadar aboveRadar: Double) -> Double {
        max(20, 57.5 * aboveRadar / 1000 - 121)
    }

    /// Eq. (5): POSH as a fraction 0…1 (not rounded).
    @inlinable public static func probability(shi: Double, warningThreshold wt: Double) -> Double {
        guard shi > 0, wt > 0 else { return 0 }
        if shi.isInfinite { return 1 }
        return min(1, max(0, (29 * log(shi / wt) + 50) / 100))
    }

    /// Eq. (3) over one column: the levels' beam-centre heights (ascending), reflectivities (dBZ; −∞ no echo)
    /// and half-power half-widths (m, vertical), `count` of them. Returns the SHI with Witt's layer depths and two
    /// bounds from where in each beam the reflectivity can lie: W_T at the beam's lower edge (`low`) and upper
    /// edge (`high`); `high` is +∞ when the highest level still has hail flux (Z > 40 dBZ: the echo may continue
    /// above). Nil with fewer than two levels (Witt: not computed).
    public static func columnIndex(heights h: [Float], dbz z: [Float], halfWidths half: [Float], count n: Int,
                                   freezingLevel h0: Float, minus20 hm20: Float) -> (shi: Float, low: Float, high: Float)? {
        guard n >= 2 else { return nil }
        let f0 = Double(h0), f20 = Double(hm20)
        var shi = 0.0, low = 0.0, high = 0.0
        for i in 0..<n {
            let e = kineticEnergyFlux(dbz: Double(z[i]))
            if e == 0 { continue }
            let depth: Double
            if i == 0 {
                depth = Double(h[0]) > f0 ? (Double(h[0]) + Double(h[1])) / 2 - f0 : Double(h[1] - h[0])
            } else if i == n - 1 {
                depth = Double(h[i] - h[i - 1])
            } else {
                depth = Double(h[i + 1] - h[i - 1]) / 2
            }
            let c = Double(h[i]), w = Double(half[i])
            shi += 0.1 * temperatureWeight(height: c, freezingLevel: f0, minus20: f20) * e * depth
            low += 0.1 * temperatureWeight(height: c - w, freezingLevel: f0, minus20: f20) * e * depth
            high += 0.1 * temperatureWeight(height: c + w, freezingLevel: f0, minus20: f20) * e * depth
        }
        if kineticEnergyFlux(dbz: Double(z[n - 1])) > 0 { high = .infinity }
        return (Float(shi), Float(low), Float(high))
    }
}

/// How the beams sample the levels the hail diagnostics need, at one column (bits).
public struct HailSampling: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The highest beam over the column has hail flux (> 40 dBZ): SHI, MESH and POSH are lower bounds.
    public static let openTop = HailSampling(rawValue: 1)
    /// The −20 °C height lies between two beams (in neither half-power beam): the reflectivity there is interpolated.
    public static let minus20InGap = HailSampling(rawValue: 2)
    /// The −20 °C height is above the highest beam (near the radar, the cone of silence): not measured.
    public static let minus20AboveBeams = HailSampling(rawValue: 4)
    /// The −20 °C height is below the lowest beam (far range): not measured.
    public static let minus20BelowBeams = HailSampling(rawValue: 8)
    /// The half-power beam nearest the −20 °C height is deeper than the 0 to −20 °C layer (far range): the
    /// temperature weighting of SHI is not resolved.
    public static let layerUnresolved = HailSampling(rawValue: 16)
    /// The 0 °C height is above the highest beam: nothing above it was measured.
    public static let freezingAboveBeams = HailSampling(rawValue: 32)

    /// Short phrases for tool results and captions, in bit order.
    public var phrases: [String] {
        var out: [String] = []
        if contains(.openTop) { out.append("hail flux in the highest beam: SHI, MESH and POSH are lower bounds") }
        if contains(.minus20InGap) { out.append("−20 °C level between two tilts: reflectivity there interpolated") }
        if contains(.minus20AboveBeams) { out.append("−20 °C level above the highest tilt (cone of silence): not measured") }
        if contains(.minus20BelowBeams) { out.append("−20 °C level below the lowest tilt (far range): not measured") }
        if contains(.layerUnresolved) { out.append("beam deeper than the 0 to −20 °C layer: the temperature weighting is not resolved") }
        if contains(.freezingAboveBeams) { out.append("0 °C level above the highest tilt: nothing above it measured") }
        return out
    }

    /// The sampling of the −20 °C height by a column's levels (ascending beam-centre heights, half-power
    /// half-widths, reflectivities) and the reflectivity there: the beam whose half-power beam contains it
    /// (the nearest centre when several do), else linear in dBZ between the two beams around it (no echo counts as
    /// `floor`), NaN when it is above or below every beam; −∞ when there is no echo.
    public static func minus20(heights h: [Float], dbz z: [Float], halfWidths half: [Float], count n: Int,
                               freezingLevel h0: Float, minus20 hm20: Float, floor: Float = 0) -> (dbz: Float, sampling: HailSampling) {
        guard n > 0 else { return (.nan, []) }
        var flags: HailSampling = []
        if h0 > h[n - 1] + half[n - 1] { flags.insert(.freezingAboveBeams) }
        var nearest = 0
        for i in 1..<max(1, n) where abs(h[i] - hm20) < abs(h[nearest] - hm20) { nearest = i }
        if 2 * half[nearest] > hm20 - h0 { flags.insert(.layerUnresolved) }
        if abs(h[nearest] - hm20) <= half[nearest] { return (z[nearest], flags) }
        if hm20 > h[n - 1] + half[n - 1] { return (.nan, flags.union(.minus20AboveBeams)) }
        if hm20 < h[0] - half[0] { return (.nan, flags.union(.minus20BelowBeams)) }
        flags.insert(.minus20InGap)
        for k in 0..<(n - 1) where h[k] <= hm20 && hm20 <= h[k + 1] {
            if z[k] == -.infinity && z[k + 1] == -.infinity { return (-.infinity, flags) }
            let a = z[k] == -.infinity ? floor : z[k], b = z[k + 1] == -.infinity ? floor : z[k + 1]
            let f = (hm20 - h[k]) / max(1, h[k + 1] - h[k])
            return (a + f * (b - a), flags)
        }
        return (.nan, flags)
    }
}

/// FMI's operational hail index and the documented bias of POH and HHI in Finland: Tuovinen, J.-P., H. Hohti and
/// D. M. Schultz, 2020: Enlarging the severe hail database in Finland by using a radar-based hail detection
/// algorithm and email surveys to limit underreporting and population biases. Wea. Forecasting 35, 711–721,
/// doi:10.1175/WAF-D-19-0142.1 (sections 2a and 2c).
///
/// - Eq. (2), HHI = POH(Δh)/10, Δh = H45 − H0, "ranges from 0 to 15, is dimensionless"; 10 "is equivalent to" Δh
///   5.5 km and 15 to Δh 9 km. The formula is terse: read with POH (Eq. 1, Holleman 2001) in per cent and not
///   clipped at 100 %, it gives 10.5 at 5.5 km and 15.2 at 9 km, close to the paper's anchors; with POH as a
///   fraction it could not exceed 0.1. That reading is implemented, capped at 15.
/// - Survey criterion: POH 80–100 % (later HHI 8–10) for at least 15 min within a cell; from 2012, with the 0 °C
///   level near 4 km, HHI ≥ 10 for 15 min. A criterion for asking about hail, not a hail forecast.
/// - Verified bias: POH (and HHI) overestimated hail when the melting level was well above the summer mean of about
///   3000 m (July 2010: HHI ≤ 10 came back as rain only) and underestimated it when the 0 °C level was at least
///   1500 m below that mean.
/// - THI, the "tuned hail index" (2017), from FMI's interpretation guide for THI ("Nollarajan mukaan modifioidun
///   rakeiden indeksin (THI) tulkintaohje", internal document, supplied by the user): HHI plus an offset from the
///   0 °C height H0: +2 below 1200 m, +1 from 1200 m to 1700 m, 0 from 1700 m to 3500 m, −1 above 3500 m. It lowers
///   the index in warm air and raises it in cold air, the direction the bias above asks for. The 2020 paper's
///   section 2c prints the opposite sign and an extra ±2 step at 4 km; the guide is implemented.
/// - Open 45 dBZ tops: FMI extrapolates upward with reflectivity falling 5 dBZ/km above the highest measurement
///   when that still has more than 45 dBZ, and flags each POH as measured or extrapolated (Saltikoff, E., J.-P.
///   Tuovinen, J. Kotro, T. Kuitunen and H. Hohti, 2010: A climatological comparison of radar and ground
///   observations of hail in Finland. J. Appl. Meteor. Climatol. 49, 101–114, section 4a: about 8 % of values;
///   "can overestimate"). `extrapolatedTop`; shown only as a labelled estimate next to the measured lower bound. In
///   the cone of silence the highest beam is only a few km up and the estimate can fall far short of a deep storm.
public enum FMIHailIndex {
    /// HHI (0…15) for a 45 dBZ top `deltaH` metres above the 0 °C level; +∞ → 15, −∞ (no 45 dBZ echo) → 0.
    @inlinable public static func hhi(deltaH: Double) -> Double {
        if deltaH == .infinity { return 15 }
        if deltaH == -.infinity { return 0 }
        return min(15, max(0, (31.9 + 13.3 * deltaH / 1000) / 10))
    }

    /// The survey criterion's thresholds and duration (Tuovinen et al. 2020).
    public static let persistenceThresholds: [Double] = [8, 10]
    public static let persistenceMinutes = 15.0

    /// The summer-mean 0 °C height the bias is stated against (m MSL), and the heights where it was documented.
    public static let meanFreezingLevel = 3000.0
    public static let warmFreezingLevel = 3500.0
    public static let coldFreezingLevel = 1500.0

    /// The documented bias at freezing level `h0` (m MSL), for Finnish radars (the mean is Finland's): nil within
    /// 1.5–3.5 km. Says what THI does there; the cold side adds Holleman's 2 km restriction.
    public static func freezingLevelCaveat(_ h0: Double) -> String? {
        let offset = thiOffset(freezingLevel: h0)
        let thiNote = offset == 0 ? "" : String(format: "; FMI's THI corrects HHI by %+.0f here", offset)
        if h0 >= warmFreezingLevel {
            return String(format: "0 °C at %.1f km, well above the Finnish summer mean of ~3 km: POH and HHI overestimated hail "
                          + "in such conditions (Tuovinen et al. 2020)", h0 / 1000) + thiNote
        }
        if h0 <= coldFreezingLevel {
            return String(format: "0 °C at %.1f km, at least 1.5 km below the Finnish summer mean of ~3 km: POH and HHI "
                          + "underestimated hail in such conditions (Tuovinen et al. 2020)", h0 / 1000) + thiNote
                + "; in the Dutch POH verification shallow \"winter hail\" verified poorly and the scores hold for freezing levels "
                + "of 2 km or more (Holleman 2001, as quoted in Saltikoff et al. 2010)"
        }
        return nil
    }

    /// THI's offset to HHI at 0 °C height `h0` (m MSL; the guide does not say MSL or above ground). The guide's
    /// intervals are open; boundaries here: 1200 m → +1, 1700 m → 0, 3500 m → 0 (only above 3500 m gets −1).
    public static func thiOffset(freezingLevel h0: Double) -> Double {
        if h0 < 1200 { return 2 }
        if h0 < 1700 { return 1 }
        if h0 <= 3500 { return 0 }
        return -1
    }

    /// THI's largest value: HHI's 15 plus the cold offset of 2.
    public static let thiMaximum = 17.0

    /// THI for a 45 dBZ top `deltaH` metres above a 0 °C level of `h0` m MSL: HHI's 0…15 plus `thiOffset`. The
    /// offset is added after HHI's 15 cap and before its 0 floor, so THI − HHI never exceeds the offset or has the
    /// other sign; 0…17. No 45 dBZ echo (−∞): 0, as HHI.
    @inlinable public static func thi(deltaH: Double, freezingLevel h0: Double) -> Double {
        if deltaH == -.infinity { return 0 }
        let raw = deltaH == .infinity ? 15 : min(15, (31.9 + 13.3 * deltaH / 1000) / 10)
        return max(0, raw + thiOffset(freezingLevel: h0))
    }

    /// FMI's open-top rule (Saltikoff et al. 2010): reflectivity falls by this much per km above the highest beam.
    public static let openTopLapse = 5.0

    /// The height (m) where `threshold` dBZ is reached above a beam centred at `beamCentre` (m) that measured
    /// `reflectivity` ≥ `threshold` with nothing measured above it below the threshold, at `openTopLapse`.
    @inlinable public static func extrapolatedTop(beamCentre: Double, reflectivity: Double, threshold: Double) -> Double {
        beamCentre + max(0, reflectivity - threshold) / openTopLapse * 1000
    }

    /// Whether the caveat applies: an FMI radar (ODIM node "fi…"), whose climate the paper describes.
    public static func applies(siteID: String) -> Bool { siteID.lowercased().hasPrefix("fi") }
}

/// Which height of an isotherm a product used: none, one value everywhere, or a model surface per grid point.
public enum IsothermUse: Sendable, Hashable {
    case none
    /// One height (m MSL) for every point.
    case single(Double)
    /// The model's surface at each point: its lowest and highest height over the covered points (m MSL), and how
    /// many covered points fell back to `fallback` (outside the model's grid).
    case field(lowest: Double, highest: Double, fallbackPoints: Int, fallback: Double?)

    /// "0 °C per grid point from the model's surface, 2.49–3.14 km MSL" / "0 °C 2.98 km MSL everywhere".
    public func text(_ temperature: Double) -> String {
        let name = String(format: "%.0f °C", temperature).replacingOccurrences(of: "-", with: "−")
        switch self {
        case .none: return name + ": none"
        case .single(let h): return String(format: "%@ %.2f km MSL everywhere (one value)", name, h / 1000)
        case let .field(lo, hi, n, fallback):
            var s = String(format: "%@ per grid point from the model's sloping surface, %.2f–%.2f km MSL", name, lo / 1000, hi / 1000)
            if n > 0, let fallback { s += String(format: " (%d points outside its grid at %.2f km)", n, fallback / 1000) }
            return s
        }
    }

    /// The heights (m MSL, NaN where none) of `field`, else `single`, at every point of `grid` around `origin`.
    public static func levels(grid: GroundGrid, origin: LatLon, field: IsothermSurface?, single: Double?) -> [Float] {
        var out = [Float](repeating: single.map { Float($0) } ?? .nan, count: grid.count)
        guard let field else { return out }
        out.withUnsafeMutableBufferPointer { o in
            parallelChunks(grid.ny, minimumChunk: 8) { rows in
                for row in rows {
                    let y = grid.y(row: row)
                    for column in 0..<grid.nx {
                        if let h = field.height(at: origin.point(x: grid.x(column: column), y: y)) {
                            o[row * grid.nx + column] = Float(h)
                        }
                    }
                }
            }
        }
        return out
    }

    /// What `levels(grid:origin:field:single:)` used over the covered points.
    public static func summary(levels: [Float], covered: [Bool], field: IsothermSurface?, single: Double?, grid: GroundGrid,
                               origin: LatLon) -> IsothermUse {
        guard let field else { return single.map { .single($0) } ?? .none }
        var lo = Float.infinity, hi = -Float.infinity, fallback = 0
        let fallbackValue = single.map { Float($0) }
        for p in levels.indices where covered[p] {
            let h = levels[p]
            guard h.isFinite else { continue }
            if let f = fallbackValue, h == f,
               field.height(at: origin.point(x: grid.x(column: p % grid.nx), y: grid.y(row: p / grid.nx))) == nil {
                fallback += 1
                continue
            }
            lo = min(lo, h); hi = max(hi, h)
        }
        guard lo <= hi else { return single.map { .single($0) } ?? .none }
        return .field(lowest: Double(lo), highest: Double(hi), fallbackPoints: fallback, fallback: single)
    }
}
