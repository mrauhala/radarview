import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// File ▸ Saved Events ▸ Manage Saved Events…: every saved event with its source, radars, span and saved date;
/// open, rename, duplicate, delete (after a confirmation), a note, export and import of single event files.
@Observable
final class SavedEventsModel {
    struct Row: Identifiable, Equatable {
        var id: String
        var name: String
        var data: String
        var span: String
        var saved: String
        var note: String
        var local: Bool
        /// Files of a local event that are gone.
        var missing: [String]
        var files: [String]
        var file: String
        var writer: String
    }

    var rows: [Row] = []
    var problems: [String] = []
    var selection: String?
    var noteDraft = ""
    var status = ""
    var folder = ""

    @ObservationIgnored var open: (String) -> Void = { _ in }
    @ObservationIgnored var rename: (String) -> Void = { _ in }
    @ObservationIgnored var duplicate: (String) -> Void = { _ in }
    @ObservationIgnored var delete: (String) -> Void = { _ in }
    @ObservationIgnored var export: (String) -> Void = { _ in }
    @ObservationIgnored var importFile: () -> Void = {}
    @ObservationIgnored var saveNote: (String, String) -> Void = { _, _ in }
    @ObservationIgnored var reveal: () -> Void = {}

    var selected: Row? { rows.first { $0.id == selection } }

    /// The note field differs from the selected event's saved note.
    var hasUnsavedNote: Bool { selected.map { noteDraft != $0.note } ?? false }

    /// Reloads the list (after a rename, delete, duplicate, import or a save elsewhere), selecting `name` if given.
    /// The note being typed stays while the same event is selected, also when it was renamed (`renamed`: its old
    /// name); it is reset only when another event is selected.
    func reload(from store: SavedEventStore, select name: String? = nil, renamed: String? = nil) {
        let previous = selection
        let listing = store.list()
        rows = listing.entries.map { entry in
            let e = entry.event
            return Row(id: SavedEvent.key(e.name), name: e.name, data: e.dataSummary, span: e.spanText,
                       saved: SavedEvent.span(e.saved, e.saved) + " UTC", note: e.note, local: e.hasLocalFiles,
                       missing: e.files.filter { !FileManager.default.fileExists(atPath: $0) }, files: e.files,
                       file: entry.url.lastPathComponent, writer: e.writer ?? "")
        }
        problems = listing.problems
        folder = store.directory.path
        if let name { selection = SavedEvent.key(name) }
        if selection == nil || !rows.contains(where: { $0.id == selection }) { selection = rows.first?.id }
        let sameEvent = selection == previous || (previous != nil && previous == renamed.map(SavedEvent.key))
        if !sameEvent { noteDraft = selected?.note ?? "" }
    }
}

struct SavedEventsView: View {
    @Bindable var model: SavedEventsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                List(selection: $model.selection) {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).fontWeight(.semibold)
                            Text(row.data + (row.local && !row.missing.isEmpty ? " — \(row.missing.count) missing" : ""))
                                .font(.caption).foregroundStyle(row.missing.isEmpty ? Color.secondary : Color.orange)
                            Text(row.span).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(row.id)
                        .contextMenu {
                            Button("Open") { model.open(row.name) }
                            Button("Rename…") { model.rename(row.name) }
                            Button("Duplicate") { model.duplicate(row.name) }
                            Button("Export…") { model.export(row.name) }
                            Divider()
                            Button("Delete…") { model.delete(row.name) }
                        }
                    }
                }
                .frame(minWidth: 260, idealWidth: 300)
                .onChange(of: model.selection) { model.noteDraft = model.selected?.note ?? "" }
                detail.frame(minWidth: 320, maxWidth: .infinity, alignment: .topLeading)
            }
            if !model.problems.isEmpty {
                DisclosureGroup("\(model.problems.count) file\(model.problems.count == 1 ? "" : "s") in the folder could not be read (skipped)") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(model.problems, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                        }
                    }
                    .frame(maxHeight: 90)
                }
                .font(.caption)
            }
            HStack {
                Button("Import…") { model.importFile() }
                Button("Show Folder in Finder") { model.reveal() }
                Spacer()
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(12)
        .frame(minWidth: 640, minHeight: 380)
    }

    @ViewBuilder private var detail: some View {
        if let row = model.selected {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.name).font(.title3).fontWeight(.semibold).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                    GridRow { Text("Data").foregroundStyle(.secondary); Text(row.data).textSelection(.enabled) }
                    GridRow { Text("Span").foregroundStyle(.secondary); Text(row.span) }
                    GridRow { Text("Saved").foregroundStyle(.secondary); Text(row.saved + (row.writer.isEmpty ? "" : " by \(row.writer)")) }
                    GridRow { Text("File").foregroundStyle(.secondary); Text(row.file).textSelection(.enabled) }
                }
                .font(.callout)
                if row.local {
                    Text(row.missing.isEmpty ? "Local files (all \(row.files.count) present)"
                         : "Local files: \(row.missing.count) of \(row.files.count) are gone")
                        .font(.caption).foregroundStyle(row.missing.isEmpty ? Color.secondary : Color.orange)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            // By position: a file listed twice is two rows (as ids they would collide).
                            ForEach(Array(row.files.enumerated()), id: \.offset) { _, path in
                                Text((row.missing.contains(path) ? "✕ " : "") + path).font(.caption2.monospaced())
                                    .foregroundStyle(row.missing.contains(path) ? Color.orange : Color.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxHeight: 70)
                }
                Text("Note").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $model.noteDraft)
                    .font(.callout)
                    .frame(minHeight: 60)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                HStack {
                    Button("Open") { model.open(row.name) }.keyboardShortcut(.defaultAction)
                    Button("Rename…") { model.rename(row.name) }
                    Button("Duplicate") { model.duplicate(row.name) }
                    Button("Export…") { model.export(row.name) }
                    Button("Delete…") { model.delete(row.name) }
                    Spacer()
                    Button("Save Note") { model.saveNote(row.name, model.noteDraft) }
                        .disabled(model.noteDraft == row.note)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("No saved events").font(.title3)
                Text("File ▸ Save Event As… (⇧⌘S) saves what is loaded and the view under a name.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// The manager window (one for the app). Destructive actions ask first; errors are shown in the window's status
/// line.
final class SavedEventsWindowController: NSWindowController {
    private static var shared: SavedEventsWindowController?
    let model = SavedEventsModel()
    private weak var viewer: ViewerWindowController?
    var store: SavedEventStore { SavedEventStore.standard }

    static func show(viewer: ViewerWindowController) {
        let controller = shared ?? SavedEventsWindowController()
        shared = controller
        controller.viewer = viewer
        controller.model.reload(from: controller.store)
        if controller.window?.isVisible != true, let parent = viewer.window {
            let frame = parent.frame
            controller.window?.setFrameTopLeftPoint(NSPoint(x: frame.midX - 360, y: frame.maxY - 80))
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// The viewer window the manager was last opened from.
    static var currentViewer: ViewerWindowController? { shared?.viewer }

    /// Reloads the open manager (after a save elsewhere). `name` is selected unless a note is being typed for
    /// the selected event.
    static func refresh(select name: String? = nil) {
        guard let shared, shared.window?.isVisible == true else { return }
        shared.model.reload(from: shared.store, select: shared.model.hasUnsavedNote ? nil : name)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Saved Events"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SavedEventsView(model: model))
        window.setFrameAutosaveName("SavedEvents")
        super.init(window: window)
        model.open = { [weak self] name in
            guard let self, let viewer = self.viewer else { return }
            viewer.openSavedEvent(named: name)
            viewer.window?.makeKeyAndOrderFront(nil)
        }
        model.rename = { [weak self] name in self?.rename(name) }
        model.duplicate = { [weak self] name in
            guard let self else { return }
            self.perform { "Duplicated as “\(try self.store.duplicate(name).event.name)”" }
        }
        model.delete = { [weak self] name in self?.delete(name) }
        model.export = { [weak self] name in self?.export(name) }
        model.importFile = { [weak self] in
            guard let self else { return }
            Self.importFile(parent: self.window, viewer: self.viewer)
        }
        model.saveNote = { [weak self] name, note in
            guard let self else { return }
            self.perform(select: name) {
                try self.store.setNote(note.trimmingCharacters(in: .whitespacesAndNewlines), of: name)
                return "Note saved"
            }
        }
        model.reveal = { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(at: self.store.directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.activateFileViewerSelecting([self.store.directory])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Runs a store action and shows its result (or error) in the status line, then reloads the list.
    private func perform(select name: @autoclosure () -> String? = nil, renamed: String? = nil, _ body: () throws -> String) {
        do {
            let text = try body()
            model.reload(from: store, select: name(), renamed: renamed)
            model.status = text
        } catch {
            model.reload(from: store, select: name(), renamed: renamed)
            model.status = error.localizedDescription
        }
    }

    private func rename(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Rename “\(name)”"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = name
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = SavedEvent.cleanName(field.stringValue)
        let store = store
        var outcome = (text: "Not renamed", select: name)
        perform(select: outcome.select, renamed: name) {
            outcome = try Self.rename(name, to: newName, in: store) { ViewerWindowController.confirmReplace($0, store: store) }
            return outcome.text
        }
    }

    /// Renames `name`; when another event is called `newName`, replaces it only if `confirmReplace` says so. The
    /// result's `select` is the event to select afterwards: the renamed one, or `name` when it was not renamed.
    static func rename(_ name: String, to newName: String, in store: SavedEventStore,
                       confirmReplace: (String) -> Bool) throws -> (text: String, select: String) {
        do {
            try store.rename(name, to: newName, overwrite: false)
        } catch SavedEventError.exists(let other) {
            guard confirmReplace(other) else { return ("Not renamed", name) }
            try store.rename(name, to: newName, overwrite: true)
        }
        return ("Renamed to “\(newName)”", newName)
    }

    private func delete(_ name: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete “\(name)”?"
        alert.informativeText = "The saved event (its data selection, view and note) is removed. Downloaded volumes stay in the "
            + "cache and local files are not touched. This cannot be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        perform {
            try store.delete(name)
            return "Deleted “\(name)”"
        }
    }

    private func export(_ name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = SavedEventStore.fileStem(for: name) + ".json"
        panel.message = "Export “\(name)” as a file to open on another Mac (File ▸ Saved Events ▸ Import Saved Event…)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform(select: name) {
            try store.export(name, to: url)
            return "Exported to \(url.path)"
        }
    }

    /// Asks for a saved-event file and adds it to the saved events (checked like the folder's own files; a name
    /// that exists: replace, keep both, or cancel). Nothing is loaded and nothing is fetched until it is opened.
    static func importFile(parent: NSWindow?, viewer: ViewerWindowController?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a saved-event file (exported from RadarView). Importing loads nothing."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let store = SavedEventStore.standard
        var message: String
        var isError = false
        var imported: String?
        do {
            let event = try SavedEventStore.read(url)
            var name = event.name
            var overwrite = false
            if store.contains(name) {
                let alert = NSAlert()
                alert.messageText = "A saved event called “\(name)” exists"
                alert.informativeText = "Replace it with the imported one, or keep both (the imported one gets a new name)?"
                alert.addButton(withTitle: "Keep Both")
                alert.addButton(withTitle: "Replace…")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn: name = store.availableName(name)
                case .alertSecondButtonReturn:
                    guard ViewerWindowController.confirmReplace(name, store: store) else { return }
                    overwrite = true
                default: return
                }
            }
            let entry = try store.importEvent(from: url, as: name, overwrite: overwrite)
            imported = entry.event.name
            message = "Imported “\(entry.event.name)” (\(entry.event.dataSummary), \(entry.event.spanText)); open it to load its data"
            if entry.event.hasLocalFiles {
                let missing = entry.event.files.filter { !FileManager.default.fileExists(atPath: $0) }.count
                if missing > 0 { message += ". \(missing) of its \(entry.event.files.count) local files are not on this Mac" }
            }
        } catch {
            message = "Could not import \(url.lastPathComponent): \(error.localizedDescription)"
            isError = true
        }
        viewer?.model.note(message, isError: isError, duration: 10)
        if let shared, shared.window?.isVisible == true {
            shared.model.reload(from: store, select: imported)
            shared.model.status = message
        }
    }
}
