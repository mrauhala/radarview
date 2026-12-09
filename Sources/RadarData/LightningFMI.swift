import Foundation
import RadarCore

/// FMI lightning from the open-data WFS stored query `fmi::observations::lightning::multipointcoverage`
/// (the NORDLIS network: FMI's sensors with Nordic and Baltic partners).
///
/// Service facts (checked against the live service 2026-12-09):
/// - Fields: `multiplicity`, `peak_current` (kA, signed), `cloud_indicator` (0 = cloud-to-ground, 1 = cloud pulse;
///   only indicator-0 records carry multiplicities above 1, as ground flashes do), `ellipse_major` (location
///   accuracy; the metadata says "m" but the values, 0.1–10, are km as in Vaisala's UALF).
/// - At most 168 hours per request ("Too long time interval requested! No more than 168.000000 hours allowed.");
///   no bbox size limit was hit with all of Europe. Requests are paced under FMI's published limits (20 000 per day,
///   600 per 5 minutes; see `FMIOpenData`).
/// - Archive: data back to at least July 1998 (ground strokes only until about 2005); a July 1995 week returns
///   nothing. The EDR `flash` collection holds only the last 24 hours, so the WFS is used throughout.
/// - Served region: strokes come back for about 50–72 N, 5 W–42 E; detection is best over Finland and its
///   surroundings (`coreRegion`).
///
/// Requests go per 6-hour UTC chunk and per rectangle of 1° × 2° cache tiles (see `TileChunkCache`), cached under
/// `~/Library/Caches/RadarView/lightning/fmi/`.
public struct FMILightningSource: LightningSource {
    /// Shares the in-memory cache across the app.
    public static let shared = FMILightningSource()

    public let id = "fmi"
    public let name = "FMI lightning (NORDLIS)"
    public let attribution = "Lightning: FMI open data (CC BY 4.0)"
    public let servedRegion = LatLonBox(south: 50, west: -5, north: 72, east: 42)
    public let coreRegion = LatLonBox(south: 58.5, west: 17, north: 71, east: 33)
    static let coreName = "Finland and surroundings (58.5–71 N, 17–33 E)"
    public var retention: SourceRetention {
        SourceRetention(kind: .archive(since: SourceCatalog.utc(1998, 1, 1)),
                        summary: "Archive from 1998 (ground strokes only until about 2005)",
                        publicationDelay: "strokes appear within minutes")
    }

    static let storedQuery = "fmi::observations::lightning::multipointcoverage"
    static let parameters = "multiplicity,peak_current,cloud_indicator,ellipse_major"
    /// Longest interval one call accepts (31 days is 124 chunk requests).
    static let maximumInterval: TimeInterval = 31 * 86_400

    private static let defaultCache = makeCache(directory: TileChunkCache<CachedStroke>.defaultDirectory("lightning"))

    let session: URLSession
    let baseURL: String
    let cache: TileChunkCache<CachedStroke>
    let now: @Sendable () -> Date
    let retryDelays: [Duration]

    /// Uses the shared cache under `~/Library/Caches/RadarView/lightning` unless `cacheDirectory` is given.
    public init(session: URLSession? = nil, cacheDirectory: URL? = nil) {
        self.init(session: session, baseURL: FMIOpenData.wfsBase,
                  cache: cacheDirectory.map { Self.makeCache(directory: $0) } ?? Self.defaultCache)
    }

    init(session: URLSession?, baseURL: String, cache: TileChunkCache<CachedStroke>,
         now: @escaping @Sendable () -> Date = { Date() }, retryDelays: [Duration] = [.seconds(2), .seconds(6)]) {
        self.session = session ?? RadarHTTP.session
        self.baseURL = baseURL
        self.cache = cache
        self.now = now
        self.retryDelays = retryDelays
    }

    static func makeCache(directory: URL?) -> TileChunkCache<CachedStroke> {
        TileChunkCache(directory: directory, chunkLength: 6 * 3600, finalAge: 3600, liveTTL: 60) {
            TileIndex(latitude: $0.stroke.latitude, longitude: $0.stroke.longitude)
        }
    }

    public func coverage(of box: LatLonBox) -> ObservationCoverage {
        ObservationCoverage.assess(box, served: servedRegion, core: coreRegion, provider: "FMI lightning",
                                   coreName: Self.coreName)
    }

    public func strokes(in box: LatLonBox, during interval: DateInterval) async throws -> LightningData {
        guard box.isValid else { throw ObservationDataError.invalidRequest("Invalid area \(box): latitudes must be within ±90 and longitudes within ±180") }
        guard interval.duration <= Self.maximumInterval else {
            throw ObservationDataError.invalidRequest("Lightning interval of \(Int(interval.duration / 86_400)) days is too long: ask for 31 days or less per call")
        }
        let coverage = coverage(of: box)
        func result(_ strokes: [LightningStroke]) -> LightningData {
            LightningData(sourceID: id, attribution: attribution, box: box, interval: interval, coverage: coverage, strokes: strokes)
        }
        guard coverage.hasData, interval.duration > 0, let served = box.intersection(servedRegion) else { return result([]) }
        let current = now()
        // Nothing to ask for in the future.
        guard interval.start < current else { return result([]) }

        let session = self.session, baseURL = self.baseURL, retryDelays = self.retryDelays
        let groups = try await cache.items(box: served, interval: interval, variant: "fmi", now: current) { tileBox, chunk in
            guard chunk.start < current else { return [] }   // a chunk that has not started yet
            let end = min(chunk.end, current)
            let url = try RadarHTTP.url(baseURL, query: [
                ("service", "WFS"), ("version", "2.0.0"), ("request", "getFeature"),
                ("storedquery_id", Self.storedQuery),
                ("bbox", String(format: "%.4f,%.4f,%.4f,%.4f", tileBox.west, tileBox.south, tileBox.east, tileBox.north)),
                ("starttime", UTC.iso8601(chunk.start)), ("endtime", UTC.iso8601(end)),
                ("parameters", Self.parameters),
            ])
            let response = try await FMIOpenData.get(url, session: session, accept: "application/xml", retryDelays: retryDelays)
            let strokes = try await Self.parse(response.data)
            return strokes.filter { $0.time >= chunk.start && $0.time < chunk.end }.map(CachedStroke.init)
        }
        return result(groups.joined().map(\.stroke))
    }

    @concurrent
    static func parse(_ data: Data) async throws -> [LightningStroke] {
        try FMILightningParser.parse(data)
    }
}

/// A stroke in the cache's compact form: `[time, lat, lon, kA, multiplicity, cloud indicator, accuracy km]`,
/// with null for a missing current and -1 for a missing multiplicity or accuracy.
struct CachedStroke: Codable, Sendable {
    var stroke: LightningStroke

    init(_ stroke: LightningStroke) { self.stroke = stroke }

    init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        let time = try c.decode(Double.self), lat = try c.decode(Double.self), lon = try c.decode(Double.self)
        let current: Double? = try c.decodeNil() ? nil : c.decode(Double.self)
        let multiplicity = try c.decode(Int.self), indicator = try c.decode(Int.self)
        let accuracy = try c.decode(Double.self)
        stroke = LightningStroke(time: Date(timeIntervalSince1970: time), latitude: lat, longitude: lon, peakCurrent: current,
                                 multiplicity: multiplicity >= 0 ? multiplicity : nil, isCloudToGround: indicator == 0,
                                 locationAccuracyKm: accuracy >= 0 ? accuracy : nil)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(stroke.time.timeIntervalSince1970)
        try c.encode(stroke.latitude)
        try c.encode(stroke.longitude)
        try c.encode(stroke.peakCurrent.flatMap { $0.isFinite ? $0 : nil })
        try c.encode(stroke.multiplicity ?? -1)
        try c.encode(stroke.isCloudToGround ? 0 : 1)
        try c.encode(stroke.locationAccuracyKm.flatMap { $0.isFinite ? $0 : nil } ?? -1)
    }
}

// MARK: - WFS multipointcoverage XML

/// Reads a WFS `multipointcoverage` response: per `wfs:member`, the `gmlcov:positions` block (lat lon unixtime
/// triplets; `srsDimension` honoured), the `gml:doubleOrNilReasonTupleList` values block (one tuple per position)
/// and the `swe:field` names of the range type, which come after the values. `NaN` values read as missing; a
/// position without a valid time or location is skipped. An `ExceptionReport` throws with its text.
final class FMILightningParser: NSObject, XMLParserDelegate {
    fileprivate struct Member {
        var positions = ""
        var values = ""
        var fields: [String] = []
        var dimension = 3
    }
    private var members: [Member] = []
    private var current: Member?
    private var capture: WritableKeyPath<Member, String>?
    private var exceptionTexts: [String] = []
    private var inException = false
    private var exceptionText = ""
    private var sawRoot = false

    static let source = "FMI lightning"

    static func parse(_ data: Data) throws -> [LightningStroke] {
        let delegate = FMILightningParser()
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
        guard delegate.sawRoot else {
            throw RadarDataError.malformedListing(source: source, reason: "not a WFS FeatureCollection")
        }
        var strokes: [LightningStroke] = []
        for member in delegate.members { strokes += try member.strokes() }
        return strokes
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        switch elementName {
        case "FeatureCollection": sawRoot = true
        case "member": current = Member()
        case "SimpleMultiPoint":
            if let text = attributes["srsDimension"], let dimension = Int(text), dimension >= 3 { current?.dimension = dimension }
        case "positions": capture = \.positions
        case "doubleOrNilReasonTupleList": capture = \.values
        case "field": if let name = attributes["name"] { current?.fields.append(name) }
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
        case "positions", "doubleOrNilReasonTupleList": capture = nil
        case "member":
            if let current { members.append(current) }
            current = nil
        case "ExceptionText":
            inException = false
            let text = exceptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !text.hasPrefix("URI:") { exceptionTexts.append(text) }
        default: break
        }
    }
}

extension FMILightningParser.Member {
    func strokes() throws -> [LightningStroke] {
        let source = FMILightningParser.source
        let positions = Self.numbers(positions)
        let values = Self.numbers(values)
        guard !positions.isEmpty else { return [] }
        guard positions.count % dimension == 0 else {
            throw RadarDataError.malformedListing(source: source, reason: "\(positions.count) position numbers are not \(dimension)-tuples")
        }
        let count = positions.count / dimension
        let width = fields.isEmpty ? (values.count / count) : fields.count
        guard width > 0, values.count == count * width else {
            throw RadarDataError.malformedListing(source: source, reason: "\(values.count) values for \(count) strokes × \(width) fields")
        }
        func column(_ name: String) -> Int? { fields.firstIndex(of: name) }
        // Without field names, assume the requested order.
        let names = ["multiplicity", "peak_current", "cloud_indicator", "ellipse_major"]
        let iMult = fields.isEmpty ? 0 : column(names[0])
        let iCurrent = fields.isEmpty ? 1 : column(names[1])
        let iCloud = fields.isEmpty ? 2 : column(names[2])
        let iEllipse = fields.isEmpty ? (width > 3 ? 3 : nil) : column(names[3])
        guard let iCloud, iCloud < width else {
            throw RadarDataError.malformedListing(source: source, reason: "no cloud_indicator field (fields: \(fields.joined(separator: ", ")))")
        }
        var strokes: [LightningStroke] = []
        strokes.reserveCapacity(count)
        for k in 0..<count {
            let lat = positions[k * dimension], lon = positions[k * dimension + 1], time = positions[k * dimension + 2]
            guard lat.isFinite, lon.isFinite, time.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { continue }
            func value(_ index: Int?) -> Double? {
                guard let index, index < width else { return nil }
                let v = values[k * width + index]
                return v.isFinite ? v : nil
            }
            // From the network: a multiplicity outside 0…1000 (or 1e20) is missing, not a trap in Int(_:).
            let multiplicity = value(iMult).flatMap { $0 >= 0 && $0 <= 1000 ? Int(exactly: $0.rounded()) : nil }
            strokes.append(LightningStroke(time: Date(timeIntervalSince1970: time), latitude: lat, longitude: lon,
                                           peakCurrent: value(iCurrent), multiplicity: multiplicity,
                                           isCloudToGround: value(iCloud).map { $0.rounded() == 0 } ?? false,
                                           locationAccuracyKm: value(iEllipse)))
        }
        return strokes
    }

    /// Whitespace-separated numbers; "NaN" and anything unreadable become NaN.
    static func numbers(_ text: String) -> [Double] {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }).map { Double($0) ?? .nan }
    }
}
