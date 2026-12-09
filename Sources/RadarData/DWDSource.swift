import Foundation
import RadarModel
import Synchronization

/// Deutscher Wetterdienst single-site sweeps from open data (no key):
/// `https://opendata.dwd.de/weather/radar/sites/`.
///
/// One file holds one sweep of one quantity, e.g.
/// `sweep_vol_z/isn/hdf5/filter_polarimetric/ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5`
/// (`ras07-stqual-…` under `filter_simple`; `pcpng01` for the precipitation scan). The time stamp is the
/// sweep's end time plus "00"; `NN` is the 0-based sweep number. Every 5 minutes each of the 17 radars runs
/// the terrain-following precipitation scan (1 sweep, done about 35 s after the slot starts) and the volume
/// scan (10 sweeps at 5.5, 4.5, 3.5, 2.5, 1.5, 0.5, 8, 12, 17, 25°, done about 4 min after the slot start).
/// Files appear 15–80 s after their sweep ends and are kept for 48 hours.
///
/// Discovery lists only one **anchor** directory per site and product: the DBZH directory of the chosen filter
/// (an nginx index of about 1 MB for the volume scan, 0.1 MB for the precipitation scan). Every quantity file
/// of a sweep carries the same time stamp, so the other quantities' URLs are derived by substitution; one that
/// does not exist comes back as a missing part (404). Volumes are grouped by site, 5-minute slot (sweep end
/// time floored to 5 minutes) and product, and labelled "volume" or "precip".
///
/// Fair use: an anchor listing is answered from memory for `minimumListingInterval` (60 s) after it was
/// fetched, and concurrent requests for it share one transfer.
///
/// Cost per volume scan (10 sweeps), measured on isn 2026-12-08: DBZH ≈ 1.6 MB, VRADH ≈ 1.5 MB, TH ≈ 2.6 MB,
/// TV ≈ 2.6 MB, ZDR ≈ 1.4 MB, KDP ≈ 1.2 MB, UZDR/URHOHV/UPHIDP ≈ 3 MB each; one request per sweep and moment
/// (see `Configuration`).
public struct DWDSource: RadarSource {
    public let id = "dwd"
    public let name = "DWD (Germany)"
    public let attribution = "Source: Deutscher Wetterdienst, CC BY 4.0"

    public enum Product: String, Sendable, Hashable, CaseIterable, Codable {
        /// The 10-sweep volume scan.
        case volume
        /// The terrain-following precipitation scan (1 sweep; `where/elangle` is a placeholder, the real
        /// elevation is per ray, see `Sweep.isTerrainFollowing`).
        case precip

        var fileToken: String { self == .volume ? "vol5minng01" : "pcpng01" }
        var directoryToken: String { self == .volume ? "vol" : "pcp" }
        public var sweepCount: Int { self == .volume ? 10 : 1 }
        /// Declared elevation of sweep `NN`, degrees.
        public static let volumeElevations: [Double] = [5.5, 4.5, 3.5, 2.5, 1.5, 0.5, 8, 12, 17, 25]
        func elevation(sweep: Int) -> Double? {
            self == .volume ? Self.volumeElevations[safe: sweep] : 0.8
        }
    }

    /// DWD's two clutter-filter variants of DBZH and VRADH.
    public enum Filter: String, Sendable, Hashable, CaseIterable, Codable {
        case simple, polarimetric
    }

    /// The per-sweep files DWD publishes, by file-name token.
    public enum Moment: String, Sendable, Hashable, CaseIterable, Codable {
        case dbzh, vradh, th, tv
        /// `AttCorrZDRCorr` in the file → `ZDR`.
        case zdr = "attcorrzdrcorr"
        /// `KDPCorr` in the file → `KDP`.
        case kdp = "kdpcorr"
        case uzdr, urhohv, uphidp

        public var quantity: Quantity {
            switch self {
            case .dbzh: .dbzh
            case .vradh: .vradh
            case .th: .th
            case .tv: Quantity("TV")
            case .zdr: .zdr
            case .kdp: .kdp
            case .uzdr: Quantity("UZDR")
            case .urhohv: Quantity("URHOHV")
            case .uphidp: Quantity("UPHIDP")
            }
        }

        /// Directory below `sites/` (with a trailing slash).
        func directory(product: Product, code: String, filter: Filter) -> String {
            let p = product.directoryToken
            switch self {
            case .dbzh: return "sweep_\(p)_z/\(code)/hdf5/filter_\(filter.rawValue)/"
            case .vradh: return "sweep_\(p)_v/\(code)/hdf5/filter_\(filter.rawValue)/"
            case .th, .tv: return "sweep_\(p)_z/\(code)/unfiltered/"
            case .zdr: return "sweep_\(p)_zdr/\(code)/filter_polarimetric/"
            case .uzdr: return "sweep_\(p)_zdr/\(code)/unfiltered/"
            case .kdp: return "sweep_\(p)_kdp/\(code)/filter_polarimetric/"
            case .urhohv: return "sweep_\(p)_rhohv/\(code)/unfiltered/"
            case .uphidp: return "sweep_\(p)_phidp/\(code)/unfiltered/"
            }
        }

        /// Only DBZH and VRADH come in two filter variants; `filter_simple` names start `ras07-stqual-`.
        func filePrefix(filter: Filter) -> String {
            (self == .dbzh || self == .vradh) && filter == .simple ? "ras07-stqual-" : "ras07-"
        }
    }

    /// What to list and fetch. DBZH (the anchor) is always fetched.
    public struct Configuration: Sendable, Hashable, Codable {
        public var products: [Product]
        public var filter: Filter
        public var moments: [Moment]

        public init(products: [Product] = [.volume, .precip], filter: Filter = .polarimetric,
                    moments: [Moment] = Configuration.specialist) {
            self.products = products.isEmpty ? [.volume] : products
            self.filter = filter
            self.moments = [.dbzh] + moments.filter { $0 != .dbzh }
        }

        /// DBZH, VRADH, TH and the dual-pol moments (ZDR, KDP, UZDR, URHOHV, UPHIDP): 8 files per sweep,
        /// 80 requests and about 21 MB per volume scan, 8 requests and about 3 MB per precipitation scan
        /// (Isen, 2026-12-08 22:40 UTC, light precipitation; the unfiltered moments are the largest).
        public static let specialist: [Moment] = [.dbzh, .vradh, .th, .zdr, .kdp, .uzdr, .urhohv, .uphidp]
        /// DBZH and VRADH: 20 requests and about 3 MB per volume scan.
        public static let basic: [Moment] = [.dbzh, .vradh]
        /// Every published moment including TV: 9 files per sweep, about 23 MB per volume scan.
        public static let complete: [Moment] = Moment.allCases

        public static let `default` = Configuration()

        /// Short signature for volume ids, e.g. "polarimetric:dbzh+vradh".
        var signature: String { filter.rawValue + ":" + moments.map(\.rawValue).joined(separator: "+") }
    }

    static let defaultBaseURL = "https://opendata.dwd.de/weather/radar/sites/"
    /// DWD keeps 48 hours; an hour of slack covers the rolling edge.
    static let archiveDepth: TimeInterval = 49 * 3600

    /// ODIM node id, name, position and antenna height (DWD site list); the URL code is the node id
    /// without "de".
    public static let siteTable: [RadarSite] = [
        RadarSite(id: "deasb", name: "Borkum", latitude: 53.564129, longitude: 6.748317, height: 36),
        RadarSite(id: "deboo", name: "Boostedt", latitude: 54.004381, longitude: 10.046899, height: 125),
        RadarSite(id: "dedrs", name: "Dresden", latitude: 51.124639, longitude: 13.768639, height: 263),
        RadarSite(id: "deeis", name: "Eisberg", latitude: 49.540667, longitude: 12.402788, height: 799),
        RadarSite(id: "deess", name: "Essen", latitude: 51.405649, longitude: 6.967111, height: 185),
        RadarSite(id: "defbg", name: "Feldberg", latitude: 47.873611, longitude: 8.003611, height: 1516),
        RadarSite(id: "defld", name: "Flechtdorf", latitude: 51.311197, longitude: 8.801998, height: 628),
        RadarSite(id: "dehnr", name: "Hannover", latitude: 52.460083, longitude: 9.694533, height: 98),
        RadarSite(id: "deisn", name: "Isen", latitude: 48.174705, longitude: 12.101779, height: 678),
        RadarSite(id: "demem", name: "Memmingen", latitude: 48.042145, longitude: 10.219222, height: 724),
        RadarSite(id: "deneu", name: "Neuhaus", latitude: 50.500114, longitude: 11.135034, height: 880),
        RadarSite(id: "denhb", name: "Neuheilenbach", latitude: 50.109656, longitude: 6.548328, height: 586),
        RadarSite(id: "deoft", name: "Offenthal", latitude: 49.984745, longitude: 8.712933, height: 246),
        RadarSite(id: "depro", name: "Prötzel", latitude: 52.648667, longitude: 13.858212, height: 194),
        RadarSite(id: "deros", name: "Rostock", latitude: 54.17566, longitude: 12.058076, height: 37),
        RadarSite(id: "detur", name: "Türkheim", latitude: 48.585379, longitude: 9.782675, height: 768),
        RadarSite(id: "deumd", name: "Ummendorf", latitude: 52.160096, longitude: 11.176091, height: 185),
    ]

    public let configuration: Configuration
    let session: URLSession
    /// `.../sites/` with a trailing slash.
    let baseURL: String
    let minimumListingInterval: TimeInterval
    let now: @Sendable () -> Date
    let listings: DWDListingCache

    /// Every instance made with this initialiser shares one listing cache, so the fair-use interval holds
    /// across configurations (the anchor listing is the same for every moment set).
    public init(configuration: Configuration = .default, session: URLSession? = nil) {
        self.init(configuration: configuration, session: session, baseURL: Self.defaultBaseURL,
                  minimumListingInterval: 60, listings: .shared)
    }

    init(configuration: Configuration, session: URLSession?, baseURL: String, minimumListingInterval: TimeInterval,
         now: @escaping @Sendable () -> Date = { Date() }, listings: DWDListingCache = DWDListingCache()) {
        self.configuration = configuration
        self.session = session ?? RadarHTTP.session
        self.baseURL = baseURL.hasSuffix("/") ? baseURL : baseURL + "/"
        self.minimumListingInterval = minimumListingInterval
        self.now = now
        self.listings = listings
    }

    public func sites() async throws -> [RadarSite] { Self.siteTable }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let code = try Self.code(for: site.id)
        guard interval.end >= now().addingTimeInterval(-Self.archiveDepth) else { return [] }
        var references: [VolumeReference] = []
        for product in configuration.products {
            let files = try await anchorListing(product: product, code: code)
            references += Self.volumes(from: files, product: product, siteID: site.id, code: code,
                                       configuration: configuration, baseURL: baseURL)
                .filter { interval.contains($0.nominalTime) }
        }
        return Self.sorted(references)
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let code = try Self.code(for: site.id)
        var references: [VolumeReference] = []
        for product in configuration.products {
            let files = try await anchorListing(product: product, code: code)
            references += Self.volumes(from: files, product: product, siteID: site.id, code: code,
                                       configuration: configuration, baseURL: baseURL)
        }
        return Array(Self.sorted(references).suffix(count))
    }

    /// The newest volume of `product`, complete or not (for live use), or nil.
    public func newestVolume(site: RadarSite, product: Product) async throws -> VolumeReference? {
        let code = try Self.code(for: site.id)
        let files = try await anchorListing(product: product, code: code)
        return Self.volumes(from: files, product: product, siteID: site.id, code: code,
                            configuration: configuration, baseURL: baseURL).last
    }

    // MARK: - Listing

    func anchorURL(product: Product, code: String) throws -> URL {
        try RadarHTTP.url(baseURL + Moment.dbzh.directory(product: product, code: code, filter: configuration.filter),
                          query: [])
    }

    /// The anchor directory's files, from memory if listed less than `minimumListingInterval` ago.
    func anchorListing(product: Product, code: String) async throws -> [DWDFile] {
        let url = try anchorURL(product: product, code: code)
        let session = self.session
        return try await listings.value(for: url.absoluteString, now: now(), interval: minimumListingInterval) {
            let data = try await RadarHTTP.get(url, session: session, accept: "text/html")
            return Self.parseIndex(data)
        }
    }

    /// Volumes of one product from an anchor listing, ascending by time.
    static func volumes(from files: [DWDFile], product: Product, siteID: String, code: String,
                        configuration: Configuration, baseURL: String) -> [VolumeReference] {
        var bySlot: [Date: [Int: DWDFile]] = [:]
        for file in files where file.product == product && file.code == code && file.moment == .dbzh
            && file.isSimpleFilter == (configuration.filter == .simple) {
            bySlot[file.slot, default: [:]][file.sweep] = file   // one file per sweep and slot
        }
        return bySlot.keys.sorted().compactMap { slot in
            guard let sweeps = bySlot[slot] else { return nil }
            return reference(slot: slot, anchors: sweeps.keys.sorted().compactMap { sweeps[$0] }, product: product,
                             siteID: siteID, configuration: configuration, baseURL: baseURL)
        }
    }

    /// The multi-part reference for the anchor files of one slot (sorted by sweep number).
    static func reference(slot: Date, anchors: [DWDFile], product: Product, siteID: String,
                          configuration: Configuration, baseURL: String) -> VolumeReference? {
        var parts: [VolumePart] = []
        for anchor in anchors {
            for moment in configuration.moments {
                guard let url = URL(string: baseURL + anchor.path(for: moment, filter: configuration.filter)) else { continue }
                parts.append(VolumePart(url: url, byteCount: moment == .dbzh ? anchor.size : nil,
                                        quantities: [moment.quantity],
                                        elevations: product.elevation(sweep: anchor.sweep).map { [$0] } ?? [],
                                        sweepIndex: anchor.sweep, time: anchor.endTime))
            }
        }
        guard !parts.isEmpty else { return nil }
        let complete = Set(anchors.map(\.sweep)) == Set(0..<product.sweepCount)
        let id = "dwd/\(siteID)/\(product.rawValue)/\(configuration.signature)/\(UTC.iso8601(slot))"
        return VolumeReference(id: id, sourceID: "dwd", siteID: siteID, nominalTime: slot, parts: parts,
                               expectedPartCount: product.sweepCount * configuration.moments.count,
                               isComplete: complete, label: product.rawValue)
    }

    static func sorted(_ references: [VolumeReference]) -> [VolumeReference] {
        references.sorted { ($0.nominalTime, $0.label) < ($1.nominalTime, $1.label) }
    }

    static func code(for siteID: String) throws -> String {
        guard siteTable.contains(where: { $0.id == siteID }), siteID.hasPrefix("de") else {
            throw RadarDataError.unknownSite(source: "DWD", siteID: siteID)
        }
        return String(siteID.dropFirst(2))
    }

    // MARK: - nginx index

    /// Parses an nginx autoindex page: one `<a href="name">…</a> DD-Mon-YYYY HH:MM  size` row per file.
    /// Rows whose name is not a DWD sweep file are skipped.
    static func parseIndex(_ data: Data) -> [DWDFile] {
        var files: [DWDFile] = []
        let text = String(decoding: data, as: UTF8.self)
        // nginx ends lines with CRLF, which Swift reads as one Character ("\r\n" != "\n").
        for line in text.split(whereSeparator: \.isNewline) {
            guard let start = line.range(of: "href=\""),
                  let end = line[start.upperBound...].firstIndex(of: "\"") else { continue }
            let name = line[start.upperBound..<end]
            guard var file = DWDFile(name: name) else { continue }
            // After the link: date, time, size.
            if let close = line.range(of: "</a>") {
                let fields = line[close.upperBound...].split(separator: " ", omittingEmptySubsequences: true)
                if fields.count >= 3 { file.size = Int(fields[2]) }
                if fields.count >= 2 { file.modified = parseIndexDate(fields[0], fields[1]) }
            }
            files.append(file)
        }
        return files
    }

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "08-Dec-2026" + "21:59" (UTC).
    static func parseIndexDate(_ day: Substring, _ time: Substring) -> Date? {
        let d = day.split(separator: "-"), t = time.split(separator: ":")
        guard d.count == 3, t.count >= 2, let dd = Int(d[0]), let month = months.firstIndex(of: String(d[1])),
              let yyyy = Int(d[2]), let hh = Int(t[0]), let mm = Int(t[1]) else { return nil }
        return UTC.calendar.date(from: DateComponents(year: yyyy, month: month + 1, day: dd, hour: hh, minute: mm))
    }
}

/// One DWD sweep file name, e.g. `ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5`.
struct DWDFile: Sendable, Hashable {
    var product: DWDSource.Product
    var moment: DWDSource.Moment
    var isSimpleFilter: Bool
    /// 0-based sweep number `NN`.
    var sweep: Int
    /// Sweep end time (UTC, whole seconds).
    var endTime: Date
    /// The 16-digit stamp as written (end time + "00").
    var stamp: String
    /// Three-letter site code and WMO number.
    var code: String
    var wmo: String
    var size: Int?
    var modified: Date?

    /// The 5-minute slot the sweep belongs to: end time floored to 5 minutes.
    var slot: Date { Date(timeIntervalSince1970: (endTime.timeIntervalSince1970 / 300).rounded(.down) * 300) }

    init?(name: some StringProtocol) {
        var rest = Substring(name)
        guard rest.hasPrefix("ras07-") else { return nil }
        rest = rest.dropFirst(6)
        isSimpleFilter = rest.hasPrefix("stqual-")
        if isSimpleFilter { rest = rest.dropFirst(7) }
        let fields = rest.split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[1] == "sweeph5onem",
              let product = DWDSource.Product.allCases.first(where: { $0.fileToken == fields[0] }),
              let moment = DWDSource.Moment(rawValue: String(fields[2])) else { return nil }
        let tail = fields[3].split(separator: "-", omittingEmptySubsequences: false)
        guard tail.count == 5, tail[4] == "hd5", tail[0].count == 2, let sweep = Int(tail[0]),
              tail[1].count == 16, tail[1].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let minute = UTC.date(compact: tail[1].prefix(12)), let seconds = Int(tail[1].dropFirst(12).prefix(2)),
              seconds < 60, !tail[2].isEmpty, tail[2].utf8.allSatisfy({ (0x61...0x7a).contains($0) }),
              !tail[3].isEmpty, tail[3].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        self.product = product
        self.moment = moment
        self.sweep = sweep
        self.endTime = minute.addingTimeInterval(TimeInterval(seconds))
        self.stamp = String(tail[1])
        self.code = String(tail[2])
        self.wmo = String(tail[3])
    }

    /// The file name of `moment` for the same sweep.
    func name(for moment: DWDSource.Moment, filter: DWDSource.Filter) -> String {
        let number = sweep < 10 ? "0\(sweep)" : String(sweep)
        return moment.filePrefix(filter: filter) + "\(product.fileToken)_sweeph5onem_\(moment.rawValue)_\(number)-\(stamp)-\(code)-\(wmo)-hd5"
    }

    /// Path below `sites/` of `moment` for the same sweep.
    func path(for moment: DWDSource.Moment, filter: DWDSource.Filter) -> String {
        moment.directory(product: product, code: code, filter: filter) + name(for: moment, filter: filter)
    }

    /// The same sweep number `seconds` later (for predicting the next volume's file names).
    func shifted(by seconds: TimeInterval) -> DWDFile {
        var copy = self
        copy.endTime = endTime.addingTimeInterval(seconds)
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: copy.endTime)
        copy.stamp = String(format: "%04d%02d%02d%02d%02d%02d00", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                            c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        copy.size = nil
        copy.modified = nil
        return copy
    }
}

/// Anchor listings by URL, kept for the fair-use interval; concurrent requests share one transfer.
final class DWDListingCache: Sendable {
    /// Shared by every `DWDSource` made with the public initialiser.
    static let shared = DWDListingCache()

    private struct Entry {
        var task: Task<[DWDFile], any Error>
        var started: Date
    }
    private let entries = Mutex<[String: Entry]>([:])

    func value(for key: String, now: Date, interval: TimeInterval,
               fetch: @escaping @Sendable () async throws -> [DWDFile]) async throws -> [DWDFile] {
        let task: Task<[DWDFile], any Error> = entries.withLock { entries in
            if let entry = entries[key], now >= entry.started, now.timeIntervalSince(entry.started) < interval {
                return entry.task
            }
            let task = Task { try await fetch() }
            entries[key] = Entry(task: task, started: now)
            return task
        }
        do {
            return try await task.value
        } catch {
            // A failed listing is not cached.
            entries.withLock { entries in
                if let entry = entries[key], entry.started == now { entries[key] = nil }
            }
            throw error
        }
    }

    /// Forgets every listing (tests, or a forced refresh).
    func removeAll() { entries.withLock { $0.removeAll() } }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
