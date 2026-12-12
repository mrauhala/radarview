import Foundation

/// The custom-source configuration file: `~/Library/Application Support/RadarView/sources.json`, or the file
/// `RADARVIEW_SOURCES_FILE` names (tests and private set-ups point it elsewhere).
///
/// ```json
/// { "version": 1,
///   "sources": [ { "id": "archive", "name": "Radar archive", "kind": "s3",
///                  "endpoint": "https://objects.example.org", "bucket": "radar-{yyyy}",
///                  "directory": "{yyyy}/{MM}/{dd}/{site}/", "file": "{yyyy}{MM}{dd}{HH}{mm}_{site}.h5" } ] }
/// ```
///
/// Parsing is strict: unknown keys, wrong types and invalid values are reported with the source and key they belong
/// to. A source with problems is left out (and reported); the others still load. A file that is not JSON, too large
/// or of another version loads nothing. Every value is treated as data: hosts, paths and templates are checked
/// before anything is sent anywhere (`CustomSourceDefinition.resolved()`).
public struct CustomSourceConfiguration: Sendable {
    public static let environmentKey = "RADARVIEW_SOURCES_FILE"
    public static let fileName = "sources.json"
    public static let currentVersion = 1
    static let maximumFileBytes = 1 << 20

    public var definitions: [CustomSourceDefinition]
    /// The sources that passed every check, in file order.
    public var resolved: [ResolvedCustomSource]
    /// One line per problem ("Source \"raw\": \"port\" must be 1–65535").
    public var problems: [String]
    /// Entries of the file that are not in `definitions` (not an object, unknown keys, wrong types): an editor that
    /// rewrote the file from `definitions` would lose them.
    public var unreadableEntries = 0

    public init(definitions: [CustomSourceDefinition] = [], resolved: [ResolvedCustomSource] = [], problems: [String] = []) {
        self.definitions = definitions
        self.resolved = resolved
        self.problems = problems
    }

    /// `RADARVIEW_SOURCES_FILE` when set, else `sources.json` in the app's Application Support folder.
    public static func defaultURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment[environmentKey], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: false)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RadarView", isDirectory: true).appendingPathComponent(fileName, isDirectory: false)
    }

    /// Reads `url`. A missing file is an empty configuration, not an error.
    public static func load(from url: URL, reservedIDs: Set<String> = Set(RadarSources.builtIn.map(\.id))) throws -> CustomSourceConfiguration {
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? Int, size > maximumFileBytes {
                throw CustomSourceConfigError(problems: ["\(url.lastPathComponent) is larger than 1 MB"], sourceLabel: "")
            }
            data = try Data(contentsOf: url)
        } catch let error as CustomSourceConfigError {
            throw error
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return CustomSourceConfiguration()
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) { return CustomSourceConfiguration() }
            throw CustomSourceConfigError(problems: ["cannot read \(url.lastPathComponent): \(error.localizedDescription)"], sourceLabel: "")
        }
        return try parse(data, reservedIDs: reservedIDs)
    }

    // MARK: Parsing

    static let sourceKeys: Set<String> = [
        "id", "name", "shortName", "attribution", "kind", "endpoint", "bucket", "addressing", "region", "credential",
        "environmentCredentials", "host", "user", "port", "root", "directory", "file", "group", "familySeparator", "siteID", "sites",
        "earliest", "latest", "keepDays", "cadenceMinutes",
    ]
    static let siteKeys: Set<String> = ["code", "name", "lat", "lon", "height"]

    public static func parse(_ data: Data, reservedIDs: Set<String> = Set(RadarSources.builtIn.map(\.id))) throws -> CustomSourceConfiguration {
        guard data.count <= maximumFileBytes else {
            throw CustomSourceConfigError(problems: ["the file is larger than 1 MB"], sourceLabel: "")
        }
        let root: ConfigJSON
        do {
            root = try JSONDecoder().decode(ConfigJSON.self, from: data)
        } catch {
            throw CustomSourceConfigError(problems: ["the file is not valid JSON (\(Self.jsonErrorText(error)))"], sourceLabel: "")
        }
        guard case .object(let top) = root else {
            throw CustomSourceConfigError(problems: ["the file must hold a JSON object {\"version\": 1, \"sources\": [...]}"], sourceLabel: "")
        }
        let unknownTop = Set(top.keys).subtracting(["version", "sources"])
        guard unknownTop.isEmpty else {
            throw CustomSourceConfigError(problems: ["unknown top-level key " + unknownTop.sorted().map { "\"\($0.prefix(40))\"" }.joined(separator: ", ")
                                                     + " (expected \"version\" and \"sources\")"], sourceLabel: "")
        }
        guard case .number(let version)? = top["version"], version == Double(currentVersion) else {
            throw CustomSourceConfigError(problems: ["\"version\" must be \(currentVersion)"], sourceLabel: "")
        }
        guard case .array(let items)? = top["sources"] else {
            throw CustomSourceConfigError(problems: ["\"sources\" must be a list"], sourceLabel: "")
        }
        guard items.count <= CustomSourceDefinition.maximumSources else {
            throw CustomSourceConfigError(problems: ["more than \(CustomSourceDefinition.maximumSources) sources"], sourceLabel: "")
        }
        var configuration = CustomSourceConfiguration()
        var seen = Set<String>()
        for (n, item) in items.enumerated() {
            var readable = false
            do {
                let definition = try definition(from: item, index: n)
                configuration.definitions.append(definition)
                readable = true
                let resolved = try definition.resolved(reservedIDs: reservedIDs)
                guard seen.insert(definition.id).inserted else {
                    throw CustomSourceConfigError(problems: ["\"id\" \"\(definition.id)\" is used by an earlier source"],
                                                  sourceLabel: definition.label)
                }
                configuration.resolved.append(resolved)
            } catch let error as CustomSourceConfigError {
                if !readable { configuration.unreadableEntries += 1 }
                let label = error.sourceLabel.isEmpty ? "sources[\(n)]" : "sources[\(n)] (\(error.sourceLabel))"
                configuration.problems += error.problems.map { "\(label): \($0)" }
            }
        }
        return configuration
    }

    static func definition(from json: ConfigJSON, index n: Int) throws -> CustomSourceDefinition {
        guard case .object(let o) = json else {
            throw CustomSourceConfigError(problems: ["must be an object"], sourceLabel: "")
        }
        var problems: [String] = []
        let label = o["id"]?.string.map { "\"\($0.prefix(32))\"" } ?? ""
        let unknown = Set(o.keys).subtracting(sourceKeys)
        if !unknown.isEmpty {
            problems.append("unknown key " + unknown.sorted().map { "\"\($0.prefix(40))\"" }.joined(separator: ", "))
        }
        func string(_ key: String, required: Bool = false) -> String? {
            switch o[key] {
            case nil, .null?:
                if required { problems.append("\"\(key)\" is required") }
                return nil
            case .string(let s)?: return s
            default:
                problems.append("\"\(key)\" must be a string")
                return nil
            }
        }
        func integer(_ key: String) -> Int? {
            switch o[key] {
            case nil, .null?: return nil
            case .number(let d)? where d == d.rounded() && abs(d) < 1e9: return Int(d)
            default:
                problems.append("\"\(key)\" must be a whole number")
                return nil
            }
        }
        func bool(_ key: String) -> Bool? {
            switch o[key] {
            case nil, .null?: return nil
            case .bool(let b)?: return b
            default:
                problems.append("\"\(key)\" must be true or false")
                return nil
            }
        }
        func choice<T: RawRepresentable & CaseIterable>(_ key: String, _ type: T.Type, required: Bool = false) -> T? where T.RawValue == String {
            guard let raw = string(key, required: required) else { return nil }
            guard let value = T(rawValue: raw) else {
                problems.append("\"\(key)\" must be one of " + T.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", "))
                return nil
            }
            return value
        }

        let id = string("id", required: true) ?? ""
        let name = string("name", required: true) ?? ""
        let kind = choice("kind", CustomSourceDefinition.Kind.self, required: true)
        let directory = string("directory", required: true)
        let file = string("file", required: true)
        var definition = CustomSourceDefinition(id: id, name: name, kind: kind ?? .s3, directory: directory ?? "", file: file ?? "")
        definition.shortName = string("shortName")
        definition.attribution = string("attribution")
        definition.endpoint = string("endpoint")
        definition.bucket = string("bucket")
        definition.addressing = choice("addressing", CustomSourceDefinition.Addressing.self)
        definition.region = string("region")
        definition.credential = string("credential")
        definition.environmentCredentials = bool("environmentCredentials")
        definition.host = string("host")
        definition.user = string("user")
        definition.port = integer("port")
        definition.root = string("root")
        definition.group = choice("group", CustomSourceDefinition.Grouping.self)
        definition.familySeparator = string("familySeparator")
        definition.siteID = string("siteID")
        definition.earliest = string("earliest")
        definition.latest = string("latest")
        definition.keepDays = integer("keepDays")
        definition.cadenceMinutes = integer("cadenceMinutes")
        switch o["sites"] {
        case nil, .null?: break
        case .array(let entries)?:
            var sites: [CustomSourceDefinition.Site] = []
            for (k, entry) in entries.prefix(CustomSourceDefinition.maximumSites + 1).enumerated() {
                guard case .object(let s) = entry else { problems.append("\"sites[\(k)]\" must be an object"); continue }
                let unknownSite = Set(s.keys).subtracting(siteKeys)
                if !unknownSite.isEmpty {
                    problems.append("\"sites[\(k)]\" has unknown key " + unknownSite.sorted().map { "\"\($0.prefix(40))\"" }.joined(separator: ", "))
                }
                guard case .string(let code)? = s["code"] else { problems.append("\"sites[\(k)].code\" must be a string"); continue }
                var site = CustomSourceDefinition.Site(code: code)
                switch s["name"] {
                case nil, .null?: break
                case .string(let text)?: site.name = text
                default: problems.append("\"sites[\(k)].name\" must be a string")
                }
                for (key, path) in [("lat", \CustomSourceDefinition.Site.latitude), ("lon", \.longitude), ("height", \.height)] {
                    switch s[key] {
                    case nil, .null?: break
                    case .number(let value)?: site[keyPath: path] = value
                    default: problems.append("\"sites[\(k)].\(key)\" must be a number")
                    }
                }
                sites.append(site)
            }
            definition.sites = sites
        default:
            problems.append("\"sites\" must be a list")
        }
        guard problems.isEmpty, kind != nil, directory != nil, file != nil else {
            throw CustomSourceConfigError(problems: problems, sourceLabel: label)
        }
        return definition
    }

    static func jsonErrorText(_ error: any Error) -> String {
        if case DecodingError.dataCorrupted(let context) = error {
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            return underlying ?? context.debugDescription
        }
        return "unreadable"
    }

    // MARK: Writing

    /// The file text for `definitions`: pretty JSON with the keys in a fixed, readable order.
    public static func text(for definitions: [CustomSourceDefinition]) -> String {
        var out = "{\n  \"version\": \(currentVersion),\n  \"sources\": ["
        for (n, d) in definitions.enumerated() {
            out += n == 0 ? "\n" : ",\n"
            var fields: [(String, String)] = [("id", quote(d.id)), ("name", quote(d.name))]
            func add(_ key: String, _ value: String?) { if let value { fields.append((key, quote(value))) } }
            add("shortName", d.shortName)
            add("attribution", d.attribution)
            fields.append(("kind", quote(d.kind.rawValue)))
            add("endpoint", d.endpoint)
            add("bucket", d.bucket)
            add("addressing", d.addressing?.rawValue)
            add("region", d.region)
            add("credential", d.credential)
            if let env = d.environmentCredentials { fields.append(("environmentCredentials", env ? "true" : "false")) }
            add("host", d.host)
            add("user", d.user)
            if let port = d.port { fields.append(("port", String(port))) }
            add("root", d.root)
            fields.append(("directory", quote(d.directory)))
            fields.append(("file", quote(d.file)))
            add("group", d.group?.rawValue)
            add("familySeparator", d.familySeparator)
            add("siteID", d.siteID)
            add("earliest", d.earliest)
            add("latest", d.latest)
            if let keep = d.keepDays { fields.append(("keepDays", String(keep))) }
            if let cadence = d.cadenceMinutes { fields.append(("cadenceMinutes", String(cadence))) }
            if let sites = d.sites {
                let rows = sites.map { s -> String in
                    var parts = ["\"code\": \(quote(s.code))"]
                    if let name = s.name { parts.append("\"name\": \(quote(name))") }
                    if let lat = s.latitude { parts.append("\"lat\": \(number(lat))") }
                    if let lon = s.longitude { parts.append("\"lon\": \(number(lon))") }
                    if let h = s.height { parts.append("\"height\": \(number(h))") }
                    return "        { " + parts.joined(separator: ", ") + " }"
                }
                fields.append(("sites", rows.isEmpty ? "[]" : "[\n" + rows.joined(separator: ",\n") + "\n      ]"))
            }
            out += "    {\n" + fields.map { "      \(quote($0.0)): \($0.1)" }.joined(separator: ",\n") + "\n    }"
        }
        out += definitions.isEmpty ? "]\n}\n" : "\n  ]\n}\n"
        return out
    }

    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x2028 || scalar.value == 0x2029 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int(value)) }
        return String(value)
    }

    /// Writes `definitions` to `url` atomically (a temporary file renamed into place), creating the folder.
    public static func write(_ definitions: [CustomSourceDefinition], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text(for: definitions).utf8).write(to: url, options: .atomic)
    }
}

/// A JSON value for strict checking: booleans and numbers stay distinct (`JSONDecoder` refuses `1` as a Bool).
enum ConfigJSON: Decodable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ConfigJSON])
    case object([String: ConfigJSON])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([ConfigJSON].self) { self = .array(value); return }
        if let value = try? container.decode([String: ConfigJSON].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
    }

    var string: String? { if case .string(let s) = self { s } else { nil } }
}
