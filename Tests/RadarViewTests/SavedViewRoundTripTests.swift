import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// A saved view brings back the whole view model. Every stored property of `ViewerModel` (and of the view state it
/// holds: viewports and their content parameters, overlays, composite and analysis settings) is set to a value
/// other than a fresh model's, the view is saved through a saved-event file and applied to a fresh model, and the two
/// models are compared field by field (by reflection, not by a list of fields). A property added later fails here
/// until it is set below and carried by the view document, or named in `notView` with the reason.
@MainActor @Suite
struct SavedViewRoundTripTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-convective")

    /// Not part of the view, with the reason (paths with `[*]` for any index or key).
    static let notView: [String: String] = [
        "context": "the GPU context", "onChange": "the observer", "persists": "a construction flag",
        "volumes": "the data (a saved event keeps it as radars and times or files)",
        "derived": "computed from the state", "userAnnotationCache": "a cache", "stationFrontCache": "a cache", "dualDopplerCache": "a cache",
        "hover": "the pointer", "loupe": "the pointer", "windowLevelDrag": "a drag in progress", "opacityDrag": "a drag in progress",
        "sectionDrawArmed": "a drawing in progress", "sectionEdit": "a drag in progress", "regionEdit": "a drag in progress",
        "lastSectionViewport": "the last section dragged", "provisionalSections": "loading in progress", "autoFit": "loading in progress",
        "interacting": "a drag in progress", "interactionTimer": "a drag in progress", "panelReadouts": "the pointer",
        "lastObserver": "the observer dialog's last entry (the lines it drew are annotations)",
        "player": "playback in progress", "isPlaying": "playback in progress", "playTimer": "playback in progress",
        "lastTick": "playback in progress", "ageTimer": "the lightning age clock", "renderLoopKeys": "an export in progress",
        "statusMessage": "the status line", "statusIsError": "the status line", "noteTimer": "the status line",
        "drawableSize": "the window size", "uiScale": "the screen",
        "analysis": "a store (its view settings: analysis.settings, analysis.userFreezingLevel)",
        "environment": "a store (its view settings: environment.preferences.isotherms and .panel)",
        "hailMaps": "a store (computed maps)",
        "viewports[*].savedContent": "what E / L replaced, for pressing it again",
        "radars[*].id": "the data", "radars[*].name": "the data", "radars[*].latitude": "the data", "radars[*].longitude": "the data",
        "radars[*].label": "the data",
        "viewports[*].content.volume3D.skipping": "a test switch", "viewports[*].content.volume3D.automatic": "computed from the data",
        "environment.preferences.policy": "an app preference (Settings), not the view",
        "environment.preferences.sources": "an app preference", "environment.preferences.soundings": "an app preference",
        "environment.preferences.soundingRadiusKm": "an app preference", "environment.preferences.soundingWindowHours": "an app preference",
        "environment.preferences.maximumSoundings": "an app preference", "environment.preferences.preferSounding": "an app preference",
    ].merging(["lightning", "stations"].flatMap { overlay in
        ["status", "data", "fetched", "fetchedAt", "pending", "task", "generation", "layers", "plots", "source", "fetchCount"]
            .map { ("\(overlay).\($0)", "fetch state") }
    }, uniquingKeysWith: { a, _ in a })

    // MARK: Reflection

    enum Leaf: Equatable {
        case number(Double)
        case text(String)

        func matches(_ other: Leaf) -> Bool {
            switch (self, other) {
            case (.number(let a), .number(let b)): abs(a - b) <= 1e-6 + 1e-6 * max(abs(a), abs(b))
            case (.text(let a), .text(let b)): a == b
            default: false
            }
        }
    }

    /// `[3]` → `[*]`: the property a path belongs to.
    static func normalized(_ path: String) -> String {
        path.replacing(/\[[^\]]*\]/, with: "[*]")
    }

    static func flatten(_ value: Any, _ path: String, into out: inout [String: Leaf], depth: Int = 0) {
        let normal = normalized(path)
        if notView[normal] != nil { return }
        guard depth < 24 else {
            out[path] = .text("…")
            return
        }
        switch value {
        case let d as Double: out[path] = .number(d); return
        case let f as Float: out[path] = .number(Double(f)); return
        case let i as Int: out[path] = .number(Double(i)); return
        case let b as Bool: out[path] = .text(b ? "true" : "false"); return
        case let s as String: out[path] = .text(s); return
        case let d as Date: out[path] = .number(d.timeIntervalSince1970); return
        case let v as SIMD2<Double>: out[path + ".x"] = .number(v.x); out[path + ".y"] = .number(v.y); return
        case let v as SIMD3<Double>:
            out[path + ".x"] = .number(v.x); out[path + ".y"] = .number(v.y); out[path + ".z"] = .number(v.z); return
        default: break
        }
        let m = Mirror(reflecting: value)
        switch m.displayStyle {
        case .optional:
            if let child = m.children.first { flatten(child.value, path, into: &out, depth: depth + 1) } else { out[path] = .text("nil") }
        case .collection:
            if m.children.isEmpty { out[path] = .text("[]") }
            for (n, child) in m.children.enumerated() { flatten(child.value, "\(path)[\(n)]", into: &out, depth: depth + 1) }
        case .set:
            out[path] = .text(m.children.map { String(describing: $0.value) }.sorted().joined(separator: ", "))
        case .dictionary:
            let pairs = m.children.compactMap { child -> (String, Any)? in
                let kv = Array(Mirror(reflecting: child.value).children)
                return kv.count == 2 ? (String(describing: kv[0].value), kv[1].value) : nil
            }.sorted { $0.0 < $1.0 }
            if pairs.isEmpty { out[path] = .text("[:]") }
            for (k, v) in pairs { flatten(v, "\(path)[\(k)]", into: &out, depth: depth + 1) }
        case .enum:
            if let child = m.children.first {
                flatten(child.value, "\(path).\(child.label ?? "case")", into: &out, depth: depth + 1)
            } else {
                out[path] = .text(String(describing: value))
            }
        case .struct, .tuple, .class:
            if m.children.isEmpty { out[path] = .text(String(describing: value)) }
            for (n, child) in m.children.enumerated() {
                let label = (child.label ?? ".\(n)").replacingOccurrences(of: "$__lazy_storage_$_", with: "")
                flatten(child.value, path.isEmpty ? label : "\(path).\(label)", into: &out, depth: depth + 1)
            }
        default:
            out[path] = .text(String(describing: value))
        }
    }

    /// The view state of `model` as leaves by path.
    static func viewLeaves(_ model: ViewerModel) -> [String: Leaf] {
        var out: [String: Leaf] = [:]
        flatten(model, "", into: &out)
        flatten(model.analysis.settings, "analysis.settings", into: &out)
        flatten(model.analysis.userFreezingLevel as Any, "analysis.userFreezingLevel", into: &out)
        flatten(model.environment.preferences, "environment.preferences", into: &out)
        return out
    }

    // MARK: Models

    struct Session {
        let context: RenderContext
        let renderer: Renderer
        let volumes: [LoadedVolume]
    }

    /// Utajärvi 14:00 and 14:05 and Nurmes 14:00 (two radars, two times), read once and shared by the models.
    static func session() throws -> Session? {
        let names = ["202106221400_fiuta_PVOL.h5", "202106221405_fiuta_PVOL.h5", "202106221400_finur_PVOL.h5"]
        let urls = names.map { fixtures.appendingPathComponent($0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }), let context = try? RenderContext() else { return nil }
        let volumes = try urls.map { url in
            LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(try ODIMReader.read(url: url), context: context),
                         timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil)
        }
        return Session(context: context, renderer: try Renderer(context: context, uiScale: 1), volumes: volumes)
    }

    /// A model with the session's volumes, its overlays and environment kept off the network.
    static func model(_ s: Session) -> (MCPToolbox, ViewerModel) {
        let model = ViewerModel(context: s.context, persists: false)
        model.setDrawable(size: SIMD2(1200, 900), scale: 1)
        model.lightning.source = LightningOverlayModelTests.FakeSource(strokes: [])
        model.stations.source = StationOverlayModelTests.FakeSource()
        model.environment.planner = { EnvironmentStoreTests.plan($0, cheap: false) }
        model.environment.fetcher = { _, _, _ in throw CancellationError() }
        for (n, v) in s.volumes.enumerated() { model.add(v, select: n == 0) }
        let output = OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("radarview-test-\(UUID().uuidString)"))
        return (MCPToolbox(host: SavedEventTests.Host(model: model, renderer: s.renderer), output: output), model)
    }

    /// `kinds` in a 2×2 layout.
    static func showing(_ kinds: [ViewportContentKind]) -> (ViewerModel) -> Void {
        { model in
            model.setLayout(.twoByTwo)
            for (i, kind) in kinds.enumerated() {
                if kind == .hail { model.showHailMap(.poh, viewport: i) } else { model.showContent(kind, viewport: i) }
            }
        }
    }

    // MARK: Setting everything

    static let t1400 = SavedEvent.parseTime("2021-06-22T14:00:00Z")!
    static let t1405 = SavedEvent.parseTime("2021-06-22T14:05:00Z")!

    /// Every window-level view setting, away from its default.
    static func setWindow(_ box: MCPToolbox, _ model: ViewerModel) throws {
        model.toggleDealiased()
        model.toggleLink(.time)
        model.toggleLink(.elevation)
        if !model.smoothing { model.toggleSmoothing() }
        if model.showRings { model.toggleRings() }
        if !model.showSpokes { model.toggleSpokes() }
        model.togglePalettes()
        model.toggleColourLock()
        model.placeLabels = .dense
        _ = try box.applyView([
            "colour_range": [["quantity": "DBZH", "min": -5, "max": 60], ["quantity": "ZDR", "min": -1, "max": 4]],
            "annotations": ["add": [["type": "point", "id": "report", "lat": 64.9, "lon": 26.3, "label": "Hail report"]]],
        ])
        model.setLightningWindow(3.5)
        model.toggleLightningAgeColours()
        model.toggleLightning()
        model.setStationTolerance(20)
        model.toggleStations()
        model.toggleSectionsFollowCursor()
        model.setCompositeMethod(.mean)
        model.compositeSettings.diagnostic = .difference(1, 0)
        model.compositeSettings.tolerance = 900
        model.compositeSettings.dualDoppler = true
        model.compositeSettings.weighting = CompositeWeighting(rangeScale: 80_000, heightScale: 1_500, undetectValue: -20)
        model.setRadarVisible("finur", false)
        model.setRadarWeight("fiuta", 2.5)
        model.loopRange.length = 2
        var a = model.analysis.settings
        a.motion = .fixed(u: 7.5, v: 12.25, label: "cell 12 motion")
        a.cellsShown = true
        a.cellThreshold = 40
        a.likeWithLike = false
        a.followCell = true
        a.selectedTrack = 3
        a.cellPanel = true
        a.vadPanel = true
        a.qvpPanel = true
        a.calipers = [CaliperRequest(volumeKey: model.volumes[0].key, sweepIndex: 1, from: LatLon(latitude: 64.8, longitude: 26.0),
                                     to: LatLon(latitude: 64.85, longitude: 26.1), quantity: Quantity("VRADH"))]
        a.chainVolumes = false
        a.dimLowConfidence = true
        a.dealiasPanel = true
        a.shearMask = ShearConfidenceMask.allCases.first { $0 != a.shearMask }!
        a.shearKernel = .fine
        a.adaptiveVelocityRange = false
        a.dealiasFirstGuess = .fallback
        model.analysis.settings = a
        model.analysis.userFreezingLevel = 2800
        model.environment.preferences.isotherms = true
        model.environment.preferences.panel = true
        model.pinned = (Cursor4D(point: GeoPoint(latitude: 64.9, longitude: 26.3), height: 2500, time: t1400), 1)
        model.focus(2)
        model.rebuildDerived()
    }

    /// Pass A: PPI, section, CAPPI and MAX with every parameter set.
    static func setPassA(_ box: MCPToolbox, _ model: ViewerModel) throws {
        let fiuta1405 = model.volumes[1].key
        model.setTime(fiuta1405, source: 0)
        model.setRadar("fiuta", composite: false, viewport: 0)
        model.selectQuantity([Quantity("VRADH"), .dbzh], viewport: 0)
        model.applySweep(2, viewport: 0)
        model.setCamera(Camera(centre: GeoPoint(latitude: 64.9, longitude: 26.2), metresPerPixel: 150), viewport: 0)
        model.viewports[1].sectionBearing = 65
        model.updateContent(.verticalSection(VerticalSectionParameters(
            start: GeoPoint(latitude: 64.7, longitude: 25.9), end: GeoPoint(latitude: 65.0, longitude: 26.6), bottom: 500, top: 9000,
            autoHeight: true, slabHalfWidth: 2000, slabOperator: .mean, mode: .nearest, beamCentreLines: false, selection: .fineGates)), viewport: 1)
        model.setRadar(nil, composite: true, viewport: 2)
        model.updateContent(.cappi(CAPPIParameters(height: 2500, pseudo: false, mode: .nearest, selection: .coarseGates)), viewport: 2)
        model.setRadar("finur", composite: false, viewport: 3)
        model.updateContent(.max(MAXParameters(bottom: 1000, top: 8000, operator: .min, sidePanels: false, panelMode: .nearest,
                                               selection: .sweeps([0, 1, 2]))), viewport: 3)
    }

    /// Pass B: echo top, VIL, 3D and a hail map with every parameter set.
    static func setPassB(_ box: MCPToolbox, _ model: ViewerModel) throws {
        model.updateContent(.echoTop(EchoTopParameters(threshold: 25, output: .uncertainty, selection: .fineGates)), viewport: 0)
        model.updateContent(.vil(VILParameters(cap: 60, selection: .coarseGates)), viewport: 1)
        model.selectQuantity([Quantity("ZDR"), .dbzh], viewport: 2)
        var p = Volume3DParameters(region: VolumeRegion(centre: SIMD2(12_000, -8_000), halfSize: 40_000, bottom: 500, top: 13_000),
                                   camera: OrbitCamera(target: SIMD3(12_000, -8_000, 4_000), azimuth: 210, elevation: 25, distance: 150_000),
                                   exaggeration: 3, mode: .isosurface, preset: "shell", quality: .high, sampling: .nearest,
                                   clipPlane: ClipPlane3D(point: SIMD3(12_000, -8_000, 0), normal: SIMD3(0.6, 0.8, 0)),
                                   clipEnabled: true, sectionClip: true, floor: 1500, ceiling: 11_000, fusion: .height,
                                   opacityShift: 4, opacityGain: 1.5, showsShadow: false, showsSweepCones: true)
        p.automatic = nil
        model.updateContent(.volume3D(p), viewport: 2)
        model.showHailMap(.mesh, viewport: 3)
        model.setCamera(Camera(centre: GeoPoint(latitude: 64.6, longitude: 26.8), metresPerPixel: 220), viewport: 3)
    }

    /// The paths of `leaves` whose value is not the reference's (or that the reference does not have).
    static func changed(_ leaves: [String: Leaf], from reference: [String: Leaf]) -> Set<String> {
        Set(leaves.compactMap { path, leaf in reference[path].map { leaf.matches($0) } == true ? nil : normalized(path) })
    }

    @Test func everyViewSettingRoundTrips() throws {
        guard let s = try Self.session() else { return }
        var present = Set<String>(), set = Set<String>()
        var values: [String: [Leaf]] = [:]
        var mismatches: [String] = []
        // Each pass: the layout and contents (also the reference: "not set"), then the settings.
        let passes: [(name: String, prepare: (ViewerModel) -> Void, configure: (MCPToolbox, ViewerModel) throws -> Void)] = [
            ("PPI, section, CAPPI, MAX", Self.showing([.ppi, .verticalSection, .cappi, .max]), Self.setPassA),
            ("echo top, VIL, 3D, hail", Self.showing([.echoTop, .vil, .volume3D, .hail]), Self.setPassB),
            ("interrogation protocol", { $0.applyProtocol(4) }, { _, _ in }),
            ("multi-radar protocol", { $0.applyProtocol(9) }, { _, _ in }),
        ]
        for pass in passes {
            let (box, model) = Self.model(s)
            pass.prepare(model)
            try pass.configure(box, model)
            try Self.setWindow(box, model)
            let original = Self.viewLeaves(model)
            present.formUnion(original.keys.map(Self.normalized))
            let (_, reference) = Self.model(s)
            pass.prepare(reference)
            set.formUnion(Self.changed(original, from: Self.viewLeaves(reference)))
            for (path, leaf) in original { values[Self.normalized(path), default: []].append(leaf) }

            // Through a saved-event file into a fresh model.
            let event = try #require(box.savedEvent(named: "Round trip"))
            let reread = try SavedEventStore.decode(SavedEventStore.encode(event))
            let (freshBox, fresh) = Self.model(s)
            let notes = freshBox.applySavedView(try #require(reread.view)).filter { !$0.contains("no environment is loaded") }
            #expect(notes.isEmpty, "\(pass.name): \(notes)")
            let restored = Self.viewLeaves(fresh)
            for path in Set(original.keys).union(restored.keys).sorted() {
                let a = original[path], b = restored[path]
                if let a, let b, a.matches(b) { continue }
                mismatches.append("\(pass.name): \(path): saved \(a.map { "\($0)" } ?? "—"), restored \(b.map { "\($0)" } ?? "—")")
            }
        }
        // Also exercised: what takes different values in different passes (the layout, what each viewport shows).
        for (path, leaves) in values where leaves.contains(where: { !$0.matches(leaves[0]) }) { set.insert(path) }
        // An optional left nil or an enum's other case counts as exercised when what it holds is.
        let notSet = present.subtracting(set).filter { p in !set.contains { $0.hasPrefix(p + ".") || $0.hasPrefix(p + "[") } }.sorted()
        #expect(notSet.isEmpty, "Set these to a non-default value in this test (and carry them in the view document), or name them in notView: \(notSet)")
        #expect(mismatches.isEmpty, "Not restored (\(mismatches.count)):\n\(mismatches.prefix(60).joined(separator: "\n"))")
    }

    /// volume3d.floor_dbz is the lowest value shown: it moves the opacity ramp, get_view_state reports the same value,
    /// and the 3D floor height (settings.volume3d.floor_m) is untouched.
    @Test func floorDBZIsTheLowestValueShown() throws {
        guard let s = try Self.session() else { return }
        let (box, model) = Self.model(s)
        model.showContent(.volume3D, viewport: 0)
        model.updateContent(.volume3D(Volume3DParameters(preset: "cores", floor: 2000)), viewport: 0)
        let before = try #require(box.viewState()["viewports"]?[0]?["volume3d"]?["floor_dbz"]?.doubleValue)
        _ = try box.applyView(["viewports": [["index": 0, "volume3d": ["floor_dbz": 40]]]])
        guard case .volume3D(let p) = model.viewports[0].content else { Issue.record("not 3D"); return }
        #expect(p.floor == 2000, "the floor height is not the value floor")
        #expect(abs(p.opacityShift - (40 - before)) < 1e-9)
        #expect(box.viewState()["viewports"]?[0]?["volume3d"]?["floor_dbz"]?.doubleValue == 40)
        #expect(box.viewState()["viewports"]?[0]?["settings"]?["volume3d"]?["floor_m"]?.doubleValue == 2000)
        // MIP has no opacity ramp: said, nothing changed.
        _ = try box.applyView(["viewports": [["index": 0, "volume3d": ["mode": "mip"]]]])
        let notes = try box.applyView(["viewports": [["index": 0, "volume3d": ["floor_dbz": 20]]]])
        #expect(notes.contains { $0.contains("MIP") })
    }

    /// Hostile or newer settings: a bad value is refused with its path and changes nothing; an unknown key is a note.
    @Test func settingsAreChecked() throws {
        guard let s = try Self.session() else { return }
        let (box, model) = Self.model(s)
        model.showContent(.verticalSection, viewport: 0)
        let before = model.viewports[0].content
        #expect(throws: ToolFailure.self) {
            try box.applyView(["viewports": [["index": 0, "settings": ["section": ["top_m": 9000, "bottom_m": 1e9]]]]])
        }
        #expect(throws: ToolFailure.self) {
            try box.applyView(["viewports": [["index": 0, "settings": ["section": ["sweeps": "every"]]]]])
        }
        #expect(model.viewports[0].content == before)
        #expect(throws: ToolFailure.self) { try box.applyView(["settings": ["storm_motion": ["u_ms": 1, "v_ms": 2, "label": "a\u{202E}b"]]]) }
        #expect(throws: ToolFailure.self) { try box.applyView(["settings": ["calipers": .array(Array(repeating: ["volume": "x"], count: 30))]]) }
        let notes = try box.applyView(["settings": ["colours_locked": true, "from_the_future": 1]])
        #expect(model.coloursLocked)
        #expect(notes.contains { $0.contains("from_the_future") })
        // A section's settings in a PPI viewport: a note, nothing else.
        let ppiNotes = try box.applyView(["viewports": [["index": 0, "content": "ppi", "settings": ["section": ["top_m": 5000]]]]])
        #expect(ppiNotes.contains { $0.contains("settings.section") })
    }
}
