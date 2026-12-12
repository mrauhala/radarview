import Foundation
import RadarModel

/// One user-defined archive, as written in the custom-source configuration (`sources.json` in RadarView's Application
/// Support folder, see `CustomSourceConfiguration`): an S3-compatible object store, an SFTP server or a local directory
/// tree, with a directory template (one listing per UTC day, or per day and site), a file-name pattern that yields the
/// time, site and optional task, and how files group into volumes.
///
/// Values are kept as written (strings for dates) so the settings editor can round-trip them; `resolved()` checks
/// everything and returns the parsed form a `CustomRadarSource` runs on. Secrets are never part of a definition: an
/// S3 source names a `credential` whose key pair lives in the Keychain (`CredentialStore`).
public struct CustomSourceDefinition: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case s3, sftp, directory
    }

    /// S3 request style: `https://endpoint/bucket/key` or `https://bucket.endpoint/key`.
    public enum Addressing: String, Sendable, Hashable, CaseIterable {
        case path, virtual
    }

    /// How listed files become volumes.
    public enum Grouping: String, Sendable, Hashable, CaseIterable {
        /// Every file is a volume.
        case none
        /// The files of one site with the same time are one volume.
        case time
        /// Same time and the same task family: the task without a one-letter member after its last `familySeparator`
        /// (default `_` or `-`: `LOW_A`, `LOW-M` → `LOW`; `SECTOR_NE` is a family of its own).
        case family
    }

    public struct Site: Sendable, Hashable {
        /// The code as the archive writes it ("ABC", "abcde").
        public var code: String
        public var name: String?
        public var latitude: Double?
        public var longitude: Double?
        /// Antenna height above mean sea level, metres.
        public var height: Double?

        public init(code: String, name: String? = nil, latitude: Double? = nil, longitude: Double? = nil, height: Double? = nil) {
            self.code = code; self.name = name; self.latitude = latitude; self.longitude = longitude; self.height = height
        }
    }

    public var id: String
    public var name: String
    public var shortName: String?
    public var attribution: String?
    public var kind: Kind
    // S3
    public var endpoint: String?
    public var bucket: String?
    public var addressing: Addressing?
    public var region: String?
    public var credential: String?
    public var environmentCredentials: Bool?
    // SFTP
    public var host: String?
    public var user: String?
    public var port: Int?
    // Directory tree
    public var root: String?
    // All kinds
    public var directory: String
    public var file: String
    public var group: Grouping?
    public var familySeparator: String?
    /// The id a radar gets (volumes, the site list, the cache), made from its code as the archive writes it:
    /// `"xy{site:lower}"` gives radar `ABC` the id `xyabc`, so files of one radar in two archives that name it
    /// differently share an id. Default: the code in lower case. Paths and names still use the code.
    public var siteID: String?
    public var sites: [Site]?
    /// "YYYY-MM-DD" (UTC): the first and last day the archive holds.
    public var earliest: String?
    public var latest: String?
    /// A rolling archive: only the last `keepDays` days are kept.
    public var keepDays: Int?
    public var cadenceMinutes: Int?

    public init(id: String, name: String, kind: Kind, directory: String, file: String) {
        self.id = id; self.name = name; self.kind = kind; self.directory = directory; self.file = file
    }

    // MARK: Limits and syntax

    static var idPattern: Regex<Substring> { /[a-z][a-z0-9_-]{1,31}/ }
    static var credentialPattern: Regex<Substring> { /[A-Za-z0-9._-]{1,64}/ }
    static var regionPattern: Regex<Substring> { /[a-z0-9-]{1,32}/ }
    static var userPattern: Regex<Substring> { /[A-Za-z0-9._][A-Za-z0-9._-]{0,63}/ }
    /// Host names (or ~/.ssh/config aliases): letters, digits, `.` and `-`, not starting with `-` or `.`.
    static var hostPattern: Regex<Substring> { /[A-Za-z0-9][A-Za-z0-9.-]{0,252}/ }
    static var sitePattern: Regex<Substring> { /[A-Za-z0-9][A-Za-z0-9-]{0,31}/ }
    /// Ids no custom source may take besides the built-in ones.
    static let reservedIDs: Set<String> = ["local", "any", "all", "custom", "file"]
    public static let maximumSources = 50
    public static let maximumSites = 1000
    /// Characters a `siteID` template may add to the code.
    static let maximumSiteIDAffix = 16

    // MARK: Resolving

    /// The checked, parsed form. Throws a `CustomSourceConfigError` listing every problem.
    public func resolved(reservedIDs extra: Set<String> = Set(RadarSources.builtIn.map(\.id))) throws -> ResolvedCustomSource {
        var problems: [String] = []
        func problem(_ key: String, _ text: String) { problems.append("\"\(key)\" \(text)") }
        func template(_ key: String, _ text: String, slash: Bool) -> ArchiveTemplate? {
            do { return try ArchiveTemplate(text, allowsSlash: slash) } catch {
                problem(key, error.message)
                return nil
            }
        }

        if id.wholeMatch(of: Self.idPattern) == nil {
            problem("id", "must be 2–32 characters: a lower-case letter, then lower-case letters, digits, _ or -")
        } else if Self.reservedIDs.contains(id) || extra.contains(id) {
            problem("id", "\"\(id)\" is taken by a built-in source")
        }
        if let message = Self.checkText(name, maximum: 80) { problem("name", message) }
        if let shortName, let message = Self.checkText(shortName, maximum: 16) { problem("shortName", message) }
        if let attribution, let message = Self.checkText(attribution, maximum: 300, allowEmpty: true) { problem("attribution", message) }

        // Location
        var location: ResolvedCustomSource.Location?
        let unused: [(String, Bool)]
        switch kind {
        case .s3:
            unused = [("host", host != nil), ("user", user != nil), ("port", port != nil), ("root", root != nil)]
            var endpointURL: URL?
            if let endpoint {
                switch Self.checkEndpoint(endpoint) {
                case .success(let url): endpointURL = url
                case .failure(let message): problem("endpoint", message.message)
                }
            } else {
                problem("endpoint", "is required for an S3 source")
            }
            var bucketTemplate: ArchiveTemplate?
            if let bucket {
                if let t = template("bucket", bucket, slash: false) {
                    if t.fields.contains(where: { $0 != .year }) {
                        problem("bucket", "may only use {yyyy}")
                    } else if let sample = try? t.expand(.init(year: 2020, month: 1, day: 1)),
                              sample.wholeMatch(of: /[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/) == nil {
                        problem("bucket", "must give a bucket name of 3–63 lower-case letters, digits, . and -")
                    } else {
                        bucketTemplate = t
                    }
                }
            } else {
                problem("bucket", "is required for an S3 source")
            }
            if let region, region.wholeMatch(of: Self.regionPattern) == nil {
                problem("region", "must be lower-case letters, digits and - (e.g. us-east-1)")
            }
            if let credential, credential.wholeMatch(of: Self.credentialPattern) == nil {
                problem("credential", "must be 1–64 letters, digits, . _ or -")
            }
            if let endpointURL, let bucketTemplate {
                location = .s3(endpoint: endpointURL, bucket: bucketTemplate, addressing: addressing ?? .path,
                               region: region ?? "us-east-1", credential: credential,
                               environmentCredentials: environmentCredentials ?? false)
            }
        case .sftp:
            unused = [("endpoint", endpoint != nil), ("bucket", bucket != nil), ("addressing", addressing != nil),
                      ("region", region != nil), ("credential", credential != nil),
                      ("environmentCredentials", environmentCredentials != nil), ("root", root != nil)]
            var valid = true
            if let host {
                if host.wholeMatch(of: Self.hostPattern) == nil || host.hasSuffix(".") || host.contains("..") {
                    problem("host", "must be a host name or ~/.ssh/config alias: letters, digits, . and -, not starting with - (no user@ or :port; use \"user\" and \"port\")")
                    valid = false
                }
            } else {
                problem("host", "is required for an SFTP source")
            }
            if let user, user.wholeMatch(of: Self.userPattern) == nil {
                problem("user", "must be 1–64 letters, digits, . _ or -, not starting with -")
                valid = false
            }
            if let port, !(1...65535).contains(port) {
                problem("port", "must be 1–65535")
                valid = false
            }
            if let host, valid { location = .sftp(host: host, user: user, port: port) }
        case .directory:
            unused = [("endpoint", endpoint != nil), ("bucket", bucket != nil), ("addressing", addressing != nil),
                      ("region", region != nil), ("credential", credential != nil),
                      ("environmentCredentials", environmentCredentials != nil), ("host", host != nil), ("user", user != nil),
                      ("port", port != nil)]
            if let root {
                switch Self.checkRoot(root) {
                case .success(let url): location = .directory(root: url)
                case .failure(let message): problem("root", message.message)
                }
            } else {
                problem("root", "is required for a directory source")
            }
        }
        for (key, present) in unused where present { problem(key, "does not apply to a \(kind.rawValue) source") }

        // Templates
        let directoryTemplate: ArchiveTemplate?
        let trimmedDirectory = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        if trimmedDirectory.isEmpty {
            directoryTemplate = nil   // files directly in the root / bucket
        } else if let t = template("directory", trimmedDirectory, slash: true) {
            if let bad = t.fields.first(where: { !$0.isDayOrSite }) {
                problem("directory", "may only use {yyyy} {MM} {dd} and the site placeholders, not {\(bad.rawValue)}: one listing per day (and site)")
                directoryTemplate = nil
            } else if kind == .s3, t.isAbsolute {
                problem("directory", "is a key prefix inside the bucket: it must not start with /")
                directoryTemplate = nil
            } else if kind == .directory, t.isAbsolute {
                problem("directory", "is relative to \"root\": it must not start with /")
                directoryTemplate = nil
            } else if t.componentTemplates.filter(\.containsSite).count > 1 {
                problem("directory", "may hold the site in one directory level only")
                directoryTemplate = nil
            } else {
                directoryTemplate = t
            }
        } else {
            directoryTemplate = nil
        }
        let fileTemplate = template("file", file, slash: false)
        if let fileTemplate {
            // The year may also come from a bucket per year.
            let bucketFields = (try? bucket.map { try ArchiveTemplate($0, allowsSlash: false) })??.fields ?? []
            let all = fileTemplate.fields.union(directoryTemplate?.fields ?? []).union(kind == .s3 ? bucketFields : [])
            for (field, what) in [(ArchiveTemplate.Field.hour, "{HH}"), (.minute, "{mm}")] where !fileTemplate.contains(field) {
                problem("file", "must contain \(what): the file name gives the volume time")
            }
            for (field, what) in [(ArchiveTemplate.Field.year, "{yyyy}"), (.month, "{MM}"), (.day, "{dd}")] where !all.contains(field) {
                problem("file", "or \"directory\" must contain \(what)")
            }
            if !fileTemplate.containsSite && directoryTemplate?.containsSite != true {
                problem("file", "or \"directory\" must contain the site ({site}, {site:upper} or {site:lower})")
            }
            if (group ?? .none) == .family && !fileTemplate.contains(.task) {
                problem("group", "\"family\" needs {task} in \"file\"")
            }
        }
        if let familySeparator, ![".", "_", "-"].contains(familySeparator) {
            problem("familySeparator", "must be one of . _ -")
        }
        var siteIDTemplate: ArchiveTemplate?
        if let siteID, let t = template("siteID", siteID, slash: false) {
            let sites = t.tokens.filter { if case .field(let f) = $0 { f.isSite } else { false } }.count
            let literal = t.tokens.compactMap { if case .literal(let text) = $0 { text } else { nil } }.joined()
            if let bad = t.fields.first(where: { !$0.isSite }) {
                problem("siteID", "may only use the site placeholder, not {\(bad.rawValue)}")
            } else if sites != 1 {
                problem("siteID", "must contain the site placeholder ({site}, {site:lower} or {site:upper}) once")
            } else if literal.utf8.count > Self.maximumSiteIDAffix
                        || !literal.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d }) {
                problem("siteID", "may add at most \(Self.maximumSiteIDAffix) lower-case letters, digits or - to the site (e.g. \"xy{site:lower}\")")
            } else {
                siteIDTemplate = t
            }
        }
        let mapping = SiteIDMapping(siteIDTemplate)

        // Sites
        var siteTable: [RadarSite]?
        var codes: [String: String] = [:]
        if let sites {
            if sites.isEmpty { problem("sites", "is empty: leave it out to discover sites by listing") }
            if sites.count > Self.maximumSites { problem("sites", "has more than \(Self.maximumSites) entries") }
            var table: [RadarSite] = []
            for (n, site) in sites.prefix(Self.maximumSites).enumerated() {
                let key = "sites[\(n)]"
                guard site.code.wholeMatch(of: Self.sitePattern) != nil else {
                    problem(key + ".code", "must be 1–32 letters, digits or - (not starting with -)")
                    continue
                }
                let siteID = mapping.id(forCode: site.code)
                if codes[siteID] != nil { problem(key + ".code", "\"\(site.code)\" appears twice (codes are compared ignoring case)") }
                if let name = site.name, let message = Self.checkText(name, maximum: 80) { problem(key + ".name", message) }
                if (site.latitude == nil) != (site.longitude == nil) { problem(key, "needs both lat and lon, or neither") }
                if let lat = site.latitude, !(lat.isFinite && (-90...90).contains(lat)) { problem(key + ".lat", "must be -90…90") }
                if let lon = site.longitude, !(lon.isFinite && (-180...180).contains(lon)) { problem(key + ".lon", "must be -180…180") }
                if let h = site.height, !(h.isFinite && (-500...9000).contains(h)) { problem(key + ".height", "must be -500…9000 m") }
                codes[siteID] = site.code
                table.append(RadarSite(id: siteID, name: site.name ?? site.code, latitude: site.latitude ?? .nan,
                                       longitude: site.longitude ?? .nan, height: site.height ?? 0))
            }
            siteTable = table
        }

        // Time span
        let earliestDate = earliest.flatMap { text -> Date? in
            guard let date = Self.parseDay(text) else { problem("earliest", "must be a UTC date YYYY-MM-DD"); return nil }
            return date
        }
        let latestDate = latest.flatMap { text -> Date? in
            guard let date = Self.parseDay(text) else { problem("latest", "must be a UTC date YYYY-MM-DD"); return nil }
            return date
        }
        if let earliestDate, let latestDate, latestDate < earliestDate { problem("latest", "is before \"earliest\"") }
        if let keepDays {
            if !(1...36_500).contains(keepDays) { problem("keepDays", "must be 1–36500") }
            if earliest != nil { problem("keepDays", "and \"earliest\" exclude each other (rolling or archive)") }
        }
        if let cadenceMinutes, !(1...1440).contains(cadenceMinutes) { problem("cadenceMinutes", "must be 1–1440") }

        guard problems.isEmpty, let location, let fileTemplate else {
            throw CustomSourceConfigError(problems: problems.isEmpty ? ["is incomplete"] : problems, sourceLabel: label)
        }
        return ResolvedCustomSource(definition: self, location: location, directory: directoryTemplate, file: fileTemplate,
                                    grouping: group ?? .none, familySeparator: familySeparator ?? ArchiveGrouping.defaultSeparators, siteTable: siteTable,
                                    siteCodes: codes, siteIDs: mapping, earliest: earliestDate, latest: latestDate, keepDays: keepDays,
                                    cadenceMinutes: cadenceMinutes)
    }

    /// "sources[2] (\"archive\")" style label for messages.
    var label: String { id.isEmpty ? "a source" : "\"\(id.prefix(32))\"" }

    static func checkText(_ text: String, maximum: Int, allowEmpty: Bool = false) -> String? {
        if !allowEmpty && text.trimmingCharacters(in: .whitespaces).isEmpty { return "is empty" }
        if text.count > maximum { return "is longer than \(maximum) characters" }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }) {
            return "contains control characters"
        }
        return nil
    }

    struct Message: Error { var message: String }

    /// `https://host[:port]` (http only for this machine), nothing else: no user, path, query or fragment.
    static func checkEndpoint(_ text: String) -> Result<URL, Message> {
        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return .failure(Message(message: "must be an https URL such as https://objects.example.org"))
        }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        guard scheme == "https" || (scheme == "http" && local) else {
            return .failure(Message(message: "must use https (http only for localhost)"))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(Message(message: "must not hold a user name or password (keys go in the Keychain)"))
        }
        guard components.path.isEmpty || components.path == "/", components.query == nil, components.fragment == nil else {
            return .failure(Message(message: "must be just scheme, host and optional port (no path or query)"))
        }
        guard host.wholeMatch(of: hostPattern) != nil || local, !host.hasSuffix(".") else {
            return .failure(Message(message: "has an invalid host name"))
        }
        if let port = components.port, !(1...65535).contains(port) { return .failure(Message(message: "has an invalid port")) }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        clean.port = components.port
        guard let url = clean.url else { return .failure(Message(message: "is not a valid URL")) }
        return .success(url)
    }

    /// An absolute directory (or `~/…`) without `.`/`..` components or control characters.
    static func checkRoot(_ text: String) -> Result<URL, Message> {
        let expanded = (text as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return .failure(Message(message: "must be an absolute path (/… or ~/…)")) }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return .failure(Message(message: "contains control characters"))
        }
        let parts = expanded.split(separator: "/", omittingEmptySubsequences: true)
        if parts.contains(where: { $0 == "." || $0 == ".." }) { return .failure(Message(message: "must not contain . or .. directories")) }
        return .success(URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL)
    }

    static func parseDay(_ text: String) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/), let y = Int(match.1), let m = Int(match.2),
              let d = Int(match.3), (1...12).contains(m), (1...31).contains(d),
              let date = UTC.calendar.date(from: DateComponents(year: y, month: m, day: d)),
              UTC.calendar.component(.day, from: date) == d else { return nil }
        return date
    }
}

/// A definition after `CustomSourceDefinition.resolved()`: templates compiled, dates parsed, defaults applied.
public struct ResolvedCustomSource: Sendable {
    public enum Location: Sendable, Hashable {
        case s3(endpoint: URL, bucket: ArchiveTemplate, addressing: CustomSourceDefinition.Addressing, region: String,
                credential: String?, environmentCredentials: Bool)
        case sftp(host: String, user: String?, port: Int?)
        case directory(root: URL)
    }

    public var definition: CustomSourceDefinition
    public var location: Location
    /// Nil: files lie directly in the bucket / root.
    public var directory: ArchiveTemplate?
    public var file: ArchiveTemplate
    public var grouping: CustomSourceDefinition.Grouping
    /// The characters that may stand before a task's member letter ("_-" unless one is configured).
    public var familySeparator: String
    /// The configured sites (ids from `siteIDs`), or nil to discover them by listing.
    public var siteTable: [RadarSite]?
    /// Site id → the code as the archive writes it (configured sites).
    public var siteCodes: [String: String]
    /// Code ↔ site id.
    public var siteIDs: SiteIDMapping
    public var earliest: Date?
    public var latest: Date?
    public var keepDays: Int?
    public var cadenceMinutes: Int?

    public var id: String { definition.id }
}

/// How a source's radars are named: the id of a code (as the archive writes it), and the code (in lower case) of an
/// id. Without a `siteID` template the id is the code in lower case. Ids are lower-case letters, digits and -.
public struct SiteIDMapping: Sendable {
    private let template: ArchiveTemplate?
    /// The template with literals as written and the site as `{site}`, matched against ids in lower case.
    private let matcher: ArchiveTemplate?

    init(_ template: ArchiveTemplate?) {
        self.template = template
        self.matcher = template.flatMap { t in
            let text = t.tokens.map { token -> String in
                switch token {
                case .literal(let literal): literal
                case .field(let field): field.isSite ? "{site}" : "{\(field.rawValue)}"
                }
            }.joined()
            return try? ArchiveTemplate(text, allowsSlash: false)
        }
    }

    /// True when ids are not simply the codes in lower case.
    public var isMapped: Bool { template != nil }

    public func id(forCode code: String) -> String {
        guard let template, let id = try? template.expand(.init(year: 1970, month: 1, day: 1, site: code)) else { return code.lowercased() }
        return id.lowercased()
    }

    /// The code (lower case) whose id is `id`; nil when this source makes no such id.
    public func code(forID id: String) -> String? {
        let id = id.lowercased()
        guard let matcher else { return id }
        guard let code = matcher.match(id)?.site?.lowercased(), self.id(forCode: code) == id else { return nil }
        return code
    }
}

/// Problems found in the custom-source configuration, each a precise sentence ("\"port\" must be 1–65535").
public struct CustomSourceConfigError: Error, LocalizedError, Sendable, Equatable {
    public var problems: [String]
    /// Which source (`"archive"`), or "" for the file as a whole.
    public var sourceLabel: String

    public init(problems: [String], sourceLabel: String) {
        self.problems = problems
        self.sourceLabel = sourceLabel
    }

    public var errorDescription: String? {
        (sourceLabel.isEmpty ? "" : "Source \(sourceLabel): ") + problems.joined(separator: "; ")
    }
}
