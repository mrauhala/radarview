import Foundation
import RadarModel
import Synchronization

// MARK: - Backends

/// One entry of a directory (or object-store prefix) listing.
struct ArchiveEntry: Sendable, Hashable {
    /// The last path component.
    var name: String
    var size: Int?
    var isDirectory: Bool
}

/// Where a custom source's files live: an S3-compatible store, an SFTP server or a local directory tree.
protocol ArchiveBackend: Sendable {
    /// The entries directly inside `directory` (expanded directory template: relative, or absolute for SFTP; "" for
    /// the top) as of `day` (S3: the bucket of that year). `namePrefix` narrows object-store listings to names that
    /// start with it; other backends may ignore it. A directory that does not exist lists as empty.
    func list(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry]
    /// The URL a volume reference carries for a listed file.
    func fileURL(directory: String, name: String, day: Date) -> URL?
    /// Downloads remote files (nil: local files, read in place).
    var transport: (any VolumeTransport)? { get }
    /// Day listings run at most this many at a time.
    var listingConcurrency: Int { get }
    /// True when `namePrefix` narrows the listing on the server (object stores). Otherwise a directory is listed
    /// whole, once for every site in it, and names are filtered here.
    var narrowsByPrefix: Bool { get }
    /// Listings worth keeping on disk (remote ones).
    var isRemote: Bool { get }
    /// Ends connections kept open between requests.
    func close() async
}

/// Downloads a file of a source that a plain URLSession GET cannot fetch (signed S3, SFTP) into `file`, which the
/// caller created and renames into the cache afterwards. 404-like answers throw `RadarDataError.httpStatus(404)` so a
/// missing part counts as missing.
protocol VolumeTransport: Sendable {
    func download(_ url: URL, to file: URL, expectedBytes: Int?, progress: ProgressFanout) async throws
}

/// Errors of custom sources, written for the person who configured them. They never contain secrets.
public enum CustomSourceError: Error, LocalizedError, Sendable, Equatable {
    /// HTTP 401/403 from an object store. `hint` says what to do (credentials missing, rejected, signature).
    case accessDenied(source: String, hint: String)
    /// ssh/sftp failed; `message` is OpenSSH's own text with what to check.
    case ssh(source: String, message: String)
    /// A listed name or URL that is refused (path traversal, wrong host).
    case refused(source: String, reason: String)
    case rangeTooLong(source: String, days: Int)
    /// No configured or discoverable site has this id.
    case unknownSite(source: String, siteID: String)
    /// Live mode follows the public sources' feeds only.
    case noLiveMode(source: String)

    public var errorDescription: String? {
        switch self {
        case let .accessDenied(source, hint): "\(source): access denied: \(hint)"
        case let .ssh(source, message): "\(source): \(message)"
        case let .refused(source, reason): "\(source): refused \(reason)"
        case let .rangeTooLong(source, days): "\(source): at most \(days) days can be listed at once"
        case let .unknownSite(source, siteID): "\(source): no site \"\(siteID)\" (configure it in \"sites\", or check the listing)"
        case let .noLiveMode(source): "\(source): live mode is available for the public sources only; load the latest volumes instead"
        }
    }
}

// MARK: - Grouping

/// One listed file whose name matched the file pattern.
public struct ArchiveFile: Sendable, Hashable {
    public var url: URL
    public var name: String
    /// The site code as written in the archive.
    public var siteCode: String
    public var time: Date
    public var task: String?
    public var size: Int?

    public init(url: URL, name: String, siteCode: String, time: Date, task: String? = nil, size: Int? = nil) {
        self.url = url; self.name = name; self.siteCode = siteCode; self.time = time; self.task = task; self.size = size
    }
}

/// Groups listed files into volumes (`CustomSourceDefinition.Grouping`): every file alone; all files of a site with
/// one time; or the files of one time and task family, where the family is the task without a one-letter member
/// suffix after its last separator, `_` or `-` unless the source names one (`LOW_A` … `LOW_M` and `LOW-A` …
/// `LOW-M` → `LOW`; `SCAN_A`, `SCAN_B` → `SCAN`; `WIDE` and `SECTOR_NE` stay what they are): with `_` the rule
/// `IRISFileName` applies to local IRIS files. Parts are ordered by file name, so a volume of single-sweep files
/// reaches the reader as one multi-part reference (`ODIMReader.readMerged` orders the sweeps).
/// The volume's label is the family (or the task for single files), so volumes of different tasks at the same time
/// stay apart. Site ids are the codes in lower case.
public enum ArchiveGrouping {
    /// The family of `task`; `separators`: the characters that may stand before the member letter.
    public static func family(of task: String?, separators: String = defaultSeparators) -> String {
        guard let task, !task.isEmpty else { return "" }
        guard let index = task.lastIndex(where: { separators.contains($0) }), index > task.startIndex else { return task }
        let member = task[task.index(after: index)...]
        guard member.count == 1, let letter = member.first, letter.isASCII, letter.isLetter else { return task }
        return String(task[..<index])
    }

    public static let defaultSeparators = "_-"

    /// `siteID`: the id of a site code (`SiteIDMapping`; by default the code in lower case).
    public static func volumes(_ files: [ArchiveFile], grouping: CustomSourceDefinition.Grouping, separators: String = defaultSeparators,
                               sourceID: String, siteID: (String) -> String = { $0.lowercased() }) -> [VolumeReference] {
        struct Key: Hashable { var site: String; var time: Date; var label: String; var name: String }
        var groups: [Key: [ArchiveFile]] = [:]
        var ids: [String: String] = [:]
        for file in files {
            let site: String
            if let known = ids[file.siteCode] { site = known } else { site = siteID(file.siteCode); ids[file.siteCode] = site }
            let key: Key
            switch grouping {
            case .none: key = Key(site: site, time: file.time, label: file.task ?? "", name: file.name)
            case .time: key = Key(site: site, time: file.time, label: "", name: "")
            case .family: key = Key(site: site, time: file.time, label: family(of: file.task, separators: separators), name: "")
            }
            groups[key, default: []].append(file)
        }
        var references: [VolumeReference] = []
        for (key, members) in groups {
            var seen = Set<URL>()
            let parts = members.sorted { $0.name < $1.name }.filter { seen.insert($0.url).inserted }
            guard let first = parts.first else { continue }
            if parts.count == 1 {
                references.append(VolumeReference(sourceID: sourceID, siteID: key.site, nominalTime: key.time, url: first.url,
                                                  byteCount: first.size, label: key.label))
            } else {
                references.append(VolumeReference(sourceID: sourceID, siteID: key.site, nominalTime: key.time,
                                                  parts: parts.map { VolumePart(url: $0.url, byteCount: $0.size, time: $0.time) },
                                                  label: key.label))
            }
        }
        return references.sorted { ($0.nominalTime, $0.label, $0.id) < ($1.nominalTime, $1.label, $1.id) }
    }
}

// MARK: - Listings

/// A day listing matched against a source's file template: the files of each site (by code in lower case; "" for
/// names without a site, whose folder names it) and the site codes seen. Volumes are grouped once per site, when first
/// asked for, and kept with the listing.
final class ParsedListing: Sendable {
    let files: [String: [ArchiveFile]]
    let sites: [String]
    let fileCount: Int
    let at = Date()
    private let volumesBySite = Mutex([String: [VolumeReference]]())

    init(files: [String: [ArchiveFile]], sites: [String]) {
        self.files = files
        self.sites = sites
        self.fileCount = files.values.reduce(0) { $0 + $1.count }
    }

    /// The files of `code` (those whose name has no site belong to the site of the folder).
    func files(of code: String) -> [ArchiveFile] {
        let own = files[code.lowercased()] ?? []
        guard let unnamed = files[""], !unnamed.isEmpty else { return own }
        return own + unnamed.map { var file = $0; file.siteCode = code; return file }
    }

    func volumes(of code: String, group: ([ArchiveFile]) -> [VolumeReference]) -> [VolumeReference] {
        let key = code.lowercased()
        if let hit = volumesBySite.withLock({ $0[key] }) { return hit }
        let made = group(files(of: code))
        volumesBySite.withLock { $0[key] = made }
        return made
    }
}

/// Work that several callers wait for under one key (a listing, a match): it runs once, and is cancelled when the last
/// caller waiting for it is.
final class SharedWork<Value: Sendable>: Sendable {
    private struct Entry {
        var task: Task<Value, any Error>
        var waiters: Int
        var id: UInt64
    }
    private let state = Mutex((entries: [String: Entry](), next: UInt64(0)))

    func run(_ key: String, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let (task, id) = state.withLock { s -> (Task<Value, any Error>, UInt64) in
            if var entry = s.entries[key] {
                entry.waiters += 1
                s.entries[key] = entry
                return (entry.task, entry.id)
            }
            s.next += 1
            let task = Task { try await work() }
            s.entries[key] = Entry(task: task, waiters: 1, id: s.next)
            return (task, s.next)
        }
        defer {
            state.withLock { s in
                guard var entry = s.entries[key], entry.id == id else { return }
                entry.waiters -= 1
                if entry.waiters <= 0 { s.entries[key] = nil } else { s.entries[key] = entry }
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            let alone = state.withLock { s in s.entries[key].map { $0.id == id && $0.waiters <= 1 } ?? false }
            if alone { task.cancel() }
        }
    }
}

// MARK: - Source

/// A `RadarSource` defined by the user (`CustomSourceDefinition`): lists one UTC day (or day and site) at a time,
/// matches names against the file pattern, groups files into volumes and hands out references whose downloads go
/// through the source's transport (`VolumeStore` asks `CustomSourceRegistry` for it by source id).
///
/// Sites come from the configured table, or are discovered by listing recent days (cached for 10 minutes), together
/// with every site a listing has shown before (kept on disk); their coordinates are then unknown (NaN) until a file is
/// opened, which carries its own. A directory is listed once per day for all the sites in it (a flat day folder of
/// every radar is never listed per site), one listing at a time per directory; listings of days before yesterday are
/// kept in memory and, for remote archives, on disk (`ListingDiskCache`), recent ones for a minute. A day or site
/// that is missing lists as empty.
public final class CustomRadarSource: RadarSource, Sendable {
    public let id: String
    public let name: String
    public let attribution: String
    public let spec: ResolvedCustomSource
    let backend: any ArchiveBackend

    static let discoveryLifetime: TimeInterval = 600
    static let discoveryDays = 4
    static let maximumDays = 62
    static let maximumLookbackDays = 14
    static let listingCacheEntries = 64
    /// Today's and yesterday's listings are reused this long.
    static let recentListingLifetime: TimeInterval = 60

    private struct State {
        var discovered: (sites: [RadarSite], codes: [String: String], at: Date)?
        /// Site codes (as written) any listing has shown, this session and before.
        var known: [String: String] = [:]
        var knownLoaded = false
        var listings: [String: (entries: [ArchiveEntry], at: Date)] = [:]
        var listingOrder: [String] = []
        /// Listings matched against the file template, by listing key; `parsedFiles` counts their files.
        var parsed: [String: ParsedListing] = [:]
        var parsedOrder: [String] = []
        var parsedFiles = 0
        /// How many listings were matched (tests).
        var parseCount = 0
    }
    private let state = Mutex(State())
    private let listingWork = SharedWork<[ArchiveEntry]>()
    private let parseWork = SharedWork<ParsedListing>()
    /// Matched listings kept in memory, in files (a flat day folder of every radar holds some 37,000).
    static let parsedFileBudget = 250_000
    let diskCache: ListingDiskCache?

    init(spec: ResolvedCustomSource, backend: any ArchiveBackend, diskCache: ListingDiskCache? = nil) {
        self.spec = spec
        self.backend = backend
        self.diskCache = backend.isRemote ? diskCache : nil
        self.id = spec.definition.id
        self.name = spec.definition.name
        self.attribution = spec.definition.attribution ?? ""
    }

    /// A source with the backend its kind calls for.
    public convenience init(_ spec: ResolvedCustomSource, credentials: any CredentialStore, session: URLSession? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment, diskCache: ListingDiskCache? = nil) {
        let backend: any ArchiveBackend
        switch spec.location {
        case let .s3(endpoint, bucket, addressing, region, credential, useEnvironment):
            let provider = S3CredentialProvider(name: credential, useEnvironment: useEnvironment, store: credentials,
                                                environment: environment)
            backend = S3Archive(sourceName: spec.definition.name, endpoint: endpoint, bucket: bucket, addressing: addressing,
                                region: region, credentials: provider, session: session ?? RadarHTTP.session)
        case let .sftp(host, user, port):
            backend = SFTPArchive(sourceName: spec.definition.name, connection: .shared(host: host, user: user, port: port))
        case let .directory(root):
            backend = LocalArchive(root: root)
        }
        self.init(spec: spec, backend: backend, diskCache: diskCache)
    }

    /// What a listing depends on besides the day and folder: the server or root (a changed definition lists anew).
    var locationKey: String {
        switch spec.location {
        case let .s3(endpoint, bucket, addressing, _, _, _): "s3|\(endpoint.absoluteString)|\(bucket)|\(addressing.rawValue)"
        case let .sftp(host, user, port): "sftp|" + SFTPConnection.key(host, user, port)
        case let .directory(root): "dir|\(root)"
        }
    }

    /// What the site codes a listing shows depend on.
    var sitesKey: String { "\(locationKey)|\(spec.directory?.description ?? "")|\(spec.file.description)" }

    public var shortName: String { spec.definition.shortName ?? id }
    /// True when the sites come from the configuration (listing them needs no network).
    public var hasSiteTable: Bool { spec.siteTable != nil }

    public var retention: SourceRetention {
        let cadence = spec.cadenceMinutes.map { "a volume every \($0) min" } ?? "volume cadence not configured"
        if let days = spec.keepDays {
            return SourceRetention(kind: .rolling(depth: TimeInterval(days) * 86_400), summary: "Last \(days) days (rolling)",
                                   publicationDelay: cadence)
        }
        let until = spec.latest.map { " to " + Self.dayText($0) } ?? ""
        if let earliest = spec.earliest {
            return SourceRetention(kind: .archive(since: earliest), summary: "Archive from \(Self.dayText(earliest))" + until,
                                   publicationDelay: cadence)
        }
        return SourceRetention(kind: .archive(since: Date(timeIntervalSince1970: 0)),
                               summary: "Archive" + (until.isEmpty ? " (span not configured)" : until), publicationDelay: cadence)
    }

    static func dayText(_ date: Date) -> String { UTC.dayPath(date).replacingOccurrences(of: "/", with: "-") }

    // MARK: RadarSource

    public func sites() async throws -> [RadarSite] {
        if let table = spec.siteTable { return table }
        if let cached = state.withLock({ $0.discovered }), Date().timeIntervalSince(cached.at) < Self.discoveryLifetime {
            return cached.sites
        }
        var lastError: (any Error)?
        for day in discoveryDays() {
            do {
                if try await !discoverSites(on: day).isEmpty { break }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        // Recent days may be missing from an archive: the sites seen on other days (and in earlier sessions) count.
        let known = knownCodes()
        if known.isEmpty, let lastError { throw lastError }
        return remember(known)
    }

    /// Site codes seen so far (loaded from disk once).
    func knownCodes() -> [String] {
        let load = state.withLock { s -> Bool in
            defer { s.knownLoaded = true }
            return !s.knownLoaded
        }
        if load, let stored = diskCache?.sites(sourceID: id, key: sitesKey) { learn(stored, persist: false) }
        return state.withLock { $0.known.values.sorted() }
    }

    /// Adds site codes a listing showed; new ones are written to disk.
    func learn(_ codes: [String], persist: Bool = true) {
        let valid = codes.filter { $0.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil }
        let all = state.withLock { s -> [String]? in
            var added = false
            for code in valid where s.known[code.lowercased()] == nil {
                s.known[code.lowercased()] = code
                added = true
            }
            if added, let at = s.discovered?.at { s.discovered = siteList(Array(s.known.values), at: at) }
            return added ? s.known.values.sorted() : nil
        }
        if persist, let all { diskCache?.storeSites(all, sourceID: id, key: sitesKey) }
    }

    /// The sites a listing of `day` shows (the "Test" button and discovery). Codes keep the archive's case.
    public func discoverSites(on day: Date) async throws -> [String] {
        let values = ArchiveTemplate.Values(day: day)
        var codes: [String] = []
        if let directory = spec.directory, directory.containsSite {
            let components = directory.componentTemplates
            guard let index = components.firstIndex(where: \.containsSite) else { return [] }
            let parent = try components[..<index].map { try $0.expand(values) }.joined(separator: "/")
            let prefix = directory.isAbsolute ? "/" + parent : parent
            for entry in try await cachedList(prefix, day: day, namePrefix: "") where entry.isDirectory {
                if let site = components[index].match(entry.name)?.site { codes.append(site) }
            }
        } else {
            let directory = try spec.directory?.expand(values) ?? ""
            codes = try await parsedListing(directory, day: day, namePrefix: spec.file.expandedPrefix(values)).sites
        }
        var seen = Set<String>()
        // Unique first: the pattern check is not cheap, and a folder may hold thousands of names of one site.
        let found = codes.filter { seen.insert($0.lowercased()).inserted }
            .filter { $0.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil }.sorted()
        _ = knownCodes()
        learn(found)
        return found
    }

    private func remember(_ codes: [String]) -> [RadarSite] {
        let list = siteList(codes, at: Date())
        state.withLock { $0.discovered = list }
        return list.sites
    }

    /// Sites named by their codes (as the archive writes them), with ids from the source's `siteID` rule; `codes`:
    /// site id → code.
    private func siteList(_ codes: [String], at: Date) -> (sites: [RadarSite], codes: [String: String], at: Date) {
        let sorted = codes.map { (id: spec.siteIDs.id(forCode: $0), code: $0) }.sorted { $0.id < $1.id }
        let sites = sorted.map { RadarSite(id: $0.id, name: $0.code, latitude: .nan, longitude: .nan, height: 0) }
        return (sites, Dictionary(sorted.map { ($0.id, $0.code) }, uniquingKeysWith: { a, _ in a }), at)
    }

    /// Today (or the archive's last day) and a few days before it, not before the archive's first day.
    func discoveryDays(now: Date = Date()) -> [Date] {
        var day = UTC.startOfDay(min(now, spec.latest ?? now))
        var days: [Date] = []
        for _ in 0..<Self.discoveryDays {
            if let earliest = spec.earliest, day < earliest { break }
            days.append(day)
            guard let previous = UTC.calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return days
    }

    /// A radar of a source without a site table that its recent listings did not show (an archive that ended, or a
    /// radar that was off): `text` is a site id of this source or a code as the archive writes it; no position until
    /// a file is read.
    public func assumedSite(_ text: String) -> RadarSite? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard spec.siteTable == nil else { return nil }
        let code = spec.siteIDs.isMapped ? spec.siteIDs.code(forID: text) ?? text : text
        guard code.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil else { return nil }
        return RadarSite(id: spec.siteIDs.id(forCode: code), name: code, latitude: .nan, longitude: .nan, height: 0)
    }

    /// The archive's code for a site id (by default ids are codes in lower case; see `SiteIDMapping`).
    func code(for site: RadarSite) async throws -> String {
        let id = site.id.lowercased()
        if let code = spec.siteCodes[id] { return code }
        if spec.siteTable != nil { throw CustomSourceError.unknownSite(source: name, siteID: site.id) }
        if let code = state.withLock({ $0.discovered?.codes[id] }) { return code }
        guard let key = spec.siteIDs.code(forID: id) else { throw CustomSourceError.unknownSite(source: name, siteID: site.id) }
        // Upper- or lower-case placeholders fix the case; a discovered site's name is its code as written; otherwise
        // discovery tells it.
        let fields = spec.file.fields.union(spec.directory?.fields ?? [])
        if !fields.contains(.site) { return key }
        if site.name.lowercased() == key, site.name.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil { return site.name }
        if (try? await sites()) != nil, let code = state.withLock({ $0.discovered?.codes[id] }) { return code }
        guard key.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil else {
            throw CustomSourceError.unknownSite(source: name, siteID: site.id)
        }
        return key
    }

    public func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        let code = try await code(for: site)
        let days = clipped(FMISource.utcDays(covering: interval))
        guard days.count <= Self.maximumDays else { throw CustomSourceError.rangeTooLong(source: name, days: Self.maximumDays) }
        var volumes: [VolumeReference] = []
        let width = max(1, backend.listingConcurrency)
        var start = 0
        while start < days.count {
            let batch = days[start..<min(start + width, days.count)]
            try await withThrowingTaskGroup(of: [VolumeReference].self) { group in
                for day in batch { group.addTask { try await self.dayVolumes(on: day, code: code) } }
                for try await found in group { volumes += found.filter { interval.contains($0.nominalTime) } }
            }
            start += width
        }
        return Self.ordered(volumes)
    }

    static func ordered(_ volumes: [VolumeReference]) -> [VolumeReference] {
        volumes.sorted { ($0.nominalTime, $0.label, $0.id) < ($1.nominalTime, $1.label, $1.id) }
    }

    public func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] {
        guard count > 0 else { return [] }
        let code = try await code(for: site)
        let perDay = 1440 / max(1, spec.cadenceMinutes ?? 5)
        let lookback = min(Self.maximumLookbackDays, count / max(1, perDay) + 2)
        let now = Date()
        var day = UTC.startOfDay(min(now, spec.latest ?? now))
        var volumes: [VolumeReference] = []
        for _ in 0..<lookback {
            if let earliest = spec.earliest, day < earliest { break }
            volumes += try await dayVolumes(on: day, code: code).filter { $0.nominalTime <= now.addingTimeInterval(600) }
            if volumes.count >= count { break }
            guard let previous = UTC.calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return Array(Self.ordered(volumes).suffix(count))
    }

    func grouped(_ files: [ArchiveFile]) -> [VolumeReference] {
        ArchiveGrouping.volumes(files, grouping: spec.grouping, separators: spec.familySeparator, sourceID: id,
                                siteID: spec.siteIDs.id(forCode:))
    }

    /// Days within the configured span.
    func clipped(_ days: [Date]) -> [Date] {
        days.filter { day in
            if let earliest = spec.earliest, day < earliest { return false }
            if let latest = spec.latest, day > latest { return false }
            return true
        }
    }

    // MARK: Listing

    /// The files of one site listed for one UTC day, matched against the file pattern.
    func files(on day: Date, code: String) async throws -> [ArchiveFile] {
        try await parsedListing(on: day, code: code).files(of: code)
    }

    /// The volumes of one site on one UTC day (grouped once per listing and site, then kept with it).
    func dayVolumes(on day: Date, code: String) async throws -> [VolumeReference] {
        try await parsedListing(on: day, code: code).volumes(of: code) { grouped($0) }
    }

    func parsedListing(on day: Date, code: String) async throws -> ParsedListing {
        let values = ArchiveTemplate.Values(day: day, site: code)
        let directory = try spec.directory?.expand(values) ?? ""
        return try await parsedListing(directory, day: day, namePrefix: spec.file.expandedPrefix(values))
    }

    /// The listing of `directory` for `day`, matched once against the file template and kept (as long as the
    /// listing itself: past days for the session, recent ones for a minute). Concurrent requests share one match.
    func parsedListing(_ directory: String, day: Date, namePrefix: String) async throws -> ParsedListing {
        let key = listingKey(directory, day: day, namePrefix: namePrefix)
        let stable = isStable(day)
        let hit = state.withLock { s -> ParsedListing? in
            guard let parsed = s.parsed[key], stable || Date().timeIntervalSince(parsed.at) < Self.recentListingLifetime else { return nil }
            return parsed
        }
        if let hit { return hit }
        return try await parseWork.run(key) { [self] in
            let entries = try await cachedList(directory, day: day, namePrefix: namePrefix)
            let parsed = parse(entries, directory: directory, day: day)
            keepParsed(parsed, key: key)
            // A folder of every site's files shows all of them.
            if !(spec.directory?.containsSite ?? false), !parsed.sites.isEmpty {
                _ = knownCodes()
                learn(parsed.sites)
            }
            return parsed
        }
    }

    /// Matches every name of a listing once: files by site, and the sites seen.
    func parse(_ entries: [ArchiveEntry], directory: String, day: Date) -> ParsedListing {
        state.withLock { $0.parseCount += 1 }
        let dayComponents = UTC.calendar.dateComponents([.year, .month, .day], from: day)
        var bySite: [String: [ArchiveFile]] = [:]
        var codes: [String: String] = [:]
        for entry in entries where !entry.isDirectory {
            guard let captures = spec.file.match(entry.name), let time = Self.time(captures, day: dayComponents),
                  let url = backend.fileURL(directory: directory, name: entry.name, day: day) else { continue }
            let site = captures.site ?? ""
            let key = site.lowercased()
            if !site.isEmpty, codes[key] == nil { codes[key] = site }
            bySite[key, default: []].append(ArchiveFile(url: url, name: entry.name, siteCode: site, time: time, task: captures.task,
                                                        size: entry.size))
        }
        let sites = codes.values.filter { $0.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil }.sorted()
        return ParsedListing(files: bySite, sites: sites)
    }

    private func keepParsed(_ parsed: ParsedListing, key: String) {
        state.withLock { s in
            if let old = s.parsed[key] {
                s.parsedFiles -= old.fileCount
                s.parsedOrder.removeAll { $0 == key }
            }
            s.parsed[key] = parsed
            s.parsedOrder.append(key)
            s.parsedFiles += parsed.fileCount
            while s.parsedFiles > Self.parsedFileBudget, s.parsedOrder.count > 1 {
                let oldest = s.parsedOrder.removeFirst()
                s.parsedFiles -= s.parsed.removeValue(forKey: oldest)?.fileCount ?? 0
            }
            // The text of the listing is not needed in memory any more (the disk keeps it).
            if s.listings.removeValue(forKey: key) != nil { s.listingOrder.removeAll { $0 == key } }
        }
    }

    /// How many listings were matched so far (tests).
    var parseCount: Int { state.withLock { $0.parseCount } }

    func listingKey(_ directory: String, day: Date, namePrefix: String) -> String {
        "\(locationKey)|\(UTC.iso8601(day))|\(directory)|\(backend.narrowsByPrefix ? namePrefix : "")"
    }

    /// Days before yesterday: an archive's past does not change.
    func isStable(_ day: Date) -> Bool { day < UTC.startOfDay(Date()).addingTimeInterval(-86_400) }

    static func time(_ c: ArchiveTemplate.Captures, day: DateComponents) -> Date? {
        guard let hour = c.hour, let minute = c.minute, hour < 24, minute < 60, (c.second ?? 0) < 60 else { return nil }
        let year = c.year ?? day.year, month = c.month ?? day.month, dayOfMonth = c.day ?? day.day
        guard let year, let month, let dayOfMonth, (1...12).contains(month), (1...31).contains(dayOfMonth),
              let date = UTC.calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth, hour: hour,
                                                                minute: minute, second: c.second ?? 0)),
              UTC.calendar.component(.day, from: date) == dayOfMonth else { return nil }
        return date
    }

    /// A listing: from memory (days before yesterday: for the session; recent days: for a minute), from disk (past
    /// days of a remote archive), or from the backend, one request at a time per folder however many sites ask.
    func cachedList(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry] {
        let prefix = backend.narrowsByPrefix ? namePrefix : ""
        let key = listingKey(directory, day: day, namePrefix: namePrefix)
        let stable = isStable(day)
        let hit = state.withLock { s -> [ArchiveEntry]? in
            guard let cached = s.listings[key], stable || Date().timeIntervalSince(cached.at) < Self.recentListingLifetime else { return nil }
            return cached.entries
        }
        if let hit { return hit }
        return try await listingWork.run(key) { [self] in
            if stable, let diskCache, let stored = diskCache.entries(sourceID: id, key: key) {
                keep(stored, key: key)
                return stored
            }
            let entries = try await backend.list(directory, day: day, namePrefix: prefix)
            keep(entries, key: key)
            if stable, let diskCache { diskCache.store(entries, sourceID: id, key: key) }
            return entries
        }
    }

    private func keep(_ entries: [ArchiveEntry], key: String) {
        state.withLock { s in
            if s.listings[key] == nil { s.listingOrder.append(key) }
            s.listings[key] = (entries, Date())
            while s.listingOrder.count > Self.listingCacheEntries { s.listings[s.listingOrder.removeFirst()] = nil }
        }
    }

    var transport: (any VolumeTransport)? { backend.transport }

    /// Ends connections kept open between requests (an SFTP control master).
    public func closeConnections() async { await backend.close() }
    func close() async { await backend.close() }

    // MARK: Test

    /// What one day holds: sites, and for one site the volumes (the settings' "Test" button). Errors are thrown.
    public func test(day: Date, siteID: String?) async throws -> CustomSourceTestReport {
        let clock = ContinuousClock()
        let start = clock.now
        let codes: [String]
        if let table = spec.siteTable {
            codes = table.map { spec.siteCodes[$0.id] ?? $0.id }
        } else {
            codes = try await discoverSites(on: day)
        }
        // A site id of this source, or a code as the archive writes it.
        let chosen = siteID.map { typed -> String in
            let text = typed.lowercased()
            return codes.first { spec.siteIDs.id(forCode: $0) == text } ?? codes.first { $0.lowercased() == text }
                ?? spec.siteIDs.code(forID: text) ?? typed
        } ?? codes.first
        var report = CustomSourceTestReport(day: day, sites: codes, siteID: chosen.map(spec.siteIDs.id(forCode:)), volumes: [],
                                            files: 0, bytes: nil, seconds: 0)
        if let code = chosen {
            let files = try await self.files(on: UTC.startOfDay(day), code: code)
            report.files = files.count
            let sizes = files.compactMap(\.size)
            report.bytes = sizes.isEmpty ? nil : sizes.reduce(0, +)
            report.volumes = try await dayVolumes(on: UTC.startOfDay(day), code: code)
        }
        let elapsed = (clock.now - start).components
        report.seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18
        return report
    }
}

/// What `CustomRadarSource.test(day:siteID:)` found.
public struct CustomSourceTestReport: Sendable {
    public var day: Date
    /// Site codes found (or configured).
    public var sites: [String]
    public var siteID: String?
    public var volumes: [VolumeReference]
    /// Files of `siteID` that matched the file pattern.
    public var files: Int
    public var bytes: Int?
    public var seconds: Double

    /// A few lines for the settings pane.
    public var summary: String {
        var lines = ["\(CustomRadarSource.dayText(day)): \(sites.count) site\(sites.count == 1 ? "" : "s")"
                     + (sites.isEmpty ? "" : " (" + sites.prefix(12).joined(separator: ", ") + (sites.count > 12 ? ", …" : "") + ")")]
        if let siteID {
            var line = "\(siteID): \(files) file\(files == 1 ? "" : "s") in \(volumes.count) volume\(volumes.count == 1 ? "" : "s")"
            if let bytes { line += String(format: ", %.1f MB", Double(bytes) / 1e6) }
            lines.append(line)
            if let first = volumes.first, let last = volumes.last {
                let labels = Set(volumes.map(\.label)).filter { !$0.isEmpty }.sorted()
                lines.append("\(UTC.iso8601(first.nominalTime)) … \(UTC.iso8601(last.nominalTime))"
                             + (labels.isEmpty ? "" : "; tasks " + labels.prefix(8).joined(separator: ", ")))
                let parts = volumes.map { $0.allParts.count }
                if let most = parts.max(), most > 1 { lines.append("up to \(most) files per volume") }
            }
        }
        lines.append(String(format: "listed in %.1f s", seconds))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Registry

/// The custom sources in use: `RadarSources.all`, `SourceCatalog` and `VolumeStore` consult `shared`. The app loads it
/// from the configuration file at launch and on change (`CustomSourceConfiguration`); tests build their own registry.
public final class CustomSourceRegistry: Sendable {
    public static let shared = CustomSourceRegistry(diskCache: .standard)
    /// Posted (on the thread that installed) after the sources changed.
    public static let didChange = Notification.Name("net.radarview.customSourcesDidChange")

    private struct State {
        var sources: [CustomRadarSource] = []
        var problems: [String] = []
        var url: URL?
    }
    private let state = Mutex(State())
    public let credentials: any CredentialStore
    let session: URLSession?
    /// Where remote sources keep past days' listings (nil: in memory only).
    public let diskCache: ListingDiskCache?

    public init(credentials: any CredentialStore = KeychainCredentialStore(), session: URLSession? = nil,
                diskCache: ListingDiskCache? = nil) {
        self.credentials = credentials
        self.session = session
        self.diskCache = diskCache
    }

    public var sources: [CustomRadarSource] { state.withLock { $0.sources } }
    /// Problems of the last load, one line each.
    public var problems: [String] { state.withLock { $0.problems } }
    /// The file of the last load.
    public var configurationURL: URL? { state.withLock { $0.url } }

    public func source(id: String) -> CustomRadarSource? {
        state.withLock { $0.sources.first { $0.id == id } }
    }

    /// Replaces the sources with those of `configuration`; connections of the old ones are closed.
    public func install(_ configuration: CustomSourceConfiguration, from url: URL? = nil) {
        let sources = configuration.resolved.map { CustomRadarSource($0, credentials: credentials, session: session, diskCache: diskCache) }
        let old = state.withLock { s -> [CustomRadarSource] in
            let old = s.sources
            s.sources = sources
            s.problems = configuration.problems
            if let url { s.url = url }
            return old
        }
        if !old.isEmpty { Task.detached { for source in old { await source.close() } } }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Loads `url` (a missing file means no custom sources) and installs what is valid. Returns the configuration
    /// with its problems; a file that cannot be read at all keeps the current sources and reports why.
    @discardableResult
    public func load(from url: URL) -> CustomSourceConfiguration {
        do {
            let configuration = try CustomSourceConfiguration.load(from: url)
            install(configuration, from: url)
            return configuration
        } catch {
            let message = "\(url.lastPathComponent): " + ((error as? CustomSourceConfigError)?.problems.joined(separator: "; ")
                                                           ?? error.localizedDescription)
            state.withLock { s in
                s.problems = [message]
                s.url = url
            }
            NotificationCenter.default.post(name: Self.didChange, object: self)
            return CustomSourceConfiguration(problems: [message])
        }
    }

    func transport(forSourceID id: String) -> (any VolumeTransport)? {
        state.withLock { $0.sources.first { $0.id == id } }?.transport
    }

    /// Ends kept-open connections (SFTP control masters). Call before the process exits.
    public func closeConnections() async {
        for source in sources { await source.close() }
    }
}
