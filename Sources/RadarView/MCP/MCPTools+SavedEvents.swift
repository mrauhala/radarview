import Foundation
import RadarData
import RadarMCP
import RadarModel

// MARK: MCP (M7)

/// Saved events for Claude: `open_event` with `saved` opens one (its radars and span, then its view),
/// `set_view_state` with `save_as` saves the session under a name (never replacing an existing one unless
/// `overwrite_saved` is true), `session_status` lists them. There is no delete: removing the user's saved events is
/// left to the user (File ▸ Saved Events ▸ Manage Saved Events…).
extension MCPToolbox {
    /// The store the tools use (the app's folder, or `RADARVIEW_SAVED_EVENTS_DIR`); tests replace it.
    static var savedEventStore: () -> SavedEventStore = { .standard }

    /// The saved event `name` for `open_event`. Events made from local files are opened in the app only.
    func savedEventForOpening(_ name: String) throws -> SavedEvent {
        let event: SavedEvent
        do {
            event = try Self.savedEventStore().entry(named: name).event
        } catch {
            throw ToolFailure(error.localizedDescription)
        }
        guard !event.hasLocalFiles else {
            throw ToolFailure("Saved event \"\(event.name)\" was made from local files (\(event.files.count)); open_event loads public data "
                              + "only. The user can open it in RadarView (File ▸ Saved Events) or with RadarView --open-saved.")
        }
        return event
    }

    /// Radars open_event loads at once (its `sites` and `max_radars` take at most 4).
    static let maximumEventRadars = 4

    /// The radars of a saved event that open_event loads, each from its own source, and those it leaves out with the
    /// reason (a source this RadarView does not have, a radar its source does not list now, more radars than
    /// open_event loads): `{"site", "source", "reason"}`. Throws only when none can be loaded.
    func savedEventTargets(_ event: SavedEvent) async throws -> (targets: [EventTarget], leftOut: [JSONValue]) {
        let (targets, leftOut) = await Self.savedEventSelection(event, limit: Self.maximumEventRadars,
                                                                source: { RadarSources.source(id: $0) }, sites: { await Self.sites(of: $0) })
        guard !targets.isEmpty else {
            let reasons = leftOut.compactMap { o in o["site"]?.stringValue.map { "\($0) (\(o["reason"]?.stringValue ?? ""))" } }
            throw ToolFailure("Saved event \"\(event.name)\": no radar can be loaded" + (reasons.isEmpty ? "." : ": " + reasons.joined(separator: "; ") + "."))
        }
        return (targets, leftOut)
    }

    /// `savedEventTargets` with the sources and their radar lists given (tests).
    static func savedEventSelection(_ event: SavedEvent, limit: Int, source: (String) -> (any RadarSource)?,
                                  sites: (any RadarSource) async -> [RadarSite]?) async -> (targets: [EventTarget], leftOut: [JSONValue]) {
        var targets: [EventTarget] = []
        var leftOut: [JSONValue] = []
        func leave(_ site: String, _ group: SavedEvent.Radars, _ reason: String) {
            leftOut.append(["site": .string(site), "source": .string(group.source), "reason": .string(reason)])
        }
        for group in event.radars {
            guard let source = source(group.source) else {
                for id in group.sites { leave(id, group, "source \(group.source) is not in this RadarView") }
                continue
            }
            let listed = await sites(source)
            for id in group.sites {
                let folded = SiteSearch.fold(id)
                guard let listed else {
                    leave(id, group, "\(source.name)'s radar list could not be fetched")
                    continue
                }
                guard let site = listed.first(where: { SiteSearch.fold($0.id) == folded }) else {
                    leave(id, group, "\(source.name) does not list it now")
                    continue
                }
                guard targets.count < limit else {
                    leave(id, group, "open_event loads at most \(limit) radars")
                    continue
                }
                targets.append(EventTarget(source: source, site: site, distance: nil, options: group.options))
            }
        }
        return (targets, leftOut)
    }

    /// " Left out of the saved event: dkrom (dmi does not list it now); fiika (open_event loads at most 4 radars)."
    /// Empty when nothing was.
    nonisolated static func leftOutText(_ leftOut: [JSONValue]) -> String {
        let items = leftOut.compactMap { o in o["site"]?.stringValue.map { "\($0) (\(o["reason"]?.stringValue ?? "left out"))" } }
        return items.isEmpty ? "" : " Left out of the saved event: " + items.joined(separator: "; ") + "."
    }

    /// `set_view_state` `save_as`: the session (what is loaded and the resulting view) saved under `name`. An
    /// existing name is refused unless `overwrite` (Claude never replaces the user's events by accident).
    func saveSession(as rawName: String, overwrite: Bool) throws -> JSONValue {
        try requireData()
        let name = SavedEvent.cleanName(rawName)
        if let problem = SavedEvent.nameProblem(name) { throw ToolFailure("save_as: " + problem) }
        let store = Self.savedEventStore()
        guard overwrite || !store.contains(name) else {
            throw ToolFailure("A saved event called \"\(name)\" exists. Choose another save_as name, or ask the user whether to replace it "
                              + "(overwrite_saved: true replaces it).")
        }
        guard let event = savedEvent(named: name) else { throw ToolFailure("Nothing is loaded to save.") }
        do {
            let entry = try store.save(event, overwrite: overwrite)
            SavedEventsWindowController.refresh()  // an open manager lists it; the user's selection and note stay
            return ["name": .string(entry.event.name), "data": .string(event.dataSummary), "span": .string(event.spanText),
                    "file": .string(entry.url.lastPathComponent)]
        } catch {
            throw ToolFailure("save_as: " + error.localizedDescription)
        }
    }

    /// For `session_status`: the newest saved events (names, data and span; notes are left out).
    func savedEventsSummary(limit: Int = 20) -> JSONValue {
        let listing = Self.savedEventStore().list()
        var o: [String: JSONValue] = [
            "count": .int(listing.entries.count),
            "newest": .array(listing.entries.prefix(limit).map { entry in
                let e = entry.event
                return ["name": .string(e.name), "data": .string(e.dataSummary), "start": .string(SavedEvent.iso(e.start)),
                        "end": .string(SavedEvent.iso(e.end)), "local_files": .bool(e.hasLocalFiles), "has_view": .bool(e.view != nil)]
            }),
        ]
        if !listing.problems.isEmpty { o["unreadable_files"] = .int(listing.problems.count) }
        return .object(o)
    }
}

/// The notes of applying a saved view in `open_event`'s load task, read by the call when it returns.
final class SavedViewNotes {
    var notes: [String] = []
}

extension MCPToolbox {
    /// `set_view_state`'s input: the view document plus `save_as` and `overwrite_saved` (not part of the document,
    /// so `render_image`'s `view` does not take them).
    static var setViewSchema: JSONValue {
        guard case .object(var o) = viewSchema, case .object(var properties)? = o["properties"] else { return viewSchema }
        properties["save_as"] = Schema.string("Then save the session under this name", maxLength: 120)
        properties["overwrite_saved"] = Schema.boolean("Replace that saved event (ask the user first)")
        o["properties"] = .object(properties)
        return .object(o)
    }

    /// Refuses `save_as` before anything changes: a bad name, nothing loaded, or a name that exists without
    /// `overwrite_saved`.
    func checkSaveAs(_ args: MCPArguments) throws {
        guard let raw = args.string("save_as") else { return }
        try requireData()
        let name = SavedEvent.cleanName(raw)
        if let problem = SavedEvent.nameProblem(name) { throw ToolFailure("save_as: " + problem) }
        if args.bool("overwrite_saved") != true, Self.savedEventStore().contains(name) {
            throw ToolFailure("A saved event called \"\(name)\" exists; nothing was changed. Choose another save_as name, or ask the user "
                              + "whether to replace it (overwrite_saved: true).")
        }
    }

    /// Saves the session when `save_as` is given; its summary (nil otherwise).
    func saveAsIfAsked(_ args: MCPArguments) throws -> JSONValue? {
        guard let name = args.string("save_as") else { return nil }
        return try saveSession(as: name, overwrite: args.bool("overwrite_saved") ?? false)
    }
}
