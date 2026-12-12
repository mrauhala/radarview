import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender
import Synchronization
import Testing
@testable import RadarView

/// Rotation tracks in the app (`ViewportContent.rotationTrack`, `RotationTrackStore`): the store's discarding when the
/// series changes, the window rule (the shown radar's volumes from the first up to the shown one), the probe's not
/// sampled, and the view document's names and settings.
///
/// The store test waits for events (`AnalysisWork`), never for the clock; the computation is held at its start
/// (`runGate`) until the series has changed.
@MainActor @Suite(.serialized)
struct RotationTrackViewTests {
    typealias V = CoupletTrackTests.Vortex

    /// Where the vortex is in volume `k`: from 26 km east-north-east of the radar, 3 km per volume (10 m/s).
    static func centre(_ k: Int) -> (x: Double, y: Double) {
        (CoupletTrackTests.p.x - 4000 + 2400 * Double(k), CoupletTrackTests.p.y - 3000 + 1800 * Double(k))
    }

    /// Volume `k` (three sweeps 0.5–2.5° to 50 km, VRADDH, 30 dBZ) with a cyclonic vortex of 2 km core radius, 20 m/s.
    static func volume(_ k: Int) -> RadarVolume {
        let c = centre(k)
        return CoupletTrackTests.volume(k, [V(x: c.x, y: c.y, radius: 2000, vmax: 20)])
    }

    static func job(_ k: Int, _ signature: String, volumes: [RadarVolume]) -> RotationTrackStore.Job {
        RotationTrackStore.Job(key: "v\(k)", volume: volumes[k], dealiased: [:], signature: signature)
    }

    // MARK: Store

    /// The series changes while a frame is computed (another time window, another radar): the frame is discarded,
    /// the new series' frame computed and kept. Then a re-analysed volume (a new signature for the same key) and a
    /// volume removed while computing: both stopped and discarded.
    @Test(.timeLimit(.minutes(5)))
    func storeDiscardsWhenTheSeriesChanges() async throws {
        let volumes = (0..<3).map { Self.volume($0) }
        let store = RotationTrackStore()
        var gate = Latch()
        store.runGate = { [gate] in await gate.wait() }
        store.want([Self.job(0, "a0", volumes: volumes), Self.job(1, "a1", volumes: volumes)])
        await store.work.started(atLeast: 1)
        #expect(store.isPending("a0") && store.isPending("a1"))
        // The series changes while v0 runs.
        store.want([Self.job(2, "a2", volumes: volumes)])
        #expect(!store.isPending("a0") && !store.isPending("a1") && store.isPending("a2"))
        gate.open()
        await store.work.started(atLeast: 2)
        await store.work.idle()
        #expect(store.work.cancelled == 1, "v0's frame was discarded")
        #expect(store.work.started == 2, "v1 was never started")
        #expect(Set(store.frames.keys) == ["v2"] && store.frame("v2", signature: "a2") != nil)

        // v2 re-analysed while its new frame is computed, then removed while the next one runs.
        gate = Latch()
        store.runGate = { [gate] in await gate.wait() }
        store.want([Self.job(2, "b2", volumes: volumes)])
        await store.work.started(atLeast: 3)
        store.want([Self.job(2, "c2", volumes: volumes)])
        gate.open()
        await store.work.started(atLeast: 4)
        await store.work.idle()
        #expect(store.work.cancelled == 2, "the frame of the old analysis was discarded")
        #expect(store.frame("v2", signature: "c2") != nil && store.frame("v2", signature: "b2") == nil)

        gate = Latch()
        store.runGate = { [gate] in await gate.wait() }
        store.want([Self.job(1, "a1", volumes: volumes)])
        await store.work.started(atLeast: 5)
        store.retain(["v0", "v2"])   // v1 removed
        gate.open()
        await store.work.idle()
        #expect(store.work.cancelled == 3 && store.frames["v1"] == nil)
        #expect(store.isIdle)
    }

    // MARK: Window

    /// A model with four volumes of the moving vortex, analysed, and the store computing at once (nil without Metal).
    static func model() throws -> ViewerModel? {
        guard let context = try? RenderContext() else { return nil }
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(800, 600), scale: 1)
        model.analysis.synchronous = true
        model.rotationTracks.synchronous = true
        for k in 0..<4 {
            let url = URL(fileURLWithPath: "/nonexistent/v\(k).h5")
            model.add(LoadedVolume(key: "v\(k)", reference: .local(url), gpu: try GPUVolume.upload(Self.volume(k), context: context),
                                   timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: k == 0)
        }
        model.analysis.runAllNow()
        return model
    }

    static func point(_ model: ViewerModel, _ c: (x: Double, y: Double)) -> GeoPoint {
        let p = LatLon(CoupletTrackTests.site).point(x: c.x, y: c.y)
        return GeoPoint(latitude: p.latitude, longitude: p.longitude)
    }

    /// The track holds the volumes from the first to the shown one: stepping on grows it, stepping back shrinks it, and
    /// the last time shows the whole path with the time of the maximum at each centre. Beyond the sweeps' reach the
    /// probe says "not sampled", in clear flow it gives a value near zero.
    @Test(.requiresMetal)
    func windowRunsFromTheFirstVolumeToTheShownOne() throws {
        let model = try #require(try Self.model())
        let times = (0..<4).map { CoupletTrackTests.t0.addingTimeInterval(300 * Double($0)) }
        model.showVolume(key: "v3")
        model.showRotationTrack(RotationTrackParameters(), viewport: 0)
        let all = try #require(model.rotationTrackState(0))
        #expect(all.window.map(\.key) == ["v0", "v1", "v2", "v3"] && all.frames.count == 4 && all.pending == 0, "\(all.leftOut)")
        let track = try #require(all.track)
        let peak = try #require(track.peak(.cyclonic))
        print(String(format: "[rotation] app window: peak %.2f m/s/km", peak.value))
        #expect(peak.value > 6 && peak.value < 12)
        let swaths = track.swaths(.cyclonic, threshold: 4)
        #expect(swaths.count == 1 && swaths.first?.first.time == times[0] && swaths.first?.last.time == times[3],
                "\(swaths.map { ($0.points, $0.first.time, $0.last.time) })")
        for k in 0..<4 {
            let c = Self.centre(k)
            let p = try #require(track.grid.index(x: c.x, y: c.y))
            #expect(track.time(.cyclonic, at: p) == times[k], "centre \(k)")
        }
        // Drawn: a product grid with the rotation scale; the caption names the window and the inputs.
        #expect(model.viewport(0).productGrids.count == 1)
        #expect(model.viewport(0).primaryScale?.lutKey == VolumeColorScales.rotationCyclonic.lutKey)
        let note = model.derived[0].colourNote ?? ""
        #expect(note.contains("4 volumes") && note.contains("echo ≥ 20 dBZ") && note.contains("dealiased velocity"), "\(note)")
        #expect(model.overlayCredits.contains { $0.hasPrefix("Rotation track 0–2 km") })

        // Stepping back: v0 and v1 only; the vortex's later centres have no rotation then.
        model.showVolume(key: "v1")
        let early = try #require(model.rotationTrackState(0)?.track)
        #expect(model.rotationTrackState(0)?.frames.count == 2)
        let late = try #require(early.grid.index(x: Self.centre(3).x, y: Self.centre(3).y))
        #expect(early.cyclonic[late] < 3, "\(early.cyclonic[late])")
        #expect((early.peak(.cyclonic)?.time ?? .distantFuture) <= times[1])
        // Stepping on again extends it to the same track.
        model.showVolume(key: "v3")
        let again = try #require(model.rotationTrackState(0)?.track)
        #expect(zip(again.cyclonic, track.cyclonic).allSatisfy { $0 == $1 || ($0.isNaN && $1.isNaN) } && again.times.count == 4)

        // The probe: a value with its time at a centre; not sampled beyond the 50 km sweeps; near zero in clear flow.
        model.pin(Self.point(model, Self.centre(2)), viewport: 0)
        let line = try #require(model.probe()?.lines.first)
        #expect(line.quantity == "ASHR 0–2 km" && line.hasValue && line.context.contains("max at 15:10Z"), "\(line.value) \(line.context)")
        #expect(model.probe()?.column.first?.hasPrefix("Rotation track 0–2 km") == true)
        model.pin(Self.point(model, (x: -48_000, y: -30_000)), viewport: 0)
        let outside = try #require(model.probe()?.lines.first)
        #expect(!outside.hasValue && outside.context.hasPrefix("not sampled"), "\(outside.value) \(outside.context)")
        model.pin(Self.point(model, (x: -20_000, y: -15_000)), viewport: 0)
        let clear = try #require(model.probe()?.lines.first)
        #expect(clear.hasValue && abs(Double(clear.value.split(separator: " ").first ?? "") ?? 99) < 1.5, "\(clear.value)")
        // The 3–6 km layer: the 2.5° beam is at 2.3 km at 50 km, so nothing is sampled there.
        model.showRotationTrack(RotationTrackParameters(layer: .mid), viewport: 0)
        model.pin(Self.point(model, Self.centre(2)), viewport: 0)
        let mid = try #require(model.probe()?.lines.first)
        #expect(!mid.hasValue && mid.context.hasPrefix("not sampled"), "\(mid.context)")
        model.unpin()
    }

    // MARK: View document

    /// "rotation_low" and "rotation_mid" are contents of the view document with the sense in settings.rotation_track:
    /// set, read back the same, set again from what was read; get_view_state summarises the track (its window, the
    /// strongest point and the swaths), and the colour range is the track's own.
    @Test(.requiresMetal)
    func contentRoundTripsThroughTheViewDocument() throws {
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        for name in ["rotation_low", "rotation_mid"] {
            let doc = try json(#"{"viewports": [{"index": 0, "content": "\#(name)"}]}"#)
            #expect(SchemaValidator.validate(doc, against: MCPToolbox.viewSchema, path: "view").isEmpty)
            _ = try box.applyView(doc)
            #expect(model.viewports[0].content == .rotationTrack(RotationTrackParameters(layer: name == "rotation_low" ? .low : .mid)))
            let state = box.viewState()
            #expect(state["viewports"]?[0]?["content"]?.stringValue == name)
            let item = try #require(state["viewports"]?[0])
            _ = try box.applyView(.object(["viewports": .array([.object(["index": .int(0), "content": item["content"] ?? .null])])]))
            #expect(MCPToolbox.contentName(model.viewports[0].content) == name)
        }
        // The sense through the settings, and back.
        _ = try box.applyView(try json(#"{"viewports": [{"index": 0, "settings": {"rotation_track": {"sense": "anticyclonic"}}}]}"#))
        #expect(model.viewports[0].content == .rotationTrack(RotationTrackParameters(layer: .mid, sense: .anticyclonic)))
        #expect(box.viewState()["viewports"]?[0]?["settings"]?["rotation_track"]?["sense"]?.stringValue == "anticyclonic")
        // Another content name keeps the sense of the track shown.
        _ = try box.applyView(try json(#"{"viewports": [{"index": 0, "content": "rotation_low"}]}"#))
        #expect(model.viewports[0].content == .rotationTrack(RotationTrackParameters(layer: .low, sense: .anticyclonic)))
        #expect(ViewportContentKind.rotationTrack.isPlanView && !ViewportContentKind.rotationTrack.isVolumeView)
        #expect(MCPCommandTable.entries.contains { $0.name == "rotation_track" } && MCPCommandTable.entries.contains { $0.name == "rotation_sense" })
        // A word that is no layer is refused with the words that are.
        let notes = try box.applyView(try json(#"{"viewports": [{"index": 0, "settings": {"rotation_track": {"layer": "high"}}}]}"#))
        #expect(notes.contains { $0.contains("low, mid") }, "\(notes)")
    }

    /// get_view_state's rotation_track: the window, the maximum with its place and time, the swaths over the scale's
    /// weak end; probe's rotation_track at a point.
    @Test(.requiresMetal)
    func viewStateSummarisesTheTrack() throws {
        let model = try #require(try Self.model())
        let renderer = try Renderer(context: model.context, uiScale: 1)
        let output = OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("radarview-test-\(UUID().uuidString)"))
        let box = MCPToolbox(host: MCPFollowUpTests.TestHost(model: model, renderer: renderer), output: output)
        model.showVolume(key: "v3")
        _ = try box.applyView(try json(#"{"viewports": [{"index": 0, "content": "rotation_low"}]}"#))
        let summary = try #require(box.viewState()["viewports"]?[0]?["rotation_track"])
        #expect(summary["window"]?["volumes"]?.intValue == 4 && summary["window"]?["pending"]?.intValue == 0)
        let peak = try #require(summary["max"]?["value"]?.doubleValue)
        #expect(peak > 6 && summary["max"]?["time"]?.stringValue != nil && summary["max"]?["lat"]?.doubleValue != nil)
        #expect(summary["swath_count"]?.intValue == 1 && summary["swaths"]?[0]?["length_km"]?.doubleValue ?? 0 > 6, "\(summary.prettyText)")
        #expect(summary["this_volume_max"]?["value"]?.doubleValue != nil)
        #expect(box.colourRangeJSON(0)?["group"]?.stringValue == "rotation_track")
        let c = LatLon(CoupletTrackTests.site).point(x: Self.centre(1).x, y: Self.centre(1).y)
        let at = try #require(box.rotationTracksAt(c)?[0])
        #expect(at["state"]?.stringValue == "shear" && at["cyclonic"]?["value"]?.doubleValue ?? 0 > 5, "\(at.prettyText)")
    }

    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}

/// Opens once; every wait returns then (and at once after).
nonisolated private final class Latch: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let open = state.withLock { s in
                if s.open { return true }
                s.waiters.append(c)
                return false
            }
            if open { c.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        for c in waiters { c.resume() }
    }
}
