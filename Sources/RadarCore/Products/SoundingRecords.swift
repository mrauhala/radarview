import Foundation

/// One raw radiosonde record as a provider reports it: any of pressure, height, temperature, humidity and wind may
/// be missing (IGRA significant levels have no height; wind-only levels have no pressure or temperature).
public struct SoundingRecord: Sendable, Hashable, Codable {
    /// hPa.
    public var pressure: Double?
    /// m MSL (geopotential height).
    public var height: Double?
    /// °C.
    public var temperature: Double?
    public var dewPoint: Double?
    /// %, over water; used when `dewPoint` is missing.
    public var relativeHumidity: Double?
    /// Degrees the wind blows from.
    public var windDirection: Double?
    /// m/s.
    public var windSpeed: Double?

    public init(pressure: Double? = nil, height: Double? = nil, temperature: Double? = nil, dewPoint: Double? = nil,
                relativeHumidity: Double? = nil, windDirection: Double? = nil, windSpeed: Double? = nil) {
        self.pressure = pressure
        self.height = height
        self.temperature = temperature
        self.dewPoint = dewPoint
        self.relativeHumidity = relativeHumidity
        self.windDirection = windDirection
        self.windSpeed = windSpeed
    }

    var wind: WindVector? {
        guard let d = windDirection, let s = windSpeed, d.isFinite, s.isFinite, s >= 0, (0...360).contains(d) else { return nil }
        return WindVector(speed: s, directionFrom: d)
    }
}

/// Turns raw radiosonde records into profile levels.
public enum SoundingAssembly {
    /// Profile levels from `records` (any order):
    ///
    /// 1. Thermodynamic levels are the records with pressure and temperature, sorted by pressure. The dew point
    ///    comes from the record or from its relative humidity (Bolton).
    /// 2. Missing heights are integrated hypsometrically (virtual temperature, layer mean) between the nearest
    ///    levels with a reported height; inside a gap the closure error against the next reported height is spread
    ///    linearly, so reported heights are kept exactly. Above the last or below the first reported height the
    ///    integration runs open-ended.
    /// 3. Winds from every record with a wind and a height (including wind-only levels) are interpolated in height,
    ///    as u and v, onto the thermodynamic levels.
    /// 4. When `minimumSpacing` > 0, levels closer than that (m) to the previous kept level are dropped (2-second
    ///    FMI data has ~10 m steps), except the first and the last; temperature extremes (inversions) are kept.
    public static func levels(_ records: [SoundingRecord], minimumSpacing: Double = 0) -> (levels: [AtmosphericProfile.Level], notes: [String]) {
        var notes: [String] = []
        var thermo = records.filter {
            ($0.pressure.map { $0.isFinite && $0 > 0 } ?? false) && ($0.temperature.map(\.isFinite) ?? false)
        }.sorted { ($0.pressure ?? 0) > ($1.pressure ?? 0) }
        // Drop repeated pressures (keep the first).
        var seen = Set<Double>()
        thermo = thermo.filter { seen.insert($0.pressure ?? 0).inserted }
        guard thermo.count >= 2 else { return ([], ["Fewer than two levels with pressure and temperature"]) }

        let tv: [Double] = thermo.map { r in
            let t = r.temperature ?? 0, p = r.pressure ?? 1000
            let td = r.dewPoint ?? r.relativeHumidity.flatMap { Thermo.dewPoint(relativeHumidity: $0, temperature: t) }
            let mix = td.map { Thermo.mixingRatio(dewPoint: min($0, t), pressure: p) } ?? 0
            return Thermo.virtualTemperature(kelvin: t + Thermo.zeroCelsius, mixingRatio: mix)
        }
        func dz(_ i: Int, _ j: Int) -> Double {
            Thermo.rd / Thermo.g * (tv[i] + tv[j]) / 2 * log((thermo[i].pressure ?? 1) / (thermo[j].pressure ?? 1))
        }
        var heights: [Double?] = thermo.map { $0.height.flatMap { $0.isFinite ? $0 : nil } }
        let known = heights.indices.filter { heights[$0] != nil }
        guard let firstKnown = known.first, let lastKnown = known.last else {
            return ([], ["No level reports a height: the column cannot be placed"])
        }
        var filled = 0
        // Gaps between reported heights: integrate, then spread the closure error.
        for (a, b) in zip(known, known.dropFirst()) where b - a > 1 {
            var z = [Double](repeating: 0, count: b - a + 1)
            z[0] = heights[a] ?? 0
            for k in 1...(b - a) { z[k] = z[k - 1] + dz(a + k - 1, a + k) }
            let closure = (heights[b] ?? z[b - a]) - z[b - a]
            for k in 1..<(b - a) {
                heights[a + k] = z[k] + closure * Double(k) / Double(b - a)
                filled += 1
            }
        }
        if lastKnown < thermo.count - 1 {
            for i in (lastKnown + 1)..<thermo.count { heights[i] = (heights[i - 1] ?? 0) + dz(i - 1, i); filled += 1 }
        }
        if firstKnown > 0 {
            for i in stride(from: firstKnown - 1, through: 0, by: -1) { heights[i] = (heights[i + 1] ?? 0) - dz(i, i + 1); filled += 1 }
        }
        if filled > 0 { notes.append("\(filled) level heights integrated hypsometrically between reported heights") }

        // Winds by height.
        var windPoints: [(z: Double, w: WindVector)] = []
        for (i, r) in thermo.enumerated() { if let w = r.wind, let z = heights[i] { windPoints.append((z, w)) } }
        for r in records where r.temperature == nil || r.pressure == nil {
            if let w = r.wind, let z = r.height, z.isFinite { windPoints.append((z, w)) }
        }
        windPoints.sort { $0.z < $1.z }
        func windAt(_ z: Double) -> WindVector? {
            guard let first = windPoints.first, let last = windPoints.last, z >= first.z - 1e-6, z <= last.z + 1e-6 else { return nil }
            var lo = 0, hi = windPoints.count - 1
            if hi == 0 { return first.w }
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if windPoints[mid].z <= z { lo = mid } else { hi = mid }
            }
            let a = windPoints[lo], b = windPoints[hi]
            let f = b.z > a.z ? min(1, max(0, (z - a.z) / (b.z - a.z))) : 0
            return WindVector(u: a.w.u + f * (b.w.u - a.w.u), v: a.w.v + f * (b.w.v - a.w.v))
        }

        var levels: [AtmosphericProfile.Level] = []
        for (i, r) in thermo.enumerated() {
            guard let z = heights[i], let p = r.pressure, let t = r.temperature else { continue }
            let td = r.dewPoint ?? r.relativeHumidity.flatMap { Thermo.dewPoint(relativeHumidity: $0, temperature: t) }
            levels.append(.init(pressure: p, height: z, temperature: t, dewPoint: td.map { min($0, t) }, wind: windAt(z)))
        }
        if minimumSpacing > 0, levels.count > 2 {
            let before = levels.count
            var kept: [AtmosphericProfile.Level] = [levels[0]]
            for k in 1..<(levels.count - 1) {
                let previous = levels[k - 1].temperature, next = levels[k + 1].temperature, t = levels[k].temperature
                let extreme = (t > previous && t > next) || (t < previous && t < next)
                if levels[k].height - (kept.last?.height ?? -.infinity) >= minimumSpacing || (extreme && abs(t - previous) > 0.3) {
                    kept.append(levels[k])
                }
            }
            kept.append(levels[levels.count - 1])
            levels = kept
            if levels.count < before { notes.append("Thinned from \(before) to \(levels.count) levels (≥ \(Int(minimumSpacing)) m apart, extremes kept)") }
        }
        return (levels, notes)
    }
}
