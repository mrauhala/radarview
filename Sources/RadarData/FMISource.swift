import Foundation
import RadarModel

/// Finnish Meteorological Institute radar volumes on the anonymous S3 bucket
/// `fmi-opendata-radar-volume-hdf5` (eu-west-1).
///
/// Keys look like `2026/12/08/fivih/202612081810_fivih_PVOL.h5`. A volume is produced every 5 minutes and the
/// object appears about 5¾ minutes after its nominal time; objects are 16–25 MB. The archive goes back to 2007.
/// S3 has no fair-use limit, but polling more often than every 30 s near the expected arrival gains nothing.
public struct FMISource: RadarSource {
    public let id = "fmi"
    public let name = "FMI (Finland)"
    public let attribution = "Finnish Meteorological Institute open data, CC BY 4.0"

    static let defaultBucketURL = "https://fmi-opendata-radar-volume-hdf5.s3.eu-west-1.amazonaws.com/"
    /// Volumes per UTC day at the 5-minute cadence.
    static let volumesPerDay = 288
    /// How many UTC days `latestVolumes` looks back at most.
    static let maximumLookbackDays = 14
    /// Concurrent day listings in `volumes(site:in:)`.
    static let listingConcurrency = 4

    let session: URLSession
    /// Virtual-hosted bucket URL with a trailing slash; keys are appended to it.
    let bucketURL: String

    public init(session: URLSession? = nil) {
        self.init(session: session, bucketURL: Self.defaultBucketURL)
    }

    init(session: URLSession?, bucketURL: String) {
        self.session = session ?? RadarHTTP.session
        self.bucketURL = bucketURL.hasSuffix("/") ? bucketURL : bucketURL + "/"
    }

    public static let siteTable: [RadarSite] = [
        RadarSite(id: "fianj", name: "Anjalankoski", latitude: 60.904, longitude: 27.108, height: 0),
        RadarSite(id: "fikuo", name: "Kuopio", latitude: 62.863, longitude: 27.381, height: 0),
        RadarSite(id: "fikor", name: "Korpo", latitude: 60.128, longitude: 21.643, height: 0),
        RadarSite(id: "fiuta", name: "Utajärvi", latitude: 64.775, longitude: 26.319, height: 0),
        RadarSite(id: "filuo", name: "Luosto", latitude: 67.139, longitude: 26.897, height: 0),
        RadarSite(id: "fivim", name: "Vimpeli", latitude: 63.105, longitude: 23.821, height: 0),
        RadarSite(id: "fikes", name: "Kesälahti", latitude: 61.907, longitude: 29.798, height: 0),
        RadarSite(id: "fipet", name: "Petäjävesi", latitude: 62.305, longitude: 25.440, height: 0),
        RadarSite(id: "finur", name: "Nurmes", latitude: 63.838, longitude: 29.449, height: 0),
        RadarSite(id: "fivih", name: "Vihti", latitude: 60.556, longitude: 24.496, height: 0),
        RadarSite(id: "fikan", name: "Kankaanpää", latitude: 61.811, longitude: 22.502, height: 0),
        RadarSite(id: "fikau", name: "Kaunispää", latitude: 68.434, longitude: 27.444, height: 0),
    ]

    public func sites() async throws -> [RadarSite] { Self.siteTable }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let siteID = try Self.validated(site.id)
        let days = Self.utcDays(covering: interval)
        var collected: [VolumeReference] = []
        // List a few days at a time; each day is one (rarely two) ListObjectsV2 pages.
        var start = 0
        while start < days.count {
            let batch = days[start..<min(start + Self.listingConcurrency, days.count)]
            try await withThrowingTaskGroup(of: [VolumeReference].self) { group in
                for day in batch {
                    group.addTask { try await self.listDay(day, siteID: siteID) }
                }
                for try await references in group { collected += references }
            }
            start += Self.listingConcurrency
        }
        return Self.sortedUnique(collected.filter { interval.contains($0.nominalTime) })
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let siteID = try Self.validated(site.id)
        let lookback = min(Self.maximumLookbackDays, count / Self.volumesPerDay + 2)
        var day = UTC.startOfDay(Date())
        var collected: [VolumeReference] = []
        for _ in 0..<lookback {
            collected += try await listDay(day, siteID: siteID)
            if collected.count >= count { break }
            guard let previous = UTC.calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return Array(Self.sortedUnique(collected).suffix(count))
    }

    // MARK: - Listing

    /// Volumes with a nominal time after `time`: one small `start-after` listing per UTC day from `time`'s day
    /// to today (one request for a live poll instead of the whole day's 288 keys).
    public func volumes(site: RadarSite, after time: Date) async throws -> [VolumeReference] {
        let siteID = try Self.validated(site.id)
        var collected: [VolumeReference] = []
        for day in Self.utcDays(covering: DateInterval(start: time, end: max(time, Date()))) {
            let startAfter = day <= time ? "\(UTC.dayPath(day))/\(siteID)/\(Self.stamp(time))_\(siteID)_PVOL.h5" : nil
            collected += try await listDay(day, siteID: siteID, startAfter: startAfter)
        }
        return Self.sortedUnique(collected.filter { $0.nominalTime > time })
    }

    /// "YYYYMMDDHHMM" (UTC).
    static func stamp(_ date: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// All volumes of one site on one UTC day (after the key `startAfter`, if given).
    func listDay(_ day: Date, siteID: String, startAfter: String? = nil) async throws -> [VolumeReference] {
        let prefix = "\(UTC.dayPath(day))/\(siteID)/"
        var references: [VolumeReference] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", prefix)]
            if let token { query.append(("continuation-token", token)) } else if let startAfter {
                query.append(("start-after", startAfter))
            }
            let url = try RadarHTTP.url(bucketURL, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/xml")
            let page = try S3ListingParser.parse(data)
            for object in page.objects {
                if let reference = Self.reference(forKey: object.key, size: object.size, bucketURL: bucketURL),
                   reference.siteID == siteID {
                    references.append(reference)
                }
            }
            pages += 1
            // Guard against a server that keeps saying "truncated" without a new token.
            guard page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token,
                  pages < 100 else { break }
            token = next
        } while true
        return references
    }

    /// The volume reference for an S3 key, or nil if the key is not a `<YYYYMMDDHHMM>_<site>_PVOL.h5` volume.
    static func reference(forKey key: String, size: Int?, bucketURL: String = defaultBucketURL) -> VolumeReference? {
        guard let parsed = parseKey(key),
              let url = URL(string: bucketURL + key) else { return nil }
        return VolumeReference(sourceID: "fmi", siteID: parsed.siteID, nominalTime: parsed.nominalTime,
                               url: url, byteCount: size, label: "")
    }

    /// Parses `YYYY/MM/DD/<site>/YYYYMMDDHHMM_<site>_PVOL.h5`, checking that the folders agree with the filename.
    static func parseKey(_ key: String) -> (siteID: String, nominalTime: Date)? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return nil }
        guard let (siteID, nominalTime) = parseFilename(parts[4]) else { return nil }
        let datePart = "\(parts[0])\(parts[1])\(parts[2])"
        guard parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts[3] == siteID,
              datePart == UTC.dayPath(nominalTime).replacingOccurrences(of: "/", with: "") else { return nil }
        return (siteID, nominalTime)
    }

    /// Parses `YYYYMMDDHHMM_<site>_PVOL.h5`.
    static func parseFilename(_ name: some StringProtocol) -> (siteID: String, nominalTime: Date)? {
        let fields = name.split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[2] == "PVOL.h5",
              let time = UTC.date(compact: fields[0]),
              isSiteID(fields[1]) else { return nil }
        return (String(fields[1]), time)
    }

    static func isSiteID(_ text: some StringProtocol) -> Bool {
        !text.isEmpty && text.count <= 16 && text.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) }
    }

    static func validated(_ siteID: String) throws -> String {
        guard isSiteID(siteID) else { throw RadarDataError.unknownSite(source: "FMI", siteID: siteID) }
        return siteID
    }

    /// Start of every UTC day that overlaps `interval`.
    static func utcDays(covering interval: DateInterval) -> [Date] {
        var days: [Date] = []
        var day = UTC.startOfDay(interval.start)
        while day <= interval.end, days.count < 366 * 20 {
            days.append(day)
            guard let next = UTC.calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return days
    }

    static func sortedUnique(_ references: [VolumeReference]) -> [VolumeReference] {
        var seen = Set<String>()
        return references.sorted { ($0.nominalTime, $0.id) < ($1.nominalTime, $1.id) }
            .filter { seen.insert($0.id).inserted }
    }
}

// MARK: - S3 ListObjectsV2 XML

struct S3ListingPage: Sendable, Equatable {
    struct Object: Sendable, Equatable {
        var key: String
        var size: Int?
        var lastModified: String?
        var etag: String?
    }
    var objects: [Object] = []
    /// `<CommonPrefixes><Prefix>` of a listing with a delimiter ("sub-directories"), verbatim.
    var commonPrefixes: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?
}

/// Parses a ListObjectsV2 response (`<ListBucketResult>`) with XMLParser.
final class S3ListingParser: NSObject, XMLParserDelegate {
    private var page = S3ListingPage()
    private var path: [String] = []
    private var text = ""
    private var current: S3ListingPage.Object?
    private var sawRoot = false
    private var errorCode: String?

    static func parse(_ data: Data, source: String = "FMI S3") throws -> S3ListingPage {
        let delegate = S3ListingParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true   // element names without the S3 namespace prefix
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "unknown XML error"
            throw RadarDataError.malformedListing(source: source, reason: reason)
        }
        if let code = delegate.errorCode {
            throw RadarDataError.malformedListing(source: source, reason: "S3 error \(code)")
        }
        guard delegate.sawRoot else {
            throw RadarDataError.malformedListing(source: source, reason: "no ListBucketResult element")
        }
        return delegate.page
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(elementName)
        text = ""
        if path.count == 1, elementName == "ListBucketResult" { sawRoot = true }
        if path == ["ListBucketResult", "Contents"] { current = S3ListingPage.Object(key: "") }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch path {
        case ["ListBucketResult", "IsTruncated"]:
            page.isTruncated = value.lowercased() == "true"
        case ["ListBucketResult", "NextContinuationToken"]:
            page.nextContinuationToken = value
        case ["ListBucketResult", "Contents", "Key"]:
            current?.key = text   // keys are taken verbatim
        case ["ListBucketResult", "Contents", "Size"]:
            current?.size = Int(value)
        case ["ListBucketResult", "Contents", "LastModified"]:
            current?.lastModified = value
        case ["ListBucketResult", "Contents", "ETag"]:
            current?.etag = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        case ["ListBucketResult", "Contents"]:
            if let current, !current.key.isEmpty { page.objects.append(current) }
            current = nil
        case ["ListBucketResult", "CommonPrefixes", "Prefix"]:
            if !text.isEmpty { page.commonPrefixes.append(text) }
        case ["Error", "Code"]:
            errorCode = value
        default:
            break
        }
        path.removeLast()
        text = ""
    }
}
