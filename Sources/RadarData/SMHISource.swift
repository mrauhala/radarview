import Foundation
import RadarModel
import Synchronization

/// Swedish Meteorological and Hydrological Institute radar volumes from the open radar API (no key):
/// `https://opendata-download-radar.smhi.se/api/version/1.0/area/<area>/product/qcvol/YYYY/MM/DD.json`.
///
/// Each of the 12 radars is an "area" (`angelholm`, `hemse`, …) with one product, `qcvol`: the full
/// quality-controlled polar volume (ODIM_H5 2.2 `PVOL`, 10 sweeps, 15 int16 quantities, 13–15 MB). A volume is
/// produced every 5 minutes and is published about 4¾ minutes after its nominal time, but the Varnish cache in
/// front of the API keeps a listing for about 10 minutes (despite `Cache-Control: max-age=10`), so the newest
/// listed volume is typically 5–15 minutes old. Only the last 24 hours are kept, so at most two UTC day
/// listings (about 50 kB each) are ever needed. A day listing gives the file key
/// `radar_<area>_qcvol_YYYYMMDDHHMM` (UTC, also when a `timeZone` is requested) and a dated download link; the
/// product's `latest.h5` link is never used because its name does not identify the volume.
///
/// Fair use: SMHI asks clients not to download the same data repeatedly and to cache within the update cycle.
/// Every day listing is therefore answered from memory until `minimumPollInterval` (5 minutes) has passed
/// since it was fetched, for both `volumes(site:in:)` and `latestVolumes(site:count:)`.
public struct SMHISource: RadarSource {
    public let id = "smhi"
    public let name = "SMHI (Sweden)"
    public let attribution = "Contains data from SMHI (Swedish Meteorological and Hydrological Institute), CC BY 4.0"

    /// Version 1.0 rather than `latest`, so a future API version cannot change the listing format underneath.
    static let defaultBaseURL = "https://opendata-download-radar.smhi.se/api/version/1.0/"
    static let product = "qcvol"
    static let format = "h5"
    /// SMHI keeps the last 24 hours; an hour of slack covers the rolling edge.
    static let archiveDepth: TimeInterval = 25 * 3600

    /// ODIM node id → SMHI area key.
    static let areaKeys: [String: String] = [
        "seang": "angelholm", "seatv": "atvidaberg", "sebaa": "balsta", "sehem": "hemse",
        "sehuv": "hudiksvall", "sekaa": "karlskrona", "sekrn": "kiruna", "selek": "leksand",
        "sella": "lulea", "seoer": "ornskoldsvik", "seosd": "ostersund", "sevax": "vara",
    ]

    /// Node ids, names, positions and antenna heights as written in the files' root `what/source` and `where`.
    public static let siteTable: [RadarSite] = [
        RadarSite(id: "sekrn", name: "Kiruna", latitude: 67.7088, longitude: 20.6178, height: 647),
        RadarSite(id: "sella", name: "Luleå", latitude: 65.4309, longitude: 21.8650, height: 69),
        RadarSite(id: "seoer", name: "Örnsköldsvik", latitude: 63.6395, longitude: 18.4019, height: 522),
        RadarSite(id: "seosd", name: "Östersund", latitude: 63.2951, longitude: 14.7591, height: 466),
        RadarSite(id: "sehuv", name: "Hudiksvall", latitude: 61.5771, longitude: 16.7144, height: 389),
        RadarSite(id: "selek", name: "Leksand", latitude: 60.7230, longitude: 14.8776, height: 457),
        RadarSite(id: "sebaa", name: "Bålsta", latitude: 59.6110, longitude: 17.5833, height: 83),
        RadarSite(id: "sevax", name: "Vara", latitude: 58.2556, longitude: 12.8260, height: 164),
        RadarSite(id: "seatv", name: "Åtvidaberg", latitude: 58.1059, longitude: 15.9365, height: 222),
        RadarSite(id: "sehem", name: "Hemse", latitude: 57.3035, longitude: 18.4001, height: 85),
        RadarSite(id: "seang", name: "Ängelholm", latitude: 56.3675, longitude: 12.8517, height: 209),
        RadarSite(id: "sekaa", name: "Karlskrona", latitude: 56.2955, longitude: 15.6102, height: 132),
    ]

    let session: URLSession
    /// API version URL with a trailing slash; `area/...` is appended to it.
    let baseURL: String
    /// Minimum time between requests for the same day listing.
    let minimumPollInterval: TimeInterval
    let now: @Sendable () -> Date
    private let listingCache = SMHIListingCache()

    public init(session: URLSession? = nil) {
        self.init(session: session, baseURL: Self.defaultBaseURL, minimumPollInterval: 5 * 60)
    }

    init(session: URLSession?, baseURL: String, minimumPollInterval: TimeInterval,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session ?? RadarHTTP.session
        self.baseURL = baseURL.hasSuffix("/") ? baseURL : baseURL + "/"
        self.minimumPollInterval = minimumPollInterval
        self.now = now
    }

    public func sites() async throws -> [RadarSite] { Self.siteTable }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let area = try Self.areaKey(for: site.id)
        let now = self.now()
        // Only days inside the archive window are listed; older days are always empty.
        let start = max(interval.start, now.addingTimeInterval(-Self.archiveDepth))
        let end = min(interval.end, now.addingTimeInterval(600))
        guard start <= end else { return [] }
        let days = FMISource.utcDays(covering: DateInterval(start: start, end: end))
        var collected: [VolumeReference] = []
        try await withThrowingTaskGroup(of: [VolumeReference].self) { group in
            for day in days {
                group.addTask { try await self.listDay(day, area: area, now: now) }
            }
            for try await references in group { collected += references }
        }
        return Self.sortedUnique(collected.filter { interval.contains($0.nominalTime) })
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let area = try Self.areaKey(for: site.id)
        let now = self.now()
        let today = UTC.startOfDay(now)
        var collected = try await listDay(today, area: area, now: now)
        // Early in the UTC day (or for a long count) the rest of the 24-hour archive is in yesterday's listing.
        if collected.count < count, let yesterday = UTC.calendar.date(byAdding: .day, value: -1, to: today) {
            collected += try await listDay(yesterday, area: area, now: now)
        }
        return Array(Self.sortedUnique(collected).suffix(count))
    }

    // MARK: - Requests

    /// The day listing URL, e.g. `.../area/hemse/product/qcvol/2026/12/08.json`.
    func dayURL(_ day: Date, area: String) throws -> URL {
        try RadarHTTP.url("\(baseURL)area/\(area)/product/\(Self.product)/\(UTC.dayPath(day)).json", query: [])
    }

    /// All volumes of one area on one UTC day, from memory if fetched less than `minimumPollInterval` ago.
    func listDay(_ day: Date, area: String, now: Date) async throws -> [VolumeReference] {
        let url = try dayURL(day, area: area)
        let key = url.absoluteString
        if let cached = listingCache.lookup(key, now: now, interval: minimumPollInterval) { return cached }
        try Task.checkCancellation()
        let data = try await RadarHTTP.get(url, session: session, accept: "application/json")
        let references = try Self.parseDay(data, area: area)
        listingCache.store(key, references: references, at: now, interval: minimumPollInterval)
        return references
    }

    static func areaKey(for siteID: String) throws -> String {
        guard let area = areaKeys[siteID] else { throw RadarDataError.unknownSite(source: "SMHI", siteID: siteID) }
        return area
    }

    // MARK: - Listing JSON

    private struct DayListing: Decodable {
        var files: [Lossy<File>]

        private enum CodingKeys: String, CodingKey { case files }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // A day without data says `"files": []`; a document without the key is not a day listing.
            guard container.contains(.files) else {
                throw DecodingError.keyNotFound(CodingKeys.files, .init(codingPath: [], debugDescription: "no files"))
            }
            files = try container.decodeIfPresent([Lossy<File>].self, forKey: .files) ?? []
        }
    }

    /// Decodes a value, or nil if this one element is malformed, so one bad entry does not sink the listing.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    private struct File: Decodable {
        var key: String
        var formats: [Lossy<Format>]?
    }

    private struct Format: Decodable {
        var key: String
        var link: String
    }

    /// Parses one day listing. Entries are skipped unless the key is `radar_<area>_qcvol_<YYYYMMDDHHMM>` for
    /// this area and an `h5` format links over https to the dated file named after the key.
    static func parseDay(_ data: Data, area: String) throws -> [VolumeReference] {
        let listing: DayListing
        do {
            listing = try JSONDecoder().decode(DayListing.self, from: data)
        } catch {
            throw RadarDataError.malformedListing(source: "SMHI", reason: String(describing: error))
        }
        guard let siteID = areaKeys.first(where: { $0.value == area })?.key else {
            throw RadarDataError.unknownSite(source: "SMHI", siteID: area)
        }
        var references: [VolumeReference] = []
        for case let file? in listing.files.map(\.value) {
            guard let parsed = parseFileKey(file.key), parsed.area == area, parsed.product == product,
                  let link = file.formats?.lazy.compactMap(\.value).first(where: { $0.key.lowercased() == format })?.link,
                  let url = URL(string: link), url.scheme == "https",
                  url.lastPathComponent == "\(file.key).\(format)" else { continue }
            references.append(VolumeReference(sourceID: "smhi", siteID: siteID, nominalTime: parsed.nominalTime,
                                              url: url, byteCount: nil, label: ""))
        }
        return references
    }

    /// Parses `radar_<area>_<product>_<YYYYMMDDHHMM>` (UTC).
    static func parseFileKey(_ key: String) -> (area: String, product: String, nominalTime: Date)? {
        let fields = key.split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == "radar",
              FMISource.isSiteID(fields[1]), FMISource.isSiteID(fields[2]),
              let time = UTC.date(compact: fields[3]) else { return nil }
        return (String(fields[1]), String(fields[2]), time)
    }

    static func sortedUnique(_ references: [VolumeReference]) -> [VolumeReference] {
        FMISource.sortedUnique(references)
    }
}

/// Day listings by URL, kept for the fair-use interval.
private final class SMHIListingCache: Sendable {
    private struct Entry {
        var references: [VolumeReference]
        var fetched: Date
    }
    private let entries = Mutex<[String: Entry]>([:])

    func lookup(_ key: String, now: Date, interval: TimeInterval) -> [VolumeReference]? {
        entries.withLock { entries in
            guard let entry = entries[key], now >= entry.fetched,
                  now.timeIntervalSince(entry.fetched) < interval else { return nil }
            return entry.references
        }
    }

    func store(_ key: String, references: [VolumeReference], at date: Date, interval: TimeInterval) {
        entries.withLock { entries in
            entries = entries.filter { date.timeIntervalSince($0.value.fetched) < interval }
            entries[key] = Entry(references: references, fetched: date)
        }
    }
}
