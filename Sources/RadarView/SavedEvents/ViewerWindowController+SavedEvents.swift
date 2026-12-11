import AppKit
import RadarCore
import RadarData
import RadarMCP

/// The window's saved events: File ▸ Save Event As… (⇧⌘S), File ▸ Saved Events, the section of the Open Event
/// dialog, `--open-saved` and the manager window all end here.
extension ViewerWindowController {
    /// A toolbox over this window, for the view document (`savedView`, `applySavedView`). It writes no files.
    var viewDocumentBox: MCPToolbox {
        MCPToolbox(host: WindowMCPHost(viewer: self),
                   output: OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("RadarView", isDirectory: true)))
    }

    // MARK: Saving

    /// ⇧⌘S: asks for a name (and a note) and saves what is loaded with the view. An existing name is replaced only
    /// after a confirmation.
    func saveEventAs() {
        guard !model.volumes.isEmpty else {
            model.note("Nothing is loaded to save as an event", isError: true)
            return
        }
        let box = viewDocumentBox
        let store = SavedEventStore.standard
        var name = box.defaultSavedEventName()
        var note = ""
        var problem: String?
        while true {
            let alert = NSAlert()
            alert.messageText = "Save Event"
            guard let preview = box.savedEvent(named: "preview") else { return }
            alert.informativeText = (problem.map { $0 + "\n\n" } ?? "")
                + "Saves \(preview.dataSummary), \(preview.spanText), and the view: layout, each viewport's content, quantity and "
                + "sweep, map cameras, section lines, the time shown, colour ranges and annotations."
                + (preview.hasLocalFiles ? " Local files are saved by their paths." : "")
            let nameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 420, height: 24))
            nameField.stringValue = name
            nameField.placeholderString = "Name"
            let noteField = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
            noteField.stringValue = note
            noteField.placeholderString = "Note (optional)"
            let stack = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 54))
            stack.addSubview(nameField)
            stack.addSubview(noteField)
            alert.accessoryView = stack
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = nameField
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            name = SavedEvent.cleanName(nameField.stringValue)
            note = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let p = SavedEvent.nameProblem(name) {
                problem = p
                continue
            }
            if note.count > SavedEvent.maximumNoteLength || note.unicodeScalars.contains(where: SavedEvent.isUnsafeScalar) {
                problem = "The note is too long or contains control characters."
                continue
            }
            break
        }
        guard let event = box.savedEvent(named: name, note: note) else { return }
        do {
            try saveEvent(event, store: store)
        } catch {
            model.note(error.localizedDescription, isError: true, duration: 8)
        }
    }

    /// Saves, asking before an existing event of the name is replaced.
    func saveEvent(_ event: SavedEvent, store: SavedEventStore) throws {
        do {
            try store.save(event, overwrite: false)
        } catch SavedEventError.exists(let existing) {
            guard Self.confirmReplace(existing, store: store) else { return }
            try store.save(event, overwrite: true)
        }
        model.note("Saved event “\(event.name)”: \(event.dataSummary), \(event.spanText)", duration: 6)
        SavedEventsWindowController.refresh(select: event.name)
    }

    /// "Replace “Kuopio”?" — true when the user chose Replace.
    static func confirmReplace(_ name: String, store: SavedEventStore) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace “\(name)”?"
        let existing = try? store.entry(named: name).event
        alert.informativeText = "A saved event with this name exists"
            + (existing.map { " (\($0.dataSummary), \($0.spanText), saved \(SavedEvent.span($0.saved, $0.saved)) UTC)" } ?? "")
            + ". Replacing it cannot be undone."
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Opening

    /// Opens the saved event called `name` (case does not matter); errors go to the status bar.
    func openSavedEvent(named name: String) {
        do {
            openSavedEvent(try SavedEventStore.standard.entry(named: name).event)
        } catch {
            model.note(error.localizedDescription, isError: true, duration: 10)
        }
    }

    /// Replaces what is loaded with the saved event: its files that are still there (the ones that are gone are
    /// named) and its radars through the same path as Open Event (retention check and messages included); once the
    /// loads are over, the saved view is applied.
    func openSavedEvent(_ event: SavedEvent) {
        let plan = event.openPlan(isVolumeFile: { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true && AppDelegate.isVolumeFile(url)
        })
        guard !plan.isEmpty else {
            model.note("Cannot open “\(event.name)”: " + (plan.missingText ?? "it names no data") + ".", isError: true, duration: 12)
            return
        }
        SavedEventSession.generation += 1
        let generation = SavedEventSession.generation
        SavedEventSession.pendingView = event.view != nil
        if live.isLive { live.stop() }
        loader.cancelAll()
        model.note("Opening saved event “\(event.name)”: \(event.dataSummary), \(event.spanText)"
                   + (plan.missingText.map { ". " + $0 } ?? ""), isError: plan.missingText != nil, duration: 10)
        Task { @MainActor [weak self] in
            // Loads still stopping hold their keys; the new ones start when they are gone.
            for _ in 0..<100 where self?.loader.isBusy == true { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, generation == SavedEventSession.generation else { return }
            // A storm motion set by hand for another event is cleared; the event's own (in its view) is restored below.
            self.model.stormMotionForEvent(EventScope(sites: event.radars.flatMap(\.sites), start: event.start, end: event.end))
            self.model.removeAll()
            if !plan.files.isEmpty { self.loader.open(files: plan.files) }
            for request in plan.requests { self.openEvent(request) }
            while self.loader.isBusy {
                try? await Task.sleep(for: .milliseconds(200))
                guard generation == SavedEventSession.generation else { return }
            }
            defer { if generation == SavedEventSession.generation { SavedEventSession.pendingView = false } }
            // A load error on the status line (a radar the source no longer keeps) stays readable.
            let loadError = self.model.statusIsError && !self.model.statusMessage.isEmpty ? self.model.statusMessage : nil
            guard let view = event.view else { return }
            guard !self.model.volumes.isEmpty else {
                if loadError == nil {
                    self.model.note("“\(event.name)”: nothing could be loaded, so its view was not applied.", isError: true, duration: 10)
                }
                return
            }
            await self.waitForViewQuantities(view, generation: generation)
            guard generation == SavedEventSession.generation else { return }
            let notes = self.viewDocumentBox.applySavedView(view)
            let problems = (loadError.map { [$0] } ?? []) + (plan.missingText.map { [$0] } ?? [])
            self.model.note("Saved event “\(event.name)”: view restored" + (problems + notes).prefix(3).map { ". " + $0 }.joined(),
                            isError: !problems.isEmpty, duration: notes.isEmpty && problems.isEmpty ? 5 : 12)
        }
    }

    /// Waits (at most `limit` seconds) for the analysis that the view's derived quantities (VRADDH and the like)
    /// need at the view's time, so their sweeps can be chosen as saved.
    private func waitForViewQuantities(_ view: JSONValue, generation: Int, limit: TimeInterval = 120) async {
        let wanted = (view["viewports"]?.arrayValue ?? []).compactMap { $0["quantity"]?.stringValue }.map { Quantity($0.uppercased()) }
        let time = view["time"]?.stringValue.flatMap(SavedEvent.parseTime)
        func waiting() -> Bool {
            guard !wanted.isEmpty, model.analysis.pendingCount > 0 else { return false }
            let candidates: [LoadedVolume] = if let time {
                Dictionary(grouping: model.volumes, by: \.siteID).values.compactMap { volumes in
                    volumes.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
                }
            } else {
                model.current.map { [$0] } ?? []
            }
            return candidates.contains { v in wanted.contains { !v.volume.quantities.contains($0) } && model.analysis.analysis(v.key) == nil }
        }
        guard waiting() else { return }
        model.note("Saved event: waiting for the analysis (dealiasing) its view needs", duration: 30)
        let start = Date()
        while waiting(), Date().timeIntervalSince(start) < limit, generation == SavedEventSession.generation {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    @objc func openSavedEventItem(_ sender: Any?) {
        guard let name = (sender as? NSMenuItem)?.representedObject as? String else { return }
        window?.makeKeyAndOrderFront(nil)  // also when chosen with the Saved Events window in front
        openSavedEvent(named: name)
    }

    @objc func showSavedEventsManager(_ sender: Any?) {
        SavedEventsWindowController.show(viewer: self)
    }

    @objc func importSavedEvent(_ sender: Any?) {
        SavedEventsWindowController.importFile(parent: window, viewer: self)
    }
}

/// The window's saved-event state across calls: which opening is the latest (an older one does not apply its view
/// over a newer one), and whether a saved view is still to be applied (the launch script waits for it).
enum SavedEventSession {
    static var generation = 0
    static var pendingView = false
}

/// Fills File ▸ Saved Events when it opens: the newest saved events (at most `limit`), then Manage and Import.
final class SavedEventsMenuDelegate: NSObject, NSMenuDelegate {
    static let shared = SavedEventsMenuDelegate()
    static let limit = 12

    /// The viewer window the items act on: the main window's, else the one the manager was opened from, else the
    /// frontmost viewer (so the items work while the Saved Events window is in front).
    static func targetViewer() -> ViewerWindowController? {
        if let viewer = NSApp.mainWindow?.windowController as? ViewerWindowController { return viewer }
        if let viewer = SavedEventsWindowController.currentViewer, viewer.window?.isVisible == true { return viewer }
        return NSApp.orderedWindows.lazy.compactMap { $0.windowController as? ViewerWindowController }.first
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let viewer = Self.targetViewer()
        let listing = SavedEventStore.standard.list()
        if listing.entries.isEmpty {
            let none = NSMenuItem(title: "No Saved Events", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for entry in listing.entries.prefix(Self.limit) {
            let event = entry.event
            let item = NSMenuItem(title: event.name, action: #selector(ViewerWindowController.openSavedEventItem(_:)), keyEquivalent: "")
            item.representedObject = event.name
            item.target = viewer
            item.toolTip = "\(event.dataSummary), \(event.spanText)" + (event.note.isEmpty ? "" : "\n\(event.note.prefix(300))")
            menu.addItem(item)
        }
        var notes: [String] = []
        if listing.entries.count > Self.limit { notes.append("\(listing.entries.count - Self.limit) more in Manage Saved Events") }
        if !listing.problems.isEmpty {
            notes.append("\(listing.problems.count) file\(listing.problems.count == 1 ? "" : "s") could not be read (see Manage)")
        }
        for text in notes {
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Saved Events…", action: #selector(ViewerWindowController.showSavedEventsManager(_:)), keyEquivalent: "")
        let importItem = NSMenuItem(title: "Import Saved Event…", action: #selector(ViewerWindowController.importSavedEvent(_:)), keyEquivalent: "")
        for item in [manage, importItem] {
            item.target = viewer
            menu.addItem(item)
        }
    }

    /// No key equivalents here: the folder is not read on every key press.
    func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
                              action: UnsafeMutablePointer<Selector?>) -> Bool {
        false
    }
}

/// The saved-events section of the Open Event dialog: the event line, and below it a menu of the saved events
/// (newest first). Choosing a saved event dims the line; Open then opens the saved event.
final class SavedEventPicker: NSObject {
    let view: NSView
    private let field: NSTextField
    private let popup: NSPopUpButton

    /// The saved event chosen (nil: the typed line).
    var chosen: String? { popup.selectedItem?.representedObject as? String }

    init(field: NSTextField, store: SavedEventStore = .standard) {
        self.field = field
        let entries = store.list().entries.prefix(40)
        popup = NSPopUpButton(frame: NSRect(x: 104, y: 0, width: 316, height: 26), pullsDown: false)
        popup.addItem(withTitle: entries.isEmpty ? "None saved (File ▸ Save Event As…)" : "— the line above —")
        for entry in entries {
            // Items added to the menu directly: addItem(withTitle:) would drop an item of the same title.
            let item = NSMenuItem(title: entry.event.name, action: nil, keyEquivalent: "")
            item.representedObject = entry.event.name
            item.toolTip = "\(entry.event.dataSummary), \(entry.event.spanText)"
            popup.menu?.addItem(item)
        }
        popup.isEnabled = !entries.isEmpty
        let label = NSTextField(labelWithString: "Saved event:")
        label.frame = NSRect(x: 0, y: 4, width: 100, height: 18)
        field.frame.origin = NSPoint(x: 0, y: 34)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 58))
        view.addSubview(field)
        view.addSubview(label)
        view.addSubview(popup)
        super.init()
        popup.target = self
        popup.action = #selector(choose(_:))
    }

    @objc private func choose(_ sender: Any?) {
        field.isEnabled = chosen == nil
    }
}
