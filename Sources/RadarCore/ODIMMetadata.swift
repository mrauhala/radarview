import Foundation

/// Parsing of ODIM metadata values, including the provider quirks seen in the fixtures.
enum ODIMMetadata {

    // MARK: what/source

    /// Splits an ODIM `what/source` string ("WIGOS:0-21010-0-814,RAD:FI53,PLC:Vihti,NOD:fivih") into
    /// key/value pairs. Keys are upper-cased; the first occurrence of a key wins.
    static func sourceFields(_ source: String) -> [String: String] {
        var fields: [String: String] = [:]
        for part in source.split(separator: ",") {
            guard let colon = part.firstIndex(of: ":") else { continue }
            let key = part[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
            let value = part[part.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty, fields[key] == nil else { continue }
            fields[key] = value
        }
        return fields
    }

    /// Site id: NOD lower-cased; else RAD, WMO or WIGOS based ids; else empty. Never derived from the file name.
    static func siteID(_ fields: [String: String]) -> String {
        if let nod = fields["NOD"] { return nod.lowercased() }
        if let rad = fields["RAD"] { return rad.lowercased() }
        if let wmo = fields["WMO"], wmo != "0", wmo != "00000" { return "wmo" + wmo }
        if let wigos = fields["WIGOS"] { return "wigos-" + wigos }
        return ""
    }

    // MARK: Times

    /// ODIM `YYYYMMDD` + `HHMMSS[.fff]`, UTC.
    static func date(_ date: String?, _ time: String?) -> Date? {
        guard let date = date?.trimmingCharacters(in: .whitespaces),
              let time = time?.trimmingCharacters(in: .whitespaces) else { return nil }
        let d = Array(date.utf8), t = Array(time.utf8)
        guard d.count >= 8, t.count >= 6,
              let year = digits(d, 0, 4), let month = digits(d, 4, 2), let day = digits(d, 6, 2),
              let hour = digits(t, 0, 2), let minute = digits(t, 2, 2), let second = digits(t, 4, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second <= 60 else { return nil }
        var fraction = 0.0
        if t.count > 7, t[6] == UInt8(ascii: "."), let value = Double(String(decoding: t[6...], as: UTF8.self)) {
            fraction = value
        }
        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = Double(days * 86_400 + hour * 3_600 + minute * 60 + second) + fraction
        return Date(timeIntervalSince1970: seconds)
    }

    private static func digits(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
        var value = 0
        for byte in bytes[start..<(start + count)] {
            guard byte >= 48, byte <= 57 else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's algorithm).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    // MARK: Range and pulse

    /// ODIM `where/rstart` is in kilometres. Some providers (AEMET, `esahr`: rstart = 200 with rscale = 1000)
    /// write metres. No operational radar starts its first gate beyond 20 km, so values above 20 are taken
    /// as metres; anything else is kilometres. Returns metres; negative or non-finite values give 0.
    static func rangeStartMetres(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw > 0 else { return 0 }
        return raw > 20 ? raw : raw * 1000
    }

    /// ODIM `how/pulsewidth` is in microseconds. AEMET and SMHI write seconds (2e-06, 5e-07);
    /// no radar pulse is shorter than 10 ns, so values below 0.01 are taken as seconds.
    static func pulseWidthMicroseconds(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        return raw < 0.01 ? raw * 1e6 : raw
    }

    // MARK: Azimuths

    /// Normalises an angle to [0, 360).
    @inline(__always)
    static func normalisedAzimuth(_ degrees: Double) -> Float {
        var a = degrees.truncatingRemainder(dividingBy: 360)
        if a < 0 { a += 360 }
        let f = Float(a)
        return f >= 360 ? 0 : f
    }

    /// Per-ray azimuth limits, normalised to [0, 360). A ray whose stop is smaller than its start wraps
    /// through north (e.g. FMI ray 0: 359.51 → 0.52).
    ///
    /// Sources in order: `how/startazA` + `how/stopazA` (sweep, then root); DMI's non-standard
    /// `how/azangels` string "start:stop,start:stop,..." (sweep, then root); `startazA` alone (stop =
    /// start + 360/nrays); otherwise synthesised uniform rays, ray i spanning
    /// [astart + i·360/nrays, astart + (i+1)·360/nrays) with `how/astart` defaulting to 0.
    static func azimuths(rays: Int, how: [AttributeSet]) -> (start: [Float], stop: [Float], measured: Bool) {
        func valid(_ values: [Double]?) -> [Double]? {
            guard let values, values.count == rays, values.allSatisfy(\.isFinite) else { return nil }
            return values
        }
        for set in how {
            if let start = valid(set.numbers("startazA")), let stop = valid(set.numbers("stopazA")) {
                return (start.map(normalisedAzimuth), stop.map(normalisedAzimuth), true)
            }
        }
        for set in how {
            if let text = set.string("azangels"), let pairs = parseAngleSpans(text, count: rays) {
                return (pairs.map { normalisedAzimuth($0.0) }, pairs.map { normalisedAzimuth($0.1) }, true)
            }
        }
        let width = 360 / Double(rays)
        for set in how {
            if let start = valid(set.numbers("startazA")) {
                return (start.map(normalisedAzimuth), start.map { normalisedAzimuth($0 + width) }, true)
            }
        }
        var astart = 0.0
        for set in how {
            if let value = set.number("astart"), value.isFinite, abs(value) <= 360 { astart = value; break }
        }
        let start = (0..<rays).map { normalisedAzimuth(astart + Double($0) * width) }
        let stop = (0..<rays).map { normalisedAzimuth(astart + Double($0 + 1) * width) }
        return (start, stop, false)
    }

    // MARK: Per-ray elevation

    /// Measured per-ray elevations from `how/startelA` and `how/stopelA` (sweep, then root), degrees.
    /// `stopelA` alone or `startelA` alone stands in for both ends. Nil unless there is exactly one finite
    /// value per ray in [-10, 91].
    static func rayElevations(rays: Int, how: [AttributeSet]) -> (start: [Float], stop: [Float])? {
        func valid(_ values: [Double]?) -> [Float]? {
            guard let values, values.count == rays,
                  values.allSatisfy({ $0.isFinite && $0 >= -10 && $0 <= 91 }) else { return nil }
            return values.map { Float($0) }
        }
        for set in how {
            let start = valid(set.numbers("startelA")), stop = valid(set.numbers("stopelA"))
            switch (start, stop) {
            case let (start?, stop?): return (start, stop)
            case let (start?, nil): return (start, start)
            case let (nil, stop?): return (stop, stop)
            case (nil, nil): continue
            }
        }
        return nil
    }

    /// Parses "a:b,c:d,..." into exactly `count` pairs of finite numbers, or nil.
    static func parseAngleSpans(_ text: String, count: Int) -> [(Double, Double)]? {
        var pairs: [(Double, Double)] = []
        pairs.reserveCapacity(count)
        for item in text.split(separator: ",") {
            let parts = item.split(separator: ":")
            guard parts.count == 2,
                  let a = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                  let b = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                  a.isFinite, b.isFinite else { return nil }
            pairs.append((a, b))
            if pairs.count > count { return nil }
        }
        return pairs.count == count ? pairs : nil
    }
}

extension Array where Element == AttributeSet {
    /// First value found walking the chain (e.g. sweep `how`, then root `how`).
    func number(_ name: String) -> Double? {
        for set in self { if let value = set.number(name) { return value } }
        return nil
    }

    func numbers(_ name: String) -> [Double]? {
        for set in self { if let value = set.numbers(name) { return value } }
        return nil
    }

    func string(_ name: String) -> String? {
        for set in self { if let value = set.string(name) { return value } }
        return nil
    }
}
