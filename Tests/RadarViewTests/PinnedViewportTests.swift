import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The pinned cursor is a point, height and time that every viewport shows; it also names the viewport it was picked
/// in: the probe marks that viewport's line and reads all quantities there, the station readout looks through its map,
/// and get_view_state and saved views report it (settings.cursor.viewport). A layout change keeps the pin where it is,
/// and it keeps its viewport where that viewport is still there (at its new index). Where the viewport is gone, or a
/// protocol or a sweep comparison rebuilt its slot to show something else, the pin belongs to the focused viewport: it
/// never names an index the layout does not have, nor a slot that now shows something it was not picked in.
@MainActor @Suite
struct PinnedViewportTests {
    typealias R = SavedViewRoundTripTests

    struct Change {
        var name: String
        var start: (ViewerModel) -> Void = { $0.applyProtocol(2) }  // dual-pol 2 × 2: four PPIs of different quantities
        var pinIn: Int
        var focus: Int = 0
        var change: (ViewerModel) -> Void
        /// The viewport the pin belongs to afterwards.
        var expected: Int
        /// Whether 0.2.1 left the pin on a viewport the layout no longer has.
        var outside = false
    }

    static let changes: [Change] = [
        Change(name: "2 × 2 to single, pinned in B", pinIn: 1, change: { $0.setLayout(.single) }, expected: 0, outside: true),
        Change(name: "2 × 2 to 1 × 2, pinned in the focused D", pinIn: 3, focus: 3, change: { $0.setLayout(.oneByTwo) },
               expected: 1, outside: true),
        Change(name: "2 × 2 to 1 × 2, pinned in B (B stays)", pinIn: 1, change: { $0.setLayout(.oneByTwo) }, expected: 1),
        Change(name: "single to 2 × 2, pinned in A (A stays)", start: { $0.applyProtocol(1) }, pinIn: 0,
               change: { $0.setLayout(.twoByTwo) }, expected: 0),
        Change(name: "protocol 1, pinned in B", pinIn: 1, change: { $0.applyProtocol(1) }, expected: 0, outside: true),
        Change(name: "protocol 3 rebuilds the 2 × 2, pinned in B", pinIn: 1, change: { $0.applyProtocol(3) }, expected: 0),
        Change(name: "protocol 8 (single 3D), pinned in C", pinIn: 2, change: { $0.applyProtocol(8) }, expected: 0, outside: true),
        Change(name: "compare sweeps, pinned in D", pinIn: 3, change: { $0.compareSweeps() }, expected: 0, outside: true),
        Change(name: "compare sweeps, pinned in B (B becomes the copy)", pinIn: 1, change: { $0.compareSweeps() }, expected: 0),
        Change(name: "compare sweeps, pinned in the focused B (B becomes A)", pinIn: 1, focus: 1,
               change: { $0.compareSweeps() }, expected: 0),
        Change(name: "B turned into a section in place (B stays)", pinIn: 1,
               change: { $0.showContent(.verticalSection, viewport: 1) }, expected: 1),
    ]

    /// `change` applied to a fresh model with a pin picked at the centre of viewport `pinIn`; nil when it could not pin.
    static func model(_ s: R.Session, _ change: Change) -> (MCPToolbox, ViewerModel, Cursor4D)? {
        let (box, model) = R.model(s)
        change.start(model)
        model.focus(change.focus)
        model.pin(viewport: change.pinIn, pixel: model.centrePixel(change.pinIn))
        guard let (cursor, i) = model.pinned, i == change.pinIn else { return nil }
        change.change(model)
        return (box, model, cursor)
    }

    /// The pin stays where it is and names a viewport that is there; the probe marks that one, and get_view_state
    /// reports it.
    @Test(.requiresMetal,
          .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5", "fmi-convective/202106221405_fiuta_PVOL.h5",
                            "fmi-convective/202106221400_finur_PVOL.h5"))
    func aLayoutChangeKeepsThePinOnAViewportThatIsThere() throws {
        let s = try #require(try R.session())
        for change in Self.changes {
            let (box, model, cursor) = try #require(Self.model(s, change), "\(change.name): no pin")
            let pin = try #require(model.pinned, "\(change.name): the pin is gone")
            #expect(pin.cursor == cursor, "\(change.name): the pin moved")
            #expect(model.viewports.indices.contains(pin.viewport),
                    "\(change.name): the pin names viewport \(pin.viewport) in a layout of \(model.viewports.count)")
            #expect(pin.viewport == change.expected, "\(change.name): viewport \(pin.viewport), expected \(change.expected)")
            #expect(box.viewState()["settings"]?["cursor"]?["viewport"]?.intValue == change.expected,
                    "\(change.name): get_view_state reports \(box.viewState()["settings"]?["cursor"]?["viewport"]?.compactText ?? "none")")
            if model.viewports.count > 1 {
                let report = try #require(model.probe(), "\(change.name): no probe")
                let marked = report.lines.filter(\.isSource).map(\.letter)
                #expect(marked == [viewportLetter(change.expected)], "\(change.name): the probe marks \(marked)")
            }
        }
    }

    /// get_view_state's document after such a change goes into set_view_state as it is: into a fresh model (a client
    /// restoring the view) it pins the same cursor in the same viewport with nothing refused, and into the same model
    /// it changes nothing.
    @Test(.requiresMetal,
          .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5", "fmi-convective/202106221405_fiuta_PVOL.h5",
                            "fmi-convective/202106221400_finur_PVOL.h5"))
    func theViewStateAfterALayoutChangeGoesBack() throws {
        let s = try #require(try R.session())
        for change in Self.changes {
            let (box, model, _) = try #require(Self.model(s, change), "\(change.name): no pin")
            let doc = try JSONValue.parse(try #require(ToolResult.data("The current view.", box.viewState()).structured).encoded())
            let problems = SchemaValidator.validate(doc, against: MCPToolbox.setViewSchema)
            #expect(problems.isEmpty, "\(change.name): the schema refuses \(problems)")
            let reported = doc["settings"]?["cursor"]

            let (freshBox, fresh) = R.model(s)
            let notes = try freshBox.applyView(doc)
            #expect(notes.filter(MCPToolbox.isRefusal).isEmpty, "\(change.name): a fresh model refused \(notes)")
            #expect(fresh.pinned?.viewport == model.pinned?.viewport,
                    "\(change.name): a fresh model pins in \(fresh.pinned.map { "\($0.viewport)" } ?? "none"), not \(model.pinned.map { "\($0.viewport)" } ?? "none")")
            #expect(freshBox.viewState()["settings"]?["cursor"] == reported,
                    "\(change.name): \(freshBox.viewState()["settings"]?["cursor"]?.compactText ?? "none") from \(reported?.compactText ?? "none")")

            let before = R.viewLeaves(model)
            let again = try box.applyView(doc)
            #expect(again.filter(MCPToolbox.isRefusal).isEmpty, "\(change.name): refused \(again)")
            let changed = R.changed(R.viewLeaves(model), from: before).union(R.changed(before, from: R.viewLeaves(model)))
            #expect(changed.isEmpty, "\(change.name): set_view_state changed \(changed.sorted())")
        }
    }

    /// `doc` with `value` at `path` (objects only).
    static func setting(_ value: JSONValue, at path: ArraySlice<String>, in doc: JSONValue) -> JSONValue {
        guard let key = path.first, case .object(var o) = doc else { return value }
        o[key] = setting(value, at: path.dropFirst(), in: o[key] ?? [:])
        return .object(o)
    }

    /// 0.2.0 and 0.2.1 saved the pin with the index it was picked at after the layout had changed (here D's, 3, in the
    /// 1 × 2 of a sweep comparison; B's in a single layout; C's in protocol 8, with no map view to pin through). Such a
    /// saved event still opens with nothing refused: the pin comes back where it was saved, in the focused viewport.
    @Test(.requiresMetal,
          .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5", "fmi-convective/202106221405_fiuta_PVOL.h5",
                            "fmi-convective/202106221400_finur_PVOL.h5"))
    func aSavedEventWithAStalePinOpens() throws {
        let s = try #require(try R.session())
        // Compare sweeps pinned in D; 2 × 2 to single pinned in B; protocol 8 (3D only) pinned in C.
        for (n, stale) in [(7, 3), (0, 1), (6, 2)] {
            let change = Self.changes[n]
            let (box, _, _) = try #require(Self.model(s, change), "\(change.name): no pin")
            var event = try #require(box.savedEvent(named: "Stale pin"))
            let view = try #require(event.view)
            let saved = try #require(view["settings"]?["cursor"], "\(change.name): no cursor saved")
            // As 0.2.0 and 0.2.1 wrote it.
            event.view = Self.setting(.number(Double(stale)), at: ["settings", "cursor", "viewport"], in: view)
            let reread = try SavedEventStore.decode(SavedEventStore.encode(event))

            let (freshBox, fresh) = R.model(s)
            let notes = freshBox.applySavedView(try #require(reread.view)).filter { !$0.contains("no environment is loaded") }
            #expect(notes.isEmpty, "\(change.name): \(notes)")
            let pin = try #require(fresh.pinned, "\(change.name): no pin")
            #expect(pin.viewport == fresh.focused, "\(change.name): pinned in \(pin.viewport), focused \(fresh.focused)")
            #expect(freshBox.viewState()["settings"]?["cursor"] == saved,
                    "\(change.name): \(freshBox.viewState()["settings"]?["cursor"]?.compactText ?? "none") from \(saved.compactText)")
        }
    }
}
