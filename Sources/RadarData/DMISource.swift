import Foundation
import RadarModel
import Synchronization

/// Danish Meteorological Institute radar volumes from the open STAC API (no key):
/// `https://opendataapi.dmi.dk/v1/radardata/collections/volume/items`.
///
/// Five radars produce a volume every 5 minutes, alternating "fullRange" (240 km, at :00, :10, …) and "doppler"
/// (120 km, at :05, :15, …); the scan type is in `VolumeReference.label`. Files are about 0.85 MB and appear
/// 8–13 minutes after nominal time; the archive holds 180 days.
///
/// Fair use: DMI asks clients not to poll faster than the update cycle. `latestVolumes` therefore answers
/// repeated calls for the same site from memory until `minimumPollInterval` (5 minutes) has passed since the
/// last request, so a UI timer cannot hammer the API.
public struct DMISource: RadarSource {
    public let id = "dmi"
    public let name = "DMI (Denmark)"
    public let attribution = "Contains data from DMI (Danish Meteorological Institute), CC BY 4.0"

    static let defaultItemsURL = "https://opendataapi.dmi.dk/v1/radardata/collections/volume/items"
    static let pageLimit = 1000

    /// ODIM node id → DMI stationId (WMO number).
    static let stationIDs: [String: String] = [
        "dkrom": "60960", "dksin": "06036", "dkbor": "06194", "dkste": "06177", "dksam": "06133",
    ]

    public static let siteTable: [RadarSite] = [
        RadarSite(id: "dkrom", name: "Rømø", latitude: 55.1726, longitude: 8.5505, height: 0),
        RadarSite(id: "dksin", name: "Sindal", latitude: 57.4888, longitude: 10.1351, height: 0),
        RadarSite(id: "dkbor", name: "Bornholm", latitude: 55.1128, longitude: 14.8875, height: 0),
        RadarSite(id: "dkste", name: "Stevns", latitude: 55.3256, longitude: 12.4482, height: 0),
        RadarSite(id: "dksam", name: "Samsø", latitude: 55.8120, longitude: 10.5855, height: 0),
    ]

    let session: URLSession
    let itemsURL: String
    /// Minimum time between `latestVolumes` requests for one site.
    let minimumPollInterval: TimeInterval
    private let latestCache = LatestCache()

    public init(session: URLSession? = nil) {
        self.init(session: session, itemsURL: Self.defaultItemsURL, minimumPollInterval: 5 * 60)
    }

    init(session: URLSession?, itemsURL: String, minimumPollInterval: TimeInterval) {
        self.session = session ?? RadarHTTP.session
        self.itemsURL = itemsURL
        self.minimumPollInterval = minimumPollInterval
    }

    public func sites() async throws -> [RadarSite] { Self.siteTable }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let station = try Self.stationID(for: site.id)
        let datetime = "\(UTC.iso8601(interval.start))/\(UTC.iso8601(interval.end))"
        let references = try await fetch(station: station, siteID: site.id, datetime: datetime, maximum: nil)
        return Self.sortedUnique(references.filter { interval.contains($0.nominalTime) })
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let station = try Self.stationID(for: site.id)
        let now = Date()
        if let cached = latestCache.lookup(site: site.id, count: count, now: now, interval: minimumPollInterval) {
            return cached
        }
        let references = try await fetch(station: station, siteID: site.id, datetime: nil, maximum: count)
        let result = Array(Self.sortedUnique(references).suffix(count))
        latestCache.store(site: site.id, references: result, at: now)
        return result
    }

    // MARK: - Requests

    /// Pages through `items` newest first. Paging is offset-based and the `next` link is always present, so the
    /// loop ends when a page comes back short (or `maximum` items have been collected).
    func fetch(station: String, siteID: String, datetime: String?, maximum: Int?) async throws -> [VolumeReference] {
        var references: [VolumeReference] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let limit = min(Self.pageLimit, maximum.map { $0 - references.count } ?? Self.pageLimit)
            guard limit > 0 else { break }
            var query = [("stationId", station)]
            if let datetime { query.append(("datetime", datetime)) }
            query += [("limit", String(limit)), ("sortorder", "datetime,DESC")]
            if offset > 0 { query.append(("offset", String(offset))) }
            let url = try RadarHTTP.url(itemsURL, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/geo+json")
            let page = try Self.parseItems(data, siteID: siteID)
            references += page.references
            offset += page.returned
            if page.returned < limit || page.returned == 0 || offset > 500_000 { break }
        }
        return references
    }

    static func stationID(for siteID: String) throws -> String {
        guard let station = stationIDs[siteID] else {
            throw RadarDataError.unknownSite(source: "DMI", siteID: siteID)
        }
        return station
    }

    // MARK: - STAC JSON

    struct ItemsPage: Sendable {
        var references: [VolumeReference]
        /// Number of features the server returned (including any skipped as unusable).
        var returned: Int
    }

    private struct FeatureCollection: Decodable {
        var features: [Lossy<Feature>]
        var numberReturned: Int?
    }

    /// Decodes a value, or nil if this one element is malformed, so one bad feature does not sink the page.
    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    private struct Feature: Decodable {
        var properties: Properties
        var href: String?

        private enum CodingKeys: String, CodingKey { case properties, asset, assets }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            properties = try container.decode(Properties.self, forKey: .properties)
            // DMI uses a single `asset` object; tolerate the standard STAC `assets` spelling as well.
            let asset = (try? container.decodeIfPresent(Asset.self, forKey: .asset))
                ?? (try? container.decodeIfPresent(Asset.self, forKey: .assets))
            href = asset?.data?.href
        }
    }

    private struct Properties: Decodable {
        var datetime: String
        var scanType: String?
        var stationId: String?
    }

    private struct Asset: Decodable {
        var data: AssetData?
    }

    private struct AssetData: Decodable {
        var href: String
    }

    /// Parses one STAC `FeatureCollection`. Features without a usable time or https download URL are skipped.
    /// `siteID` is the node id to put in the references; if empty, it is derived from the station id.
    static func parseItems(_ data: Data, siteID: String = "") throws -> ItemsPage {
        let collection: FeatureCollection
        do {
            collection = try JSONDecoder().decode(FeatureCollection.self, from: data)
        } catch {
            throw RadarDataError.malformedListing(source: "DMI STAC", reason: String(describing: error))
        }
        let nodeByStation = Dictionary(uniqueKeysWithValues: stationIDs.map { ($1, $0) })
        var references: [VolumeReference] = []
        for case let feature? in collection.features.map(\.value) {
            guard let href = feature.href,
                  let url = URL(string: href), url.scheme == "https",
                  let time = UTC.parseISO8601(feature.properties.datetime) else { continue }
            let node = siteID.isEmpty ? (feature.properties.stationId.flatMap { nodeByStation[$0] } ?? "") : siteID
            references.append(VolumeReference(sourceID: "dmi", siteID: node, nominalTime: time, url: url,
                                              byteCount: nil, label: feature.properties.scanType ?? ""))
        }
        return ItemsPage(references: references, returned: collection.numberReturned ?? collection.features.count)
    }

    static func sortedUnique(_ references: [VolumeReference]) -> [VolumeReference] {
        FMISource.sortedUnique(references)
    }
}

/// Per-site memory of the last `latestVolumes` answer, for the fair-use throttle.
private final class LatestCache: Sendable {
    private struct Entry {
        var references: [VolumeReference]
        var fetched: Date
    }
    private let entries = Mutex<[String: Entry]>([:])

    func lookup(site: String, count: Int, now: Date, interval: TimeInterval) -> [VolumeReference]? {
        entries.withLock { entries in
            guard let entry = entries[site], now.timeIntervalSince(entry.fetched) < interval,
                  now >= entry.fetched,
                  entry.references.count >= count else { return nil }
            return Array(entry.references.suffix(count))
        }
    }

    func store(site: String, references: [VolumeReference], at date: Date) {
        entries.withLock { $0[site] = Entry(references: references, fetched: date) }
    }
}
