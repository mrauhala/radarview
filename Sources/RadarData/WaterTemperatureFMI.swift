import Foundation
import RadarCore

/// FMI water temperatures: tide gauges from the open-data EDR API, wave buoys from the WFS (EDR lists the buoys but
/// serves no buoy water temperature), both named from EDR's station lists.
///
/// Service facts (checked against the live services 2026-12-11):
/// - Tide gauges: EDR collection `opendata_mareograph` (14 gauges). `tw` is the 1-minute reading and `tw_pt1h_avg`
///   its hourly mean (stamped at the hour's end); the hourly mean is used: water temperature changes slowly, and
///   seven gauges over three hours are 2,945 bytes against 37,334 for `tw`. The area query
///   (`/area?coords=POLYGON(...)&datetime=a/b&parameter-name=tw_pt1h_avg&f=CoverageJSON`) returns the gauges inside
///   back to at least 2017, though the metadata advertises only the last day; an area without gauges is HTTP 204.
/// - Buoys: EDR collection `opendata_buoy` lists the wave buoys (`/locations`: fmisid, name, position), but its only
///   parameters are `whdd` and `wtp` (wave direction spread, modal period); any other name is HTTP 400. Their water
///   temperature (TWATER, open water) comes from the WFS stored query `fmi::observations::wave::simple`, which takes
///   no bbox: every buoy in one request per 6-hour chunk, positions only (hourly or half-hourly; "NaN" missing). A
///   buoy takes the name of the listed buoy within 2 km.
/// - Cached per 6-hour chunk under `~/Library/Caches/RadarView/obs/` (variants `water-tw`, per 1° × 2° tile, and
///   `water-buoy`, the whole region at once): past chunks on disk, the current one in memory for 10 minutes. The
///   station lists are kept 7 days under `obs/fmi/`.
public struct FMIWaterTemperatureSource: Sendable {
    public static let shared = FMIWaterTemperatureSource()

    public let id = "fmi-water"
    public let attribution = "Water temperature: FMI open data (CC BY 4.0)"
    /// The Baltic around Finland, where FMI's buoys and tide gauges are.
    public static let servedRegion = LatLonBox(south: 58.5, west: 19, north: 66, east: 31)
    static let tideGauges = (collection: "opendata_mareograph", parameter: "tw_pt1h_avg")
    static let buoys = (collection: "opendata_buoy", storedQuery: "fmi::observations::wave::simple", parameter: "TWATER")
    /// A buoy's WFS position this close (m) to a listed buoy takes its name and fmisid.
    static let nameMatchDistance = 2_000.0

    /// What a search found: the readings, and notes on a part that failed (the other part's readings are kept).
    public struct Found: Sendable {
        public var observations: [WaterTemperature.Observation]
        public var notes: [String]
    }

    private static let defaultDirectory = TileChunkCache<WaterTemperature.Observation>.defaultDirectory("obs")
    private static let defaultCache = makeCache(directory: defaultDirectory)
    private static let defaultGaugeList = FMIObsMetadata(directory: defaultDirectory, collection: tideGauges.collection)
    private static let defaultBuoyList = FMIObsMetadata(directory: defaultDirectory, collection: buoys.collection)

    let session: URLSession
    let edrBase: String
    let wfsBase: String
    let cache: TileChunkCache<WaterTemperature.Observation>
    let gaugeList: FMIObsMetadata
    let buoyList: FMIObsMetadata
    let now: @Sendable () -> Date
    let retryDelays: [Duration]

    /// Uses the shared cache under `~/Library/Caches/RadarView/obs` unless `cacheDirectory` is given.
    public init(session: URLSession? = nil, cacheDirectory: URL? = nil) {
        if let cacheDirectory {
            self.init(session: session, edrBase: FMIOpenData.edrBase, wfsBase: FMIOpenData.wfsBase, directory: cacheDirectory)
        } else {
            self.init(session: session, edrBase: FMIOpenData.edrBase, wfsBase: FMIOpenData.wfsBase, cache: Self.defaultCache,
                      gaugeList: Self.defaultGaugeList, buoyList: Self.defaultBuoyList)
        }
    }

    /// The cache and the station lists under `directory`.
    init(session: URLSession?, edrBase: String, wfsBase: String, directory: URL?, now: @escaping @Sendable () -> Date = { Date() },
         retryDelays: [Duration] = [.seconds(2), .seconds(6)]) {
        self.init(session: session, edrBase: edrBase, wfsBase: wfsBase, cache: Self.makeCache(directory: directory),
                  gaugeList: FMIObsMetadata(directory: directory, collection: Self.tideGauges.collection),
                  buoyList: FMIObsMetadata(directory: directory, collection: Self.buoys.collection), now: now, retryDelays: retryDelays)
    }

    init(session: URLSession?, edrBase: String, wfsBase: String, cache: TileChunkCache<WaterTemperature.Observation>,
         gaugeList: FMIObsMetadata, buoyList: FMIObsMetadata, now: @escaping @Sendable () -> Date = { Date() },
         retryDelays: [Duration] = [.seconds(2), .seconds(6)]) {
        self.session = session ?? RadarHTTP.session
        self.edrBase = edrBase
        self.wfsBase = wfsBase
        self.cache = cache
        self.gaugeList = gaugeList
        self.buoyList = buoyList
        self.now = now
        self.retryDelays = retryDelays
    }

    static func makeCache(directory: URL?) -> TileChunkCache<WaterTemperature.Observation> {
        TileChunkCache(directory: directory, chunkLength: 6 * 3600, finalAge: 3 * 3600, liveTTL: 600) {
            TileIndex(latitude: $0.latitude, longitude: $0.longitude)
        }
    }

    /// Whether FMI's stations can be near `point` (within `WaterTemperature.maximumDistance` of the served region).
    public static func mayCover(_ point: LatLon) -> Bool {
        let r = servedRegion, margin = WaterTemperature.maximumDistance / 111_000
        return point.latitude >= r.south - margin && point.latitude <= r.north + margin
            && point.longitude >= r.west - 2 * margin && point.longitude <= r.east + 2 * margin
    }

    /// The buoy and tide-gauge readings in `box` with `interval.start ≤ time < interval.end`, named where the station
    /// lists have them. Throws only when both parts fail; a part that fails is a note.
    public func observations(in box: LatLonBox, during interval: DateInterval) async throws -> Found {
        guard interval.duration <= 31 * 86_400 else {
            throw ObservationDataError.invalidRequest("Water temperature interval of \(Int(interval.duration / 86_400)) days is too long: 31 days or less")
        }
        let current = now()
        guard interval.duration > 0, interval.start < current, let area = box.intersection(Self.servedRegion) else {
            return Found(observations: [], notes: [])
        }
        var found: [WaterTemperature.Observation] = []
        var failures: [(part: String, error: any Error)] = []
        do {
            found += await name(try await tideGaugeReadings(in: area, during: interval, now: current), list: gaugeList)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            failures.append(("tide gauges (EDR)", error))
        }
        do {
            found += await name(try await buoyReadings(during: interval, now: current), list: buoyList)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            failures.append(("buoys (WFS)", error))
        }
        if failures.count == 2, let first = failures.first { throw first.error }
        return Found(observations: found.filter { box.contains(latitude: $0.latitude, longitude: $0.longitude)
                                                     && $0.time >= interval.start && $0.time < interval.end },
                     notes: failures.map { "FMI \($0.part) could not be fetched (\($0.error.localizedDescription))" })
    }

    /// The reading nearest to `point` within ±`WaterTemperature.maximumAge` of `time` (nil: none within
    /// `WaterTemperature.maximumDistance`), searched in the box round that distance; and notes on a part that failed.
    public func nearest(to point: LatLon, at time: Date) async throws -> (reading: WaterTemperature.Reading?, notes: [String]) {
        let window = DateInterval(start: time.addingTimeInterval(-WaterTemperature.maximumAge),
                                  end: time.addingTimeInterval(WaterTemperature.maximumAge + 1))
        let box = LatLonBox(centre: point, radiusKm: WaterTemperature.maximumDistance / 1000)
        let found = try await observations(in: box, during: window)
        return (WaterTemperature.nearest(found.observations, to: point, at: time), found.notes)
    }

    /// EDR area queries of the tide gauges' hourly means: one per 6-hour chunk and rectangle of missing tiles.
    private func tideGaugeReadings(in box: LatLonBox, during interval: DateInterval, now current: Date) async throws -> [WaterTemperature.Observation] {
        let session = self.session, base = self.edrBase, retryDelays = self.retryDelays
        let (collection, parameter) = Self.tideGauges
        let groups = try await cache.items(box: box, interval: interval, variant: "water-tw", now: current) { tileBox, chunk in
            guard chunk.start < current else { return [] }
            let polygon = String(format: "POLYGON((%.4f %.4f,%.4f %.4f,%.4f %.4f,%.4f %.4f,%.4f %.4f))",
                                 tileBox.west, tileBox.south, tileBox.east, tileBox.south, tileBox.east, tileBox.north,
                                 tileBox.west, tileBox.north, tileBox.west, tileBox.south)
            let url = try RadarHTTP.url(base + "/collections/\(collection)/area", query: [
                ("coords", polygon), ("datetime", "\(UTC.iso8601(chunk.start))/\(UTC.iso8601(min(chunk.end, current)))"),
                ("parameter-name", parameter), ("f", "CoverageJSON"),
            ])
            let response = try await FMIOpenData.get(url, session: session, accept: "application/vnd.cov+json, application/json",
                                                     retryDelays: retryDelays)
            if response.status == 204 || response.data.isEmpty { return [] }
            return try Self.parseCoverage(response.data, parameter: parameter, kind: .tideGauge)
                .filter { $0.time >= chunk.start && $0.time < chunk.end }
        }
        return Array(groups.joined())
    }

    /// The WFS wave query's TWATER: every buoy, one request per 6-hour chunk (the region is one rectangle of tiles).
    private func buoyReadings(during interval: DateInterval, now current: Date) async throws -> [WaterTemperature.Observation] {
        let session = self.session, base = self.wfsBase, retryDelays = self.retryDelays
        let (_, query, parameter) = Self.buoys
        let groups = try await cache.items(box: Self.servedRegion, interval: interval, variant: "water-buoy", now: current) { _, chunk in
            guard chunk.start < current else { return [] }
            let url = try RadarHTTP.url(base, query: [
                ("service", "WFS"), ("version", "2.0.0"), ("request", "getFeature"), ("storedquery_id", query),
                ("starttime", UTC.iso8601(chunk.start)), ("endtime", UTC.iso8601(min(chunk.end, current))),
                ("parameters", parameter),
            ])
            let response = try await FMIOpenData.get(url, session: session, accept: "application/xml", retryDelays: retryDelays)
            return try FMISimpleFeatureParser.parse(response.data, parameter: parameter, kind: .buoy)
                .filter { $0.time >= chunk.start && $0.time < chunk.end }
        }
        return Array(groups.joined())
    }

    /// `observations` with the fmisid and name of the listed station within `nameMatchDistance` (unchanged when the
    /// list cannot be had: names are a convenience).
    private func name(_ observations: [WaterTemperature.Observation], list: FMIObsMetadata) async -> [WaterTemperature.Observation] {
        guard !observations.isEmpty,
              let locations = try? await list.locations(session: session, baseURL: edrBase, retryDelays: retryDelays, now: now()),
              !locations.isEmpty else { return observations }
        var matched: [String: FMIObsMetadata.Location?] = [:]
        return observations.map { o in
            let key = FMIObsMetadata.coordinateKey(o.latitude, o.longitude)
            let location: FMIObsMetadata.Location?
            if let known = matched[key] {
                location = known
            } else {
                let here = LatLon(latitude: o.latitude, longitude: o.longitude)
                let nearest = locations.map { l in (l, here.distanceAndAzimuth(to: LatLon(latitude: l.latitude, longitude: l.longitude)).distance) }
                    .min { $0.1 < $1.1 }
                location = nearest.flatMap { $0.1 <= Self.nameMatchDistance ? $0.0 : nil }
                matched[key] = location
            }
            var named = o
            named.station = location?.id
            named.name = location?.name
            return named
        }
    }

    /// The readings of an EDR CoverageJSON point-series response for `parameter` (finite values between −5 and 40 °C).
    static func parseCoverage(_ data: Data, parameter: String, kind: WaterTemperature.Kind) throws -> [WaterTemperature.Observation] {
        // The shared reader keys columns by surface parameter: the water temperature column rides under `.temperature`.
        try FMICoverageJSON.series(data, parameters: [parameter: .temperature]).flatMap { series in
            let values = series.values[.temperature] ?? []
            return series.times.indices.compactMap { i -> WaterTemperature.Observation? in
                guard let value = values[safe: i] ?? nil, value.isFinite, value > -5, value < 40 else { return nil }
                return WaterTemperature.Observation(latitude: series.station.latitude, longitude: series.station.longitude,
                                                    time: series.times[i], celsius: value, kind: kind)
            }
        }
    }
}

// MARK: - WFS simple features

/// Reads a WFS simple-feature response (`BsWfs:BsWfsElement`: `gml:pos` "lat lon", `Time`, `ParameterName`,
/// `ParameterValue`), keeping `parameter`'s finite values. An `ExceptionReport` throws with its text.
final class FMISimpleFeatureParser: NSObject, XMLParserDelegate {
    private struct Element {
        var position = "", time = "", name = "", value = ""
    }
    private var elements: [Element] = []
    private var current: Element?
    private var capture: WritableKeyPath<Element, String>?
    private var exceptionTexts: [String] = []
    private var inException = false
    private var exceptionText = ""
    private var sawRoot = false

    static let source = "FMI water temperature"

    static func parse(_ data: Data, parameter: String, kind: WaterTemperature.Kind) throws -> [WaterTemperature.Observation] {
        let delegate = FMISimpleFeatureParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw RadarDataError.malformedListing(source: source, reason: parser.parserError?.localizedDescription ?? "unknown XML error")
        }
        if !delegate.exceptionTexts.isEmpty {
            throw RadarDataError.malformedListing(source: source, reason: "service error: " + delegate.exceptionTexts.joined(separator: " "))
        }
        guard delegate.sawRoot else { throw RadarDataError.malformedListing(source: source, reason: "not a WFS FeatureCollection") }
        return delegate.elements.compactMap { e in
            let pos = e.position.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
            guard e.name.trimmingCharacters(in: .whitespacesAndNewlines) == parameter, pos.count >= 2,
                  abs(pos[0]) <= 90, abs(pos[1]) <= 180,
                  let time = UTC.parseISO8601(e.time.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let value = Double(e.value.trimmingCharacters(in: .whitespacesAndNewlines)), value.isFinite,
                  value > -5, value < 40 else { return nil }
            return WaterTemperature.Observation(latitude: pos[0], longitude: pos[1], time: time, celsius: value, kind: kind)
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        switch elementName {
        case "FeatureCollection": sawRoot = true
        case "BsWfsElement": current = Element()
        case "pos": capture = \.position
        case "Time": capture = \.time
        case "ParameterName": capture = \.name
        case "ParameterValue": capture = \.value
        case "ExceptionText": inException = true; exceptionText = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let capture { current?[keyPath: capture] += string }
        if inException { exceptionText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "pos", "Time", "ParameterName", "ParameterValue": capture = nil
        case "BsWfsElement":
            if let current { elements.append(current) }
            current = nil
        case "ExceptionText":
            inException = false
            let text = exceptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !text.hasPrefix("URI:") { exceptionTexts.append(text) }
        default: break
        }
    }
}
