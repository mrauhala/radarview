import Foundation
import RadarCore
import RadarModel

/// US NEXRAD Level II: WSR-88D (and the FAA's TDWR) volumes from the NOAA Open Data Dissemination buckets on
/// AWS, anonymous, no fair-use limit stated.
///
/// - Archive `unidata-nexrad-level2` (us-east-1): keys `YYYY/MM/DD/KTLX/KTLX20130520_200356_V06[.gz]`; legacy
///   volumes (to 2008) `KTLX19990503_233134.gz`; model-data files `…_MDM` and duplicates `….001` are not
///   volumes. A volume every 4–10 minutes (the coverage pattern decides); the file is listed when the volume
///   ends (2026-12-09, KTLX: 6.6 min after its start time, the moment its last real-time chunk appeared).
///   The archive starts June 1991; most radars from the mid-1990s, TDWR later; days can be missing.
/// - Real-time chunks `unidata-nexrad-level2-chunks`: `KTLX/<volume 1…999>/YYYYMMDD-HHMMSS-NNN-{S,I,E}`, a
///   chunk every 5–15 s, the volume number counting up and wrapping; a few days of volume directories are
///   kept, with stray old directories elsewhere in the number range. Used by `NEXRADLiveFeed`.
///
/// Site ids are lowercase ICAO ids ("ktlx"); the archive and the files use the uppercase form.
public struct NEXRADSource: RadarSource {
    public static let sourceID = "nexrad"
    public let id = NEXRADSource.sourceID
    public let name = "NOAA NEXRAD (United States)"
    public let attribution = "NOAA National Weather Service (NEXRAD Level II)"

    static let defaultArchiveURL = "https://unidata-nexrad-level2.s3.amazonaws.com/"
    static let defaultChunksURL = "https://unidata-nexrad-level2-chunks.s3.amazonaws.com/"
    /// Concurrent day listings in `volumes(site:in:)`.
    static let listingConcurrency = 4
    /// How many UTC days `latestVolumes` looks back at most.
    static let maximumLookbackDays = 14
    /// At least this many volumes per day (VCP 31/32/35 in clear air: ~150; storms: ~300).
    static let minimumVolumesPerDay = 140

    let session: URLSession
    let archiveURL: String
    let chunksURL: String

    public init(session: URLSession? = nil) {
        self.init(session: session, archiveURL: Self.defaultArchiveURL, chunksURL: Self.defaultChunksURL)
    }

    init(session: URLSession?, archiveURL: String, chunksURL: String) {
        self.session = session ?? RadarHTTP.session
        self.archiveURL = archiveURL.hasSuffix("/") ? archiveURL : archiveURL + "/"
        self.chunksURL = chunksURL.hasSuffix("/") ? chunksURL : chunksURL + "/"
    }

    // MARK: Sites

    /// One radar of the bundled table (`Resources/nexrad-sites.json`, from NCEI HOMR).
    public struct Site: Sendable, Hashable, Decodable {
        /// Lowercase ICAO id, the `RadarSite.id`.
        public var id: String
        public var icao: String
        public var name: String
        /// Two-letter state or territory code ("OK", "PR"), empty abroad.
        public var state: String
        public var country: String
        public var latitude: Double
        public var longitude: Double
        /// Antenna height above mean sea level, metres.
        public var height: Double
        /// "WSR-88D" or "TDWR".
        public var type: String

        public var isTDWR: Bool { type == "TDWR" }

        /// "Oklahoma City, OK", "Andersen AFB Agana, GU"; without a state code "Kunsan, South Korea".
        public var displayName: String { state.isEmpty ? "\(name), \(country)" : "\(name), \(state)" }

        public var radarSite: RadarSite {
            RadarSite(id: id, name: displayName, latitude: latitude, longitude: longitude, height: height)
        }
    }

    /// The bundled table, by id.
    public static let siteTable: [Site] = loadSiteTable()

    static func loadSiteTable() -> [Site] {
        guard let url = Bundle.module.url(forResource: "nexrad-sites", withExtension: "json", subdirectory: "Resources")
                ?? Bundle.module.url(forResource: "nexrad-sites", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? parseSiteTable(data)) ?? []
    }

    static func parseSiteTable(_ data: Data) throws -> [Site] {
        struct File: Decodable { var sites: [Site] }
        return try JSONDecoder().decode(File.self, from: data).sites
    }

    public static func site(id: String) -> Site? {
        let key = id.lowercased()
        return siteTable.first { $0.id == key }
    }

    public func sites() async throws -> [RadarSite] { Self.siteTable.map(\.radarSite) }

    /// The uppercase ICAO id for a site id: any four letters or digits (radars missing from the table, such
    /// as test beds, can still be listed).
    static func icao(for siteID: String) throws -> String {
        let id = siteID.uppercased()
        guard id.utf8.count == 4, id.utf8.allSatisfy({ (0x41...0x5a).contains($0) || (0x30...0x39).contains($0) }),
              id.utf8.contains(where: { (0x41...0x5a).contains($0) }) else {
            throw RadarDataError.unknownSite(source: "NEXRAD", siteID: siteID)
        }
        return id
    }

    // MARK: Archive

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let icao = try Self.icao(for: site.id)
        let days = FMISource.utcDays(covering: interval)
        var collected: [VolumeReference] = []
        var start = 0
        while start < days.count {
            let batch = days[start..<min(start + Self.listingConcurrency, days.count)]
            try await withThrowingTaskGroup(of: [VolumeReference].self) { group in
                for day in batch { group.addTask { try await self.listDay(day, icao: icao) } }
                for try await references in group { collected += references }
            }
            start += Self.listingConcurrency
        }
        return Self.sortedUnique(collected.filter { interval.contains($0.nominalTime) })
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let icao = try Self.icao(for: site.id)
        let lookback = min(Self.maximumLookbackDays, count / Self.minimumVolumesPerDay + 2)
        var day = UTC.startOfDay(Date())
        var collected: [VolumeReference] = []
        for _ in 0..<lookback {
            collected += try await listDay(day, icao: icao)
            if Self.sortedUnique(collected).count >= count { break }
            guard let previous = UTC.calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return Array(Self.sortedUnique(collected).suffix(count))
    }

    /// Volumes of one radar on one UTC day (one, rarely two, listing pages).
    func listDay(_ day: Date, icao: String) async throws -> [VolumeReference] {
        let prefix = "\(UTC.dayPath(day))/\(icao)/"
        var references: [VolumeReference] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", prefix)]
            if let token { query.append(("continuation-token", token)) }
            let url = try RadarHTTP.url(archiveURL, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/xml")
            let page = try S3ListingParser.parse(data, source: "NEXRAD S3")
            for object in page.objects {
                if let reference = Self.reference(forKey: object.key, size: object.size, bucketURL: archiveURL),
                   reference.siteID == icao.lowercased() {
                    references.append(reference)
                }
            }
            pages += 1
            guard page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token,
                  pages < 100 else { break }
            token = next
        } while true
        return references
    }

    /// The reference for an archive key `YYYY/MM/DD/ICAO/<ICAO><YYYYMMDD>_<HHMMSS>[_V0n][.gz]`; nil for
    /// anything else (`_MDM`, `.001`, a radar folder that does not match the name).
    static func reference(forKey key: String, size: Int?, bucketURL: String = defaultArchiveURL) -> VolumeReference? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let parsed = NEXRADReader.parseArchiveFileName(String(parts[4])), parsed.icao == parts[3],
              let url = URL(string: bucketURL + key) else { return nil }
        return VolumeReference(sourceID: sourceID, siteID: parsed.icao.lowercased(), nominalTime: parsed.time,
                               url: url, byteCount: size, label: "")
    }

    /// Sorted by time; of several files of one volume (`…_V06` and `…_V06.gz`) the first key in key order.
    static func sortedUnique(_ references: [VolumeReference]) -> [VolumeReference] {
        var seen = Set<Date>()
        return references.sorted { ($0.nominalTime, $0.url.absoluteString) < ($1.nominalTime, $1.url.absoluteString) }
            .filter { seen.insert($0.nominalTime).inserted }
    }

    // MARK: Real-time chunks

    /// One object of the chunk bucket.
    struct Chunk: Sendable, Hashable {
        var key: String
        var url: URL
        var size: Int?
        var name: NEXRADReader.ChunkName
        var lastModified: Date?
    }

    /// The volume directories (1…999) the chunk bucket has for a radar.
    func chunkVolumeNumbers(icao: String) async throws -> [Int] {
        var numbers: [Int] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", "\(icao)/"), ("delimiter", "/")]
            if let token { query.append(("continuation-token", token)) }
            let url = try RadarHTTP.url(chunksURL, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/xml")
            let page = try S3PrefixListingParser.parse(data, source: "NEXRAD chunks")
            for prefix in page.prefixes {
                let fields = prefix.split(separator: "/")
                if fields.count == 2, fields[0] == icao, let n = Int(fields[1]), (1...999).contains(n) { numbers.append(n) }
            }
            pages += 1
            guard page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token, pages < 10 else { break }
            token = next
        } while true
        return Array(Set(numbers)).sorted()
    }

    /// The chunks of one volume directory, in sequence order (`max` limits the listing, e.g. 1 to read the
    /// volume's time).
    func listChunks(icao: String, volume: Int, max: Int? = nil) async throws -> [Chunk] {
        var chunks: [Chunk] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", "\(icao)/\(volume)/")]
            if let max { query.append(("max-keys", String(max))) }
            if let token { query.append(("continuation-token", token)) }
            let url = try RadarHTTP.url(chunksURL, query: query)
            let data = try await RadarHTTP.get(url, session: session, accept: "application/xml")
            let page = try S3ListingParser.parse(data, source: "NEXRAD chunks")
            for object in page.objects {
                if let chunk = Self.chunk(forKey: object.key, size: object.size, lastModified: object.lastModified,
                                          icao: icao, volume: volume, bucketURL: chunksURL) {
                    chunks.append(chunk)
                }
            }
            pages += 1
            guard max == nil, page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token,
                  pages < 10 else { break }
            token = next
        } while true
        return chunks.sorted { ($0.name.volumeTime, $0.name.sequence) < ($1.name.volumeTime, $1.name.sequence) }
    }

    static func chunk(forKey key: String, size: Int?, lastModified: String?, icao: String, volume: Int,
                      bucketURL: String = defaultChunksURL) -> Chunk? {
        let fields = key.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == icao, fields[1] == String(volume),
              let name = NEXRADReader.parseChunkName(String(fields[2])),
              let url = URL(string: bucketURL + key) else { return nil }
        return Chunk(key: key, url: url, size: size, name: name, lastModified: lastModified.flatMap(UTC.parseISO8601))
    }

    /// Candidates for the newest volume directory: the last number of every run of consecutive numbers
    /// (wrapping 999 → 1), the run before the widest gap first, each followed by the (up to
    /// `strayAllowance`) numbers before it: a stray old directory right after the live one (the radar writing
    /// 867, a stray 868) ends the live run, so the newest directory is then not itself a run end. The caller
    /// compares the candidates' times. Empty when every number 1…999 is present.
    static func newestVolumeCandidates(_ numbers: [Int]) -> [Int] {
        let sorted = Array(Set(numbers.filter { (1...999).contains($0) })).sorted()
        guard sorted.count < 999, !sorted.isEmpty else { return [] }
        func next(_ n: Int) -> Int { n == 999 ? 1 : n + 1 }
        func previous(_ n: Int) -> Int { n == 1 ? 999 : n - 1 }
        let present = Set(sorted)
        var ends: [(number: Int, gap: Int)] = []
        for (i, n) in sorted.enumerated() where !present.contains(next(n)) {
            let following = sorted[(i + 1) % sorted.count]
            let gap = (following - n + 999) % 999
            ends.append((n, gap == 0 ? 999 : gap))
        }
        let runEnds = ends.sorted { $0.gap > $1.gap }.map(\.number)
        var candidates = runEnds
        for end in runEnds {
            var n = end
            for _ in 0..<strayAllowance {
                n = previous(n)
                guard present.contains(n) else { break }
                if !candidates.contains(n) { candidates.append(n) }
            }
        }
        return candidates
    }

    /// Stray directories tolerated right after the newest one (`newestVolumeCandidates`).
    static let strayAllowance = 2

    /// The chunks of a directory's newest volume, in sequence order; empty unless its start chunk (`S`) is among
    /// them. A directory can hold a stray chunk of an older volume next to the current volume's chunks (KTLX/868 on
    /// 2026-12-09 kept `20261206-043145-096-I`): mixing them would give the volume the stray's time and file.
    static func newestVolumeChunks(_ chunks: [Chunk]) -> [Chunk] {
        guard let newest = chunks.map(\.name.volumeTime).max() else { return [] }
        let current = chunks.filter { $0.name.volumeTime == newest }.sorted { $0.name.sequence < $1.name.sequence }
        return current.contains { $0.name.kind == "S" } ? current : []
    }

    /// The chunk reference of a directory's newest (possibly unfinished) volume (`newestVolumeChunks`): complete
    /// once the end chunk is listed; nil when the directory holds no volume with its start chunk.
    static func chunkReference(siteID: String, chunks: [Chunk]) -> VolumeReference? {
        let chunks = newestVolumeChunks(chunks)
        guard let first = chunks.first else { return nil }
        let parts = chunks.map { VolumePart(url: $0.url, byteCount: $0.size, time: $0.lastModified) }
        let complete = chunks.contains { $0.name.kind == "E" }
        return VolumeReference(sourceID: sourceID, siteID: siteID, nominalTime: first.name.volumeTime, parts: parts,
                               expectedPartCount: complete ? parts.count : nil, isComplete: complete, label: "chunks")
    }
}

// MARK: - Listing with common prefixes

struct S3PrefixListingPage: Sendable, Equatable {
    var prefixes: [String] = []
    var isTruncated = false
    var nextContinuationToken: String?
}

/// Reads the `CommonPrefixes` of a ListObjectsV2 response made with a delimiter.
final class S3PrefixListingParser: NSObject, XMLParserDelegate {
    private var page = S3PrefixListingPage()
    private var path: [String] = []
    private var text = ""
    private var sawRoot = false
    private var errorCode: String?

    static func parse(_ data: Data, source: String) throws -> S3PrefixListingPage {
        let delegate = S3PrefixListingParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw RadarDataError.malformedListing(source: source, reason: parser.parserError?.localizedDescription ?? "unknown XML error")
        }
        if let code = delegate.errorCode { throw RadarDataError.malformedListing(source: source, reason: "S3 error \(code)") }
        guard delegate.sawRoot else { throw RadarDataError.malformedListing(source: source, reason: "no ListBucketResult element") }
        return delegate.page
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(elementName)
        text = ""
        if path.count == 1, elementName == "ListBucketResult" { sawRoot = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch path {
        case ["ListBucketResult", "CommonPrefixes", "Prefix"]: page.prefixes.append(value)
        case ["ListBucketResult", "IsTruncated"]: page.isTruncated = value.lowercased() == "true"
        case ["ListBucketResult", "NextContinuationToken"]: page.nextContinuationToken = value
        case ["Error", "Code"]: errorCode = value
        default: break
        }
        path.removeLast()
        text = ""
    }
}
