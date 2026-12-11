import Foundation
import RadarCore

/// FMI weather-station observations from the open-data EDR collection `opendata`
/// (`/edr/collections/opendata/area?coords=POLYGON(...)&datetime=a/b&parameter-name=...&f=CoverageJSON`).
///
/// Service facts (checked against the live service 2026-12-09):
/// - The collection metadata advertises only the last 24 hours, but area queries return the archive: 1-minute
///   steps where stations report them (verified 2020 and 2026), 10-minute steps back to at least 2010. EDR is used
///   for all dates; the WFS `fmi::observations::weather::multipointcoverage` query is not needed.
/// - One unknown `parameter-name` fails the whole request with HTTP 400 ("Unknown parameter-name value(s) '…'"),
///   so names are checked against the collection's `parameter_names` first and an unknown one is dropped and
///   retried once.
/// - An area without stations answers HTTP 204 with an empty body. A 61-day request for one small area worked
///   (172 s); all of Finland for 6 hours is about 3 MB and 8 s. Requests go per 6-hour chunk and per rectangle of
///   1° × 2° cache tiles, cached under `~/Library/Caches/RadarView/obs/fmi/`.
/// - Coverages carry only coordinates; names and fmisids come from `/edr/collections/opendata/locations` (matched on
///   coordinates; a few stations are not listed there and get "lat,lon" ids). Neither service publishes station
///   elevation.
/// - Rolling values: stations with 1-minute reporting give `wg_pt10m_max` every minute as the maximum of the
///   preceding 10 minutes; `.tenMinutes` keeps only whole 10 minutes, the standard 10-minute observation.
public struct FMISurfaceObsSource: SurfaceObsSource {
    public static let shared = FMISurfaceObsSource()

    public let id = "fmi"
    public let name = "FMI weather stations"
    public let attribution = "Observations: FMI open data (CC BY 4.0)"
    /// The collection's spatial extent (18–33 E, 59–70 N), stretched to the northernmost station (70.1 N).
    public let servedRegion = LatLonBox(south: 59, west: 18, north: 70.1, east: 33)

    /// FMI names per parameter, preferred first; the first one the collection lists is used.
    static let fmiNames: [SurfaceObsParameter: [String]] = [
        .windGust: ["wg_pt10m_max"], .windSpeed: ["ws_pt10m_avg"], .windDirection: ["wd_pt10m_avg"],
        .temperature: ["ta_pt1m_avg", "ta_pt10m_avg"], .dewPoint: ["td_pt1m_avg"],
        .relativeHumidity: ["rh_pt1m_avg", "rh_pt10m_avg"], .pressureMSL: ["pa_pt1m_avg"],
        .precipitationIntensity: ["pri_pt10m_avg"],
    ]
    /// Names verified valid on 2026-12-09, used when the collection metadata cannot be fetched.
    static let knownNames: Set<String> = ["wg_pt10m_max", "ws_pt10m_avg", "wd_pt10m_avg", "ta_pt1m_avg", "td_pt1m_avg",
                                          "rh_pt1m_avg", "pa_pt1m_avg", "pri_pt10m_avg"]
    static let maximumInterval: TimeInterval = 31 * 86_400

    private static let defaultDirectory = TileChunkCache<SurfaceObsSeries>.defaultDirectory("obs")
    private static let defaultCache = makeCache(directory: defaultDirectory)
    private static let defaultMetadata = FMIObsMetadata(directory: defaultDirectory)

    let session: URLSession
    let baseURL: String
    let cache: TileChunkCache<SurfaceObsSeries>
    let metadata: FMIObsMetadata
    let now: @Sendable () -> Date
    let retryDelays: [Duration]

    /// Uses the shared cache under `~/Library/Caches/RadarView/obs` unless `cacheDirectory` is given.
    public init(session: URLSession? = nil, cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.init(session: session, baseURL: FMIOpenData.edrBase, cache: Self.makeCache(directory: cacheDirectory),
                      metadata: FMIObsMetadata(directory: cacheDirectory))
        } else {
            self.init(session: session, baseURL: FMIOpenData.edrBase, cache: Self.defaultCache, metadata: Self.defaultMetadata)
        }
    }

    init(session: URLSession?, baseURL: String, cache: TileChunkCache<SurfaceObsSeries>, metadata: FMIObsMetadata,
         now: @escaping @Sendable () -> Date = { Date() }, retryDelays: [Duration] = [.seconds(2), .seconds(6)]) {
        self.session = session ?? RadarHTTP.session
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.cache = cache
        self.metadata = metadata
        self.now = now
        self.retryDelays = retryDelays
    }

    static func makeCache(directory: URL?) -> TileChunkCache<SurfaceObsSeries> {
        TileChunkCache(directory: directory?.appendingPathComponent("fmi", isDirectory: true), chunkLength: 6 * 3600,
                       finalAge: 3 * 3600, liveTTL: 120) {
            TileIndex(latitude: $0.station.latitude, longitude: $0.station.longitude)
        }
    }

    public func coverage(of box: LatLonBox) -> ObservationCoverage {
        ObservationCoverage.assess(box, served: servedRegion, core: servedRegion, provider: "FMI observations",
                                   coreName: "Finland")
    }

    public func supportedParameters() async throws -> [SurfaceObsParameter] {
        let names = try await validNames().names
        return SurfaceObsParameter.allCases.filter { Self.fmiName(for: $0, in: names) != nil }
    }

    static func fmiName(for parameter: SurfaceObsParameter, in valid: Set<String>) -> String? {
        fmiNames[parameter]?.first { valid.contains($0) }
    }

    public func observations(in area: LatLonArea, during interval: DateInterval,
                             parameters: [SurfaceObsParameter] = SurfaceObsParameter.standard,
                             resolution: SurfaceObsResolution = .tenMinutes) async throws -> SurfaceObsData {
        guard area.isValid else { throw ObservationDataError.invalidRequest("Invalid area: give a box within ±90/±180, a positive radius or a polygon of 3+ points") }
        guard interval.duration <= Self.maximumInterval else {
            throw ObservationDataError.invalidRequest("Observation interval of \(Int(interval.duration / 86_400)) days is too long: ask for 31 days or less per call")
        }
        let box = area.boundingBox
        let coverage = coverage(of: box)
        var notes: [String] = []
        var unique: [SurfaceObsParameter] = []
        for p in parameters where !unique.contains(p) { unique.append(p) }
        if unique.isEmpty { unique = SurfaceObsParameter.standard }
        func result(_ series: [SurfaceObsSeries], _ served: [SurfaceObsParameter]) -> SurfaceObsData {
            SurfaceObsData(sourceID: id, attribution: attribution, area: area, interval: interval, resolution: resolution,
                           parameters: served, series: series, coverage: coverage, notes: notes)
        }
        let current = now()
        guard coverage.hasData, let served = box.intersection(servedRegion), interval.start <= current else {
            if let note = coverage.note { notes.append(note) }
            return result([], unique)
        }

        let valid = try await validNames()
        if let note = valid.note { notes.append(note) }
        var mapping: [(SurfaceObsParameter, String)] = []
        for p in unique {
            if let name = Self.fmiName(for: p, in: valid.names) {
                mapping.append((p, name))
            } else {
                notes.append("FMI does not serve \(p.rawValue) (\(Self.fmiNames[p]?.joined(separator: "/") ?? "no FMI name")); left out")
            }
        }
        var series: [SurfaceObsSeries] = []
        for attempt in 0..<2 {
            guard !mapping.isEmpty else { break }
            do {
                series = try await load(box: served, interval: interval, mapping: mapping, now: current)
                break
            } catch let error as UnknownParameters where attempt == 0 {
                mapping.removeAll { error.names.contains($0.1) }
                notes.append("FMI rejected \(error.names.joined(separator: ", ")); retried without")
            }
        }
        let stations = try? await metadata.stations(session: session, baseURL: baseURL, retryDelays: retryDelays, now: current)
        try Task.checkCancellation()
        if stations == nil { notes.append("FMI station list unavailable: stations are named by coordinates") }
        let named = Self.finish(series, area: area, interval: interval, resolution: resolution, stations: stations ?? [:])
        notes.append("Source: FMI EDR collection 'opendata' (\(mapping.map(\.1).joined(separator: ", ")))")
        if let note = coverage.note { notes.append(note) }
        return result(named, mapping.map(\.0))
    }

    // MARK: - Fetching

    struct UnknownParameters: Error, LocalizedError {
        var names: [String]
        var errorDescription: String? { "FMI rejected the parameter names \(names.joined(separator: ", "))" }
    }

    private func validNames() async throws -> (names: Set<String>, note: String?) {
        do {
            return (try await metadata.parameterNames(session: session, baseURL: baseURL, retryDelays: retryDelays, now: now()), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (Self.knownNames, "FMI parameter list unavailable (\(error.localizedDescription)); using names known to work")
        }
    }

    /// Raw series per chunk (station ids are coordinates), merged per station.
    private func load(box: LatLonBox, interval: DateInterval, mapping: [(SurfaceObsParameter, String)],
                      now current: Date) async throws -> [SurfaceObsSeries] {
        let names = mapping.map(\.1).sorted()
        let byName = Dictionary(mapping.map { ($0.1, $0.0) }, uniquingKeysWith: { a, _ in a })
        let session = self.session, baseURL = self.baseURL, retryDelays = self.retryDelays
        // Inclusive end: a sample exactly at interval.end belongs to the chunk starting there.
        let span = DateInterval(start: interval.start, end: interval.end.addingTimeInterval(1))
        let groups = try await cache.items(box: box, interval: span, variant: names.joined(separator: "."), now: current) { tileBox, chunk in
            guard chunk.start < current else { return [] }   // a chunk that has not started yet
            let end = min(chunk.end, current)
            let polygon = String(format: "POLYGON((%.4f %.4f,%.4f %.4f,%.4f %.4f,%.4f %.4f,%.4f %.4f))",
                                 tileBox.west, tileBox.south, tileBox.east, tileBox.south, tileBox.east, tileBox.north,
                                 tileBox.west, tileBox.north, tileBox.west, tileBox.south)
            let url = try RadarHTTP.url(baseURL + "/collections/opendata/area", query: [
                ("coords", polygon), ("datetime", "\(UTC.iso8601(chunk.start))/\(UTC.iso8601(end))"),
                ("parameter-name", names.joined(separator: ",")), ("f", "CoverageJSON"),
            ])
            let response: FMIOpenData.Response
            do {
                response = try await FMIOpenData.get(url, session: session, accept: "application/vnd.cov+json, application/json",
                                                     retryDelays: retryDelays)
            } catch let RadarDataError.httpStatus(code, url, detail) where code == 400 && detail.contains("Unknown parameter-name") {
                let rejected = Self.quotedNames(detail).filter { names.contains($0) }
                if rejected.isEmpty { throw RadarDataError.httpStatus(code: code, url: url, detail: detail) }
                throw UnknownParameters(names: rejected)
            }
            if response.status == 204 || response.data.isEmpty { return [] }
            return try await Self.parse(response.data, parameters: byName).compactMap { series in
                Self.slice(series, from: chunk.start, before: chunk.end)
            }
        }
        var merged: [String: SurfaceObsSeries] = [:]
        for series in groups.joined() {
            if var existing = merged[series.station.id] {
                existing.append(series)
                merged[series.station.id] = existing
            } else {
                merged[series.station.id] = series
            }
        }
        return Array(merged.values)
    }

    /// Names in single quotes in an EDR error detail ("Unknown parameter-name value(s) 'a,b' for collection …").
    static func quotedNames(_ detail: String) -> [String] {
        let parts = detail.split(separator: "'", omittingEmptySubsequences: false)
        return stride(from: 1, to: parts.count, by: 2).flatMap { parts[$0].split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The series restricted to `from ≤ t < before`; nil when nothing is left.
    static func slice(_ series: SurfaceObsSeries, from: Date, before: Date) -> SurfaceObsSeries? {
        let keep = series.times.indices.filter { series.times[$0] >= from && series.times[$0] < before }
        guard !keep.isEmpty else { return nil }
        return SurfaceObsSeries(station: series.station, times: keep.map { series.times[$0] },
                                values: series.values.mapValues { column in keep.map { column[$0] } })
    }

    /// Names the stations, keeps those inside `area`, trims to the interval and resolution, drops empty ones.
    static func finish(_ series: [SurfaceObsSeries], area: LatLonArea, interval: DateInterval,
                       resolution: SurfaceObsResolution, stations: [String: FMIObsMetadata.Station]) -> [SurfaceObsSeries] {
        series.compactMap { raw -> SurfaceObsSeries? in
            guard area.contains(latitude: raw.station.latitude, longitude: raw.station.longitude) else { return nil }
            var s = raw
            if let known = stations[FMIObsMetadata.coordinateKey(raw.station.latitude, raw.station.longitude)] {
                s.station.id = known.id
                s.station.name = known.name
            }
            let keep = s.times.indices.filter { i in
                let t = s.times[i]
                guard interval.contains(t) else { return false }
                if resolution == .tenMinutes {
                    let seconds = Int(t.timeIntervalSince1970.rounded())
                    guard seconds % 600 == 0 else { return false }
                }
                return s.values.values.contains { $0[i] != nil }
            }
            guard !keep.isEmpty else { return nil }
            s.times = keep.map { s.times[$0] }
            s.values = s.values.mapValues { column in keep.map { column[$0] } }
            return s
        }.sorted { ($0.station.id, $0.station.latitude) < ($1.station.id, $1.station.latitude) }
    }

    @concurrent
    static func parse(_ data: Data, parameters: [String: SurfaceObsParameter]) async throws -> [SurfaceObsSeries] {
        try FMICoverageJSON.series(data, parameters: parameters)
    }
}

extension SurfaceObsSeries {
    /// Appends a later piece of the same station's series (same parameters), skipping repeated times.
    mutating func append(_ other: SurfaceObsSeries) {
        let last = times.last ?? .distantPast
        let keep = other.times.indices.filter { other.times[$0] > last }
        guard !keep.isEmpty else { return }
        let count = times.count
        times += keep.map { other.times[$0] }
        for key in Set(values.keys).union(other.values.keys) {
            let mine = values[key] ?? [Double?](repeating: nil, count: count)
            let theirs = other.values[key].map { column in keep.map { column[$0] } } ?? [Double?](repeating: nil, count: keep.count)
            values[key] = mine + theirs
        }
    }
}

// MARK: - CoverageJSON

/// Reads an EDR CoverageJSON `CoverageCollection` (or a single `Coverage`) of point series: per coverage the
/// x/y axes (one point), the t axis (ISO 8601) and one NdArray per parameter. Time steps where every requested
/// parameter is missing are dropped, so a 10-minute station in a response with a 1-minute axis keeps its 10-minute
/// steps. Values that are not numbers read as missing.
enum FMICoverageJSON {
    static let source = "FMI observations"

    private struct Document: Decodable {
        var type: String?
        var coverages: [Coverage]?
        var domain: Domain?
        var ranges: [String: NdArray]?
    }
    private struct Coverage: Decodable {
        var domain: Domain
        var ranges: [String: NdArray]
    }
    private struct Domain: Decodable {
        var axes: [String: Axis]
    }
    private struct Axis: Decodable {
        var values: [Scalar]?
        var start: Double?
        var stop: Double?
        var num: Int?

        var numbers: [Double] {
            if let values { return values.compactMap(\.number) }
            if let start, let stop, let num, num > 0 {
                return num == 1 ? [start] : (0..<num).map { start + (stop - start) * Double($0) / Double(num - 1) }
            }
            return []
        }
    }
    private struct NdArray: Decodable {
        var values: [Scalar]
    }
    private enum Scalar: Decodable {
        case number(Double)
        case text(String)
        case null

        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let d = try? c.decode(Double.self) { self = .number(d) }
            else if let s = try? c.decode(String.self) { self = .text(s) }
            else { self = .null }
        }

        var number: Double? {
            switch self {
            case .number(let d): d.isFinite ? d : nil
            case .text(let s): Double(s).flatMap { $0.isFinite ? $0 : nil }
            case .null: nil
            }
        }

        var text: String? { if case .text(let s) = self { s } else { nil } }
    }

    static func series(_ data: Data, parameters: [String: SurfaceObsParameter]) throws -> [SurfaceObsSeries] {
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw RadarDataError.malformedListing(source: source, reason: "not CoverageJSON (\(error.localizedDescription))")
        }
        var coverages = document.coverages ?? []
        if coverages.isEmpty, let domain = document.domain, let ranges = document.ranges {
            coverages = [Coverage(domain: domain, ranges: ranges)]
        }
        var dates: [String: Date] = [:]
        var result: [SurfaceObsSeries] = []
        for coverage in coverages {
            guard let lon = coverage.domain.axes["x"]?.numbers.first, let lat = coverage.domain.axes["y"]?.numbers.first,
                  abs(lat) <= 90, abs(lon) <= 180 else { continue }
            let stamps = coverage.domain.axes["t"]?.values?.compactMap(\.text) ?? []
            var times: [Date?] = []
            times.reserveCapacity(stamps.count)
            for stamp in stamps {
                if let known = dates[stamp] { times.append(known); continue }
                let date = UTC.parseISO8601(stamp)
                if let date { dates[stamp] = date }
                times.append(date)
            }
            var columns: [SurfaceObsParameter: [Double?]] = [:]
            for (name, array) in coverage.ranges {
                guard let parameter = parameters[name], array.values.count == times.count else { continue }
                columns[parameter] = array.values.map(\.number)
            }
            let keep = times.indices.filter { i in times[i] != nil && columns.values.contains { $0[i] != nil } }
            guard !keep.isEmpty else { continue }
            let station = SurfaceObsStation(id: FMIObsMetadata.coordinateKey(lat, lon), name: nil, latitude: lat, longitude: lon)
            result.append(SurfaceObsSeries(station: station, times: keep.compactMap { times[$0] },
                                           values: columns.mapValues { column in keep.map { column[$0] } }))
        }
        return result
    }
}

// MARK: - Collection metadata and station list

/// An EDR collection's (`opendata` unless given) parameter names and station list, cached in memory and on disk (7 days).
actor FMIObsMetadata {
    struct Station: Sendable, Hashable {
        var id: String
        var name: String
    }

    /// A listed location: its id (fmisid), name and position.
    struct Location: Sendable, Hashable {
        var id: String
        var name: String
        var latitude: Double
        var longitude: Double
    }

    nonisolated let directory: URL?
    /// The EDR collection (`opendata`; the water temperatures use `opendata_mareograph` and `opendata_buoy`).
    nonisolated let collection: String
    static let maximumAge: TimeInterval = 7 * 86_400
    private var names: (value: Set<String>, fetched: Date)?
    private var stationTable: (value: [String: Station], fetched: Date)?
    private var locationList: (value: [Location], fetched: Date)?

    init(directory: URL?, collection: String = "opendata") {
        self.directory = directory?.appendingPathComponent("fmi", isDirectory: true)
        self.collection = collection
    }

    /// "61.4194,23.6226": how coverages and the station list are matched.
    nonisolated static func coordinateKey(_ lat: Double, _ lon: Double) -> String {
        String(format: "%.4f,%.4f", lat, lon)
    }

    func parameterNames(session: URLSession, baseURL: String, retryDelays: [Duration], now: Date) async throws -> Set<String> {
        if let names, now.timeIntervalSince(names.fetched) < Self.maximumAge { return names.value }
        let data = try await document("collection-\(collection).json", url: baseURL + "/collections/\(collection)", session: session,
                                      retryDelays: retryDelays, now: now)
        let parsed = try Self.parseParameterNames(data)
        names = (parsed, now)
        return parsed
    }

    func stations(session: URLSession, baseURL: String, retryDelays: [Duration], now: Date) async throws -> [String: Station] {
        if let stationTable, now.timeIntervalSince(stationTable.fetched) < Self.maximumAge { return stationTable.value }
        let data = try await document("locations-\(collection).json", url: baseURL + "/collections/\(collection)/locations",
                                      session: session, retryDelays: retryDelays, now: now)
        let parsed = try Self.parseLocations(data)
        stationTable = (parsed, now)
        return parsed
    }

    /// The collection's locations with their positions (cached like `stations`).
    func locations(session: URLSession, baseURL: String, retryDelays: [Duration], now: Date) async throws -> [Location] {
        if let locationList, now.timeIntervalSince(locationList.fetched) < Self.maximumAge { return locationList.value }
        let data = try await document("locations-\(collection).json", url: baseURL + "/collections/\(collection)/locations",
                                      session: session, retryDelays: retryDelays, now: now)
        let parsed = try Self.parseLocationList(data)
        locationList = (parsed, now)
        return parsed
    }

    /// The body from the disk cache when younger than `maximumAge`, else from the network (and cached).
    private func document(_ file: String, url text: String, session: URLSession, retryDelays: [Duration], now: Date) async throws -> Data {
        let path = directory?.appendingPathComponent(file)
        if let path, let values = try? path.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate, now.timeIntervalSince(date) < Self.maximumAge,
           let data = try? Data(contentsOf: path) {
            return data
        }
        guard let url = URL(string: text) else { throw RadarDataError.invalidResponse(url: URL(fileURLWithPath: "/"), reason: "bad URL \(text)") }
        let data = try await FMIOpenData.get(url, session: session, accept: "application/json, application/geo+json",
                                             retryDelays: retryDelays).data
        if let path {
            try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: path, options: .atomic)
        }
        return data
    }

    static func parseParameterNames(_ data: Data) throws -> Set<String> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = object["parameter_names"] as? [String: Any], !names.isEmpty else {
            throw RadarDataError.malformedListing(source: "FMI EDR collection", reason: "no parameter_names")
        }
        return Set(names.keys)
    }

    static func parseLocations(_ data: Data) throws -> [String: Station] {
        var table: [String: Station] = [:]
        for l in try parseLocationList(data) {
            table[coordinateKey(l.latitude, l.longitude)] = Station(id: l.id, name: l.name)
        }
        return table
    }

    static func parseLocationList(_ data: Data) throws -> [Location] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let features = object["features"] as? [[String: Any]] else {
            throw RadarDataError.malformedListing(source: "FMI EDR locations", reason: "no features")
        }
        return features.compactMap { feature in
            guard let geometry = feature["geometry"] as? [String: Any],
                  let coordinates = geometry["coordinates"] as? [Double], coordinates.count >= 2,
                  abs(coordinates[1]) <= 90, abs(coordinates[0]) <= 180 else { return nil }
            let id = (feature["id"] as? String) ?? (feature["id"] as? Int).map(String.init)
            let name = (feature["properties"] as? [String: Any])?["name"] as? String
            guard let id else { return nil }
            return Location(id: id, name: name ?? id, latitude: coordinates[1], longitude: coordinates[0])
        }
    }
}
