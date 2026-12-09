import Foundation
import RadarCore
import Synchronization

/// FMI open data EDR: MEPS 2.5 km (MetCoOp) on 65 hybrid model levels (or 9 pressure levels) with the surface
/// collection for the screen level: the live source for Finland and the Nordic MEPS domain. FMI serves only the
/// current runs (about now − 3…6 h to now + 54 h); there is no MEPS archive in FMI open data.
///
/// Each profile is two position queries (hybrid or pressure, and surface) of ~2–6 KB in ~0.1 s, paced with the other
/// FMI requests (≤ 100/min). Winds `windums`/`windvms` are earth-relative (checked 2026-12-09 against
/// `windspeedms`/`winddirection`: within the 0.1 m/s rounding). Heights: `geomheight` (hybrid) and `geopheight`
/// (pressure) are m MSL.
///
/// Every column passes a hypsometric check before it is served: the pressure collection returned
/// `geopheight` = 39 167 m at 600 hPa on 2026-12-09, which is the geopotential (m²/s², 3 994 m × g) rather than a
/// height; such levels are repaired with a note, and a column with more than a third of its levels bad is refused.
public struct FMIMEPSSource: EnvironmentSource {
    public static let sourceID = "fmi-meps"
    public static let shared = FMIMEPSSource()

    public enum LevelType: String, Sendable { case hybrid, pressure }

    public let id = FMIMEPSSource.sourceID
    public let name = "FMI MEPS"
    public let attribution = "FMI open data (CC BY 4.0); model: MEPS 2.5 km (MetCoOp)"
    public let horizontalResolution = 2_500.0

    /// The MEPS domain as FMI advertises it (collection bbox, 2026-12-09).
    public static let domain = LatLonBox(south: 49.77, west: -18.12, north: 75.22, east: 54.23)

    public var levelType: LevelType
    public var session: URLSession
    public var cache: EnvironmentCache
    var edrBase: String
    var retryDelays: [Duration]

    public init(levelType: LevelType = .hybrid, session: URLSession = RadarHTTP.session, cache: EnvironmentCache = .shared) {
        self.levelType = levelType
        self.session = session
        self.cache = cache
        edrBase = FMIOpenData.edrBase
        retryDelays = [.seconds(2), .seconds(6)]
    }

    var collection: String { levelType == .hybrid ? "harmonie_scandinavia_hybrid" : "harmonie_scandinavia_pressure" }
    static let surfaceCollection = "harmonie_scandinavia_surface"

    /// The run span last read from each collection's metadata (keyed by URL).
    private static let extents = Mutex<[String: DateInterval]>([:])
    private var extentKey: String { "\(edrBase)/\(collection)" }
    private var knownExtent: DateInterval? { Self.extents.withLock { $0[extentKey] } }

    public func coverage(at point: LatLon, time: Date, now: Date) -> EnvironmentCoverage {
        let known = knownExtent
        let span = known ?? DateInterval(start: now.addingTimeInterval(-3 * 3600), end: now.addingTimeInterval(54 * 3600))
        let estimated = known == nil ? " (estimated)" : ""
        guard Self.domain.contains(point) else { return .notCovered("FMI MEPS covers the Nordic MEPS domain only", available: span) }
        guard time >= span.start, time <= span.end else {
            return .notCovered("FMI keeps only the current MEPS runs (\(EnvironmentFormat.hour(span.start)) to \(EnvironmentFormat.hour(span.end))\(estimated))", available: span)
        }
        return .covered(rank: 90, "MEPS 2.5 km, \(levelType == .hybrid ? "65 model levels" : "9 pressure levels"), latest run", available: span)
    }

    public func profile(at point: LatLon, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericProfile {
        let now = Date()
        let run = try await runExtent(now: now)
        let coverage = coverage(at: point, time: time, now: now)
        guard coverage.isCovered else { throw EnvironmentError.notCovered(coverage.reason) }
        let hours = ERA5Hours.bracketing(time).map(ERA5Hours.date)
        guard let first = hours.first, let last = hours.last else { throw EnvironmentError.invalidRequest("FMI MEPS: invalid time") }
        let datetime = hours.count == 1 ? UTC.iso8601(first) : "\(UTC.iso8601(first))/\(UTC.iso8601(last))"
        let coords = String(format: "POINT(%.4f %.4f)", point.longitude, point.latitude)
        let upper: [String] = levelType == .hybrid
            ? ["temperature", "dewpoint", "specifichumidity", "geomheight", "pressure", "windums", "windvms"]
            : ["temperature", "dewpoint", "geopheight", "windums", "windvms"]
        async let columnData = get(collection, coords: coords, datetime: datetime, parameters: upper, now: now)
        async let surfaceData = get(Self.surfaceCollection, coords: coords, datetime: datetime,
                                    parameters: ["temperature", "dewpoint", "pressure", "geopheight", "windums", "windvms", "cape", "freezinglevel"], now: now)
        let column = try EDRProfile.parse(try await columnData)
        let surfaceColumn = try? EDRProfile.parse(try await surfaceData)
        progress?(EnvironmentProgress(sourceID: id, phase: "download", completed: 2, total: 2, bytes: 0))

        var profiles: [AtmosphericProfile] = []
        for hour in hours {
            guard let ti = column.times.firstIndex(of: hour) else {
                throw EnvironmentError.noData("FMI MEPS has no column for \(EnvironmentFormat.hour(hour))")
            }
            var raw: [AtmosphericProfile.Level] = []
            for zi in column.z.indices {
                guard let t = column.value("temperature", t: ti, z: zi) else { continue }
                let height = levelType == .hybrid ? column.value("geomheight", t: ti, z: zi) : column.value("geopheight", t: ti, z: zi)
                let pressure = levelType == .hybrid ? column.value("pressure", t: ti, z: zi) : column.z[zi]
                // Levels above 100 hPa are left out, as for ERA5: MEPS's top levels carry rounded pressures (10, 30
                // hPa) that make their heights fail the hypsometric check, and nothing here needs them.
                guard let height, let pressure, pressure >= 100 else { continue }
                var wind: WindVector?
                if let u = column.value("windums", t: ti, z: zi), let v = column.value("windvms", t: ti, z: zi) { wind = WindVector(u: u, v: v) }
                raw.append(.init(pressure: pressure, height: height, temperature: t,
                                 dewPoint: column.value("dewpoint", t: ti, z: zi).map { min($0, t) },
                                 specificHumidity: column.value("specifichumidity", t: ti, z: zi).map { $0 / 1000 },
                                 wind: wind, modelLevel: levelType == .hybrid ? Int(exactly: column.z[zi]) : nil))
            }
            var surface: AtmosphericProfile.Surface?
            var diagnostics: [String: Double] = [:]
            if let s = surfaceColumn, let si = s.times.firstIndex(of: hour), let elevation = s.value("geopheight", t: si, z: 0) {
                var wind: WindVector?
                if let u = s.value("windums", t: si, z: 0), let v = s.value("windvms", t: si, z: 0) { wind = WindVector(u: u, v: v) }
                surface = .init(elevation: elevation, pressure: s.value("pressure", t: si, z: 0), temperature: s.value("temperature", t: si, z: 0),
                                dewPoint: s.value("dewpoint", t: si, z: 0), wind: wind)
                if let cape = s.value("cape", t: si, z: 0) { diagnostics["cape"] = cape }
                if let fl = s.value("freezinglevel", t: si, z: 0) { diagnostics["freezing_level_height"] = fl }
            }
            let location = LatLon(latitude: column.y ?? point.latitude, longitude: column.x ?? point.longitude)
            let lead = hour.timeIntervalSince(run.start)
            let base = AtmosphericProfile(levels: raw, surface: surface, validTime: hour, location: location, requestedLocation: point,
                                          requestedTime: time, distance: location.distanceAndAzimuth(to: point).distance,
                                          timeOffset: hour.timeIntervalSince(time), sourceID: id, model: "MEPS 2.5 km",
                                          kind: .forecast(leadTime: max(0, lead)), horizontalResolution: horizontalResolution,
                                          attribution: attribution,
                                          notes: ["FMI MEPS \(levelType == .hybrid ? "hybrid model levels" : "pressure levels"), run from \(EnvironmentFormat.hour(run.start)), +\(String(format: "%.0f", lead / 3600)) h"],
                                          providerDiagnostics: diagnostics)
            let checked = AtmosphericProfile.checkHydrostatic(raw, apply: base)
            if checked.rejected {
                throw EnvironmentError.implausible("FMI MEPS heights at \(EnvironmentFormat.hour(hour)) fail the hypsometric check on \(checked.issues.count) levels")
            }
            profiles.append(checked.profile)
        }
        guard var profile = profiles.first else { throw EnvironmentError.noData("FMI MEPS: no hours") }
        if profiles.count == 2 {
            guard let mixed = AtmosphericProfile.interpolate(profiles[0], profiles[1], at: time) else {
                throw EnvironmentError.noData("FMI MEPS: the two hours around \(EnvironmentFormat.hour(time)) could not be matched")
            }
            profile = mixed
        }
        profile.timeOffset = profile.validTime.timeIntervalSince(time)
        return profile
    }

    /// GET a position query (cached for 30 min: runs change every 3 h). HTTP 204 means no data.
    func get(_ collection: String, coords: String, datetime: String, parameters: [String], now: Date) async throws -> Data {
        let url = try RadarHTTP.url("\(edrBase)/collections/\(collection)/position", query: [
            ("coords", coords), ("parameter-name", parameters.joined(separator: ",")), ("datetime", datetime), ("f", "CoverageJSON"),
        ])
        let key = "fmi-meps/" + String(format: "%08x", Self.stableHash(url.absoluteString)) + ".json"
        if let data = cache.data(key, maxAge: 1800, now: now) { return data }
        let response = try await EnvironmentHTTP.get(url, session: session, accept: "application/json", pacer: FMIOpenData.pacer, retryDelays: retryDelays)
        if response.status == 204 || response.data.isEmpty {
            throw EnvironmentError.noData("FMI MEPS has no data for \(datetime) at \(coords)")
        }
        cache.store(response.data, key, now: now)
        return response.data
    }

    /// The temporal extent of the current runs (collection metadata, refreshed every 30 min).
    func runExtent(now: Date) async throws -> DateInterval {
        let key = "fmi-meps/collection-\(levelType.rawValue).json"
        var data = cache.data(key, maxAge: 1800, now: now)
        if data == nil {
            let url = try RadarHTTP.url("\(edrBase)/collections/\(collection)", query: [("f", "application/json")])
            let response = try await EnvironmentHTTP.get(url, session: session, accept: "application/json", pacer: FMIOpenData.pacer, retryDelays: retryDelays)
            cache.store(response.data, key, now: now)
            data = response.data
        }
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let extent = object["extent"] as? [String: Any], let temporal = extent["temporal"] as? [String: Any],
              let interval = (temporal["interval"] as? [[Any]])?.first, interval.count == 2,
              let a = interval[0] as? String, let b = interval[1] as? String,
              let start = UTC.parseISO8601(a), let end = UTC.parseISO8601(b), end >= start else {
            throw EnvironmentError.corruptData("FMI EDR collection \(collection) has no temporal extent")
        }
        let span = DateInterval(start: start, end: end)
        let spanKey = extentKey
        Self.extents.withLock { $0[spanKey] = span }
        return span
    }

    /// FNV-1a, for cache file names.
    static func stableHash(_ text: String) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for b in text.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        return h
    }
}

/// A CoverageJSON vertical profile (or point series) from an EDR position query: one coverage or a collection,
/// values addressed by time and vertical index whatever the axis order.
struct EDRProfile: Sendable {
    var times: [Date]
    /// Vertical axis values (model level numbers or hPa); one zero when the coverage has no z axis.
    var z: [Double]
    var x: Double?
    var y: Double?
    var ranges: [String: Range]

    struct Range: Sendable {
        var values: [Double?]
        var shape: [Int]
        var axisNames: [String]
    }

    func value(_ name: String, t: Int, z zi: Int) -> Double? {
        guard let r = ranges[name] else { return nil }
        var index = 0
        for (axis, size) in zip(r.axisNames, r.shape) {
            let i: Int
            switch axis {
            case "t": i = t
            case "z": i = zi
            default: i = 0
            }
            guard i >= 0, i < size else { return nil }
            index = index * size + i
        }
        guard index < r.values.count, let v = r.values[index], v.isFinite else { return nil }
        return v
    }

    /// Parses the first coverage (merging a collection whose coverages split the same point by time).
    static func parse(_ data: Data) throws -> EDRProfile {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EnvironmentError.corruptData("EDR answer is not JSON: \(RadarHTTP.excerpt(data))")
        }
        let coverages: [[String: Any]]
        if let list = object["coverages"] as? [[String: Any]] { coverages = list } else { coverages = [object] }
        var merged: EDRProfile?
        for coverage in coverages {
            guard let domain = coverage["domain"] as? [String: Any], let axes = domain["axes"] as? [String: Any] else { continue }
            func values(_ name: String) -> [Any]? { (axes[name] as? [String: Any])?["values"] as? [Any] }
            let times = (values("t") ?? []).compactMap { ($0 as? String).flatMap(UTC.parseISO8601) }
            let z = (values("z") ?? []).compactMap { JSONNumber.double($0) }
            var ranges: [String: Range] = [:]
            for (name, value) in (coverage["ranges"] as? [String: Any]) ?? [:] {
                guard let r = value as? [String: Any], let v = JSONNumber.doubles(r["values"]) else { continue }
                let shape = (r["shape"] as? [Any])?.compactMap { JSONNumber.int($0) } ?? [v.count]
                let names = (r["axisNames"] as? [String]) ?? ["z"]
                guard shape.count == names.count, shape.reduce(1, *) == v.count else { continue }
                ranges[name] = Range(values: v, shape: shape, axisNames: names)
            }
            let profile = EDRProfile(times: times, z: z.isEmpty ? [0] : z, x: values("x")?.first.flatMap(JSONNumber.double),
                                     y: values("y")?.first.flatMap(JSONNumber.double), ranges: ranges)
            if var m = merged {
                // Another time of the same column: append along t.
                guard m.z == profile.z, profile.times.count == 1 else { continue }
                for (name, r) in profile.ranges {
                    guard let old = m.ranges[name], old.axisNames.first == "t" || m.times.count == 1 else { continue }
                    let perTime = old.values.count / max(1, m.times.count)
                    guard r.values.count == perTime else { continue }
                    var shape = old.shape, names = old.axisNames
                    if names.first != "t" { names.insert("t", at: 0); shape.insert(1, at: 0) }
                    shape[0] += 1
                    m.ranges[name] = Range(values: old.values + r.values, shape: shape, axisNames: names)
                }
                m.times += profile.times
                merged = m
            } else {
                merged = profile
            }
        }
        guard let merged, !merged.times.isEmpty, !merged.ranges.isEmpty else {
            throw EnvironmentError.noData("EDR answer has no coverage values")
        }
        return merged
    }
}

// MARK: - FMI soundings (WFS)

/// Radiosonde ascents from FMI open data WFS (`fmi::observations::weather::sounding::multipointcoverage`):
/// Jokioinen (fmisid 101104, WMO 02963) and Sodankylä (101932, WMO 02836), back to 1980 at full resolution (1–2 s,
/// ~3 500 points, ~450 KB per ascent), thinned to 20 m. Jyväskylä (closed 2016) is not served: IGRA has it.
public struct FMISoundingSource: SoundingSource {
    public static let sourceID = "fmi-sounding"
    public static let shared = FMISoundingSource()

    public let id = FMISoundingSource.sourceID
    public let name = "FMI soundings"
    public let attribution = "FMI open data (CC BY 4.0)"

    public static let stations: [AtmosphericProfile.Station] = [
        .init(id: "101104", name: "Jokioinen", wmo: "02963", latitude: 60.81397, longitude: 23.49825, elevation: 104),
        .init(id: "101932", name: "Sodankylä", wmo: "02836", latitude: 67.36663, longitude: 26.62901, elevation: 179),
    ]
    static let firstYear = Date(timeIntervalSince1970: 315_532_800)   // 1980-01-01

    public var session: URLSession
    public var cache: EnvironmentCache
    var wfsBase: String
    var retryDelays: [Duration]
    /// Levels closer than this (m) to the previous kept level are dropped.
    public var thinning: Double

    public init(session: URLSession = RadarHTTP.session, cache: EnvironmentCache = .shared, thinning: Double = 20) {
        self.session = session
        self.cache = cache
        self.thinning = thinning
        wfsBase = FMIOpenData.wfsBase
        retryDelays = [.seconds(2), .seconds(6)]
    }

    public func stations(near point: LatLon, radiusKm: Double, at time: Date) async throws -> [AtmosphericProfile.Station] {
        guard time >= Self.firstYear else { return [] }
        return Self.stations.filter {
            LatLon(latitude: $0.latitude, longitude: $0.longitude).distanceAndAzimuth(to: point).distance <= radiusKm * 1000
        }
    }

    public func soundings(station: AtmosphericProfile.Station, around time: Date, window: TimeInterval,
                          progress: EnvironmentProgressHandler?) async throws -> [AtmosphericProfile] {
        guard Int(station.id) != nil else { throw EnvironmentError.invalidRequest("FMI station id '\(station.id)'") }
        let now = Date()
        let start = time.addingTimeInterval(-window), end = time.addingTimeInterval(window)
        let key = "soundings/fmi/\(station.id)/\(UTC.dayPath(start))/\(Int(start.timeIntervalSince1970))-\(Int(window)).json"
        let final = now.timeIntervalSince(end) > 86_400
        if let cached = cache.value([AtmosphericProfile].self, key, maxAge: final ? nil : 1800, now: now) { return cached }
        let url = try RadarHTTP.url(wfsBase, query: [
            ("service", "WFS"), ("version", "2.0.0"), ("request", "getFeature"),
            ("storedquery_id", "fmi::observations::weather::sounding::multipointcoverage"),
            ("fmisid", station.id), ("starttime", UTC.iso8601(start)), ("endtime", UTC.iso8601(end)),
        ])
        progress?(EnvironmentProgress(sourceID: id, phase: "download", completed: 0, total: 1, bytes: 0))
        let response = try await EnvironmentHTTP.get(url, session: session, accept: "application/xml", pacer: FMIOpenData.pacer, retryDelays: retryDelays)
        progress?(EnvironmentProgress(sourceID: id, phase: "download", completed: 1, total: 1, bytes: Int64(response.data.count)))
        let profiles = try Self.parse(response.data, thinning: thinning, attribution: attribution)
        cache.storeValue(profiles, key, now: now)
        return profiles
    }

    /// Parses a multipointcoverage response: one profile per `wfs:member` (station and launch).
    static func parse(_ data: Data, thinning: Double, attribution: String) throws -> [AtmosphericProfile] {
        let text = String(decoding: data, as: UTF8.self)
        if text.contains("ExceptionReport") {
            throw EnvironmentError.noData("FMI WFS: \(FMIOpenData.errorText(data))")
        }
        var out: [AtmosphericProfile] = []
        for member in text.components(separatedBy: "<wfs:member>").dropFirst() {
            func first(_ open: String, _ close: String, from: String? = nil) -> String? {
                var scope = member[...]
                if let from, let r = scope.range(of: from) { scope = scope[r.upperBound...] }
                guard let a = scope.range(of: open), let b = scope.range(of: close, range: a.upperBound..<scope.endIndex) else { return nil }
                return String(scope[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let nominalText = first("<gml:timePosition>", "</gml:timePosition>"), let nominal = UTC.parseISO8601(nominalText),
                  let fmisid = first("fmisid\">", "</gml:identifier>"),
                  let positions = first("<gmlcov:positions>", "</gmlcov:positions>"),
                  let tuples = first("<gml:doubleOrNilReasonTupleList>", "</gml:doubleOrNilReasonTupleList>") else { continue }
            let launch = first("<gml:beginPosition>", "</gml:beginPosition>").flatMap(UTC.parseISO8601)
            let name = first("locationcode/name\">", "</gml:name>") ?? fmisid
            let wmo = first("locationcode/wmo\">", "</gml:name>").map(EnvironmentSources.normalisedWMO)
            let site = first("<gml:pos>", "</gml:pos>")?.split(separator: " ").compactMap { Double($0) } ?? []
            var fields: [String] = []
            var rest = member[...]
            while let r = rest.range(of: "<swe:field name=\"") {
                let after = rest[r.upperBound...]
                guard let q = after.firstIndex(of: "\"") else { break }
                fields.append(String(after[..<q]))
                rest = after[q...]
            }
            let pos = positions.split(whereSeparator: \.isWhitespace).map { Double($0) }
            // One row per position. FMI appends rows of the last fields only (no position, pressure or wind) after
            // the positioned part of some ascents: those are ignored.
            let rows = tuples.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }.filter { !$0.isEmpty }
            let count = pos.count / 4
            guard !fields.isEmpty, pos.count % 4 == 0, rows.count >= count,
                  rows.prefix(count).allSatisfy({ $0.count == fields.count }) else {
                throw EnvironmentError.corruptData("FMI sounding \(fmisid) \(nominalText): \(count) positions, \(rows.count) value rows for \(fields.count) fields")
            }
            let vals = rows.prefix(count).flatMap { $0.map { Double($0) } }
            let ignored = rows.count - count
            func column(_ name: String) -> Int? { fields.firstIndex(of: name) }
            let ip = column("PAP_PT1S_AVG"), it = column("TAP_PT1S_AVG"), id = column("TDP_PT1S_AVG"), ir = column("RHP_PT1S_AVG")
            let iws = column("WSP_PT1S_AVG"), iwd = column("WDP_PT1S_AVG")
            var records: [SoundingRecord] = []
            records.reserveCapacity(pos.count / 4)
            for k in 0..<(pos.count / 4) {
                func v(_ i: Int?) -> Double? {
                    guard let i, let x = vals[k * fields.count + i], x.isFinite else { return nil }
                    return x
                }
                let z = pos[k * 4 + 2].flatMap { $0.isFinite ? $0 : nil }
                records.append(SoundingRecord(pressure: v(ip), height: z, temperature: v(it), dewPoint: v(id), relativeHumidity: v(ir),
                                              windDirection: v(iwd), windSpeed: v(iws)))
            }
            let (levels, notes) = SoundingAssembly.levels(records, minimumSpacing: thinning)
            guard levels.count >= 3 else { continue }
            let station = AtmosphericProfile.Station(id: fmisid, name: name, wmo: wmo, latitude: site.first ?? 0,
                                                     longitude: site.count > 1 ? site[1] : 0, elevation: site.count > 2 ? site[2] : nil)
            let location = LatLon(latitude: station.latitude, longitude: station.longitude)
            let profile = AtmosphericProfile(levels: levels, validTime: nominal, location: location, sourceID: FMISoundingSource.sourceID,
                                             model: "\(name) \(wmo ?? fmisid)", kind: .sounding, attribution: attribution, station: station,
                                             launchTime: launch,
                                             notes: ["FMI radiosonde, \(records.count) records thinned to \(levels.count) levels (≥ \(Int(thinning)) m apart)"]
                                                + (ignored > 0 ? ["\(ignored) trailing records without position ignored"] : []) + notes)
            out.append(profile)
        }
        return out.sorted { $0.validTime < $1.validTime }
    }
}
