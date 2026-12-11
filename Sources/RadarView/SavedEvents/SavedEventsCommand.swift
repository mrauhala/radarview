import Foundation

/// `RadarView --list-saved`: the saved events, newest first, one per line (name, data, span, saved date, missing
/// local files), then the files that could not be read. `--open-saved NAME` is checked here before the window opens.
enum SavedEventsCommand {
    static func list(store: SavedEventStore = .standard) -> Int32 {
        let listing = store.list()
        if listing.entries.isEmpty {
            print("No saved events in \(store.directory.path).")
        } else {
            print("\(listing.entries.count) saved event\(listing.entries.count == 1 ? "" : "s") in \(store.directory.path), newest first:")
        }
        for entry in listing.entries {
            let e = entry.event
            let missing = e.files.filter { !FileManager.default.fileExists(atPath: $0) }.count
            var line = "  \(e.name)  —  \(e.dataSummary), \(e.spanText); saved \(SavedEvent.span(e.saved, e.saved)) UTC"
            if missing > 0 { line += "; \(missing) of \(e.files.count) local files are gone" }
            print(line)
            if !e.note.isEmpty {
                print("      " + e.note.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(200))
            }
        }
        for problem in listing.problems { FileHandle.standardError.write(Data("RadarView: skipped \(problem)\n".utf8)) }
        return 0
    }

    /// The error for `--open-saved NAME` when there is no such event (nil: it exists).
    static func checkOpen(_ name: String, store: SavedEventStore = .standard) -> String? {
        do {
            _ = try store.entry(named: name)
            return nil
        } catch {
            var text = error.localizedDescription
            if text.hasSuffix(".") { text.removeLast() }
            return "--open-saved: " + text + "; RadarView --list-saved lists them."
        }
    }
}
