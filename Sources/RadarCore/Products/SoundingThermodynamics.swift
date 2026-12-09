import Foundation

/// Moist thermodynamics for profiles: saturation vapour pressure, humidity conversions, virtual temperature,
/// potential and equivalent potential temperature, the lifting condensation level, the pseudo-adiabat and the
/// isobaric wet-bulb temperature. Temperatures in °C unless a name says K, pressures in hPa, mixing ratios and
/// specific humidity in kg/kg.
///
/// Formulas: saturation vapour pressure over water and θe from Bolton (1980, Mon. Wea. Rev. 108, 1046–1053,
/// eqs. 10, 15, 21 and 43); virtual temperature T(1 + r/ε)/(1 + r); κ = R_d/c_p = 0.2854 as in Bolton.
public enum Thermo {
    /// Gas constant of dry air, J kg⁻¹ K⁻¹.
    public static let rd = 287.04
    /// Standard gravity, m s⁻².
    public static let g = 9.80665
    /// R_d / R_v.
    public static let epsilon = 0.622
    /// R_d / c_p (Bolton).
    public static let kappa = 0.2854
    /// Specific heat of dry air at constant pressure, J kg⁻¹ K⁻¹.
    public static let cp = 1005.7
    /// Latent heat of vaporisation at 0 °C, J kg⁻¹.
    public static let lv = 2.501e6
    public static let zeroCelsius = 273.15

    /// Saturation vapour pressure over water (hPa) at `t` °C (Bolton eq. 10; within 0.3 % for −35…35 °C).
    @inlinable public static func saturationVapourPressure(_ t: Double) -> Double {
        6.112 * exp(17.67 * t / (t + 243.5))
    }

    /// Dew point (°C) of vapour pressure `e` hPa (inverse of Bolton eq. 10).
    @inlinable public static func dewPoint(vapourPressure e: Double) -> Double {
        let l = log(max(e, 1e-10) / 6.112)
        return 243.5 * l / (17.67 - l)
    }

    /// Dew point (°C) from specific humidity (kg/kg) at `pressure` hPa.
    public static func dewPoint(specificHumidity q: Double, pressure p: Double) -> Double? {
        guard q.isFinite, p.isFinite, p > 0 else { return nil }
        let qq = max(q, 1e-8)
        return dewPoint(vapourPressure: qq * p / (epsilon + (1 - epsilon) * qq))
    }

    /// Dew point (°C) from relative humidity (%, over water) and temperature (°C).
    public static func dewPoint(relativeHumidity rh: Double, temperature t: Double) -> Double? {
        guard rh.isFinite, t.isFinite, rh > 0 else { return nil }
        return dewPoint(vapourPressure: min(rh, 100) / 100 * saturationVapourPressure(t))
    }

    /// Mixing ratio (kg/kg) of air with dew point `td` °C at `p` hPa.
    @inlinable public static func mixingRatio(dewPoint td: Double, pressure p: Double) -> Double {
        let e = min(saturationVapourPressure(td), 0.9 * p)
        return epsilon * e / (p - e)
    }

    /// Dew point (°C) of air with mixing ratio `r` at `p` hPa.
    @inlinable public static func dewPoint(mixingRatio r: Double, pressure p: Double) -> Double {
        dewPoint(vapourPressure: r * p / (epsilon + r))
    }

    /// Virtual temperature (K) of air at `t` °C with mixing ratio `r`.
    @inlinable public static func virtualTemperature(kelvin t: Double, mixingRatio r: Double) -> Double {
        t * (1 + r / epsilon) / (1 + r)
    }

    /// Virtual temperature (K) of a level (dry when it has no dew point or pressure).
    public static func virtualTemperature(_ level: AtmosphericProfile.Level) -> Double {
        let tk = level.temperature + zeroCelsius
        guard let td = level.dewPoint, let p = level.pressure else { return tk }
        return virtualTemperature(kelvin: tk, mixingRatio: mixingRatio(dewPoint: min(td, level.temperature), pressure: p))
    }

    /// Potential temperature (K).
    @inlinable public static func potentialTemperature(_ t: Double, pressure p: Double) -> Double {
        (t + zeroCelsius) * pow(1000 / p, kappa)
    }

    /// Temperature (K) at the lifting condensation level of air at `t`, `td` °C (Bolton eq. 15).
    @inlinable public static func lclTemperature(_ t: Double, dewPoint td: Double) -> Double {
        let tk = t + zeroCelsius, tdk = min(td, t) + zeroCelsius
        return 1 / (1 / (tdk - 56) + log(tk / tdk) / 800) + 56
    }

    /// Equivalent potential temperature (K), Bolton eq. 43 (pseudo-adiabatic, within 0.3 K).
    public static func equivalentPotentialTemperature(_ t: Double, dewPoint td: Double, pressure p: Double) -> Double {
        let tk = t + zeroCelsius
        let r = mixingRatio(dewPoint: min(td, t), pressure: p)
        let tl = lclTemperature(t, dewPoint: td)
        let theta = tk * pow(1000 / p, kappa * (1 - 0.28 * r))
        return theta * exp((3.376 / tl - 0.00254) * r * 1000 * (1 + 0.81 * r))
    }

    /// Temperature (°C) of saturated air at `p` hPa with equivalent potential temperature `thetaE` K: the
    /// pseudo-adiabat, solved by bisection on Bolton's θe (to 0.001 K).
    public static func saturatedTemperature(thetaE: Double, pressure p: Double) -> Double {
        var lo = -140.0, hi = 60.0
        for _ in 0..<48 {
            let mid = (lo + hi) / 2
            if equivalentPotentialTemperature(mid, dewPoint: mid, pressure: p) > thetaE { hi = mid } else { lo = mid }
            if hi - lo < 1e-3 { break }
        }
        return (lo + hi) / 2
    }

    /// Isobaric wet-bulb temperature (°C): the T_w with c_p (T − T_w) = L_v (r_s(T_w) − r), by bisection between
    /// the dew point and the temperature. The same psychrometric balance the research script used.
    public static func wetBulb(_ t: Double, dewPoint td: Double, pressure p: Double) -> Double {
        let r = mixingRatio(dewPoint: min(td, t), pressure: p)
        var lo = min(td, t), hi = t
        for _ in 0..<40 {
            let tw = (lo + hi) / 2
            let f = cp * (t - tw) - lv * (mixingRatio(dewPoint: tw, pressure: p) - r)
            if f > 0 { lo = tw } else { hi = tw }
        }
        return (lo + hi) / 2
    }
}

// MARK: - Parcel theory

/// A lifted parcel: CAPE, CIN, LCL, LFC and EL.
///
/// **Method.** The parcel rises dry-adiabatically (θ and its mixing ratio conserved) to its lifting condensation
/// level (Bolton eq. 15 for T_LCL, Poisson for p_LCL), then pseudo-adiabatically (Bolton θe conserved; condensate
/// removed). Buoyancy is B = g (T_v,parcel − T_v,env) / T_v,env with the virtual-temperature correction on both
/// sides (Doswell and Rasmussen 1994, Wea. Forecasting 9, 625–629): the parcel carries its own mixing ratio below
/// the LCL and the saturation mixing ratio above. The environment is the profile interpolated linearly in ln p to
/// a grid of at most 10 hPa steps (plus the LCL), and B is integrated over height with the trapezoid rule, each
/// layer split where B changes sign.
///
/// - LFC: the LCL when the parcel is buoyant there, else the first level above the LCL where B turns positive.
/// - EL: the last level above the LFC where B turns negative (the profile top, flagged, when it never does).
/// - CAPE = ∫ B dz from the LFC to the EL (net, so stable layers inside it reduce it); 0 without an LFC.
/// - CIN = ∫ min(B, 0) dz from the parcel's origin to the LFC (≤ 0); nil without an LFC.
///
/// Fragile by nature: a 1 °C error in the surface dew point changes surface-based CAPE by roughly 10–20 %, and the
/// vertical resolution of the profile matters (§4.4 of docs/research/model-data.md: the OUN 12Z sounding's
/// MUCAPE 4279 J/kg became 3338 thinned to ERA5's levels).
public struct ParcelResult: Sendable, Hashable, Codable {
    public enum Origin: String, Sendable, Hashable, Codable {
        /// The screen-level (or lowest) air.
        case surface
        /// Mean θ and mixing ratio of the lowest 100 hPa, lifted from the surface.
        case mixedLayer
        /// The level of highest θe in the lowest 300 hPa.
        case mostUnstable
        /// A given level.
        case level
    }

    public var origin: Origin
    /// Where the parcel starts: hPa, m MSL, °C.
    public var originPressure: Double
    public var originHeight: Double
    public var originTemperature: Double
    public var originDewPoint: Double
    /// J/kg (≥ 0).
    public var cape: Double
    /// J/kg (≤ 0); nil when the parcel has no LFC.
    public var cin: Double?
    public var lclPressure: Double
    /// m MSL.
    public var lclHeight: Double
    /// °C.
    public var lclTemperature: Double
    public var lfcPressure: Double?
    public var lfcHeight: Double?
    public var elPressure: Double?
    public var elHeight: Double?
    /// True when the parcel is still buoyant at the top of the profile (EL = top; CAPE is then a lower bound).
    public var elAtProfileTop: Bool
}

extension ParcelResult {
    /// Lifts a parcel through `profile`'s thermodynamic column. Nil when the column has fewer than two levels with
    /// pressure, or the parcel lies outside it.
    public static func lift(_ origin: Origin, in profile: AtmosphericProfile, pressure: Double? = nil) -> ParcelResult? {
        let column = Column(profile)
        guard column.count >= 2, let bottom = column.levels.first else { return nil }
        switch origin {
        case .surface:
            guard let td = bottom.td else { return nil }
            return column.lift(origin: .surface, p0: bottom.p, t0: bottom.t, td0: td, z0: bottom.z)
        case .mixedLayer:
            guard let (t, td) = column.mixedLayer(depth: 100) else { return nil }
            return column.lift(origin: .mixedLayer, p0: bottom.p, t0: t, td0: td, z0: bottom.z)
        case .mostUnstable:
            guard let start = column.mostUnstable(depth: 300) else { return nil }
            return column.lift(origin: .mostUnstable, p0: start.p, t0: start.t, td0: start.td ?? start.t, z0: start.z)
        case .level:
            guard let pressure, let start = column.at(pressure), let td = start.td else { return nil }
            return column.lift(origin: .level, p0: pressure, t0: start.t, td0: td, z0: start.z)
        }
    }

    /// The effective inflow layer (Thompson et al. 2007, Wea. Forecasting 22, 102–115): the lowest contiguous layer
    /// of levels whose parcels have CAPE ≥ 100 J/kg and CIN ≥ −250 J/kg, searched in the lowest 300 hPa. Returns
    /// its bottom and top pressures (hPa) and heights (m MSL), or nil when no level qualifies. Parcels start at
    /// least `spacing` hPa apart, so a dense sounding (FMI's, thousands of levels) costs ~30 ascents, not
    /// thousands; model columns (25 hPa levels) are unaffected.
    public static func effectiveInflowLayer(in profile: AtmosphericProfile, spacing: Double = 10)
        -> (bottomPressure: Double, topPressure: Double, bottomHeight: Double, topHeight: Double)? {
        let column = Column(profile)
        guard let first = column.levels.first else { return nil }
        var bottom: Column.Point?, top: Column.Point?
        var lastTried: Double?
        for point in column.levels where point.p >= first.p - 300 {
            if let last = lastTried, last - point.p < spacing { continue }
            guard let td = point.td else { continue }
            lastTried = point.p
            guard let parcel = column.lift(origin: .level, p0: point.p, t0: point.t, td0: td, z0: point.z) else { continue }
            let ok = parcel.cape >= 100 && (parcel.cin ?? -.infinity) >= -250
            if ok {
                if bottom == nil { bottom = point }
                top = point
            } else if bottom != nil {
                break
            }
        }
        guard let bottom, let top else { return nil }
        return (bottom.p, top.p, bottom.z, top.z)
    }
}

/// The thermodynamic column as (p, z, T, Td) points with pressure, bottom-up; dew points missing on a level are
/// interpolated in ln p from its neighbours (none above the last humidity level: those are treated as dry).
struct Column {
    struct Point {
        var p: Double
        var z: Double
        var t: Double
        var td: Double?
    }

    var levels: [Point]
    var count: Int { levels.count }

    init(_ profile: AtmosphericProfile) {
        var points = profile.thermodynamicColumn.compactMap { level -> Point? in
            guard let p = level.pressure, p > 0 else { return nil }
            return Point(p: p, z: level.height, t: level.temperature, td: level.dewPoint.map { min($0, level.temperature) })
        }
        points.sort { $0.p > $1.p }
        // Fill interior dew-point gaps (FMI EDR returns null dew points on some levels).
        let known = points.indices.filter { points[$0].td != nil }
        if let firstKnown = known.first, let lastKnown = known.last {
            var k = 0
            for i in firstKnown...lastKnown where points[i].td == nil {
                while k + 1 < known.count && known[k + 1] < i { k += 1 }
                guard k + 1 < known.count else { break }
                let a = points[known[k]], b = points[known[k + 1]]
                guard let tda = a.td, let tdb = b.td else { continue }
                let f = log(points[i].p / a.p) / log(b.p / a.p)
                points[i].td = min(points[i].t, tda + f * (tdb - tda))
            }
        }
        levels = points
    }

    /// Values at pressure `p` (linear in ln p), or nil outside.
    func at(_ p: Double) -> Point? {
        guard let first = levels.first, let last = levels.last, p <= first.p, p >= last.p else { return nil }
        if p == first.p { return first }
        var lo = 0, hi = levels.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if levels[mid].p >= p { lo = mid } else { hi = mid }
        }
        let a = levels[lo], b = levels[hi]
        let f = a.p == b.p ? 0 : log(p / a.p) / log(b.p / a.p)
        var td: Double?
        if let x = a.td, let y = b.td { td = x + f * (y - x) }
        return Point(p: p, z: a.z + f * (b.z - a.z), t: a.t + f * (b.t - a.t), td: td)
    }

    /// Mean θ and mixing ratio over the lowest `depth` hPa (pressure-weighted, trapezoid in p), as the parcel's
    /// temperature and dew point at the surface pressure.
    func mixedLayer(depth: Double) -> (t: Double, td: Double)? {
        guard let first = levels.first, first.td != nil else { return nil }
        let top = first.p - depth
        var samples = levels.filter { $0.p >= top && $0.td != nil }
        if let end = at(top), end.td != nil, samples.last.map({ $0.p > top + 0.01 }) ?? false { samples.append(end) }
        guard samples.count >= 2 else { return nil }
        var thetaSum = 0.0, rSum = 0.0, weight = 0.0
        for k in 0..<(samples.count - 1) {
            let a = samples[k], b = samples[k + 1]
            let dp = a.p - b.p
            guard dp > 0, let tda = a.td, let tdb = b.td else { continue }
            thetaSum += dp * (Thermo.potentialTemperature(a.t, pressure: a.p) + Thermo.potentialTemperature(b.t, pressure: b.p)) / 2
            rSum += dp * (Thermo.mixingRatio(dewPoint: tda, pressure: a.p) + Thermo.mixingRatio(dewPoint: tdb, pressure: b.p)) / 2
            weight += dp
        }
        guard weight > 0 else { return nil }
        let theta = thetaSum / weight, r = rSum / weight
        let t = theta * pow(first.p / 1000, Thermo.kappa) - Thermo.zeroCelsius
        return (t, min(t, Thermo.dewPoint(mixingRatio: r, pressure: first.p)))
    }

    /// The level of highest θe within `depth` hPa of the surface.
    func mostUnstable(depth: Double) -> Point? {
        guard let first = levels.first else { return nil }
        return levels.filter { $0.p >= first.p - depth && $0.td != nil }.max {
            Thermo.equivalentPotentialTemperature($0.t, dewPoint: $0.td ?? $0.t, pressure: $0.p)
                < Thermo.equivalentPotentialTemperature($1.t, dewPoint: $1.td ?? $1.t, pressure: $1.p)
        }
    }

    /// Lifts the parcel (see `ParcelResult`).
    func lift(origin: ParcelResult.Origin, p0: Double, t0: Double, td0: Double, z0: Double) -> ParcelResult? {
        guard let top = levels.last, p0 > top.p else { return nil }
        let td = min(td0, t0)
        let r0 = Thermo.mixingRatio(dewPoint: td, pressure: p0)
        let tk0 = t0 + Thermo.zeroCelsius
        let tl = Thermo.lclTemperature(t0, dewPoint: td)
        let pl = p0 * pow(tl / tk0, 1 / Thermo.kappa)
        let thetaE = Thermo.equivalentPotentialTemperature(t0, dewPoint: td, pressure: p0)

        // Pressure grid: the profile's levels above the origin, the LCL, and fill so no step exceeds 10 hPa.
        var anchors = levels.map(\.p).filter { $0 < p0 }
        anchors.append(p0)
        if pl < p0 && pl > top.p { anchors.append(pl) }
        anchors.sort(by: >)
        var grid: [Double] = []
        for k in 0..<anchors.count {
            grid.append(anchors[k])
            if k + 1 < anchors.count {
                let a = anchors[k], b = anchors[k + 1]
                let steps = Int(((a - b) / 10).rounded(.up))
                if steps > 1 { for s in 1..<steps { grid.append(exp(log(a) + Double(s) / Double(steps) * log(b / a))) } }
            }
        }
        struct Sample { var p: Double; var z: Double; var b: Double }
        var samples: [Sample] = []
        samples.reserveCapacity(grid.count)
        for p in grid {
            guard let env = at(p) else { continue }
            let parcelT: Double, parcelR: Double
            if p >= pl {
                parcelT = tk0 * pow(p / p0, Thermo.kappa)
                parcelR = r0
            } else {
                let t = Thermo.saturatedTemperature(thetaE: thetaE, pressure: p)
                parcelT = t + Thermo.zeroCelsius
                parcelR = Thermo.mixingRatio(dewPoint: t, pressure: p)
            }
            let tvp = Thermo.virtualTemperature(kelvin: parcelT, mixingRatio: parcelR)
            let envR = env.td.map { Thermo.mixingRatio(dewPoint: $0, pressure: p) } ?? 0
            let tve = Thermo.virtualTemperature(kelvin: env.t + Thermo.zeroCelsius, mixingRatio: envR)
            samples.append(Sample(p: p, z: p == p0 ? z0 : env.z, b: Thermo.g * (tvp - tve) / tve))
        }
        guard samples.count >= 2 else { return nil }
        let lclZ = at(pl)?.z ?? (pl >= p0 ? z0 : (samples.last?.z ?? z0))

        // Segments between samples, split at sign changes.
        struct Segment { var p0: Double; var z0: Double; var b0: Double; var p1: Double; var z1: Double; var b1: Double }
        var segments: [Segment] = []
        for k in 0..<(samples.count - 1) {
            let a = samples[k], c = samples[k + 1]
            if a.b * c.b < 0 {
                let f = a.b / (a.b - c.b)
                let pm = exp(log(a.p) + f * log(c.p / a.p)), zm = a.z + f * (c.z - a.z)
                segments.append(Segment(p0: a.p, z0: a.z, b0: a.b, p1: pm, z1: zm, b1: 0))
                segments.append(Segment(p0: pm, z0: zm, b0: 0, p1: c.p, z1: c.z, b1: c.b))
            } else {
                segments.append(Segment(p0: a.p, z0: a.z, b0: a.b, p1: c.p, z1: c.z, b1: c.b))
            }
        }
        func positive(_ s: Segment) -> Bool { s.b0 + s.b1 > 0 }
        // LFC: at or above the LCL, the bottom of the first positive segment.
        var lfcIndex: Int?
        for (i, s) in segments.enumerated() where s.p1 < pl + 1e-9 || s.p0 <= pl {
            if s.p0 > pl + 1e-9 { continue }   // entirely below the LCL
            if positive(s) { lfcIndex = i; break }
        }
        var cape = 0.0, cin: Double?
        var lfcP: Double?, lfcZ: Double?, elP: Double?, elZ: Double?
        var elAtTop = false
        if let lfc = lfcIndex {
            lfcP = segments[lfc].p0
            lfcZ = segments[lfc].z0
            // EL: the top of the last positive segment.
            let lastPositive = segments.lastIndex(where: positive) ?? lfc
            elP = segments[lastPositive].p1
            elZ = segments[lastPositive].z1
            elAtTop = lastPositive == segments.count - 1 && segments[lastPositive].b1 > 0
            for s in segments[lfc...lastPositive] { cape += (s.b0 + s.b1) / 2 * (s.z1 - s.z0) }
            var negative = 0.0
            for s in segments[..<lfc] where !positive(s) { negative += (s.b0 + s.b1) / 2 * (s.z1 - s.z0) }
            cin = min(0, negative)
        }
        return ParcelResult(origin: origin, originPressure: p0, originHeight: z0, originTemperature: t0, originDewPoint: td,
                            cape: max(0, cape), cin: cin, lclPressure: min(pl, p0), lclHeight: lclZ,
                            lclTemperature: (pl >= p0 ? tk0 : tl) - Thermo.zeroCelsius,
                            lfcPressure: lfcP, lfcHeight: lfcZ, elPressure: elP, elHeight: elZ, elAtProfileTop: elAtTop)
    }
}
