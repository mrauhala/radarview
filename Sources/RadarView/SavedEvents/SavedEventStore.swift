import Foundation
import RadarMCP

/// The saved events: one JSON file per event in a folder (`~/Library/Application Support/RadarView/Events`, or
/// `RADARVIEW_SAVED_EVENTS_DIR`; tests inject a temporary folder). File names come from the event names, made safe
/// (`fileStem`): no path separators, control or text-direction characters, leading dots or traversal; a clash gets
/// " 2", " 3"…. The name inside the file is what counts; two names differing only in case are the same event.
///
/// Writes are atomic (a temporary file renamed into place). A file that cannot be read (corrupt, too large, not a
/// saved event, a newer format) is reported in `Listing.problems` and skipped, never deleted or rewritten. Nothing
/// here touches the network.
final class SavedEventStore {
    static let environmentKey = "RADARVIEW_SAVED_EVENTS_DIR"
    nonisolated static let maximumFileBytes = 1 << 20
    /// At most this many files are read from the folder.
    static let maximumEntries = 2000
    static let fileExtension = "json"

    let directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    /// `RADARVIEW_SAVED_EVENTS_DIR` when set, else `~/Library/Application Support/RadarView/Events`.
    static func defaultDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment[environmentKey], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RadarView", isDirectory: true).appendingPathComponent("Events", isDirectory: true)
    }

    /// The store of the app (the environment is read each time, so a test process can point it elsewhere).
    static var standard: SavedEventStore { SavedEventStore(directory: defaultDirectory()) }

    struct Entry: Equatable {
        var event: SavedEvent
        var url: URL
    }

    struct Listing {
        /// Newest saved first.
        var entries: [Entry]
        /// "Kuopio.json: Not a valid saved event: data.start is missing …", one per file skipped.
        var problems: [String]
    }

    // MARK: Reading

    /// Every saved event in the folder (newest saved first) and the files that could not be read.
    func list() -> Listing {
        var entries: [Entry] = []
        var problems: [String] = []
        for url in candidateFiles() {
            do {
                entries.append(Entry(event: try Self.read(url), url: url))
            } catch {
                problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        entries.sort { ($0.event.saved, $1.event.name) > ($1.event.saved, $0.event.name) }
        // Two files with one name (copied in by hand): the newest counts, the other is reported.
        var seen = Set<String>()
        entries = entries.filter { entry in
            guard seen.insert(SavedEvent.key(entry.event.name)).inserted else {
                problems.append("\(entry.url.lastPathComponent): has the same name as a newer saved event (\"\(entry.event.name)\"); ignored")
                return false
            }
            return true
        }
        return Listing(entries: entries, problems: problems)
    }

    /// The `.json` regular files of the folder (no hidden files, links or folders), at most `maximumEntries`.
    private func candidateFiles() -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                                      options: [.skipsHiddenFiles]) else { return [] }
        return urls.filter { url in
            guard url.pathExtension.lowercased() == Self.fileExtension, !url.lastPathComponent.hasPrefix("."),
                  let values = try? url.resourceValues(forKeys: Set(keys)) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        .map { directory.appendingPathComponent($0.lastPathComponent) }  // one spelling of the folder (not /private/var…)
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        .prefix(Self.maximumEntries).map { $0 }
    }

    /// Reads and checks one saved-event file (also an import or export elsewhere on disk).
    static func read(_ url: URL) throws -> SavedEvent {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        if let size, size > maximumFileBytes { throw SavedEventError.tooLarge(size) }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.uncached])
        } catch {
            throw SavedEventError.io("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        return try decode(data)
    }

    /// Checks and decodes a saved event's bytes.
    static func decode(_ data: Data) throws -> SavedEvent {
        guard data.count <= maximumFileBytes else { throw SavedEventError.tooLarge(data.count) }
        let json: JSONValue
        do {
            json = try JSONValue.parse(data)
        } catch {
            throw SavedEventError.invalid("the file is not JSON")
        }
        return try SavedEvent(json: json)
    }

    /// Human-readable JSON: indented, keys sorted, slashes not escaped, a final newline.
    static func encode(_ event: SavedEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(event.json)
        data.append(0x0A)
        guard data.count <= maximumFileBytes else { throw SavedEventError.tooLarge(data.count) }
        return data
    }

    /// The saved event called `name` (case does not matter).
    func entry(named name: String) throws -> Entry {
        let listing = list()
        let key = SavedEvent.key(name)
        if let hit = listing.entries.first(where: { SavedEvent.key($0.event.name) == key }) { return hit }
        let names = listing.entries.map(\.event.name)
        let near = names.filter { SavedEvent.key($0).contains(key) || key.contains(SavedEvent.key($0)) }
        throw SavedEventError.notFound(name, suggestions: Array((near.isEmpty ? names : near).prefix(5)))
    }

    func contains(_ name: String) -> Bool {
        let key = SavedEvent.key(name)
        return list().entries.contains { SavedEvent.key($0.event.name) == key }
    }

    // MARK: Writing

    /// Saves `event`. An existing event of the same name is replaced only with `overwrite` (otherwise `.exists`);
    /// its file is reused.
    @discardableResult
    func save(_ event: SavedEvent, overwrite: Bool) throws -> Entry {
        if let problem = SavedEvent.nameProblem(event.name) { throw SavedEventError.badName(problem) }
        let listing = list()
        let key = SavedEvent.key(event.name)
        if let existing = listing.entries.first(where: { SavedEvent.key($0.event.name) == key }) {
            guard overwrite else { throw SavedEventError.exists(existing.event.name) }
            try write(event, to: existing.url)
            return Entry(event: event, url: existing.url)
        }
        let url = try newFileURL(for: event.name)
        try write(event, to: url)
        return Entry(event: event, url: url)
    }

    /// Renames a saved event. Another event already called `newName` is replaced only with `overwrite`. The file is
    /// renamed with the event (written under the new name first, then the old file removed).
    @discardableResult
    func rename(_ name: String, to newName: String, overwrite: Bool) throws -> Entry {
        let newName = SavedEvent.cleanName(newName)
        if let problem = SavedEvent.nameProblem(newName) { throw SavedEventError.badName(problem) }
        let old = try entry(named: name)
        var event = old.event
        event.name = newName
        if SavedEvent.key(newName) == SavedEvent.key(old.event.name) {
            try write(event, to: old.url)
            return Entry(event: event, url: old.url)
        }
        let other = list().entries.first { SavedEvent.key($0.event.name) == SavedEvent.key(newName) }
        if let other, !overwrite { throw SavedEventError.exists(other.event.name) }
        let url: URL
        if let other {
            url = other.url
        } else if Self.fileStem(for: newName).lowercased() == old.url.deletingPathExtension().lastPathComponent.lowercased() {
            url = old.url
        } else {
            url = try newFileURL(for: newName, excluding: [old.url])
        }
        // Decided before writing: on a case-insensitive volume "Rain A-B 2.json" is "rain a-b 2.json", and removing
        // the old name would remove what was just written.
        let sameFile = Self.isSameFile(url, old.url)
        try write(event, to: url)
        if !sameFile { try? FileManager.default.removeItem(at: old.url) }
        return Entry(event: event, url: sameFile ? old.url : url)
    }

    /// A copy under a free name ("Kuopio copy", "Kuopio copy 2", …), saved now.
    @discardableResult
    func duplicate(_ name: String, now: Date = Date()) throws -> Entry {
        let original = try entry(named: name)
        var copy = original.event
        copy.name = availableName(Self.truncatedName(original.event.name, suffix: " copy"))
        copy.saved = now
        return try save(copy, overwrite: false)
    }

    /// Changes the note (kept as typed, at most `SavedEvent.maximumNoteLength` characters).
    @discardableResult
    func setNote(_ note: String, of name: String) throws -> Entry {
        let entry = try entry(named: name)
        guard note.count <= SavedEvent.maximumNoteLength else {
            throw SavedEventError.badName("The note is longer than \(SavedEvent.maximumNoteLength) characters.")
        }
        guard !note.unicodeScalars.contains(where: { SavedEvent.isUnsafeScalar($0) && !["\n", "\r", "\t"].contains($0) }) else {
            throw SavedEventError.badName("The note contains control characters.")
        }
        var event = entry.event
        event.note = note
        try write(event, to: entry.url)
        return Entry(event: event, url: entry.url)
    }

    func delete(_ name: String) throws {
        let entry = try entry(named: name)
        do {
            try FileManager.default.removeItem(at: entry.url)
        } catch {
            throw SavedEventError.io("Could not delete \(entry.url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Writes one saved event to a file chosen by the user (to share it).
    func export(_ name: String, to url: URL) throws {
        let entry = try entry(named: name)
        do {
            try Self.encode(entry.event).write(to: url, options: [.atomic])
        } catch let error as SavedEventError {
            throw error
        } catch {
            throw SavedEventError.io("Could not write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Adds a saved-event file from elsewhere (another machine's export): read and checked like the folder's own
    /// files, then saved under `name` (default: its own). Loads nothing.
    @discardableResult
    func importEvent(from url: URL, as name: String? = nil, overwrite: Bool) throws -> Entry {
        var event = try Self.read(url)
        if let name { event.name = SavedEvent.cleanName(name) }
        return try save(event, overwrite: overwrite)
    }

    /// `base`, or `base 2`, `base 3`… if a saved event has that name.
    func availableName(_ base: String) -> String {
        let taken = Set(list().entries.map { SavedEvent.key($0.event.name) })
        guard taken.contains(SavedEvent.key(base)) else { return base }
        for n in 2...9_999 {
            let candidate = Self.truncatedName(base, suffix: " \(n)")
            if !taken.contains(SavedEvent.key(candidate)) { return candidate }
        }
        return Self.truncatedName(base, suffix: " " + UUID().uuidString.prefix(8))
    }

    /// `name + suffix` within the name length limit.
    static func truncatedName(_ name: String, suffix: String) -> String {
        let room = SavedEvent.maximumNameLength - suffix.count
        return SavedEvent.cleanName(String(name.prefix(max(1, room)))) + suffix
    }

    private func write(_ event: SavedEvent, to url: URL) throws {
        let data = try Self.encode(event)
        _ = try Self.decode(data)  // never write a file this version would refuse to read
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: [.atomic])
        } catch {
            throw SavedEventError.io("Could not save \"\(event.name)\" in \(directory.path): \(error.localizedDescription)")
        }
    }

    // MARK: File names

    /// Whether two URLs name one file: their paths equal ignoring case, and, where both exist, the file system says
    /// they are the same file (on a case-sensitive volume two names differing in case are two files).
    static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        guard a.standardizedFileURL.path.lowercased() == b.standardizedFileURL.path.lowercased() else { return false }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let x = try? a.resourceValues(forKeys: key).fileResourceIdentifier, let y = try? b.resourceValues(forKeys: key).fileResourceIdentifier {
            return x.isEqual(y)
        }
        return true
    }

    /// A file name (without extension) for an event name: path separators and colons replaced, control and
    /// text-direction characters dropped, white space collapsed, leading and trailing dots and spaces removed, at
    /// most 80 characters and 200 bytes; "Event" when nothing is left.
    static func fileStem(for name: String) -> String {
        var out = ""
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case "/", "\\": out.unicodeScalars.append("-")
            case ":": out.unicodeScalars.append(".")
            default:
                if SavedEvent.isUnsafeScalar(scalar) { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        func trim(_ s: String) -> String {
            s.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }
        var stem = trim(out)
        if stem.count > 80 { stem = String(stem.prefix(80)) }
        while stem.utf8.count > 200 { stem.removeLast() }
        stem = trim(stem)
        return stem.isEmpty ? "Event" : stem
    }

    /// A free file in the folder for `name` (case-insensitive: the Mac's file systems usually are). A file of
    /// `excluding` (the event's own, when renaming) counts as free, and is returned as it is named on disk.
    private func newFileURL(for name: String, excluding: [URL] = []) throws -> URL {
        let stem = Self.fileStem(for: name)
        let existing = Set(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).map { $0.lowercased() })
        for n in 1...9_999 {
            let candidate = (n == 1 ? stem : "\(stem) \(n)") + "." + Self.fileExtension
            let lower = candidate.lowercased()
            if let own = excluding.first(where: { $0.lastPathComponent.lowercased() == lower }) { return own }
            if !existing.contains(lower) { return directory.appendingPathComponent(candidate) }
        }
        throw SavedEventError.io("No free file name for \"\(name)\" in \(directory.path).")
    }
}
