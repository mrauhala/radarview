import Foundation

/// How far a derived environmental value can be trusted: the app's three-step scale (as for couplets).
public enum EnvironmentReliability: String, Sendable, Hashable, Codable, Comparable, CaseIterable {
    case low, moderate, higher

    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }

    var rank: Int {
        switch self {
        case .low: 0
        case .moderate: 1
        case .higher: 2
        }
    }

    /// `steps` steps lower, never below `.low`.
    public func downgraded(_ steps: Int = 1) -> Self {
        let r = max(0, rank - max(0, steps))
        return r == 0 ? .low : (r == 1 ? .moderate : .higher)
    }
}

/// A derived value with its reliability, typical error (same unit as the value; for vectors the vector error, for
/// CAPE J/kg) and one line saying how it was obtained and why it is trusted that much.
public struct EnvironmentValue<Value: Sendable & Hashable & Codable>: Sendable, Hashable, Codable {
    public var value: Value
    public var reliability: EnvironmentReliability
    public var typicalError: Double?
    public var reason: String

    public init(value: Value, reliability: EnvironmentReliability, typicalError: Double?, reason: String) {
        self.value = value
        self.reliability = reliability
        self.typicalError = typicalError
        self.reason = reason
    }
}

/// Every height where the temperature (or wet-bulb temperature) crosses a value, bottom-up.
public struct IsothermCrossings: Sendable, Hashable, Codable {
    public struct Crossing: Sendable, Hashable, Codable {
        /// m MSL.
        public var height: Double
        /// hPa, when the column has pressures.
        public var pressure: Double?
        /// True when it is colder above the crossing (the usual freezing level); false at the base of an
        /// inversion or a warm nose.
        public var coolingUpward: Bool
    }

    /// °C.
    public var temperature: Double
    public var crossings: [Crossing]
    /// The temperature at the bottom of the column (screen level or lowest level), °C.
    public var groundValue: Double?

    /// The lowest crossing with colder air above (m MSL): the freezing level in the usual sense.
    public var lowest: Double? { crossings.first { $0.coolingUpward }?.height }
    /// The highest crossing with colder air above (m MSL): above it the whole column is colder.
    public var highest: Double? { crossings.last { $0.coolingUpward }?.height }
    /// True when the whole column is at or below the value (the level is at or below the ground).
    public var atOrBelowGround: Bool { crossings.isEmpty && (groundValue.map { $0 <= temperature } ?? false) }

    /// Crossings of `temperature` by `value(level)` in a bottom-up column, linear in height (= in ln p, see
    /// `AtmosphericProfile`). Levels where `value` is nil are skipped.
    public static func find(_ temperature: Double, in column: [AtmosphericProfile.Level],
                            value: (AtmosphericProfile.Level) -> Double? = { $0.temperature }) -> IsothermCrossings {
        let points = column.compactMap { level -> (z: Double, p: Double?, x: Double)? in
            guard let x = value(level), x.isFinite else { return nil }
            return (level.height, level.pressure, x)
        }
        var crossings: [Crossing] = []
        for k in 0..<max(0, points.count - 1) {
            let a = points[k], b = points[k + 1]
            let da = a.x - temperature, db = b.x - temperature
            // A crossing when the sign changes; a level exactly at the value counts once (as the upper end).
            guard (da > 0 && db <= 0) || (da < 0 && db >= 0) else { continue }
            if db == 0, k + 2 < points.count, (points[k + 2].x - temperature) * da > 0 { continue }   // touches and returns
            let f = da / (da - db)
            var p: Double?
            if let pa = a.p, let pb = b.p, pa > 0, pb > 0 { p = exp(log(pa) + f * log(pb / pa)) }
            crossings.append(Crossing(height: a.z + f * (b.z - a.z), pressure: p, coolingUpward: da > 0))
        }
        return IsothermCrossings(temperature: temperature, crossings: crossings, groundValue: points.first?.x)
    }
}

/// The derived environment of one profile, each value with its reliability.
///
/// **Reliability rules** (seeds from docs/research/model-data.md §4 and §7.8; "→" = one step down):
///
/// | Quantity | Sounding | Reanalysis / analysis / forecast ≤ 12 h | Forecast > 12 h |
/// |---|---|---|---|
/// | 0 °C, −10 °C, −20 °C heights | higher ±100 m | higher ±150 m | moderate ±250 m |
/// | Wet-bulb zero | moderate ±150 m | **low ±400 m** | low |
/// | 0–6 km mean wind | higher ±2 m/s | higher ±2.5 m/s | moderate ±4 m/s |
/// | 0–3, 0–6 km shear | higher ±2 m/s | higher ±3 m/s | moderate ±5 m/s |
/// | 0–1 km shear | higher ±2 m/s | moderate ±3 m/s | low |
/// | Bunkers motion | moderate ±4 m/s | moderate ±4.5 m/s | low |
/// | SRH 0–3 km | moderate ±30 % | moderate ±50 % | low |
/// | SRH 0–1 km | moderate ±30 % | low ±50 % | low |
/// | Lapse rates | higher ±0.3 K/km | higher ±0.5 K/km | moderate |
/// | LCL | higher ±100 m | moderate ±250 m | low |
/// | CAPE / CIN | moderate ±25 % | **low ±50 %, likely an underestimate** | low |
///
/// Then → for each of: a sounding more than 3 h or 150 km from the requested time and place; a model column more
/// than 1 h from the requested time; `Options.nearConvection` (a radar cell within ~30 km: updraughts lift the 0 °C
/// level locally, outflow changes the low-level wind); fewer than 12 levels between the ground and 300 hPa (for
/// −20 °C, wet-bulb zero, LCL, CAPE and SRH); the lowest wind more than 500 m above ground (for 0–1 km shear, SRH
/// and storm motion); more than one 0 °C crossing (for the freezing level: inversions or a warm nose make "the"
/// freezing level ambiguous). Forecasts beyond 48 h go one more step down.
///
/// The basis: ERA5's 0 °C height from pressure levels matched the nearest soundings within 5–67 m in undisturbed
/// air (4 cases) but was 203 m off in a storm's wake; wet-bulb zero was 220–460 m off; ERA5 CAPE was 2858 J/kg
/// against 4830 J/kg from the Norman sounding; 0–6 km shear within 2–3 m/s and Bunkers motion within 3°/1 m/s.
/// Five comparisons rule out gross errors; they do not set error bars.
public struct EnvironmentDiagnostics: Sendable, Hashable, Codable {
    public struct Options: Sendable, Hashable {
        /// A radar cell within ~30 km at the time: every value goes one step down.
        public var nearConvection = false
        /// Storm motion for SRH; nil = the diagnosed right-mover.
        public var stormMotion: WindVector?
        /// Compute the effective inflow layer and the effective-layer Bunkers motion (about 20 parcel ascents).
        public var effectiveLayer = true

        public init() {}
    }

    /// Lowest 0 °C crossing with colder air above, m MSL (nil when the column is below 0 °C at the ground or never
    /// reaches it).
    public var freezingLevel: EnvironmentValue<Double>?
    /// All 0 °C crossings (inversions, warm noses), lowest and highest.
    public var zeroCrossings: IsothermCrossings
    /// −10 °C and −20 °C heights (lowest crossing with colder air above), m MSL.
    public var isotherm10: EnvironmentValue<Double>?
    public var isotherm20: EnvironmentValue<Double>?
    /// Wet-bulb 0 °C height, m MSL. Always flagged low for model data.
    public var wetBulbZero: EnvironmentValue<Double>?
    /// 0–6 km AGL thickness-weighted mean wind.
    public var meanWind06: EnvironmentValue<WindVector>?
    public var shear01: EnvironmentValue<SoundingWind.BulkShear>?
    public var shear03: EnvironmentValue<SoundingWind.BulkShear>?
    public var shear06: EnvironmentValue<SoundingWind.BulkShear>?
    /// The recommended supercell motion: Bunkers et al. (2014) effective layer when the profile has an effective
    /// inflow layer and a most-unstable EL, else Bunkers et al. (2000) 0–6 km.
    public var stormMotion: EnvironmentValue<SoundingWind.StormMotion>?
    /// The classic 0–6 km Bunkers et al. (2000) motion, for comparison with published values.
    public var bunkers2000: SoundingWind.StormMotion?
    /// Storm-relative helicity for `Options.stormMotion` or the right mover, m²/s².
    public var srh01: EnvironmentValue<Double>?
    public var srh03: EnvironmentValue<Double>?
    /// Environmental lapse rates, K/km (positive when cooling upward).
    public var lapseRate03: EnvironmentValue<Double>?
    public var lapseRate700500: EnvironmentValue<Double>?
    /// Surface-based LCL, m AGL.
    public var lclAGL: EnvironmentValue<Double>?
    public var surfaceBased: EnvironmentValue<ParcelResult>?
    public var mixedLayer: EnvironmentValue<ParcelResult>?
    public var mostUnstable: EnvironmentValue<ParcelResult>?
    /// Effective inflow layer, m AGL (bottom, top).
    public var effectiveInflowLayer: SoundingWind.Layer?
    /// Values the provider computed itself (ERA5's own 0 °C level and CAPE), for comparison only.
    public var providerValues: [String: Double]
    public var notes: [String]

    public init(profile: AtmosphericProfile, options: Options = Options()) {
        let context = ReliabilityContext(profile: profile, options: options)
        let column = profile.thermodynamicColumn
        let ground = profile.groundHeight ?? column.first?.height ?? 0
        var notes: [String] = []
        providerValues = profile.providerDiagnostics

        // Isotherms.
        zeroCrossings = IsothermCrossings.find(0, in: column)
        let source = context.sourceText
        func isotherm(_ crossings: IsothermCrossings, _ quantity: ReliabilityContext.Quantity, label: String) -> EnvironmentValue<Double>? {
            guard let z = crossings.lowest else { return nil }
            var extra: [String] = []
            if quantity == .freezingLevel && crossings.crossings.count > 1 {
                extra.append("\(crossings.crossings.count) crossings (" + crossings.crossings.map { String(format: "%.0f", $0.height) }.joined(separator: ", ") + " m): inversion or warm nose")
            }
            return context.value(z, quantity, method: "\(label) from \(source)", extraDowngrades: extra)
        }
        freezingLevel = isotherm(zeroCrossings, .freezingLevel, label: "Lowest 0 °C crossing")
        if zeroCrossings.atOrBelowGround {
            notes.append(String(format: "Whole column at or below 0 °C (%.1f °C at the ground): freezing level at or below ground",
                                zeroCrossings.groundValue ?? .nan))
        }
        isotherm10 = isotherm(IsothermCrossings.find(-10, in: column), .isotherm10, label: "Lowest −10 °C crossing")
        isotherm20 = isotherm(IsothermCrossings.find(-20, in: column), .isotherm20, label: "Lowest −20 °C crossing")
        let wetBulb = IsothermCrossings.find(0, in: column) { level in
            guard let td = level.dewPoint, let p = level.pressure else { return nil }
            return Thermo.wetBulb(level.temperature, dewPoint: td, pressure: p)
        }
        wetBulbZero = isotherm(wetBulb, .wetBulbZero, label: "Lowest wet-bulb 0 °C crossing (psychrometric)")

        // Winds.
        let winds = profile.windColumn
        let lowestWind = winds.first?.heightAGL
        if let m = SoundingWind.meanWind(winds, from: 0, to: 6000) {
            meanWind06 = context.value(m.wind, .meanWind, method: String(format: "Thickness-weighted mean wind %.0f–6000 m AGL", m.layer.bottom),
                                       lowestWind: lowestWind)
        }
        func shear(_ top: Double, _ quantity: ReliabilityContext.Quantity) -> EnvironmentValue<SoundingWind.BulkShear>? {
            guard let s = SoundingWind.bulkShear(winds, from: 0, to: top) else { return nil }
            return context.value(s, quantity, method: String(format: "Bulk shear %.0f–%.0f m AGL (base: lowest wind)", s.layer.bottom, s.layer.top),
                                 lowestWind: lowestWind)
        }
        shear01 = shear(1000, .shear01)
        shear03 = shear(3000, .shear03)
        shear06 = shear(6000, .shear06)

        // Parcels.
        let sb = ParcelResult.lift(.surface, in: profile)
        let ml = ParcelResult.lift(.mixedLayer, in: profile)
        let mu = ParcelResult.lift(.mostUnstable, in: profile)
        func parcel(_ p: ParcelResult?, _ label: String) -> EnvironmentValue<ParcelResult>? {
            guard let p else { return nil }
            var method = String(format: "%@ parcel from %.0f hPa: CAPE %.0f J/kg", label, p.originPressure, p.cape)
            if let cin = p.cin { method += String(format: ", CIN %.0f J/kg", cin) }
            if p.elAtProfileTop { method += " (still buoyant at the profile top: a lower bound)" }
            method += "; virtual-temperature parcel, pseudo-adiabatic (Bolton θe)"
            var v = context.value(p, .cape, method: method, scale: p.cape)
            if profile.kind.isModel && p.cape > 1000 { v.reason += "; reanalysis CAPE is biased low in high-CAPE cases" }
            return v
        }
        surfaceBased = parcel(sb, "Surface-based")
        mixedLayer = parcel(ml, "Mixed-layer (lowest 100 hPa)")
        mostUnstable = parcel(mu, "Most-unstable (lowest 300 hPa)")
        if let sb {
            lclAGL = context.value(sb.lclHeight - ground, .lcl,
                                   method: String(format: "Surface-based LCL at %.0f hPa, %.1f °C (Bolton 1980)", sb.lclPressure, sb.lclTemperature))
        }

        // Storm motion: effective layer when possible.
        bunkers2000 = SoundingWind.bunkers(winds)
        var motion = bunkers2000
        if options.effectiveLayer, let mu, mu.cape > 100, let el = mu.elHeight,
           let layer = ParcelResult.effectiveInflowLayer(in: profile) {
            let base = max(0, layer.bottomHeight - ground)
            effectiveInflowLayer = SoundingWind.Layer(bottom: base, top: max(base, layer.topHeight - ground))
            if let effective = SoundingWind.bunkersEffective(winds, inflowBase: base, equilibriumLevel: el - ground) {
                motion = effective
            }
        }
        if let motion {
            let text = String(format: "%@: right mover %.0f°/%.1f m/s, left %.0f°/%.1f m/s (mean wind %.0f–%.0f m AGL)",
                              motion.method.rawValue, motion.right.directionFrom, motion.right.speed,
                              motion.left.directionFrom, motion.left.speed, motion.layer.bottom, motion.layer.top)
            stormMotion = context.value(motion, .stormMotion, method: text, lowestWind: lowestWind)
        }
        let srhMotion = options.stormMotion ?? motion?.right
        if let c = srhMotion {
            let label = options.stormMotion == nil ? "the right mover" : "the given motion"
            if let h = SoundingWind.helicity(winds, motion: c, from: 0, to: 1000) {
                srh01 = context.value(h.value, .srh01, method: String(format: "SRH %.0f–1000 m AGL for %@", h.layer.bottom, label),
                                      scale: abs(h.value), lowestWind: lowestWind)
            }
            if let h = SoundingWind.helicity(winds, motion: c, from: 0, to: 3000) {
                srh03 = context.value(h.value, .srh03, method: String(format: "SRH %.0f–3000 m AGL for %@", h.layer.bottom, label),
                                      scale: abs(h.value), lowestWind: lowestWind)
            }
        }

        // Lapse rates.
        if let bottom = column.first, let t3 = profile.temperature(atHeight: ground + 3000), ground + 3000 > bottom.height {
            let rate = (bottom.temperature - t3) / (ground + 3000 - bottom.height) * 1000
            lapseRate03 = context.value(rate, .lapseRate, method: String(format: "Lapse rate %.0f–3000 m AGL", bottom.height - ground))
        }
        if let a = profile.level(atPressure: 700), let b = profile.level(atPressure: 500), b.height > a.height {
            let rate = (a.temperature - b.temperature) / (b.height - a.height) * 1000
            lapseRate700500 = context.value(rate, .lapseRate, method: "Lapse rate 700–500 hPa")
        }
        notes += context.notes
        self.notes = notes
    }
}

/// The reliability table of `EnvironmentDiagnostics` applied to one profile.
struct ReliabilityContext {
    enum Quantity {
        case freezingLevel, isotherm10, isotherm20, wetBulbZero, meanWind, shear06, shear03, shear01, stormMotion,
             srh03, srh01, lapseRate, lcl, cape
    }

    enum SourceClass { case sounding, model, longForecast }

    let profile: AtmosphericProfile
    let options: EnvironmentDiagnostics.Options
    let sourceClass: SourceClass
    let coarse: Bool
    let leadTime: TimeInterval?
    var notes: [String] = []

    init(profile: AtmosphericProfile, options: EnvironmentDiagnostics.Options) {
        self.profile = profile
        self.options = options
        switch profile.kind {
        case .sounding: sourceClass = .sounding; leadTime = nil
        case .reanalysis, .analysis: sourceClass = .model; leadTime = nil
        case .forecast(let lead): sourceClass = lead > 12 * 3600 ? .longForecast : .model; leadTime = lead
        }
        let levels = profile.levels.count { ($0.pressure ?? 0) >= 300 }
        coarse = profile.levels.contains { $0.pressure != nil } && levels < 12
        if coarse {
            notes.append("Only \(levels) levels between the ground and 300 hPa: −20 °C, wet-bulb zero, LCL, CAPE and SRH lose a step")
        }
    }

    /// "27 pressure levels of ERA5 reanalysis, 2026-08-16 13Z" / "Jokioinen sounding 12Z (61 km, −1.0 h)".
    var sourceText: String {
        switch profile.kind {
        case .sounding:
            var text = "\(profile.model) sounding \(EnvironmentFormat.hour(profile.validTime))"
            if profile.distance > 0 || profile.timeOffset != 0 {
                text += " (\(EnvironmentFormat.distance(profile.distance)), \(EnvironmentFormat.offset(profile.timeOffset)))"
            }
            return text
        default:
            return "\(profile.levels.count) levels of \(profile.model) \(profile.kind) \(EnvironmentFormat.hour(profile.validTime))"
        }
    }

    func base(_ q: Quantity) -> (EnvironmentReliability, Double?, String) {
        switch (q, sourceClass) {
        case (.freezingLevel, .sounding), (.isotherm10, .sounding), (.isotherm20, .sounding):
            return (.higher, 100, "sounding")
        case (.freezingLevel, .model), (.isotherm10, .model):
            return (.higher, 150, "reanalysis H0 within 5–67 m of soundings in undisturbed air")
        case (.isotherm20, .model):
            return (.higher, 150, "reanalysis H−20 within 90 m of soundings")
        case (.freezingLevel, .longForecast), (.isotherm10, .longForecast), (.isotherm20, .longForecast):
            return (.moderate, 250, "forecast beyond 12 h")
        case (.wetBulbZero, .sounding):
            return (.moderate, 150, "sounding humidity; psychrometric approximation")
        case (.wetBulbZero, _):
            return (.low, 400, "models smooth dry layers aloft: 220–460 m errors against soundings")
        case (.meanWind, .sounding):
            return (.higher, 2, "sounding")
        case (.meanWind, .model):
            return (.higher, 2.5, "reanalysis winds within 2–3 m/s RMS of soundings")
        case (.meanWind, .longForecast):
            return (.moderate, 4, "forecast beyond 12 h")
        case (.shear06, .sounding), (.shear03, .sounding), (.shear01, .sounding):
            return (.higher, 2, "sounding")
        case (.shear06, .model), (.shear03, .model):
            return (.higher, 3, "reanalysis 0–6 km shear within 2–3 m/s of soundings")
        case (.shear01, .model):
            return (.moderate, 3, "boundary-layer winds are the least certain part of a model column")
        case (.shear06, .longForecast), (.shear03, .longForecast):
            return (.moderate, 5, "forecast beyond 12 h")
        case (.shear01, .longForecast):
            return (.low, 5, "forecast beyond 12 h")
        case (.stormMotion, .sounding):
            return (.moderate, 4, "Bunkers motion itself errs by ~4 m/s for observed supercells")
        case (.stormMotion, .model):
            return (.moderate, 4.5, "Bunkers method error ~4 m/s; ERA5 within 3°/1 m/s of the Norman sounding")
        case (.stormMotion, .longForecast):
            return (.low, 6, "forecast beyond 12 h")
        case (.srh03, .sounding), (.srh01, .sounding):
            return (.moderate, nil, "sounding; SRH is sensitive to the storm motion (±30 %)")
        case (.srh03, .model):
            return (.moderate, nil, "model SRH ±50 % (ERA5 171 vs sounding 168 m²/s² 0–3 km at Norman)")
        case (.srh01, .model):
            return (.low, nil, "model 0–1 km SRH ±50 % (ERA5 142, RAP 48 vs sounding 137 m²/s² at Norman)")
        case (.srh03, .longForecast), (.srh01, .longForecast):
            return (.low, nil, "forecast beyond 12 h")
        case (.lapseRate, .sounding):
            return (.higher, 0.3, "sounding")
        case (.lapseRate, .model):
            return (.higher, 0.5, "temperatures within ~1 K of soundings at 925–300 hPa")
        case (.lapseRate, .longForecast):
            return (.moderate, 0.8, "forecast beyond 12 h")
        case (.lcl, .sounding):
            return (.higher, 100, "sounding")
        case (.lcl, .model):
            return (.moderate, 250, "depends on the model's 2 m dew point")
        case (.lcl, .longForecast):
            return (.low, 400, "forecast beyond 12 h")
        case (.cape, .sounding):
            return (.moderate, nil, "sounding; parcel choice and surface moisture make CAPE uncertain (±25 %)")
        case (.cape, _):
            return (.low, nil, "model CAPE is fragile (±50 %): ERA5 2858 vs sounding 4830 J/kg at Norman 2013-05-20")
        }
    }

    /// Downgrades that apply to `q`, as reasons.
    func downgrades(_ q: Quantity, lowestWind: Double?) -> [String] {
        var reasons: [String] = []
        switch sourceClass {
        case .sounding:
            if abs(profile.timeOffset) > 3 * 3600 { reasons.append("sounding \(EnvironmentFormat.offset(profile.timeOffset)) from the requested time") }
            if profile.distance > 150_000 { reasons.append("sounding \(EnvironmentFormat.distance(profile.distance)) away") }
        case .model, .longForecast:
            if abs(profile.timeOffset) > 3600 { reasons.append("model time \(EnvironmentFormat.offset(profile.timeOffset)) from the requested time") }
            if profile.distance > 50_000 { reasons.append("model column \(EnvironmentFormat.distance(profile.distance)) away") }
        }
        if let leadTime, leadTime > 48 * 3600 { reasons.append(String(format: "forecast +%.0f h", leadTime / 3600)) }
        if options.nearConvection { reasons.append("near convection") }
        if coarse && [.isotherm20, .wetBulbZero, .lcl, .cape, .srh01, .srh03].contains(q) { reasons.append("coarse vertical resolution") }
        if let lowestWind, lowestWind > 500, [.shear01, .srh01, .srh03, .stormMotion].contains(q) {
            reasons.append(String(format: "lowest wind %.0f m above ground", lowestWind))
        }
        return reasons
    }

    /// The value with its reliability. `scale` turns a relative error into an absolute one (CAPE, SRH).
    func value<V>(_ v: V, _ q: Quantity, method: String, scale: Double? = nil, lowestWind: Double? = nil,
                  extraDowngrades: [String] = []) -> EnvironmentValue<V> {
        let (reliability, error, basis) = base(q)
        let reasons = downgrades(q, lowestWind: lowestWind) + extraDowngrades
        var typical = error
        if typical == nil, let scale {
            switch (q, sourceClass) {
            case (.cape, .sounding): typical = 0.25 * scale
            case (.srh01, .sounding), (.srh03, .sounding): typical = 0.3 * scale
            default: typical = 0.5 * scale
            }
        }
        var reason = method + "; " + basis
        if let typical, typical > 0 { reason += String(format: " (±%@)", Self.format(typical, q)) }
        if !reasons.isEmpty { reason += "; lower: " + reasons.joined(separator: ", ") }
        return EnvironmentValue(value: v, reliability: reliability.downgraded(reasons.count), typicalError: typical, reason: reason)
    }

    static func format(_ x: Double, _ q: Quantity) -> String {
        switch q {
        case .freezingLevel, .isotherm10, .isotherm20, .wetBulbZero, .lcl: String(format: "%.0f m", x)
        case .meanWind, .shear01, .shear03, .shear06, .stormMotion: String(format: "%.1f m/s", x)
        case .srh01, .srh03: String(format: "%.0f m²/s²", x)
        case .lapseRate: String(format: "%.1f K/km", x)
        case .cape: String(format: "%.0f J/kg", x)
        }
    }
}
