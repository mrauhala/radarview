import Foundation
import RadarCore
import RadarModel
import Synchronization

/// EUMETNET MeteoGate Open Radar Data (OPERA): single-site data of ~150 radars in 22 countries on anonymous
/// S3 (Ceph, path-style) at `https://s3.r1.cloud.eumetsat.int/openradar-24h/` (backup
/// `https://object-store.os-api.cci1.ecmwf.int/openradar-24h-backup/`).
///
/// Keys: `YYYY/MM/DD/<CC>/<nod>/<PVOL|SCAN>/<nod>@<YYYYMMDDTHHMM>@<elev[_elev…]>@<QTY[_QTY…]>.h5`. Some
/// providers publish one sweep per file (SCAN: CH, DE (one file per quantity), EE, FI, FR, IE, LT, SE), others
/// whole volumes (PVOL: BE, CZ, DK, ES, HR, HU, IS, MT, NL, NO and PL (one file per quantity), RO, SK); files
/// are grouped into volumes by `ORDGrouping`. Sweeps appear 1–2 minutes after they are scanned (FR: 2–30).
/// FMI publishes only TH/DBZH/VRADH here, and its two 0.7° sweeps share one key, so the later (250 m) one
/// overwrites the earlier (500 m) one.
///
/// Days from yesterday (UTC) on come from the rolling `openradar-24h` bucket (≈ 2 days kept); older days from
/// the monthly archive buckets `openradar-archive-YYYYMM` (single-site data from 2026-01 on; earlier months
/// hold only the OPERA composites, which this source ignores). A missing archive month lists as empty.
/// A listing that fails on the primary endpoint is retried once on the backup (24-hour bucket only).
///
/// Listings are cached per day prefix and refreshed by re-listing the newest scan cycle with `start-after`
/// (merged by key; a re-uploaded key replaces the old entry), at most every `minimumListingInterval` (30 s)
/// for today and once for past days.
public struct MeteoGateSource: RadarSource {
    public static let sourceID = "meteogate"
    public let id = MeteoGateSource.sourceID
    public let name = "MeteoGate (EUMETNET OPERA)"
    public let attribution = "EUMETNET MeteoGate Open Radar Data (OPERA), licence per provider (mostly CC BY 4.0)"

    public struct Endpoints: Sendable, Hashable {
        /// Path-style base URLs with a trailing slash.
        public var primary: String
        public var backup: String?
        /// Archive base for a month: `<archiveHost>openradar-archive-YYYYMM/`.
        public var archiveHost: String
        public static let `default` = Endpoints(primary: "https://s3.r1.cloud.eumetsat.int/openradar-24h/",
                                                backup: "https://object-store.os-api.cci1.ecmwf.int/openradar-24h-backup/",
                                                archiveHost: "https://s3.r1.cloud.eumetsat.int/")
        public init(primary: String, backup: String?, archiveHost: String) {
            self.primary = primary; self.backup = backup; self.archiveHost = archiveHost
        }
    }

    /// Provider by country code, for attribution.
    public static let providers: [String: String] = [
        "BE": "Royal Meteorological Institute of Belgium", "CH": "MeteoSwiss",
        "CZ": "Czech Hydrometeorological Institute", "DE": "Deutscher Wetterdienst",
        "DK": "Danish Meteorological Institute", "EE": "Estonian Environment Agency", "ES": "AEMET",
        "FI": "Finnish Meteorological Institute", "FR": "Météo-France",
        "HR": "Croatian Meteorological and Hydrological Service", "HU": "HungaroMet", "IE": "Met Éireann",
        "IS": "Icelandic Meteorological Office", "LT": "Lithuanian Hydrometeorological Service",
        "MT": "Malta Meteorological Office", "NL": "KNMI", "NO": "Norwegian Meteorological Institute",
        "PL": "IMGW-PIB", "RO": "Meteo Romania (ANM)", "SE": "SMHI", "SK": "Slovak Hydrometeorological Institute",
    ]

    /// Attribution line for one radar: its provider, via MeteoGate.
    public static func attribution(forSiteID siteID: String) -> String {
        let country = String(siteID.prefix(2)).uppercased()
        guard let provider = providers[country] else {
            return "EUMETNET MeteoGate Open Radar Data (OPERA), licence per provider (mostly CC BY 4.0)"
        }
        return "Contains data from \(provider) via EUMETNET MeteoGate Open Radar Data (OPERA), CC BY 4.0"
    }

    let session: URLSession
    let endpoints: Endpoints
    let minimumListingInterval: TimeInterval
    let now: @Sendable () -> Date
    let siteDirectory: ORDSiteDirectory
    let listings = ORDListingCache()

    public init(session: URLSession? = nil) {
        self.init(session: session, endpoints: .default, minimumListingInterval: 30,
                  siteDirectory: ORDSiteDirectory(session: session ?? RadarHTTP.session))
    }

    init(session: URLSession?, endpoints: Endpoints, minimumListingInterval: TimeInterval,
         siteDirectory: ORDSiteDirectory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session ?? RadarHTTP.session
        self.endpoints = endpoints
        self.minimumListingInterval = minimumListingInterval
        self.siteDirectory = siteDirectory
        self.now = now
    }

    /// Radars from the MeteoGate EDR locations endpoint (cached on disk for a day), or the bundled snapshot.
    public func sites() async throws -> [RadarSite] {
        try await siteDirectory.entries().map(\.site)
    }

    /// The WIGOS-style platform id used in MQTT topics, e.g. "0-246-0-fivih".
    public func platform(forSiteID siteID: String) async -> String? {
        try? await siteDirectory.entries().first { $0.site.id == siteID }?.platform
    }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let siteID = try FMISource.validated(site.id)
        // Sweeps of a window start at or after the window start; list from the first window that can matter.
        let from = ORDGrouping.windowStart(interval.start, cycle: ORDGrouping.defaultCycle)
        let objects = try await objects(siteID: siteID, from: from, to: interval.end)
        return ORDGrouping.volumes(objects, siteID: siteID, minimumTime: from)
            .filter { interval.contains($0.nominalTime) }
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let siteID = try FMISource.validated(site.id)
        let end = now().addingTimeInterval(600)
        // Enough for `count` 5-minute volumes plus the slowest providers' delay; widen once if short.
        var span = max(3600, Double(count + 3) * 300 + 1800)
        while true {
            let from = ORDGrouping.windowStart(end.addingTimeInterval(-span), cycle: ORDGrouping.defaultCycle)
            let objects = try await objects(siteID: siteID, from: from, to: end)
            let volumes = ORDGrouping.volumes(objects, siteID: siteID, minimumTime: from)
            if volumes.count >= count || span >= 26 * 3600 { return Array(volumes.suffix(count)) }
            span = 26 * 3600
        }
    }

    // MARK: - Listing

    /// Every object of `siteID` with a key minute in [from, to + 15 min], across UTC days and buckets.
    func objects(siteID: String, from: Date, to: Date) async throws -> [ORDObject] {
        let country = String(siteID.prefix(2)).uppercased()
        let today = UTC.startOfDay(now())
        var collected: [ORDObject] = []
        for day in FMISource.utcDays(covering: DateInterval(start: from, end: max(from, to))) where day <= today {
            let recent = day >= today.addingTimeInterval(-86_400)
            for kind in ["PVOL", "SCAN"] {
                let prefix = "\(UTC.dayPath(day))/\(country)/\(siteID)/\(kind)/"
                let startAfter = day < from ? prefix + "\(siteID)@\(ORDKey.stamp(from))" : prefix
                var objects: [ORDObject]
                // A day is "live" (re-listed every `minimumListingInterval`) until 2 hours after it ended:
                // late uploads (FR up to 30 min) still land in it.
                let live = now().timeIntervalSince(day.addingTimeInterval(86_400)) < 7200
                if recent {
                    objects = try await list(bases: [endpoints.primary] + (endpoints.backup.map { [$0] } ?? []),
                                             prefix: prefix, startAfter: startAfter, live: live)
                    if objects.isEmpty, day < today {
                        objects = try await list(bases: [archiveBase(day)], prefix: prefix, startAfter: startAfter, live: false)
                    }
                } else {
                    objects = try await list(bases: [archiveBase(day)], prefix: prefix, startAfter: startAfter, live: false)
                }
                collected += objects.filter { $0.key.site == siteID && $0.key.time <= to.addingTimeInterval(900) }
            }
        }
        return collected
    }

    func archiveBase(_ day: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month], from: day)
        return endpoints.archiveHost + String(format: "openradar-archive-%04d%02d/", c.year ?? 0, c.month ?? 0)
    }

    /// One prefix listing via the cache, trying the bases in order on network or server errors.
    /// A 404 (no such bucket, e.g. an archive month that does not exist) lists as empty.
    func list(bases: [String], prefix: String, startAfter: String, live: Bool) async throws -> [ORDObject] {
        var lastError: (any Error)?
        for base in bases {
            do {
                let session = self.session
                return try await listings.objects(base: base, prefix: prefix, startAfter: startAfter, now: now(),
                                                  refreshInterval: live ? minimumListingInterval : nil) { after in
                    try await Self.listAll(base: base, prefix: prefix, startAfter: after, session: session)
                }
            } catch let RadarDataError.httpStatus(code, _, _) where code == 404 {
                return []
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? RadarDataError.malformedListing(source: "MeteoGate", reason: "no endpoint")
    }

    /// All pages of a ListObjectsV2 listing after `startAfter`.
    static func listAll(base: String, prefix: String, startAfter: String, session: URLSession) async throws -> [ORDObject] {
        var objects: [ORDObject] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", prefix)]
            if let token { query.append(("continuation-token", token)) } else if startAfter > prefix {
                query.append(("start-after", startAfter))
            }
            let url = try RadarHTTP.url(base, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/xml")
            let page = try S3ListingParser.parse(data, source: "MeteoGate S3")
            for object in page.objects {
                guard let key = ORDKey(key: object.key), let url = URL(string: base + object.key) else { continue }
                objects.append(ORDObject(key: key, url: url, size: object.size, etag: object.etag,
                                         lastModified: object.lastModified.flatMap(UTC.parseISO8601)))
            }
            pages += 1
            guard page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token,
                  pages < 200 else { break }
            token = next
        } while true
        return objects
    }
}

/// Day-prefix listings, refreshed by re-listing the newest scan cycle.
///
/// A refresh cannot continue from the last key seen: keys of one volume minute sort by their elevation *text*
/// ("0.5" < "12.0" < "2.5" < "5.5"; FMI "11.0", "16.0", "25.0" before "5.0"), so sweeps uploaded after the
/// listing that sort before its last key would never be seen. Instead every refresh lists again from the newest
/// key minute minus one scan cycle (`<site>@<stamp>`, which sorts before every key of that minute) — one page
/// per refresh — and merges by key, replacing an object whose ETag or size changed (FMI and ORD re-upload keys).
final class ORDListingCache: Sendable {
    private struct Entry {
        /// Sorted by key.
        var objects: [ORDObject]
        /// The `start-after` the entry was first listed from (it covers keys after it).
        var coveredAfter: String
        var fetched: Date
    }
    private let entries = Mutex<[String: Entry]>([:])
    /// How far before the newest key minute a refresh re-lists.
    let lookBack: TimeInterval

    init(lookBack: TimeInterval = ORDGrouping.defaultCycle) {
        self.lookBack = lookBack
    }

    /// Objects after `startAfter`. A cached entry that covers `startAfter` is returned as is when
    /// `refreshInterval` is nil (a past day) or not yet over, else refreshed (`refreshStart`) and merged.
    func objects(base: String, prefix: String, startAfter: String, now: Date, refreshInterval: TimeInterval?,
                 list: @Sendable (String) async throws -> [ORDObject]) async throws -> [ORDObject] {
        let cacheKey = base + "|" + prefix
        let cached = entries.withLock { $0[cacheKey] }
        if let cached, cached.coveredAfter <= startAfter {
            let fresh = refreshInterval.map { now >= cached.fetched && now.timeIntervalSince(cached.fetched) < $0 } ?? true
            if fresh { return cached.objects.filter { $0.key.key > startAfter } }
            let relisted = try await list(refreshStart(prefix: prefix, entry: cached))
            let merged = entries.withLock { entries -> Entry in
                var entry = entries[cacheKey] ?? cached
                entry.objects = Self.merge(entry.objects, relisted)
                entry.fetched = now
                entries[cacheKey] = entry
                return entry
            }
            return merged.objects.filter { $0.key.key > startAfter }
        }
        let objects = try await list(startAfter).sorted { $0.key.key < $1.key.key }
        entries.withLock { entries in
            // Keep a day's worth of prefixes per site and kind; drop entries untouched for 2 hours.
            entries = entries.filter { now.timeIntervalSince($0.value.fetched) < 7200 }
            entries[cacheKey] = Entry(objects: objects, coveredAfter: startAfter, fetched: now)
        }
        return objects
    }

    /// `start-after` of a refresh: the newest key minute minus `lookBack`, as `<prefix><site>@<stamp>` (before every
    /// key of that minute), never before what the entry covers; the entry's own start when it is still empty.
    private func refreshStart(prefix: String, entry: Entry) -> String {
        guard let newest = entry.objects.max(by: { $0.key.time < $1.key.time }) else { return entry.coveredAfter }
        let from = prefix + newest.key.site + "@" + ORDKey.stamp(newest.key.time.addingTimeInterval(-lookBack))
        return max(from, entry.coveredAfter)
    }

    /// `known` with `relisted` merged in by key: new keys added, a key whose ETag or size changed replaced.
    static func merge(_ known: [ORDObject], _ relisted: [ORDObject]) -> [ORDObject] {
        var byKey = Dictionary(known.map { ($0.key.key, $0) }, uniquingKeysWith: { _, b in b })
        for object in relisted {
            if let old = byKey[object.key.key], old.etag == object.etag, old.size == object.size { continue }
            byKey[object.key.key] = object
        }
        return byKey.values.sorted { $0.key.key < $1.key.key }
    }
}

// MARK: - Sites

/// One radar of the ORD network.
public struct ORDSiteEntry: Sendable, Hashable, Codable {
    public var site: RadarSite
    /// WIGOS-style platform id, e.g. "0-246-0-fivih" (MQTT topics, EDR queries).
    public var platform: String
    /// Two-letter country code of the S3 folder, e.g. "FI".
    public var country: String
}

/// The ORD site list: from the EDR `locations` endpoint, cached on disk for a day, falling back to the
/// bundled snapshot `Resources/ord-sites.json` (heights there are 0 where the provider's height is unknown;
/// the files carry the real antenna height).
final class ORDSiteDirectory: Sendable {
    static let locationsURL = "https://api.meteogate.eu/eu-eumetnet-weather-radar/collections/observations/locations"
    static let cacheLifetime: TimeInterval = 86_400

    let session: URLSession
    let locationsURL: String
    let cacheFile: URL?
    private let memory = Mutex<[ORDSiteEntry]?>(nil)

    init(session: URLSession, locationsURL: String = ORDSiteDirectory.locationsURL, cacheFile: URL? = ORDSiteDirectory.defaultCacheFile()) {
        self.session = session
        self.locationsURL = locationsURL
        self.cacheFile = cacheFile
    }

    static func defaultCacheFile() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("RadarView", isDirectory: true)
            .appendingPathComponent("meteogate-sites.json", isDirectory: false)
    }

    func entries() async throws -> [ORDSiteEntry] {
        if let cached = memory.withLock({ $0 }) { return cached }
        let entries = await load()
        memory.withLock { $0 = entries }
        return entries
    }

    private func load() async -> [ORDSiteEntry] {
        // 1. Disk cache younger than a day.
        if let cacheFile, let attributes = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modified = attributes[.modificationDate] as? Date, Date().timeIntervalSince(modified) < Self.cacheLifetime,
           let data = try? Data(contentsOf: cacheFile), let entries = try? JSONDecoder().decode([ORDSiteEntry].self, from: data),
           !entries.isEmpty {
            return entries
        }
        // 2. The EDR endpoint.
        if let url = URL(string: locationsURL),
           let data = try? await RadarHTTP.get(url, session: session, accept: "application/geo+json"),
           let entries = try? Self.parseLocations(data), !entries.isEmpty {
            let merged = Self.withKnownHeights(entries, snapshot: Self.bundled())
            if let cacheFile, let encoded = try? JSONEncoder().encode(merged) {
                try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? encoded.write(to: cacheFile, options: .atomic)
            }
            return merged
        }
        // 3. Stale disk cache, then the bundled snapshot.
        if let cacheFile, let data = try? Data(contentsOf: cacheFile),
           let entries = try? JSONDecoder().decode([ORDSiteEntry].self, from: data), !entries.isEmpty {
            return entries
        }
        return Self.bundled()
    }

    /// The snapshot shipped in the bundle.
    static func bundled() -> [ORDSiteEntry] {
        guard let url = Bundle.module.url(forResource: "ord-sites", withExtension: "json", subdirectory: "Resources")
                ?? Bundle.module.url(forResource: "ord-sites", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? parseSnapshot(data)) ?? []
    }

    /// The listed name; when the list has none (or only repeats the node id), the known name of the radar,
    /// else the node id.
    static func displayName(_ listed: String, node: String) -> String {
        let trimmed = listed.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed.lowercased() != node.lowercased() { return trimmed }
        return SiteNames.name(node: node) ?? node
    }

    /// Snapshot format: `[{"id", "platform", "name", "country", "lat", "lon", "height"}]`.
    static func parseSnapshot(_ data: Data) throws -> [ORDSiteEntry] {
        struct Row: Decodable {
            var id: String; var platform: String; var name: String; var country: String
            var lat: Double; var lon: Double; var height: Double?
        }
        return try JSONDecoder().decode([Row].self, from: data).map {
            ORDSiteEntry(site: RadarSite(id: $0.id, name: Self.displayName($0.name, node: $0.id), latitude: $0.lat, longitude: $0.lon, height: $0.height ?? 0),
                         platform: $0.platform, country: $0.country)
        }
    }

    /// Parses the EDR `locations` GeoJSON. Features whose id is not `<n>-<n>-<n>-<node>` with a 5-letter node
    /// (the OPERA composite, malformed entries) are skipped. Names "[fivih] Vihti" become "Vihti".
    static func parseLocations(_ data: Data) throws -> [ORDSiteEntry] {
        struct Collection: Decodable { var features: [Lossy<Feature>] }
        struct Feature: Decodable {
            var id: String
            var geometry: Geometry
            var properties: Properties
        }
        struct Geometry: Decodable { var coordinates: [Double] }
        struct Properties: Decodable { var name: String? }
        struct Lossy<Value: Decodable>: Decodable {
            var value: Value?
            init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
        }
        let collection: Collection
        do {
            collection = try JSONDecoder().decode(Collection.self, from: data)
        } catch {
            throw RadarDataError.malformedListing(source: "MeteoGate locations", reason: String(describing: error))
        }
        var entries: [ORDSiteEntry] = []
        for case let feature? in collection.features.map(\.value) {
            guard let node = feature.id.split(separator: "-").last.map(String.init), node.count == 5,
                  FMISource.isSiteID(node), feature.geometry.coordinates.count >= 2 else { continue }
            let lon = feature.geometry.coordinates[0], lat = feature.geometry.coordinates[1]
            guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { continue }
            var name = feature.properties.name ?? node
            if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
                name = name[name.index(after: close)...].trimmingCharacters(in: .whitespaces)
            }
            entries.append(ORDSiteEntry(site: RadarSite(id: node, name: Self.displayName(name, node: node), latitude: lat,
                                                        longitude: lon, height: 0),
                                        platform: feature.id, country: String(node.prefix(2)).uppercased()))
        }
        return entries.sorted { ($0.country, $0.site.id) < ($1.country, $1.site.id) }
    }

    /// Heights are not in the EDR list: take them from the snapshot where known.
    static func withKnownHeights(_ entries: [ORDSiteEntry], snapshot: [ORDSiteEntry]) -> [ORDSiteEntry] {
        let heights = Dictionary(snapshot.map { ($0.site.id, $0.site.height) }, uniquingKeysWith: { a, _ in a })
        return entries.map { entry in
            var entry = entry
            if entry.site.height == 0, let height = heights[entry.site.id] { entry.site.height = height }
            return entry
        }
    }
}
