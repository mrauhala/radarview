import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// Saved events: the store (round trip, names made safe, corrupt and hostile files, versions, the overwrite rule),
/// capture of what is loaded, the view document round trip, missing local files, and the MCP save rule. Every test
/// uses its own temporary folder (never ~/Library/Application Support).
@MainActor @Suite
struct SavedEventTests {
    /// A store in a new temporary folder (removed by `cleanup`).
    private func makeStore() -> SavedEventStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("radarview-saved-\(UUID().uuidString)", isDirectory: true)
        return SavedEventStore(directory: dir)
    }

    private func cleanup(_ store: SavedEventStore) {
        try? FileManager.default.removeItem(at: store.directory)
    }

    private func date(_ text: String) -> Date { SavedEvent.parseTime(text)! }

    private func sample(_ name: String = "Kuopio 2009-06-28 14:30–15:30") -> SavedEvent {
        SavedEvent(name: name, note: "Large hail at Leppävirta.\nSecond line.", saved: date("2026-12-10T09:41:00Z"),
                   start: date("2009-06-28T14:30:00Z"), end: date("2009-06-28T15:30:00Z"),
                   radars: [.init(source: "fmi", sites: ["fikuo"]), .init(source: "dmi", sites: ["dkrom"], options: ["fullrange"])],
                   view: ["protocol": 2, "time": "2009-06-28T14:45:00Z", "viewports": [["index": 1, "quantity": "VRADDH"]]],
                   writer: "RadarView test")
    }

    private func write(_ text: String, _ name: String, in store: SavedEventStore) throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: store.directory.appendingPathComponent(name))
    }

    // MARK: Store

    /// The manager keeps the note being typed while the same event stays selected (a save elsewhere, a rename of
    /// it, another event deleted); another event selected resets it. Declining to replace on a rename keeps the old
    /// name selected. Before, every reload reset the note, and a declined rename selected the other event.
    @Test func managerKeepsTheNoteBeingTyped() throws {
        let store = makeStore()
        defer { cleanup(store) }
        try store.save(sample("Alpha"), overwrite: false)
        try store.save(sample("Beta"), overwrite: false)
        let manager = SavedEventsModel()
        manager.reload(from: store, select: "Alpha")
        manager.noteDraft = "typed, not saved"
        try store.save(sample("Gamma"), overwrite: false)  // a save elsewhere (the viewer, Claude)
        manager.reload(from: store)
        #expect(manager.selection == SavedEvent.key("Alpha") && manager.noteDraft == "typed, not saved" && manager.hasUnsavedNote)
        try store.rename("Alpha", to: "Alpha 2", overwrite: false)
        manager.reload(from: store, select: "Alpha 2", renamed: "Alpha")
        #expect(manager.noteDraft == "typed, not saved")
        try store.delete("Gamma")
        manager.reload(from: store)
        #expect(manager.noteDraft == "typed, not saved")
        manager.reload(from: store, select: "Beta")
        #expect(manager.noteDraft == sample().note)

        let declined = try SavedEventsWindowController.rename("Beta", to: "alpha 2", in: store) { _ in false }
        #expect(declined.text == "Not renamed" && declined.select == "Beta")
        #expect(Set(store.list().entries.map(\.event.name)) == ["Alpha 2", "Beta"])
        let replaced = try SavedEventsWindowController.rename("Beta", to: "alpha 2", in: store) { _ in true }
        #expect(replaced.select == "alpha 2" && store.list().entries.map(\.event.name) == ["alpha 2"])
    }

    /// open_event of a saved event loads what it can (four radars) and says what it left out and why: a source this
    /// RadarView does not have, a radar its source no longer lists or whose list could not be fetched, a fifth radar.
    /// Before, unknown sources were skipped and radars beyond four dropped without a word. No network: the radar
    /// lists are given.
    @Test func savedEventRadarsLeftOutAreSaid() async throws {
        let event = SavedEvent(name: "Many radars", note: "", saved: date("2026-12-10T09:41:00Z"), start: date("2021-06-22T14:00:00Z"),
                               end: date("2021-06-22T15:00:00Z"),
                               radars: [.init(source: "fmi", sites: ["fikuo", "FIUTA", "fivan", "figone"]), .init(source: "nosuch", sites: ["x1"]),
                                        .init(source: "dmi", sites: ["dkrom", "dkste"]), .init(source: "smhi", sites: ["sella"])],
                               view: nil, writer: "RadarView test")
        func site(_ id: String) -> RadarSite { RadarSite(id: id, name: id, latitude: 60, longitude: 25, height: 100) }
        let (targets, leftOut) = await MCPToolbox.savedEventSelection(event, limit: 4, source: { RadarSources.source(id: $0) }) { source in
            switch source.id {
            case "fmi": [site("fikuo"), site("fiuta"), site("fivan")]
            case "dmi": [site("dkrom"), site("dkste")]
            default: nil
            }
        }
        #expect(targets.map(\.site.id) == ["fikuo", "fiuta", "fivan", "dkrom"])
        let reasons = Dictionary(uniqueKeysWithValues: leftOut.map { ($0["site"]?.stringValue ?? "?", $0["reason"]?.stringValue ?? "") })
        #expect(reasons.count == 4, "\(reasons)")
        #expect(reasons["figone"]?.contains("does not list it now") == true)
        #expect(reasons["x1"]?.contains("nosuch is not in this RadarView") == true)
        #expect(reasons["dkste"]?.contains("at most 4 radars") == true)
        #expect(reasons["sella"]?.contains("could not be fetched") == true)
        let text = MCPToolbox.leftOutText(leftOut)
        #expect(text.contains("Left out of the saved event: figone") && text.contains("dkste (open_event loads at most 4 radars)"))
        #expect(MCPToolbox.leftOutText([]) == "")
    }

    /// "Rain A/B" (Rain A-B.json) and "rain a-b" (rain a-b 2.json): renaming the second to "Rain A\\B" (stem
    /// "Rain A-B", whose next free name is its own file in another case) keeps it; the old code wrote it and then
    /// removed the old name, which on a case-insensitive volume is the file just written.
    @Test func renameOntoItsOwnFileInAnotherCaseKeepsIt() throws {
        let store = makeStore()
        defer { cleanup(store) }
        try store.save(sample("Rain A/B"), overwrite: false)
        let second = try store.save(sample("rain a-b"), overwrite: false)
        #expect(second.url.lastPathComponent == "rain a-b 2.json")
        let renamed = try store.rename("rain a-b", to: "Rain A\\B", overwrite: false)
        #expect(FileManager.default.fileExists(atPath: renamed.url.path))
        let listing = store.list()
        #expect(Set(listing.entries.map(\.event.name)) == ["Rain A/B", "Rain A\\B"])
        #expect(listing.entries.count == 2 && listing.problems.isEmpty)
        #expect(try store.entry(named: "Rain A\\B").event.note == sample().note)
        // A plain case-only rename: one file, the new spelling.
        try store.rename("Rain A\\B", to: "RAIN A\\B", overwrite: false)
        #expect(Set(store.list().entries.map(\.event.name)) == ["Rain A/B", "RAIN A\\B"])
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasSuffix(".json") }
        #expect(files.count == 2)
        // Save, overwrite, duplicate and delete across case: the same events, no stray files.
        try store.save(sample("rain a\\b"), overwrite: true)
        #expect(store.list().entries.count == 2)
        let copy = try store.duplicate("rain a\\b")
        #expect(copy.event.name == "rain a\\b copy" && store.list().entries.count == 3)
        try store.delete("RAIN A\\B COPY")
        try store.delete("RAIN A/B")
        #expect(store.list().entries.map(\.event.name) == ["rain a\\b"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasSuffix(".json") }.count == 1)
    }

    @Test func storeRoundTrip() throws {
        let store = makeStore()
        defer { cleanup(store) }
        let event = sample()
        let entry = try store.save(event, overwrite: false)
        #expect(entry.url.deletingLastPathComponent().standardizedFileURL == store.directory)
        #expect(entry.url.lastPathComponent == "Kuopio 2009-06-28 14.30–15.30.json")
        let listing = store.list()
        #expect(listing.problems.isEmpty)
        #expect(listing.entries.map(\.event) == [event])
        #expect(try store.entry(named: "kuopio 2009-06-28 14:30–15:30").event == event, "names match whatever the case")
        // Human-readable: indented JSON with the format and version first-class.
        let text = try String(contentsOf: entry.url, encoding: .utf8)
        #expect(text.contains("\"format\" : \"radarview-saved-event\"") && text.contains("\"version\" : 1"))
        #expect(text.contains("\"start\" : \"2009-06-28T14:30:00Z\"") && text.contains("\n  "))
        #expect(event.requests.map(\.commandLineForm) == ["fmi,fikuo,2009-06-28T14:30:00Z,2009-06-28T15:30:00Z",
                                                          "dmi:fullrange,dkrom,2009-06-28T14:30:00Z,2009-06-28T15:30:00Z"])
        // Export and import elsewhere: the same event.
        let other = makeStore()
        defer { cleanup(other) }
        let exported = other.directory.deletingLastPathComponent().appendingPathComponent("export-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: exported) }
        try store.export(event.name, to: exported)
        #expect(try other.importEvent(from: exported, overwrite: false).event == event)
    }

    @Test func namesAreMadeSafe() throws {
        #expect(SavedEvent.cleanName("  Kuopio   case \n") == "Kuopio case")
        #expect(SavedEvent.nameProblem("") != nil)
        #expect(SavedEvent.nameProblem("bell\u{07}") != nil)
        #expect(SavedEvent.nameProblem("evil\u{202E}txt.json") != nil)
        #expect(SavedEvent.nameProblem(String(repeating: "x", count: 121)) != nil)
        #expect(SavedEvent.nameProblem("Utajärvi + Nurmes 2021-06-22 13:30–14:30") == nil)
        for hostile in ["../../etc/passwd", "/etc/passwd", "..", "...", ".hidden", "a/b\\c:d", "C:\\Windows\\x", "\u{202E}fdp.exe",
                        String(repeating: "ä🌩", count: 200), " . ", "a\u{0}b"] {
            let stem = SavedEventStore.fileStem(for: hostile)
            #expect(!stem.isEmpty && !stem.hasPrefix(".") && !stem.hasSuffix(".") && !stem.hasSuffix(" "), "\(hostile) → \(stem)")
            #expect(!stem.contains("/") && !stem.contains("\\") && !stem.contains(":") && stem != "..", "\(hostile) → \(stem)")
            #expect(stem.count <= 80 && stem.utf8.count <= 200)
            #expect(!stem.unicodeScalars.contains(where: SavedEvent.isUnsafeScalar))
        }
        #expect(SavedEventStore.fileStem(for: "...") == "Event")
        // Names that make the same file name get their own files; both stay inside the folder.
        let store = makeStore()
        defer { cleanup(store) }
        let a = try store.save(sample("a/b"), overwrite: false)
        let b = try store.save(sample("a\\b"), overwrite: false)
        let c = try store.save(sample("../../a-b"), overwrite: false)
        #expect(Set([a.url, b.url, c.url].map(\.lastPathComponent)).count == 3)
        for url in [a.url, b.url, c.url] { #expect(url.deletingLastPathComponent().standardizedFileURL == store.directory) }
        #expect(store.list().entries.count == 3)
        #expect(throws: SavedEventError.self) { try store.save(sample("\u{1B}[31mred"), overwrite: false) }
    }

    @Test func corruptAndHostileFilesAreSkipped() throws {
        let store = makeStore()
        defer { cleanup(store) }
        try store.save(sample(), overwrite: false)
        var good = try #require(sample("Template").json.objectValue)
        func variant(_ change: (inout [String: JSONValue]) -> Void) -> String {
            var o = good
            change(&o)
            return JSONValue.object(o).compactText
        }
        let files: [(String, String)] = [
            ("garbage.json", "{ not json"),
            ("array.json", "[1, 2, 3]"),
            ("empty.json", ""),
            ("deep.json", String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000)),
            ("other-format.json", variant { $0["format"] = "something-else" }),
            ("no-version.json", variant { $0["version"] = nil }),
            ("string-version.json", variant { $0["version"] = "1" }),
            ("no-name.json", variant { $0["name"] = nil }),
            ("control-name.json", variant { $0["name"] = "x\u{08}y" }),
            ("bad-source.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z",
                                                        "radars": [["source": "evil", "sites": ["fikuo"]]]] }),
            ("bad-site.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z",
                                                      "radars": [["source": "fmi", "sites": ["../fikuo"]]]] }),
            ("traversal.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z",
                                                       "files": ["/Users/x/../../etc/passwd"]] }),
            ("relative.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z",
                                                      "files": ["radar/x.h5"]] }),
            ("reversed.json", variant { $0["data"] = ["start": "2009-06-28T15:30:00Z", "end": "2009-06-28T14:30:00Z",
                                                      "radars": [["source": "fmi", "sites": ["fikuo"]]]] }),
            ("relative-time.json", variant { $0["data"] = ["start": "now-2h", "end": "now",
                                                           "radars": [["source": "fmi", "sites": ["fikuo"]]]] }),
            ("nothing.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z"] }),
            ("too-many.json", variant { $0["data"] = ["start": "2009-06-28T14:30:00Z", "end": "2009-06-28T15:30:00Z",
                                                      "radars": [["source": "fmi", "sites": .array((0..<40).map { .string("r\($0)") })]]] }),
            ("view-not-object.json", variant { $0["view"] = "protocol 2" }),
        ]
        for (name, text) in files { try write(text, name, in: store) }
        // Larger than the cap: refused before it is parsed.
        try write("{\"pad\": \"" + String(repeating: "x", count: SavedEventStore.maximumFileBytes + 10) + "\"}", "huge.json", in: store)
        // Not listed at all: other extensions, hidden files, folders and links.
        try write(good.description, "notes.txt", in: store)
        try write(JSONValue.object(good).compactText, ".hidden.json", in: store)
        try FileManager.default.createDirectory(at: store.directory.appendingPathComponent("folder.json"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: store.directory.appendingPathComponent("link.json"),
                                                   withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        good["name"] = "Template"
        let listing = store.list()
        #expect(listing.entries.map(\.event.name) == [sample().name], "only the valid event is listed")
        #expect(listing.problems.count == files.count + 1, "\(listing.problems)")
        for (name, _) in files { #expect(listing.problems.contains { $0.hasPrefix(name + ":") }, "\(name) reported") }
        #expect(listing.problems.contains { $0.hasPrefix("huge.json:") && $0.contains("too large") })
        #expect(listing.problems.contains { $0.contains("traversal.json") && $0.contains("..") })
        // Corrupt files are reported, never removed or rewritten.
        #expect(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("garbage.json").path))
        // An import of a hostile file fails with the reason and adds nothing.
        #expect(throws: SavedEventError.self) {
            try store.importEvent(from: store.directory.appendingPathComponent("traversal.json"), overwrite: true)
        }
        #expect(store.list().entries.count == 1)
    }

    @Test func schemaVersions() throws {
        var o = try #require(sample().json.objectValue)
        o["version"] = 2
        #expect(throws: SavedEventError.newerVersion(2)) { try SavedEvent(json: .object(o)) }
        #expect(SavedEventError.newerVersion(2).localizedDescription.contains("newer RadarView"))
        o["version"] = 0
        #expect(throws: SavedEventError.self) { try SavedEvent(json: .object(o)) }
        o["version"] = 1.5
        #expect(throws: SavedEventError.self) { try SavedEvent(json: .object(o)) }
        // Unknown fields (a later minor addition) are kept when the event is rewritten.
        o["version"] = 1
        o["colour_scheme"] = ["future": true]
        var data = try #require(o["data"]?.objectValue)
        data["region"] = "nordic"
        o["data"] = .object(data)
        let event = try SavedEvent(json: .object(o))
        #expect(event.unknown["colour_scheme"] == ["future": true] && event.unknownData["region"] == "nordic")
        let store = makeStore()
        defer { cleanup(store) }
        try store.save(event, overwrite: false)
        let entry = try store.setNote("Checked again", of: event.name)
        let raw = try JSONValue.parse(Data(contentsOf: entry.url))
        #expect(raw["colour_scheme"]?["future"]?.boolValue == true && raw["data"]?["region"]?.stringValue == "nordic")
        #expect(raw["note"]?.stringValue == "Checked again")
        // Times: fixed UTC only.
        #expect(SavedEvent.parseTime("2009-06-28T14:30Z") == date("2009-06-28T14:30:00Z"))
        #expect(SavedEvent.parseTime("2009-06-28T14:30:00.250Z") == date("2009-06-28T14:30:00Z"))
        for bad in ["now", "now-1h", "2009-06-28T14:30:00+02:00", "2009-02-30T00:00:00Z", "202106211130", ""] {
            #expect(SavedEvent.parseTime(bad) == nil, "\(bad)")
        }
    }

    @Test func overwriteRule() throws {
        let store = makeStore()
        defer { cleanup(store) }
        let first = try store.save(sample("Case A"), overwrite: false)
        var changed = sample("case a")
        changed.note = "replaced"
        #expect(throws: SavedEventError.exists("Case A")) { try store.save(changed, overwrite: false) }
        #expect(try store.entry(named: "Case A").event.note == sample().note, "a refused save changes nothing")
        let replaced = try store.save(changed, overwrite: true)
        #expect(replaced.url == first.url && store.list().entries.count == 1)
        #expect(try store.entry(named: "CASE A").event.note == "replaced")

        try store.save(sample("Case B"), overwrite: false)
        #expect(throws: SavedEventError.exists("Case B")) { try store.rename("case a", to: "case b", overwrite: false) }
        #expect(store.list().entries.count == 2)
        let renamed = try store.rename("case a", to: "Case B", overwrite: true)
        #expect(store.list().entries.map(\.event.name) == ["Case B"] && renamed.event.note == "replaced")
        // Renaming to another case of the same name keeps the file.
        let recased = try store.rename("Case B", to: "CASE B", overwrite: false)
        #expect(recased.url == renamed.url && store.list().entries.map(\.event.name) == ["CASE B"])
        let copy = try store.duplicate("case b")
        #expect(copy.event.name == "CASE B copy" && copy.url != recased.url)
        #expect(try store.duplicate("case b").event.name == "CASE B copy 2")
        try store.delete("CASE B copy")
        #expect(store.list().entries.map(\.event.name).sorted() == ["CASE B", "CASE B copy 2"])
        #expect(throws: SavedEventError.self) { try store.delete("no such event") }
        #expect(store.availableName("CASE B") == "CASE B 2")
    }

    // MARK: Capture and opening

    @Test func captureOfWhatIsLoaded() throws {
        let t = date("2009-06-28T14:30:00Z")
        func v(_ source: String, _ site: String, _ name: String, _ minutes: Double, label: String = "", files: [URL] = []) -> SavedEvent.Loaded {
            SavedEvent.Loaded(sourceID: source, siteID: site, siteName: name, time: t.addingTimeInterval(minutes * 60), label: label, files: files)
        }
        let one = [v("fmi", "fikuo", "Kuopio", 30), v("fmi", "fikuo", "Kuopio", 0), v("fmi", "fikuo", "Kuopio", 15)]
        #expect(SavedEvent.defaultName(one) == "Kuopio 2009-06-28 14:30–15:00")
        let event = try #require(SavedEvent.capture(one, name: "x", view: nil, saved: t))
        #expect(event.start == t && event.end == t.addingTimeInterval(1800))
        #expect(event.radars == [.init(source: "fmi", sites: ["fikuo"])] && event.files.isEmpty)

        let mixed = one + [v("dmi", "dkrom", "Rømø", 5, label: "fullRange"), v("fmi", "fivim", "Vimpeli", 10),
                           v("local", "fiuta", "Utajärvi", -1440, files: [URL(fileURLWithPath: "/data/202106221400_fiuta_PVOL.h5")])]
        let captured = try #require(SavedEvent.capture(mixed, name: "y", view: nil, options: ["fmi/fivim": ["basic"]]))
        #expect(captured.radars == [.init(source: "fmi", sites: ["fikuo", "fivim"], options: ["basic"]),
                                    .init(source: "dmi", sites: ["dkrom"], options: ["fullrange"])])
        #expect(captured.files == ["/data/202106221400_fiuta_PVOL.h5"] && captured.kind == "local files and public data")
        #expect(SavedEvent.defaultName(mixed) == "Kuopio + 3 radars 2009-06-27 14:30–2009-06-28 15:00")
        #expect(SavedEvent.defaultName([v("fmi", "fiuta", "Utajärvi", 0), v("fmi", "finur", "Nurmes", 0)])
                == "Utajärvi + Nurmes 2009-06-28 14:30")
        #expect(SavedEvent.capture([], name: "z", view: nil) == nil)
    }

    @Test func missingLocalFilesAreNamed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("radarview-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let present = dir.appendingPathComponent("202106221400_fiuta_PVOL.h5")
        let text = dir.appendingPathComponent("notes.txt")
        try Data([0]).write(to: present)
        try Data([0]).write(to: text)
        let gone = dir.appendingPathComponent("202106221405_fiuta_PVOL.h5").path
        var event = sample("Local")
        event.radars = []
        event.files = [present.path, gone, text.path]
        let plan = event.openPlan(isVolumeFile: AppDelegate.isVolumeFile)
        #expect(plan.files == [present] && plan.missing == [gone] && plan.notVolumes == [text.path] && plan.requests.isEmpty)
        let message = try #require(plan.missingText)
        #expect(message.contains("1 of 3 files is gone: 202106221405_fiuta_PVOL.h5"))
        #expect(message.contains("notes.txt"))
        event.files = [gone]
        #expect(event.openPlan(isVolumeFile: AppDelegate.isVolumeFile).isEmpty)
        // A saved local event round-trips its paths.
        #expect(try SavedEventStore.decode(SavedEventStore.encode(event)).files == [gone])
    }

    // MARK: Commands

    @Test func keysAndOptions() {
        #expect(KeyBindings.command(for: .char("s", [.command, .shift])) == .saveEvent)
        #expect(KeyBindings.binding(for: .saveEvent)?.section == .file)
        #expect(CommandLineOptions.opensDialog(.saveEvent), "--keys refuses it")
        let options = CommandLineOptions.parse(["RadarView", "--open-saved", "Kuopio case", "--list-saved"])
        #expect(options.errors.isEmpty && options.openSaved == "Kuopio case" && options.listSaved)
        #expect(options.modeWarnings.isEmpty)
        #expect(!CommandLineOptions.parse(["RadarView", "--open-saved"]).errors.isEmpty)
        #expect(CommandLineOptions.usage.contains("--open-saved NAME") && CommandLineOptions.usage.contains("--list-saved"))
        #expect(SavedEventStore.defaultDirectory(environment: [SavedEventStore.environmentKey: "/tmp/x"]).path == "/tmp/x")
        #expect(SavedEventStore.defaultDirectory(environment: [:]).path.hasSuffix("Application Support/RadarView/Events"))
    }

    // MARK: The view (needs Metal and the fixtures)

    final class Host: MCPViewerHost {
        let model: ViewerModel
        let renderer: Renderer
        init(model: ViewerModel, renderer: Renderer) {
            self.model = model
            self.renderer = renderer
        }
        var modeName: String { "test" }
        var liveSession: LiveSession? { nil }
        func startLive(_ plan: LiveFeedPlan) {}
        func stopLive() {}
        func prepareRender() async {}
    }

    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5")

    /// A toolbox over a model with one fixture volume (nil without Metal or the fixture).
    private func loadedBox() throws -> (MCPToolbox, ViewerModel)? {
        guard FileManager.default.fileExists(atPath: Self.fixture.path), let context = try? RenderContext() else { return nil }
        let renderer = try Renderer(context: context, uiScale: 1)
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1200, 900), scale: 1)
        let volume = try ODIMReader.read(url: Self.fixture)
        model.add(LoadedVolume(key: Self.fixture.path, reference: .local(Self.fixture), gpu: try GPUVolume.upload(volume, context: context),
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        let output = OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("radarview-test-\(UUID().uuidString)"))
        return (MCPToolbox(host: Host(model: model, renderer: renderer), output: output), model)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func viewRoundTrip() throws {
        guard let (box, model) = try loadedBox() else { return }
        let site = try #require(model.current?.volume.site)
        let setup: JSONValue = [
            "protocol": 5,
            "viewports": [
                ["index": 0, "quantity": "VRADH", "elevation": 1.5,
                 "camera": ["lat": .number(site.latitude + 0.3), "lon": .number(site.longitude - 0.2), "range_km": 70]],
                ["index": 1, "section": ["start": ["lat": .number(site.latitude + 0.1), "lon": .number(site.longitude - 0.6)],
                                         "end": ["lat": .number(site.latitude + 0.5), "lon": .number(site.longitude + 0.4)],
                                         "top_km": 9, "mode": "nearest"]],
            ],
            "cursor": ["lat": .number(site.latitude + 0.25), "lon": .number(site.longitude)],
            "colour_range": ["quantity": "DBZH", "min": -5, "max": 60],
            "annotations": ["add": [["type": "point", "id": "report", "lat": .number(site.latitude + 0.2), "lon": .number(site.longitude),
                                     "label": "Hail report"]]],
            "overlays": ["rings": false, "spokes": true],
            "storm_motion": ["from_deg": 240, "speed_ms": 12],
        ]
        _ = try box.applyView(setup)
        let saved = box.savedView()
        #expect(SchemaValidator.validate(saved, against: MCPToolbox.viewSchema, path: "view").isEmpty, "the saved view is a valid document")
        #expect(saved["protocol"]?.intValue == 5 && saved["viewports"]?.arrayValue?.count == 2)
        #expect(saved["colour_range"]?[0]?["min"]?.doubleValue == -5)

        // Through a file and back.
        let store = makeStore()
        defer { cleanup(store) }
        let event = try #require(box.savedEvent(named: "Round trip"))
        #expect(event.files == [Self.fixture.standardizedFileURL.path] && event.radars.isEmpty, "a local volume is saved by its path")
        try store.save(event, overwrite: false)
        let reread = try store.entry(named: "Round trip").event
        #expect(reread.view == saved)

        // Change everything, then apply the saved view: the same document comes back.
        _ = try box.applyView(["protocol": 2, "cursor": ["clear": true], "annotations": ["clear": true],
                               "overlays": ["rings": true, "spokes": false], "storm_motion": ["vad": true]])
        model.rangeOverrides.removeAll()
        model.rangeOverrides[ScaleGroup(Quantity("ZDR"))] = -1...3
        #expect(box.savedView() != saved)
        let notes = box.applySavedView(try #require(reread.view))
        #expect(notes.filter(MCPToolbox.isRefusal).isEmpty, "the whole view applied (open_event: view_applied true): \(notes)")
        #expect(notes.isEmpty, "\(notes)")
        let restored = box.savedView()
        for key in Set(saved.objectValue?.keys.map { $0 } ?? []).union(restored.objectValue?.keys.map { $0 } ?? []) {
            #expect(restored[key] == saved[key], "\(key): \(restored[key]?.compactText ?? "nil") vs \(saved[key]?.compactText ?? "nil")")
        }
        #expect(model.rangeOverrides[ScaleGroup(Quantity("ZDR"))] == nil, "colour ranges are exactly the saved ones")

        // A view that no longer fits (a radar that is not loaded, an unknown field, a bad sweep) is applied in part.
        var partial = try #require(saved.objectValue)
        partial["viewports"] = [["index": 0, "radar": "nosuch", "quantity": "DBZH"], ["index": 1, "sweep": 55, "elevation": 0.5]]
        partial["future_field"] = true
        let partialNotes = box.applySavedView(.object(partial))
        #expect(partialNotes.contains { $0.contains("future_field") })
        #expect(partialNotes.contains { $0.contains("nosuch") })
        // What was left out says so (open_event: view_applied false, these in view_notes).
        #expect(partialNotes.filter { $0.contains("future_field") || $0.contains("nosuch") }.allSatisfy(MCPToolbox.isRefusal), "\(partialNotes)")
        #expect(model.viewports[0].quantity == .dbzh, "the rest of the viewport still applies")
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func mcpSaveRefusesToOverwrite() throws {
        #expect(MCPToolbox.setViewSchema["properties"]?["save_as"] != nil)
        #expect(MCPToolbox.viewSchema["properties"]?["save_as"] == nil, "render_image's view does not save")
        guard let (box, _) = try loadedBox() else { return }
        let store = makeStore()
        defer { cleanup(store) }
        let previous = MCPToolbox.savedEventStore
        MCPToolbox.savedEventStore = { store }
        defer { MCPToolbox.savedEventStore = previous }
        let saved = try box.saveSession(as: "Claude case", overwrite: false)
        #expect(saved["name"]?.stringValue == "Claude case")
        var original = try store.entry(named: "Claude case").event
        original.note = "the user's note"
        try store.save(original, overwrite: true)
        #expect(throws: ToolFailure.self) { try box.checkSaveAs(MCPArguments(["save_as": "claude CASE"])) }
        #expect(throws: ToolFailure.self) { try box.saveSession(as: "Claude case", overwrite: false) }
        #expect(try store.entry(named: "Claude case").event.note == "the user's note", "refused: nothing changed")
        try box.checkSaveAs(MCPArguments(["save_as": "claude case", "overwrite_saved": true]))
        #expect(throws: ToolFailure.self) { try box.checkSaveAs(MCPArguments(["save_as": "bad\u{07}name"])) }
        // Listing for session_status: names and spans, no notes.
        let summary = box.savedEventsSummary()
        #expect(summary["count"]?.intValue == 1 && summary["newest"]?[0]?["name"]?.stringValue == "Claude case")
        #expect(summary.compactText.contains("the user's note") == false)
        // open_event's saved: an event made from local files is not loaded through MCP.
        #expect(throws: ToolFailure.self) { try box.savedEventForOpening("Claude case") }
    }
}
