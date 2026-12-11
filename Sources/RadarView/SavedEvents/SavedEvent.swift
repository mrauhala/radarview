import Foundation
import RadarData
import RadarMCP

/// A saved event: what was loaded (public data as source, radars and UTC span; or local files by path) and the view
/// (the `set_view_state` document, `MCPToolbox.savedView`), under a name the user chose, with an optional note. One
/// human-readable JSON file per event in `SavedEventStore`'s folder.
///
/// The file is untrusted input (it may come from another machine): `init(json:)` checks every field and throws
/// `SavedEventError.invalid` with the reason; a newer format version is refused, never guessed at. Unknown fields are
/// kept (`unknown`, `unknownData`) and written back when the event is rewritten (renamed, note changed). Reading a
/// file never fetches anything: only opening the event loads data.
struct SavedEvent: Equatable {
    /// The `format` field of every saved-event file.
    static let format = "radarview-saved-event"
    /// The format version this build writes and reads. A file with a higher version is refused (`newerVersion`).
    nonisolated static let version = 1

    static let maximumNameLength = 120
    static let maximumNoteLength = 4000
    static let maximumRadars = 16
    static let maximumFiles = 2000
    static let maximumSpan: TimeInterval = 31 * 86_400

    /// One source's radars.
    struct Radars: Equatable {
        /// "fmi", "dmi", "smhi", "dwd", "meteogate", "nexrad".
        var source: String
        var sites: [String]
        /// Event options of the source (`dwd:precip`, `dmi:fullrange`), as `EventRequest.options`.
        var options: [String] = []
    }

    var name: String
    var note: String = ""
    var saved: Date
    /// The loaded volumes' first and last nominal times (UTC).
    var start: Date
    var end: Date
    var radars: [Radars] = []
    /// Absolute paths of the local files that were open (an event opened from files).
    var files: [String] = []
    /// The view: a `set_view_state` document (nil: none saved). Kept as read; checked against the view schema when
    /// applied (`MCPToolbox.applySavedView`).
    var view: JSONValue?
    /// "RadarView 0.1.0" (`RadarViewVersion.current`): what wrote the file.
    var writer: String?
    /// Top-level and `data` fields this version does not know, written back unchanged.
    var unknown: [String: JSONValue] = [:]
    var unknownData: [String: JSONValue] = [:]

    /// Opened from local files (its paths are listed in `files`).
    var hasLocalFiles: Bool { !files.isEmpty }

    /// Every radar id with its source ("fmi fikuo").
    var radarCount: Int { radars.reduce(0) { $0 + $1.sites.count } }

    /// "Public data", "Local files", or both.
    var kind: String {
        switch (radars.isEmpty, files.isEmpty) {
        case (false, true): "public data"
        case (true, false): "local files"
        default: "local files and public data"
        }
    }

    /// The requests that load the public part: one per radar (the same requests Open Event makes for `fiuta+finur`).
    var requests: [EventRequest] {
        radars.flatMap { group in
            group.sites.map { EventRequest(source: group.source, place: $0, start: start, end: end, options: group.options) }
        }
    }

    /// "FMI fikuo, fiika" or "3 local files".
    var dataSummary: String {
        var parts = radars.map { SourceCatalog.shortName($0.source) + " " + $0.sites.joined(separator: ", ") + Self.optionsText($0.options) }
        if !files.isEmpty { parts.append("\(files.count) local file\(files.count == 1 ? "" : "s")") }
        return parts.joined(separator: "; ")
    }

    /// "2009-06-28 14:30–15:30 UTC".
    var spanText: String { Self.span(start, end) + " UTC" }

    static func optionsText(_ options: [String]) -> String {
        options.isEmpty ? "" : " (" + options.joined(separator: ", ") + ")"
    }

    // MARK: Names

    /// A name as typed: surrounding white space removed, runs of white space made one space, composed form.
    static func cleanName(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Why `name` cannot be a saved event's name (nil: it can).
    static func nameProblem(_ name: String) -> String? {
        if name.isEmpty { return "The name is empty." }
        if name.count > maximumNameLength { return "The name is longer than \(maximumNameLength) characters." }
        if name.unicodeScalars.contains(where: isUnsafeScalar) {
            return "The name contains control or text-direction characters."
        }
        if name != cleanName(name) { return "The name has leading, trailing or repeated white space." }
        return nil
    }

    /// Two names are the same event when they differ only in case (as file names on the Mac).
    static func key(_ name: String) -> String {
        cleanName(name).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Control characters (C0, DEL, C1) and the bidirectional overrides and isolates that could make a name read
    /// differently from what it is.
    static func isUnsafeScalar(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    // MARK: Times

    static let isoFormatter: DateFormatter = formatter("yyyy-MM-dd'T'HH:mm:ss'Z'")
    static let dayFormatter: DateFormatter = formatter("yyyy-MM-dd")
    static let minuteFormatter: DateFormatter = formatter("HH:mm")

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }

    static func iso(_ date: Date) -> String { isoFormatter.string(from: date) }

    /// "2009-06-28 14:30–15:30", "2009-06-28 14:30", "2009-06-28 23:30–2009-06-29 00:30".
    static func span(_ start: Date, _ end: Date) -> String {
        let day = dayFormatter.string(from: start), first = minuteFormatter.string(from: start)
        guard end > start else { return "\(day) \(first)" }
        let endDay = dayFormatter.string(from: end), last = minuteFormatter.string(from: end)
        return endDay == day ? "\(day) \(first)–\(last)" : "\(day) \(first)–\(endDay) \(last)"
    }

    /// A UTC time as written in the file: `2009-06-28T14:30:00Z` (also without seconds, or with fractions). Nothing
    /// relative ("now") and no offsets: a saved event names fixed times.
    static func parseTime(_ text: String) -> Date? {
        guard text.count <= 40,
              text.wholeMatch(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?Z/) != nil,
              let date = EventTime.parse(String(text.prefix(19)).replacingOccurrences(of: "Z", with: "") + "Z", relativeTo: nil,
                                         now: Date(timeIntervalSince1970: 0))
        else { return nil }
        return date
    }

    // MARK: JSON

    /// The file's JSON (pretty-printed, sorted keys: `SavedEventStore.encode`).
    var json: JSONValue {
        var data: [String: JSONValue] = unknownData
        data["kind"] = .string(kind)
        data["start"] = .string(Self.iso(start))
        data["end"] = .string(Self.iso(end))
        data["radars"] = .array(radars.map { group in
            var o: [String: JSONValue] = ["source": .string(group.source), "sites": .array(group.sites.map { .string($0) })]
            if !group.options.isEmpty { o["options"] = .array(group.options.map { .string($0) }) }
            return .object(o)
        })
        if !files.isEmpty { data["files"] = .array(files.map { .string($0) }) }
        var o: [String: JSONValue] = unknown
        o["format"] = .string(Self.format)
        o["version"] = .int(Self.version)
        o["name"] = .string(name)
        o["note"] = .string(note)
        o["saved"] = .string(Self.iso(saved))
        if let writer { o["writer"] = .string(writer) }
        o["data"] = .object(data)
        o["view"] = view ?? .null
        return .object(o)
    }

    static let knownFields: Set<String> = ["format", "version", "name", "note", "saved", "writer", "data", "view"]
    static let knownDataFields: Set<String> = ["kind", "start", "end", "radars", "files"]

    /// Reads and checks a saved event. Throws `SavedEventError.invalid` (with the field and the reason) or
    /// `.newerVersion`.
    init(json: JSONValue) throws {
        func invalid(_ why: String) -> SavedEventError { .invalid(why) }
        guard case .object(let o) = json else { throw invalid("not a JSON object") }
        guard o["format"]?.stringValue == Self.format else { throw invalid("not a RadarView saved event (format is not \"\(Self.format)\")") }
        guard let version = o["version"]?.intValue, version >= 1 else { throw invalid("version is missing or not a whole number ≥ 1") }
        guard version <= Self.version else { throw SavedEventError.newerVersion(version) }

        guard let name = o["name"]?.stringValue else { throw invalid("name is missing") }
        if let problem = Self.nameProblem(name) { throw invalid("name: " + problem) }
        var note = ""
        if let value = o["note"], value != .null {
            guard let text = value.stringValue else { throw invalid("note is not text") }
            guard text.count <= Self.maximumNoteLength else { throw invalid("note is longer than \(Self.maximumNoteLength) characters") }
            guard !text.unicodeScalars.contains(where: { Self.isUnsafeScalar($0) && !["\n", "\r", "\t"].contains($0) }) else {
                throw invalid("note contains control characters")
            }
            note = text
        }
        guard let savedText = o["saved"]?.stringValue, let saved = Self.parseTime(savedText) else {
            throw invalid("saved is missing or not a UTC time such as 2026-12-10T09:41:00Z")
        }
        var writer: String?
        if let value = o["writer"], value != .null {
            guard let text = value.stringValue, text.count <= 80, !text.unicodeScalars.contains(where: Self.isUnsafeScalar) else {
                throw invalid("writer is not a short line of text")
            }
            writer = text
        }

        guard case .object(let data)? = o["data"] else { throw invalid("data is missing or not an object") }
        guard let startText = data["start"]?.stringValue, let start = Self.parseTime(startText) else {
            throw invalid("data.start is missing or not a UTC time")
        }
        guard let endText = data["end"]?.stringValue, let end = Self.parseTime(endText) else {
            throw invalid("data.end is missing or not a UTC time")
        }
        guard end >= start else { throw invalid("data.end is before data.start") }
        guard end.timeIntervalSince(start) <= Self.maximumSpan else { throw invalid("data spans more than 31 days") }
        let earliest = Date(timeIntervalSince1970: 0), latest = Date(timeIntervalSince1970: 7_258_118_400)  // 1970–2200
        guard start >= earliest, end <= latest else { throw invalid("data.start or data.end is outside 1970–2200") }

        var radars: [Radars] = []
        if let value = data["radars"], value != .null {
            guard let items = value.arrayValue else { throw invalid("data.radars is not a list") }
            for (n, item) in items.enumerated() {
                guard let source = item["source"]?.stringValue else { throw invalid("data.radars[\(n)].source is missing") }
                guard RadarSources.source(id: source) != nil else {
                    throw invalid("data.radars[\(n)].source \"\(source.prefix(20))\" is not a source of this RadarView ("
                                  + SourceCatalog.preferenceOrder.joined(separator: ", ") + ")")
                }
                guard let sites = item["sites"]?.arrayValue?.compactMap(\.stringValue), !sites.isEmpty,
                      sites.count == item["sites"]?.arrayValue?.count else {
                    throw invalid("data.radars[\(n)].sites must be a non-empty list of radar ids")
                }
                for site in sites where site.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,39}/) == nil {
                    throw invalid("data.radars[\(n)].sites: \"\(site.prefix(40))\" is not a radar id (letters, digits, . _ -; at most 40)")
                }
                var options: [String] = []
                if let raw = item["options"], raw != .null {
                    guard let list = raw.arrayValue?.compactMap(\.stringValue), list.count == raw.arrayValue?.count, list.count <= 8,
                          list.allSatisfy({ $0.wholeMatch(of: /[a-z0-9]{1,24}/) != nil }) else {
                        throw invalid("data.radars[\(n)].options must be at most 8 lowercase words")
                    }
                    options = list
                }
                radars.append(Radars(source: source, sites: sites, options: options))
            }
        }
        guard radars.reduce(0, { $0 + $1.sites.count }) <= Self.maximumRadars else {
            throw invalid("data.radars lists more than \(Self.maximumRadars) radars")
        }

        var files: [String] = []
        if let value = data["files"], value != .null {
            guard let list = value.arrayValue?.compactMap(\.stringValue), list.count == value.arrayValue?.count else {
                throw invalid("data.files is not a list of paths")
            }
            guard list.count <= Self.maximumFiles else { throw invalid("data.files lists more than \(Self.maximumFiles) files") }
            for path in list {
                if let problem = Self.pathProblem(path) { throw invalid("data.files: \(problem)") }
            }
            files = list
        }
        guard !radars.isEmpty || !files.isEmpty else { throw invalid("data has neither radars nor files") }

        var view: JSONValue?
        if let value = o["view"], value != .null {
            guard value.objectValue != nil else { throw invalid("view is not an object") }
            view = value
        }

        self.name = name
        self.note = note
        self.saved = saved
        self.start = start
        self.end = end
        self.radars = radars
        self.files = files
        self.view = view
        self.writer = writer
        unknown = o.filter { !Self.knownFields.contains($0.key) }
        unknownData = data.filter { !Self.knownDataFields.contains($0.key) }
    }

    init(name: String, note: String = "", saved: Date, start: Date, end: Date, radars: [Radars] = [], files: [String] = [],
         view: JSONValue? = nil, writer: String? = nil) {
        self.name = name
        self.note = note
        self.saved = saved
        self.start = start
        self.end = end
        self.radars = radars
        self.files = files
        self.view = view
        self.writer = writer
    }

    /// Why `path` is not a local file path a saved event may name (nil: it is): absolute, standardised (no `.`,
    /// `..` or `~`), no control characters, at most 1024 bytes.
    static func pathProblem(_ path: String) -> String? {
        let shown = "\"\(path.prefix(60))\""
        guard path.hasPrefix("/"), path.count > 1 else { return "\(shown) is not an absolute path" }
        guard path.utf8.count <= 1024 else { return "a path is longer than 1024 bytes" }
        guard !path.unicodeScalars.contains(where: isUnsafeScalar) else { return "\(shown) contains control characters" }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !components.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }) else {
            return "\(shown) is not a plain path (empty, . or .. components)"
        }
        return nil
    }

    // MARK: Opening

    /// What opening the event does: the files that are still there (and readable volume files), the ones that are
    /// gone or are not volume files, and the requests for the public data. Pure: `exists` and `isVolumeFile` are
    /// injected (the app passes the file system's).
    struct OpenPlan: Equatable {
        var files: [URL]
        var missing: [String]
        var notVolumes: [String]
        var requests: [EventRequest]

        /// Nothing to load: every file is gone or refused, and no radars.
        var isEmpty: Bool { files.isEmpty && requests.isEmpty }

        /// "2 of 5 files are gone: a.h5, b.h5" (nil when every file is there).
        var missingText: String? {
            var parts: [String] = []
            let total = files.count + missing.count + notVolumes.count
            if !missing.isEmpty {
                parts.append("\(missing.count) of \(total) file\(total == 1 ? "" : "s") \(missing.count == 1 ? "is" : "are") gone: "
                             + Self.list(missing))
            }
            if !notVolumes.isEmpty {
                parts.append("\(notVolumes.count) \(notVolumes.count == 1 ? "is not a volume file" : "are not volume files") "
                             + "and \(notVolumes.count == 1 ? "was" : "were") not opened: " + Self.list(notVolumes))
            }
            return parts.isEmpty ? nil : parts.joined(separator: "; ")
        }

        static func list(_ paths: [String]) -> String {
            paths.prefix(4).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (paths.count > 4 ? ", …" : "")
        }
    }

    func openPlan(exists: (String) -> Bool = { FileManager.default.isReadableFile(atPath: $0) },
                  isVolumeFile: (URL) -> Bool) -> OpenPlan {
        var plan = OpenPlan(files: [], missing: [], notVolumes: [], requests: requests)
        for path in files {
            if !exists(path) {
                plan.missing.append(path)
            } else if !isVolumeFile(URL(fileURLWithPath: path)) {
                plan.notVolumes.append(path)
            } else {
                plan.files.append(URL(fileURLWithPath: path))
            }
        }
        return plan
    }
}

enum SavedEventError: Error, LocalizedError, Equatable {
    /// The file is not a valid saved event (the reason names the field).
    case invalid(String)
    /// Written by a newer RadarView in a format this one does not read.
    case newerVersion(Int)
    case notFound(String, suggestions: [String])
    /// A saved event of this name exists (the overwrite rule: replace only when asked).
    case exists(String)
    case badName(String)
    case tooLarge(Int)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let why): "Not a valid saved event: \(why)."
        case .newerVersion(let v):
            "Saved by a newer RadarView (format version \(v); this one reads version \(SavedEvent.version)). Update RadarView to open it."
        case let .notFound(name, suggestions):
            "No saved event called \"\(name)\"" + (suggestions.isEmpty ? "." : " (saved events: " + suggestions.joined(separator: "; ") + ").")
        case .exists(let name): "A saved event called \"\(name)\" exists already."
        case .badName(let why): why
        case .tooLarge(let bytes): "The file is too large for a saved event (\(bytes / 1024) KB; at most \(SavedEventStore.maximumFileBytes / 1024) KB)."
        case .io(let why): why
        }
    }
}
