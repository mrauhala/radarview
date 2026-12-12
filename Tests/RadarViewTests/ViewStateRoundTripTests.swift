import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// get_view_state's document goes straight back into set_view_state: it passes set_view_state's schema as the MCP
/// server checks arguments, nothing in it is refused, and applying it changes nothing in the view model, for every
/// layout, protocol and content type, with the window's settings as a fresh model has them and with all of them set
/// (a pinned cursor, sections following it, the station overlay with a front, …).
@MainActor @Suite
struct ViewStateRoundTripTests {
    typealias R = SavedViewRoundTripTests

    /// Each layout, each protocol, each content type in a slot (with its parameters set), and two sweeps compared.
    static func passes() -> [(name: String, prepare: (ViewerModel) -> Void, configure: (MCPToolbox, ViewerModel) throws -> Void)] {
        ViewportLayout.allCases.map { layout in ("layout \(layout.rawValue)", { $0.setLayout(layout) }, { _, _ in }) }
            + (1...9).map { n in ("protocol \(n)", { $0.applyProtocol(n) }, { _, _ in }) }
            + [
                ("PPI, section, CAPPI, MAX", R.showing([.ppi, .verticalSection, .cappi, .max]), R.setPassA),
                ("echo top, VIL, 3D, POH", R.showing([.echoTop, .vil, .volume3D, .hail]), { box, model in
                    try R.setPassB(box, model)
                    model.showHailMap(.poh, viewport: 3)
                }),
                ("echo top, VIL, 3D, MESH", R.showing([.echoTop, .vil, .volume3D, .hail]), R.setPassB),
                ("3D in MIP and in full coverage", R.showing([.volume3D, .volume3D, .ppi, .ppi]), { _, model in
                    model.updateContent(.volume3D(Volume3DParameters(mode: .mip, preset: "cores")), viewport: 0)
                }),
                ("hodograph", R.showing([.hodograph, .ppi, .cappi, .hodograph]), { _, _ in }),
                ("rotation tracks", R.showing([.rotationTrack, .ppi, .cappi, .rotationTrack]), R.setRotationTracks),
                ("compare sweeps", { $0.compareSweeps() }, { _, _ in }),
                // A viewport asked for a quantity its volume does not have (as after moving to a radar without it).
                ("a quantity the volume lacks", { model in
                    let present = model.loaded(0)?.volume.quantities ?? []
                    guard let missing = ["LDR", "SQIH", "CCORH", "SNRH", "KDP"].map({ Quantity($0) }).first(where: { !present.contains($0) }) else { return }
                    model.viewports[0].quantities = [missing]
                    model.resolve(0, like: model.currentSweep(0))
                    model.rebuildDerived()
                }, { _, _ in }),
            ]
    }

    /// The station overlay's observations with a front in them (obsoverlay's `stations.front`).
    static func installFront(_ model: ViewerModel) throws {
        guard let site = model.current?.volume.site, let time = model.current?.time else { return }
        if !model.stations.shown { model.toggleStations() }
        model.installStations(StationFrontTests.data(around: site, time: time), request: try #require(model.stationRequest()), fetchedAt: Date())
    }

    /// Every leaf of a document by path ("viewports[2].section.top_km").
    static func leaves(_ value: JSONValue, _ path: String = "", into out: inout [String: String]) {
        switch value {
        case .object(let o):
            for (key, child) in o { leaves(child, path.isEmpty ? key : "\(path).\(key)", into: &out) }
        case .array(let items):
            if items.isEmpty { out[path] = "[]" }
            for (n, child) in items.enumerated() { leaves(child, "\(path)[\(n)]", into: &out) }
        default:
            out[path] = value.compactText
        }
    }

    @Test func getViewStateGoesBackUnchanged() throws {
        guard let s = try R.session() else { return }
        var failures: [String] = []
        var given = Set<String>()  // every key path get_view_state gave, "[]" for any index
        for pass in Self.passes() {
            for setAll in [false, true] {
                let name = "\(pass.name)\(setAll ? ", everything set" : "")"
                let (box, model) = R.model(s)
                pass.prepare(model)
                if setAll {
                    try pass.configure(box, model)
                    try R.setWindow(box, model)
                    try Self.installFront(model)
                }
                // As get_view_state returns it (its result, with the summary) and as it travels: JSON text, parsed by
                // the server and checked against set_view_state's schema.
                let result = try #require(ToolResult.data("The current view.", box.viewState()).structured)
                let doc = try JSONValue.parse(result.encoded())
                var paths: [String: String] = [:]
                Self.leaves(doc, into: &paths)
                given.formUnion(paths.keys.map { R.normalized($0).replacingOccurrences(of: "[*]", with: "[]") })
                let problems = SchemaValidator.validate(doc, against: MCPToolbox.setViewSchema)
                if !problems.isEmpty { failures.append("\(name): the schema refuses \(problems)") }

                let before = R.viewLeaves(model)
                let notes: [String]
                do {
                    notes = try box.applyView(doc)
                } catch {
                    failures.append("\(name): set_view_state failed: \(error)")
                    continue
                }
                let refused = notes.filter(MCPToolbox.isRefusal)
                if !refused.isEmpty { failures.append("\(name): refused \(refused)") }
                let after = R.viewLeaves(model)
                let changed = R.changed(after, from: before).union(R.changed(before, from: after)).sorted()
                if !changed.isEmpty {
                    let detail = changed.prefix(8).map { p in
                        let key = before.keys.first { R.normalized($0) == p } ?? after.keys.first { R.normalized($0) == p } ?? p
                        return "\(key): \(before[key].map { "\($0)" } ?? "—") → \(after[key].map { "\($0)" } ?? "—")"
                    }
                    failures.append("\(name): the view model changed: \(detail)")
                }
                // And get_view_state gives the same document again (what it only reports aside: statuses, titles).
                var again: [String: String] = [:], first: [String: String] = [:]
                Self.leaves(MCPToolbox.withoutReadOnlyKeys(try JSONValue.parse(box.viewState().encoded())), into: &again)
                Self.leaves(MCPToolbox.withoutReadOnlyKeys(doc), into: &first)
                let differing = Set(again.keys).union(first.keys).filter { again[$0] != first[$0] }.sorted()
                if !differing.isEmpty {
                    failures.append("\(name): get_view_state differs after: " + differing.prefix(8).map { "\($0): \(first[$0] ?? "—") → \(again[$0] ?? "—")" }.joined(separator: "; "))
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.count):\n\(failures.prefix(40).joined(separator: "\n"))")

        // The read-only list holds only keys get_view_state gives.
        let readOnly = MCPToolbox.readOnlyViewKeys.flatMap { entry in entry.keys.map { (entry.path + [$0]).joined(separator: ".").replacingOccurrences(of: ".[]", with: "[]") } }
        let neverGiven = readOnly.filter { key in !given.contains(key) && !given.contains { $0.hasPrefix(key + ".") || $0.hasPrefix(key + "[") } }
        #expect(neverGiven.isEmpty, "read-only keys get_view_state did not give in any pass: \(neverGiven)")
    }

    /// Read-only keys take any value and change nothing; a key that is neither settable nor reported is refused.
    @Test func readOnlyKeysAreIgnoredAndUnknownOnesRefused() throws {
        let schema = MCPToolbox.setViewSchema
        let reported: JSONValue = [
            "time_count": "anything", "links": ["cursor": false],
            "viewports": [["index": 0, "title": 12, "vil": ["cap_dbz": 1e9], "section": ["length_km": -5]]],
            "overlays": ["stations": ["front": ["not": "a string"]], "lightning": ["status": 1]],
            "storm_motion": "vad", "annotations": [],
        ]
        #expect(SchemaValidator.validate(reported, against: schema).isEmpty)
        #expect(MCPToolbox.withoutReadOnlyKeys(reported) == [
            "links": [:], "viewports": [["index": 0, "section": [:]]], "overlays": ["stations": [:], "lightning": [:]],
            "storm_motion": "vad", "annotations": [],
        ])
        for unknown: JSONValue in [["time_indexes": 1], ["viewports": [["index": 0, "titles": "A"]]], ["overlays": ["stations": ["fronts": "x"]]],
                                   ["storm_motion": "bunkers"], ["overlays": ["reflectivity_range": "custom2"]]] {
            #expect(!SchemaValidator.validate(unknown, against: schema).isEmpty, Comment(rawValue: unknown.compactText))
        }
    }

    /// The list form of annotations (get_view_state's) replaces them all, and its items are checked like `add`'s.
    @Test func annotationListReplacesThemAll() throws {
        guard let s = try R.session() else { return }
        let (box, model) = R.model(s)
        _ = try box.applyView(["annotations": ["add": [["type": "point", "id": "a", "lat": 64.9, "lon": 26.3], ["type": "point", "id": "b", "lat": 65, "lon": 26]]]])
        _ = try box.applyView(["annotations": [["type": "rings", "id": "c", "lat": 64.8, "lon": 26.1, "radii_km": [10, 20]]]])
        #expect(model.userAnnotations.map(\.id) == ["c"])
        #expect(throws: ToolFailure.self) { try box.applyView(["annotations": [["type": "point", "id": "bad id!", "lat": 64.8, "lon": 26.1]]]) }
        #expect(model.userAnnotations.map(\.id) == ["c"], "a refused list changes nothing")
        _ = try box.applyView(["annotations": []])
        #expect(model.userAnnotations.isEmpty)
    }
}
