import Foundation

// Environmental model data (phase 1a): one atmospheric column (`AtmosphericProfile`) and a small lat/lon/level grid
// (`AtmosphericBox`) from a reanalysis, an analysis, a forecast or a radiosonde. Pure values: no I/O. Providers live
// in RadarData; the derived quantities in `EnvironmentDiagnostics`.
//
// Conventions:
//   - Heights are metres above mean sea level (geopotential height for model data, GPS/geopotential height for
//     soundings) unless a name says AGL. Pressures are hPa, temperatures °C, winds m/s earth-relative (u east,
//     v north), times UTC.
//   - Vertical interpolation is linear in ln p between two levels that both have a pressure, otherwise linear in
//     height. Inside one layer the two agree for anything asked *by height*, because the level heights are
//     themselves interpolated in ln p (z is then linear in ln p): only queries *by pressure* differ.
//   - Time interpolation is linear between two profiles of the same column (same pressure levels or the same model
//     levels); winds are interpolated as u and v, never as speed and direction.

/// One atmospheric column: model levels or radiosonde levels, bottom-up, with where and when it is valid and how it
/// was obtained.
public struct AtmosphericProfile: Sendable, Hashable, Codable {
    /// How the column was produced, which sets how far its derived values can be trusted.
    public enum Kind: Sendable, Hashable, Codable, CustomStringConvertible {
        /// A reanalysis (ERA5): assimilated observations, consistent over decades, coarse (31 km).
        case reanalysis
        /// An operational analysis or the first hours of a forecast run stitched into a series (Open-Meteo
        /// historical-forecast).
        case analysis
        /// A forecast valid `leadTime` seconds after its run started.
        case forecast(leadTime: TimeInterval)
        /// An observed radiosonde ascent.
        case sounding

        public var description: String {
            switch self {
            case .reanalysis: "reanalysis"
            case .analysis: "analysis"
            case .forecast(let lead): String(format: "forecast +%.0f h", lead / 3600)
            case .sounding: "sounding"
            }
        }

        public var isModel: Bool { self != .sounding }
    }

    /// One level of the column.
    public struct Level: Sendable, Hashable, Codable {
        /// hPa; nil for providers that give heights only.
        public var pressure: Double?
        /// m MSL (geopotential height for model data).
        public var height: Double
        /// °C.
        public var temperature: Double
        /// °C; nil when the provider gave no humidity here.
        public var dewPoint: Double?
        /// kg/kg, when the provider gave it (the dew point is derived from it at load).
        public var specificHumidity: Double?
        /// Earth-relative horizontal wind, m/s.
        public var wind: WindVector?
        /// Model level number for hybrid-level providers (time interpolation matches on it).
        public var modelLevel: Int?

        public init(pressure: Double?, height: Double, temperature: Double, dewPoint: Double? = nil,
                    specificHumidity: Double? = nil, wind: WindVector? = nil, modelLevel: Int? = nil) {
            self.pressure = pressure
            self.height = height
            self.temperature = temperature
            self.dewPoint = dewPoint
            self.specificHumidity = specificHumidity
            self.wind = wind
            self.modelLevel = modelLevel
        }

        var isUsable: Bool {
            height.isFinite && temperature.isFinite && (pressure.map { $0.isFinite && $0 > 0 } ?? true)
        }
    }

    /// Screen-level values at the ground (model 2 m temperature and dew point, 10 m wind; or a station's surface
    /// observation).
    public struct Surface: Sendable, Hashable, Codable {
        /// Ground height, m MSL (model orography or station height).
        public var elevation: Double
        /// hPa.
        public var pressure: Double?
        /// °C at `temperatureHeight` above ground.
        public var temperature: Double?
        public var dewPoint: Double?
        /// Wind at `windHeight` above ground.
        public var wind: WindVector?
        /// m AGL of the temperature and dew point (2 for models, 0 for a sounding's surface record).
        public var temperatureHeight: Double
        /// m AGL of the wind (10 for models).
        public var windHeight: Double

        public init(elevation: Double, pressure: Double? = nil, temperature: Double? = nil, dewPoint: Double? = nil,
                    wind: WindVector? = nil, temperatureHeight: Double = 2, windHeight: Double = 10) {
            self.elevation = elevation
            self.pressure = pressure
            self.temperature = temperature
            self.dewPoint = dewPoint
            self.wind = wind
            self.temperatureHeight = temperatureHeight
            self.windHeight = windHeight
        }
    }

    /// A radiosonde station.
    public struct Station: Sendable, Hashable, Codable {
        /// Provider id (FMI fmisid, IGRA id such as "FIM00002963").
        public var id: String
        public var name: String
        /// WMO index, when known ("02963").
        public var wmo: String?
        public var latitude: Double
        public var longitude: Double
        /// m MSL.
        public var elevation: Double?

        public init(id: String, name: String, wmo: String? = nil, latitude: Double, longitude: Double, elevation: Double? = nil) {
            self.id = id
            self.name = name
            self.wmo = wmo
            self.latitude = latitude
            self.longitude = longitude
            self.elevation = elevation
        }
    }

    /// The two analyses a time-interpolated profile was made from.
    public struct TimeInterpolation: Sendable, Hashable, Codable {
        public var earlier: Date
        public var later: Date
        /// 0 at `earlier`, 1 at `later`.
        public var weight: Double
    }

    /// Sorted by height, at or above the ground (model levels below the surface are not included).
    public private(set) var levels: [Level]
    public var surface: Surface?
    /// When the column is valid (UTC); a sounding's nominal time.
    public var validTime: Date
    /// Where the column is valid: the requested point for an interpolated model column, the station for a sounding.
    public var location: LatLon
    public var requestedLocation: LatLon?
    public var requestedTime: Date?
    /// Great-circle distance from the requested point, m (0 when the grid was interpolated to it).
    public var distance: Double
    /// `validTime − requestedTime`, s (0 when interpolated in time to it).
    public var timeOffset: TimeInterval
    /// Provider id ("era5-arco", "open-meteo", "fmi-meps", "fmi-sounding", "igra").
    public var sourceID: String
    /// Model or station, for display: "ERA5", "ECMWF IFS 0.25°", "MEPS 2.5 km", "Jokioinen 02963".
    public var model: String
    public var kind: Kind
    /// Grid spacing, m (nil for soundings).
    public var horizontalResolution: Double?
    /// Credit line to show with any value derived from the profile.
    public var attribution: String
    public var station: Station?
    /// Balloon release time, when known.
    public var launchTime: Date?
    public var timeInterpolation: TimeInterpolation?
    /// Data handling a user should know about (corrected heights, dropped levels, interpolation).
    public var notes: [String]
    /// Values the provider computed itself, kept for comparison: e.g. "deg0l_msl", "cape", "cin",
    /// "freezing_level_height" (m, J/kg). Never used in place of the diagnostics.
    public var providerDiagnostics: [String: Double]

    public init(levels: [Level], surface: Surface? = nil, validTime: Date, location: LatLon,
                requestedLocation: LatLon? = nil, requestedTime: Date? = nil, distance: Double = 0,
                timeOffset: TimeInterval = 0, sourceID: String, model: String, kind: Kind,
                horizontalResolution: Double? = nil, attribution: String, station: Station? = nil,
                launchTime: Date? = nil, notes: [String] = [], providerDiagnostics: [String: Double] = [:]) {
        self.levels = Self.normalised(levels, surface: surface)
        self.surface = surface
        self.validTime = validTime
        self.location = location
        self.requestedLocation = requestedLocation
        self.requestedTime = requestedTime
        self.distance = distance
        self.timeOffset = timeOffset
        self.sourceID = sourceID
        self.model = model
        self.kind = kind
        self.horizontalResolution = horizontalResolution
        self.attribution = attribution
        self.station = station
        self.launchTime = launchTime
        self.timeInterpolation = nil
        self.notes = notes
        self.providerDiagnostics = providerDiagnostics
    }

    /// Finite levels sorted by height; levels below the surface (by pressure, else by height) dropped; repeated
    /// heights keep the first.
    static func normalised(_ levels: [Level], surface: Surface?) -> [Level] {
        var kept = levels.filter(\.isUsable)
        if let surface {
            if let sp = surface.pressure, sp.isFinite {
                kept.removeAll { ($0.pressure.map { $0 >= sp } ?? false) || $0.height < surface.elevation - 1 }
            } else {
                kept.removeAll { $0.height < surface.elevation - 1 }
            }
        }
        kept.sort { $0.height < $1.height }
        var out: [Level] = []
        out.reserveCapacity(kept.count)
        for level in kept where out.last.map({ level.height > $0.height }) ?? true { out.append(level) }
        return out
    }

    /// Replaces the levels (re-sorted, below-ground levels dropped).
    public mutating func setLevels(_ newLevels: [Level]) {
        levels = Self.normalised(newLevels, surface: surface)
    }

    // MARK: Column views

    /// Ground height, m MSL: the surface elevation, else the lowest level.
    public var groundHeight: Double? { surface?.elevation ?? levels.first?.height }

    /// The thermodynamic column: the screen level (when the surface has a temperature) followed by the levels
    /// above it, bottom-up. Dew points missing on a level stay nil.
    public var thermodynamicColumn: [Level] {
        var column: [Level] = []
        if let s = surface, let t = s.temperature, t.isFinite {
            column.append(Level(pressure: s.pressure, height: s.elevation + s.temperatureHeight, temperature: t,
                                dewPoint: s.dewPoint.map { min($0, t) }, wind: s.wind))
        }
        let base = column.first?.height ?? -.infinity
        column += levels.filter { $0.height > base }
        if column.count > 1, column[0].pressure == nil, let p = pressure(atHeight: column[0].height, in: Array(column.dropFirst())) {
            column[0].pressure = p
        }
        return column
    }

    /// Winds against height above ground (m AGL), bottom-up: the surface wind at its measuring height, then every
    /// level with a wind above it.
    public var windColumn: [(heightAGL: Double, wind: WindVector)] {
        guard let ground = groundHeight else { return [] }
        var column: [(Double, WindVector)] = []
        if let s = surface, let w = s.wind, w.u.isFinite, w.v.isFinite { column.append((s.windHeight, w)) }
        let base = column.first?.0 ?? -.infinity
        for level in levels {
            guard let w = level.wind, w.u.isFinite, w.v.isFinite else { continue }
            let h = level.height - ground
            if h > base, h >= 0 { column.append((h, w)) }
        }
        return column
    }

    /// The winds as a `WindProfile` (heights MSL), e.g. the dealiaser's environmental reference.
    public var windProfile: WindProfile {
        let ground = groundHeight ?? 0
        return WindProfile(levels: windColumn.map { WindProfile.Level(height: ground + $0.heightAGL, wind: $0.wind) })
    }

    /// Number of levels between the ground and `pressure` hPa (vertical resolution where it matters).
    public func levelCount(downTo pressure: Double) -> Int {
        levels.count { ($0.pressure ?? 0) >= pressure || $0.pressure == nil }
    }

    // MARK: Vertical interpolation

    /// Temperature (°C) at a height (m MSL), or nil outside the column.
    public func temperature(atHeight z: Double) -> Double? {
        Self.interpolate(thermodynamicColumn, atHeight: z) { $0.temperature }
    }

    /// Dew point (°C) at a height, or nil.
    public func dewPoint(atHeight z: Double) -> Double? {
        Self.interpolate(thermodynamicColumn.filter { $0.dewPoint != nil }, atHeight: z) { $0.dewPoint ?? .nan }
    }

    /// Pressure (hPa) at a height (ln p linear in height between levels), or nil.
    public func pressure(atHeight z: Double) -> Double? {
        pressure(atHeight: z, in: thermodynamicColumn)
    }

    private func pressure(atHeight z: Double, in column: [Level]) -> Double? {
        let withP = column.filter { $0.pressure != nil }
        return Self.interpolate(withP, atHeight: z) { log($0.pressure ?? .nan) }.map { exp($0) }
    }

    /// Height (m MSL) of a pressure (hPa), linear in ln p, or nil outside the column.
    public func height(atPressure p: Double) -> Double? {
        level(atPressure: p)?.height
    }

    /// The column interpolated to a pressure (linear in ln p for every value; wind as u and v), or nil outside.
    public func level(atPressure p: Double) -> Level? {
        let column = thermodynamicColumn.filter { $0.pressure != nil }
        guard p > 0, column.count >= 2 else { return nil }
        let lp = log(p)
        for k in 0..<(column.count - 1) {
            let a = column[k], b = column[k + 1]
            guard let pa = a.pressure, let pb = b.pressure, pa != pb else { continue }
            let la = log(pa), lb = log(pb)
            guard (lp - la) * (lp - lb) <= 0 else { continue }
            let f = (lp - la) / (lb - la)
            return Self.mix(a, b, f, pressure: p)
        }
        return nil
    }

    /// Linear interpolation of `value` in height over `column` (sorted by height); nil outside or for NaN.
    static func interpolate(_ column: [Level], atHeight z: Double, _ value: (Level) -> Double) -> Double? {
        guard let first = column.first, let last = column.last, z >= first.height, z <= last.height else { return nil }
        if column.count == 1 { return value(first) }
        var lo = 0, hi = column.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if column[mid].height <= z { lo = mid } else { hi = mid }
        }
        let a = column[lo], b = column[hi]
        let f = b.height > a.height ? (z - a.height) / (b.height - a.height) : 0
        let v = value(a) + f * (value(b) - value(a))
        return v.isFinite ? v : nil
    }

    /// Blend of two levels at fraction `f` from `a` (heights, temperatures, humidity, wind as u/v).
    static func mix(_ a: Level, _ b: Level, _ f: Double, pressure: Double?) -> Level {
        func lerp(_ x: Double, _ y: Double) -> Double { x + f * (y - x) }
        func opt(_ x: Double?, _ y: Double?) -> Double? {
            guard let x, let y else { return nil }
            return lerp(x, y)
        }
        var wind: WindVector?
        if let wa = a.wind, let wb = b.wind { wind = WindVector(u: lerp(wa.u, wb.u), v: lerp(wa.v, wb.v)) }
        return Level(pressure: pressure, height: lerp(a.height, b.height), temperature: lerp(a.temperature, b.temperature),
                     dewPoint: opt(a.dewPoint, b.dewPoint), specificHumidity: opt(a.specificHumidity, b.specificHumidity),
                     wind: wind, modelLevel: f < 0.5 ? a.modelLevel : b.modelLevel)
    }

    // MARK: Time interpolation

    /// The column at `time` between two profiles of the same column (`a` before `b`), linear in time for every
    /// value, wind as u and v. Levels are matched by pressure (isobaric data) or by model level number; levels
    /// present in only one profile are dropped. Nil when the two cannot be matched or `time` is outside them.
    public static func interpolate(_ a: AtmosphericProfile, _ b: AtmosphericProfile, at time: Date) -> AtmosphericProfile? {
        let (early, late) = a.validTime <= b.validTime ? (a, b) : (b, a)
        let span = late.validTime.timeIntervalSince(early.validTime)
        guard time >= early.validTime, time <= late.validTime else { return nil }
        if span <= 0 { return early }
        let f = time.timeIntervalSince(early.validTime) / span
        func key(_ level: Level) -> String? {
            if let m = level.modelLevel { return "m\(m)" }
            if let p = level.pressure { return String(format: "p%.2f", p) }
            return nil
        }
        var lateByKey: [String: Level] = [:]
        for level in late.levels { if let k = key(level) { lateByKey[k] = level } }
        var mixed: [Level] = []
        for level in early.levels {
            guard let k = key(level), let other = lateByKey[k] else { continue }
            let p: Double? = {
                guard let pa = level.pressure, let pb = other.pressure else { return nil }
                return pa == pb ? pa : exp(log(pa) + f * (log(pb) - log(pa)))
            }()
            mixed.append(mix(level, other, f, pressure: p))
        }
        guard mixed.count >= 2, mixed.count * 2 >= max(early.levels.count, late.levels.count) else { return nil }
        var surface: Surface?
        if let sa = early.surface, let sb = late.surface {
            func lerp(_ x: Double?, _ y: Double?) -> Double? {
                guard let x, let y else { return nil }
                return x + f * (y - x)
            }
            var wind: WindVector?
            if let wa = sa.wind, let wb = sb.wind { wind = WindVector(u: wa.u + f * (wb.u - wa.u), v: wa.v + f * (wb.v - wa.v)) }
            surface = Surface(elevation: sa.elevation + f * (sb.elevation - sa.elevation), pressure: lerp(sa.pressure, sb.pressure),
                              temperature: lerp(sa.temperature, sb.temperature), dewPoint: lerp(sa.dewPoint, sb.dewPoint),
                              wind: wind, temperatureHeight: sa.temperatureHeight, windHeight: sa.windHeight)
        }
        var out = early
        out.surface = surface
        out.levels = normalised(mixed, surface: surface)
        out.validTime = time
        out.timeOffset = out.requestedTime.map { time.timeIntervalSince($0) } ?? 0
        out.timeInterpolation = TimeInterpolation(earlier: early.validTime, later: late.validTime, weight: f)
        var diagnostics: [String: Double] = [:]
        for (name, x) in early.providerDiagnostics {
            if let y = late.providerDiagnostics[name] { diagnostics[name] = x + f * (y - x) }
        }
        out.providerDiagnostics = diagnostics
        var notes = early.notes
        for note in late.notes where !notes.contains(note) { notes.append(note) }
        notes.append(String(format: "Interpolated linearly in time between %@ and %@ (weight %.2f)",
                            EnvironmentFormat.hour(early.validTime), EnvironmentFormat.hour(late.validTime), f))
        out.notes = notes
        return out
    }

    // MARK: Hydrostatic consistency

    /// One level whose height disagreed with the hypsometric equation.
    public struct HeightIssue: Sendable, Hashable, Codable {
        public var pressure: Double
        public var reported: Double
        /// The height used instead (nil: the level was dropped).
        public var replacement: Double?
        public var note: String
    }

    /// Checks every level's height against the hypsometric thickness from its neighbours, z₂ − z₁ =
    /// (R_d/g)·T̄_v·ln(p₁/p₂), and repairs the ones that disagree by more than max(`tolerance` m, 3 % of the layer).
    /// A height ten times (or a tenth of) the hydrostatic value is read as a decimal-point error and divided (or
    /// multiplied) by ten; any other bad height is replaced by the hypsometric height from the level below. Each
    /// repair adds a note. More than a third of the levels bad: the profile is returned unchanged with
    /// `rejected == true`. Levels without pressure are not checked.
    ///
    /// FMI's EDR MEPS pressure collection returned 39 167 m for 600 hPa (hydrostatic ≈ 3 917 m) on 2026-12-09:
    /// this check catches that.
    public func checkingHydrostaticConsistency(tolerance: Double = 30) -> (profile: AtmosphericProfile, issues: [HeightIssue], rejected: Bool) {
        Self.checkHydrostatic(levels, tolerance: tolerance, apply: self)
    }

    /// The same check on raw levels (in any order) before they are sorted by height: a level with a wildly wrong
    /// height would otherwise be sorted out of its pressure order. Providers call this on what they parsed.
    public static func checkHydrostatic(_ raw: [Level], tolerance: Double = 30, apply profile: AtmosphericProfile)
        -> (profile: AtmosphericProfile, issues: [HeightIssue], rejected: Bool) {
        var column = raw.filter { $0.isUsable && $0.pressure != nil }.sorted { ($0.pressure ?? 0) > ($1.pressure ?? 0) }
        let others = raw.filter { $0.isUsable && $0.pressure == nil }
        let n = column.count
        guard n >= 3 else { return (profile, [], false) }
        func thickness(_ a: Level, _ b: Level) -> Double? {
            guard let pa = a.pressure, let pb = b.pressure, pa > 0, pb > 0 else { return nil }
            let tv = (Thermo.virtualTemperature(a) + Thermo.virtualTemperature(b)) / 2
            return Thermo.rd / Thermo.g * tv * log(pa / pb)
        }
        func agrees(_ a: Level, _ b: Level) -> Bool {
            guard let dz = thickness(a, b) else { return true }
            return abs((b.height - a.height) - dz) <= max(tolerance, 0.03 * abs(dz))
        }
        var issues: [HeightIssue] = []
        // Lowest level: repaired when it disagrees with the next level while the next two agree.
        if !agrees(column[0], column[1]) && agrees(column[1], column[2]), let dz = thickness(column[0], column[1]) {
            issues.append(repair(&column[0], hydrostatic: column[1].height - dz, layer: dz))
        }
        for i in 1..<n {
            let a = column[i - 1]
            guard !agrees(a, column[i]), let dz = thickness(a, column[i]) else { continue }
            if i + 1 < n, agrees(column[i], column[i + 1]), !agrees(a, column[i + 1]) {
                // Everything above agrees with itself but not with what is below: an offset between two parts of
                // the column that this check cannot attribute. Reported, not repaired.
                issues.append(HeightIssue(pressure: column[i].pressure ?? 0, reported: column[i].height, replacement: column[i].height,
                                          note: String(format: "Thickness %.0f–%.0f hPa is %.0f m against %.0f m hydrostatic (not repaired)",
                                                       a.pressure ?? 0, column[i].pressure ?? 0, column[i].height - a.height, dz)))
                continue
            }
            issues.append(repair(&column[i], hydrostatic: a.height + dz, layer: dz))
        }
        guard !issues.isEmpty else { return (profile, [], false) }
        var out = profile
        if issues.count * 3 > n {
            out.notes.append("Heights fail the hypsometric check on \(issues.count) of \(n) levels: profile rejected")
            return (out, issues, true)
        }
        out.levels = normalised(column + others, surface: profile.surface)
        out.notes += issues.map(\.note)
        return (out, issues, false)
    }

    private static func repair(_ level: inout Level, hydrostatic z: Double, layer: Double) -> HeightIssue {
        let reported = level.height
        let p = level.pressure ?? 0
        // Geopotential (m²/s²) served as height first: it is g ≈ 9.8 times the height, which reads as "about ten
        // times". Then plain decimal-point errors.
        let candidates: [(Double, String)] = [(1 / Thermo.g, "geopotential (m²/s²), not height: divided by g"),
                                              (0.1, "ten times the hydrostatic height: divided by 10"),
                                              (10, "a tenth of the hydrostatic height: multiplied by 10")]
        for (factor, text) in candidates {
            let candidate = reported * factor
            if abs(candidate - z) <= max(30, 0.02 * abs(layer)) {
                level.height = candidate
                return HeightIssue(pressure: p, reported: reported, replacement: candidate,
                                   note: String(format: "%.0f hPa height %.0f m is %@ → %.0f m (hydrostatic %.0f m)",
                                                p, reported, text, candidate, z))
            }
        }
        level.height = z
        return HeightIssue(pressure: p, reported: reported, replacement: z,
                           note: String(format: "%.0f hPa height %.0f m disagrees with the hypsometric thickness (expected %.0f m): replaced",
                                        p, reported, z))
    }
}

// MARK: - Grid box

/// A small latitude/longitude/pressure-level grid of temperature, height and wind (plus screen-level fields), for
/// vertical sections and 3-D isotherm surfaces, and the store the point profiles are interpolated from.
///
/// Three-dimensional arrays are `[level][latitude][longitude]` flattened (`index(level:row:column:)`), two-dimensional
/// ones `[latitude][longitude]`. NaN marks a missing value. Pressure-level values below the model ground are kept as
/// the provider gave them (ERA5 extrapolates them); `profile(at:)` drops the levels below the interpolated surface
/// pressure.
public struct AtmosphericBox: Sendable, Hashable, Codable {
    /// Ascending, degrees.
    public var latitudes: [Double]
    /// Ascending, degrees in −180…180.
    public var longitudes: [Double]
    /// hPa, bottom-up (descending).
    public var pressures: [Double]
    /// °C.
    public var temperature: [Float]
    /// m MSL (geopotential height).
    public var height: [Float]
    /// °C; nil when the provider has no humidity.
    public var dewPoint: [Float]?
    /// kg/kg, when the provider gave it.
    public var specificHumidity: [Float]?
    public var u: [Float]
    public var v: [Float]
    /// Ground height, m MSL.
    public var surfaceElevation: [Float]?
    /// hPa.
    public var surfacePressure: [Float]?
    /// 2 m temperature and dew point, °C.
    public var surfaceTemperature: [Float]?
    public var surfaceDewPoint: [Float]?
    /// 10 m wind.
    public var surfaceU: [Float]?
    public var surfaceV: [Float]?
    /// Provider-computed 2-D fields (e.g. "deg0l_msl", "cape", "cin"), `[latitude][longitude]`.
    public var extras: [String: [Float]]

    public var validTime: Date
    public var sourceID: String
    public var model: String
    public var kind: AtmosphericProfile.Kind
    /// Grid spacing, m.
    public var horizontalResolution: Double?
    public var attribution: String
    public var notes: [String]

    public init(latitudes: [Double], longitudes: [Double], pressures: [Double], temperature: [Float], height: [Float],
                dewPoint: [Float]? = nil, specificHumidity: [Float]? = nil, u: [Float], v: [Float],
                surfaceElevation: [Float]? = nil, surfacePressure: [Float]? = nil, surfaceTemperature: [Float]? = nil,
                surfaceDewPoint: [Float]? = nil, surfaceU: [Float]? = nil, surfaceV: [Float]? = nil,
                extras: [String: [Float]] = [:], validTime: Date, sourceID: String, model: String,
                kind: AtmosphericProfile.Kind, horizontalResolution: Double?, attribution: String, notes: [String] = []) {
        self.latitudes = latitudes
        self.longitudes = longitudes
        self.pressures = pressures
        self.temperature = temperature
        self.height = height
        self.dewPoint = dewPoint
        self.specificHumidity = specificHumidity
        self.u = u
        self.v = v
        self.surfaceElevation = surfaceElevation
        self.surfacePressure = surfacePressure
        self.surfaceTemperature = surfaceTemperature
        self.surfaceDewPoint = surfaceDewPoint
        self.surfaceU = surfaceU
        self.surfaceV = surfaceV
        self.extras = extras
        self.validTime = validTime
        self.sourceID = sourceID
        self.model = model
        self.kind = kind
        self.horizontalResolution = horizontalResolution
        self.attribution = attribution
        self.notes = notes
    }

    public var rows: Int { latitudes.count }
    public var columns: Int { longitudes.count }
    public var levelCount: Int { pressures.count }

    /// True when every array has the size its axes imply.
    public var isConsistent: Bool {
        let n3 = rows * columns * levelCount, n2 = rows * columns
        let threeD = [temperature, height, u, v] + [dewPoint, specificHumidity].compactMap { $0 }
        let twoD = [surfaceElevation, surfacePressure, surfaceTemperature, surfaceDewPoint, surfaceU, surfaceV].compactMap { $0 }
            + Array(extras.values)
        return rows > 0 && columns > 0 && levelCount > 0 && threeD.allSatisfy { $0.count == n3 } && twoD.allSatisfy { $0.count == n2 }
    }

    @inlinable public func index(level: Int, row: Int, column: Int) -> Int { (level * rows + row) * columns + column }

    /// The grid box around a point: rows/columns and bilinear weights, or nil outside the grid.
    public func cell(containing point: LatLon) -> (row: Int, column: Int, fy: Double, fx: Double)? {
        guard rows >= 1, columns >= 1, let lat0 = latitudes.first, let lat1 = latitudes.last,
              let lon0 = longitudes.first, let lon1 = longitudes.last else { return nil }
        var lon = point.longitude
        if lon < lon0 - 1e-9 { lon += 360 }
        if lon > lon1 + 1e-9 { lon -= 360 }
        let lat = point.latitude
        guard lat >= lat0 - 1e-9, lat <= lat1 + 1e-9, lon >= lon0 - 1e-9, lon <= lon1 + 1e-9 else { return nil }
        func locate(_ axis: [Double], _ x: Double) -> (Int, Double) {
            guard axis.count > 1 else { return (0, 0) }
            var i = 0
            while i < axis.count - 2 && axis[i + 1] <= x { i += 1 }
            let span = axis[i + 1] - axis[i]
            let f = span > 0 ? min(1, max(0, (x - axis[i]) / span)) : 0
            return (i, f)
        }
        let (r, fy) = locate(latitudes, lat)
        let (c, fx) = locate(longitudes, lon)
        return (r, c, fy, fx)
    }

    /// Bilinear weights of the four corners (row offset, column offset, weight); corners beyond a single-row or
    /// single-column grid collapse onto it.
    private func corners(_ cell: (row: Int, column: Int, fy: Double, fx: Double)) -> [(Int, Int, Double)] {
        let r1 = min(cell.row + 1, rows - 1), c1 = min(cell.column + 1, columns - 1)
        return [(cell.row, cell.column, (1 - cell.fy) * (1 - cell.fx)), (cell.row, c1, (1 - cell.fy) * cell.fx),
                (r1, cell.column, cell.fy * (1 - cell.fx)), (r1, c1, cell.fy * cell.fx)]
    }

    private func bilinear(_ values: [Float], level: Int?, _ weights: [(Int, Int, Double)]) -> Double? {
        var sum = 0.0, wsum = 0.0
        for (r, c, w) in weights where w > 0 {
            let i = level.map { index(level: $0, row: r, column: c) } ?? (r * columns + c)
            guard i < values.count else { return nil }
            let x = Double(values[i])
            guard x.isFinite else { return nil }
            sum += w * x
            wsum += w
        }
        return wsum > 0 ? sum / wsum : nil
    }

    /// The column at `point`, bilinear in latitude/longitude per level (wind as u and v), levels at or below the
    /// interpolated surface pressure dropped. Nil outside the grid.
    public func profile(at point: LatLon, requestedTime: Date? = nil) -> AtmosphericProfile? {
        guard isConsistent, let cell = cell(containing: point) else { return nil }
        let w = corners(cell)
        var surface: AtmosphericProfile.Surface?
        if let elevation = surfaceElevation.flatMap({ bilinear($0, level: nil, w) }) {
            var wind: WindVector?
            if let su = surfaceU.flatMap({ bilinear($0, level: nil, w) }), let sv = surfaceV.flatMap({ bilinear($0, level: nil, w) }) {
                wind = WindVector(u: su, v: sv)
            }
            let t2 = surfaceTemperature.flatMap { bilinear($0, level: nil, w) }
            surface = .init(elevation: elevation, pressure: surfacePressure.flatMap { bilinear($0, level: nil, w) },
                            temperature: t2, dewPoint: surfaceDewPoint.flatMap { bilinear($0, level: nil, w) }.map { min($0, t2 ?? $0) },
                            wind: wind)
        }
        var levels: [AtmosphericProfile.Level] = []
        for k in 0..<levelCount {
            guard let t = bilinear(temperature, level: k, w), let z = bilinear(height, level: k, w) else { continue }
            var wind: WindVector?
            if let uu = bilinear(u, level: k, w), let vv = bilinear(v, level: k, w) { wind = WindVector(u: uu, v: vv) }
            let q = specificHumidity.flatMap { bilinear($0, level: k, w) }
            var td = dewPoint.flatMap { bilinear($0, level: k, w) }
            if td == nil, let q { td = Thermo.dewPoint(specificHumidity: q, pressure: pressures[k]) }
            levels.append(.init(pressure: pressures[k], height: z, temperature: t, dewPoint: td.map { min($0, t) },
                                specificHumidity: q, wind: wind))
        }
        var diagnostics: [String: Double] = [:]
        for (name, field) in extras { if let x = bilinear(field, level: nil, w) { diagnostics[name] = x } }
        return AtmosphericProfile(levels: levels, surface: surface, validTime: validTime, location: point,
                                  requestedLocation: point, requestedTime: requestedTime, distance: 0,
                                  timeOffset: requestedTime.map { validTime.timeIntervalSince($0) } ?? 0,
                                  sourceID: sourceID, model: model, kind: kind, horizontalResolution: horizontalResolution,
                                  attribution: attribution,
                                  notes: notes + [String(format: "Bilinear between the 4 grid points around %.3f°N %.3f°E", point.latitude, point.longitude)],
                                  providerDiagnostics: diagnostics)
    }

    /// Height (m MSL) of the lowest crossing from above to below `temperature` (°C) going up, per column
    /// (`[latitude][longitude]`), linear in ln p between levels; NaN where the column is colder at the ground or
    /// never that cold. Levels below the ground are skipped when the surface pressure is known.
    public func isothermHeights(_ temperature: Double) -> [Float] {
        var out = [Float](repeating: .nan, count: rows * columns)
        for r in 0..<rows {
            for c in 0..<columns {
                let sp = surfacePressure.map { Double($0[r * columns + c]) }
                var previous: (z: Double, t: Double)?
                if let st = surfaceTemperature.map({ Double($0[r * columns + c]) }), st.isFinite,
                   let ze = surfaceElevation.map({ Double($0[r * columns + c]) }), ze.isFinite {
                    previous = (ze + 2, st)
                }
                for k in 0..<levelCount {
                    if let sp, sp.isFinite, pressures[k] >= sp { continue }
                    let i = index(level: k, row: r, column: c)
                    let t = Double(self.temperature[i]), z = Double(height[i])
                    guard t.isFinite, z.isFinite else { continue }
                    if let p = previous {
                        if p.t <= temperature { break }   // colder at the bottom: no warm-to-cold crossing from below
                        if t <= temperature {
                            let f = (p.t - temperature) / (p.t - t)
                            out[r * columns + c] = Float(p.z + f * (z - p.z))
                            break
                        }
                    }
                    previous = (z, t)
                }
            }
        }
        return out
    }
}

/// Text helpers shared by the environment code.
public enum EnvironmentFormat {
    /// "2026-08-16 13Z" (or "13:20Z" when not on the hour).
    public static func hour(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let base = String(format: "%04d-%02d-%02d %02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0)
        return (c.minute ?? 0) == 0 ? base + "Z" : base + String(format: ":%02dZ", c.minute ?? 0)
    }

    /// "1.2 km" / "350 m".
    public static func distance(_ metres: Double) -> String {
        metres >= 1000 ? String(format: "%.0f km", metres / 1000) : String(format: "%.0f m", metres)
    }

    /// "+1.5 h" / "−20 min".
    public static func offset(_ seconds: TimeInterval) -> String {
        abs(seconds) >= 3600 ? String(format: "%+.1f h", seconds / 3600) : String(format: "%+.0f min", seconds / 60)
    }
}
