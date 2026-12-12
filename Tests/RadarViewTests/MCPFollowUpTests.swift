import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

// MARK: MCP (M7)

/// The MCP follow-ups: couplets grouped by time step, column edge sensitivity and the azimuth convention, one
/// velocity colour range per loop (MCP and the window), lightning in the view document and in captions.
@MainActor @Suite(.timeLimit(.minutes(10)))
struct MCPFollowUpTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: find_couplets

    /// The trombi case (docs/test-cases.md): the 6–7.6 m/s cyclonic couplets at 13:25–13:35 rank below the 14:xx ones
    /// over the window, but grouped by time every time step keeps its best and its strongest rotation.
    @Test func coupletsGroupedByTimeHideNoTimeStep() {
        let t0 = Date(timeIntervalSince1970: 1_786_886_700)
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        let keys = [
            CoupletRankKey(time: at(0), reliability: 1, halfDeltaV: 6.0, rotational: true),
            CoupletRankKey(time: at(5), reliability: 1, halfDeltaV: 6.3, rotational: true),
            CoupletRankKey(time: at(10), reliability: 1, halfDeltaV: 7.6, rotational: true),
            CoupletRankKey(time: at(55), reliability: 1, halfDeltaV: 11.3, rotational: false),
            CoupletRankKey(time: at(55), reliability: 1, halfDeltaV: 10.2, rotational: true),
            CoupletRankKey(time: at(55), reliability: 1, halfDeltaV: 9.6, rotational: true),
            CoupletRankKey(time: at(60), reliability: 1, halfDeltaV: 9.1, rotational: false),
            CoupletRankKey(time: at(60), reliability: 0, halfDeltaV: 12.0, rotational: true),
            CoupletRankKey(time: at(65), reliability: 1, halfDeltaV: 9.4, rotational: false),
        ]
        let byReliability = MCPToolbox.rankCouplets(keys, by: "reliability")
        // Over the window the 14:xx couplets come first: a top 3 would hide 13:25–13:35.
        #expect(Array(byReliability.prefix(3)) == [3, 4, 5])
        #expect(byReliability.last == 7, "low reliability last")
        let picks = MCPToolbox.pickPerTime(keys, ranking: byReliability, perTime: 1)
        #expect(picks.map(\.index) == [0, 1, 2, 3, 4, 6, 7, 8])
        // 14:20: the convergent pair is the best, its cyclonic one is added; 14:25: the low-reliability rotation too.
        #expect(picks.first { $0.index == 4 }?.reason == "strongest rotation at this time")
        #expect(picks.first { $0.index == 7 }?.reason == "strongest rotation at this time")
        #expect(picks.first { $0.index == 0 }?.reason == "best at this time")
        #expect(MCPToolbox.pickPerTime(keys, ranking: byReliability, perTime: 2).map(\.index) == [0, 1, 2, 3, 4, 6, 7, 8])
        #expect(MCPToolbox.pickPerTime(keys, ranking: byReliability, perTime: 3).map(\.index) == [0, 1, 2, 3, 4, 5, 6, 7, 8])

        #expect(MCPToolbox.rankCouplets(keys, by: "vrot") == [7, 3, 4, 5, 8, 6, 2, 1, 0])
        #expect(MCPToolbox.rankCouplets(keys, by: "time") == [0, 1, 2, 3, 4, 5, 6, 7, 8])
        // Equal reliability and strength: rotation before radial shear.
        let tie = [CoupletRankKey(time: t0, reliability: 1, halfDeltaV: 8, rotational: false),
                   CoupletRankKey(time: t0, reliability: 1, halfDeltaV: 8, rotational: true)]
        #expect(MCPToolbox.rankCouplets(tie, by: "reliability") == [1, 0])
    }

    @Test(.requiresMetal)
    func coupletArgumentsAreInTheSchema() throws {
        let (box, _) = try #require(try Self.makeBox())
        let tool = try #require(box.tools().first { $0.name == "find_couplets" }?.inputSchema)
        let good = try json(#"{"lat": 61.38, "lon": 23.45, "group_by": "time", "per_time": 2, "rank_by": "vrot", "sense": "rotation"}"#)
        #expect(SchemaValidator.validate(good, against: tool, path: "arguments").isEmpty)
        for bad in [#"{"rank_by": "size"}"#, #"{"sense": "clockwise"}"#, #"{"group_by": "radar"}"#, #"{"per_time": 0}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: tool, path: "arguments").isEmpty, "\(bad)")
        }
    }

    // MARK: column_history

    /// 360 rays × 200 bins of 500 m at 0.5°: undetect, except a 50 dBZ gate and an optional 20 dBZ one.
    private static func reflectivityVolume(strong: (ray: Int, bin: Int), weak: (ray: Int, bin: Int)?,
                                           azimuthOffset: Float = 0) -> RadarVolume {
        let rays = 360, bins = 200
        let values = (0..<rays * bins).map { i -> Float in
            let ray = i / bins, bin = i % bins
            if ray == strong.ray, bin == strong.bin { return 50 }
            if let weak, ray == weak.ray, bin == weak.bin { return 20 }
            return MomentEncoder.undetect
        }
        let dbzh = MomentEncoder.encode(values, rays: rays, bins: bins, quantity: .dbzh, encoding: MomentEncoding(gain: 0.5, offset: -32))
        func wrap(_ a: Float) -> Float { (a + 360).truncatingRemainder(dividingBy: 360) }
        let start = (0..<rays).map { wrap(Float($0) + azimuthOffset) }, stop = (0..<rays).map { wrap(Float($0 + 1) + azimuthOffset) }
        let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: 500,
                          azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true, moments: [.dbzh: dbzh])
        return RadarVolume(site: RadarSite(id: "test", name: "Test", latitude: 61.77, longitude: 23.08, height: 150),
                           nominalTime: Date(timeIntervalSince1970: 1_786_886_400), sweeps: [sweep], beamWidthH: 1, beamWidthV: 1)
    }

    /// A value whose gate lies within half a beam width of the circle's edge is flagged, with the value of the circle
    /// shrunk by that half width; a value near the centre is not.
    @Test func columnValuesAtTheCircleEdgeAreFlagged() {
        let radius = 3000.0
        func run(_ volume: RadarVolume) -> (edge: [ColumnEdgeKey: (margin: Double, inner: Double?)], value: Double?) {
            let site = LatLon(volume.site)
            // 60 km out along ray 90's centre (90.5°): half a beam width there is 0.52 km.
            let centre = site.destination(azimuth: 90.5, distance: 60_000)
            let halfBeam = 60_000 * tan(0.5 * .pi / 180)
            let column = ColumnHistory.Column(time: volume.nominalTime, sweeps: ColumnHistory.sample(volume: volume, centre: centre, radius: radius))
            let inner = [ColumnHistory.sample(volume: volume, centre: centre, radius: radius - halfBeam)]
            return (MCPToolbox.edgeSensitive([column], inner: inner, site: site, centre: centre, radius: radius, halfBeam: halfBeam),
                    column.sweeps.first?.value)
        }
        // 50 dBZ 2.75 km from the centre (0.25 km inside the edge), 20 dBZ near the centre.
        let atEdge = run(Self.reflectivityVolume(strong: (90, 125), weak: (90, 119)))
        #expect(atEdge.value == 50)
        let flagged = atEdge.edge[ColumnEdgeKey(column: 0, sweep: 0)]
        #expect(flagged.map { $0.margin > 0 && $0.margin < 520 } == true, "\(String(describing: flagged))")
        #expect(flagged?.inner == 20)
        // The same 50 dBZ 0.25 km from the centre: not edge-sensitive.
        let inside = run(Self.reflectivityVolume(strong: (90, 120), weak: nil))
        #expect(inside.value == 50 && inside.edge.isEmpty)
    }

    @Test func azimuthOffsetOfTheMeasuredRays() throws {
        #expect(abs(try #require(MCPToolbox.azimuthOffset(Self.reflectivityVolume(strong: (0, 0), weak: nil).sweeps[0]))) < 0.01)
        let shifted = try #require(MCPToolbox.azimuthOffset(Self.reflectivityVolume(strong: (0, 0), weak: nil, azimuthOffset: -0.44).sweeps[0]))
        #expect(abs(shifted + 0.44) < 0.01, "\(shifted)")
    }

    // MARK: One velocity colour range per loop

    @Test func loopLimitIsARobustMaximum() {
        #expect(VelocityRange.loopLimit([]) == nil)
        #expect(VelocityRange.loopLimit([20]) == 20)
        #expect(VelocityRange.loopLimit([8, 16, 32]) == 32, "up to 9 frames: the largest")
        // 12 frames, one stretched by unresolved gates: it does not set the loop's range.
        #expect(VelocityRange.loopLimit([12, 12, 16, 12, 16, 12, 16, 12, 12, 16, 12, 56]) == 16)
    }

    /// Three frames whose own adaptive ranges are ±8, ±16 and ±32 m/s (|V| 6, 14 and 30 over echo).
    private static func velocityModel() throws -> ViewerModel? {
        guard let context = try? RenderContext() else { return nil }
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(800, 600), scale: 1)
        let rays = 90, bins = 50
        for (k, speed) in [Float(6), 14, 30].enumerated() {
            let v = (0..<rays * bins).map { $0 % 2 == 0 ? speed : -speed }
            let vraddh = MomentEncoder.encode(v, rays: rays, bins: bins, quantity: .dealiasedVelocity, encoding: DerivedEncoding.velocity)
            let dbzh = MomentEncoder.encode([Float](repeating: 30, count: rays * bins), rays: rays, bins: bins, quantity: .dbzh,
                                            encoding: MomentEncoding(gain: 0.5, offset: -32))
            let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: 500,
                              azimuthStart: (0..<rays).map { Float($0 * 4) }, azimuthStop: (0..<rays).map { Float(($0 + 1) * 4 % 360) },
                              hasMeasuredAzimuths: true, nyquistVelocity: 7.6, moments: [.dbzh: dbzh, .dealiasedVelocity: vraddh])
            let volume = RadarVolume(site: RadarSite(id: "test", name: "Test", latitude: 61.77, longitude: 23.08, height: 150),
                                     nominalTime: Date(timeIntervalSince1970: 1_786_886_400 + Double(k) * 300), sweeps: [sweep],
                                     beamWidthH: 1, beamWidthV: 1)
            let url = URL(fileURLWithPath: "/tmp/loop-colours-\(k).h5")
            model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(volume, context: context),
                                   timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        }
        model.selectQuantity([.dealiasedVelocity], viewport: 0)
        return model
    }

    /// While a loop plays, every frame keeps the loop's range (the largest of ±8, ±16, ±32); stopped, each frame has
    /// its own again. A loop being rendered (renderLoopKeys) does the same.
    @Test(.requiresMetal)
    func playingLoopKeepsOneVelocityRange() throws {
        let model = try #require(try Self.velocityModel())
        func limit() -> Double? { model.derived[0].scale?.range.upperBound }
        model.showVolume(at: 0)
        #expect(limit() == 8)
        model.showVolume(at: 2)
        #expect(limit() == 32)
        model.togglePlay()
        defer { model.stopPlaying() }
        #expect(model.isPlaying)
        for k in 0..<3 {
            model.showVolume(at: k)
            #expect(limit() == 32, "frame \(k)")
            #expect(model.derived[0].colourNote?.contains("whole loop") == true, "\(model.derived[0].colourNote ?? "")")
        }
        model.stopPlaying()
        model.showVolume(at: 0)
        #expect(limit() == 8)
        #expect(model.derived[0].colourNote?.contains("whole loop") == false)

        model.renderLoopKeys = model.timeline.map(\.key)
        model.rebuildDerived()
        #expect(limit() == 32)
        // A range the user set wins over the loop's.
        model.rangeOverrides[ScaleGroup(.dealiasedVelocity)] = -10...10
        model.rebuildDerived()
        #expect(limit() == 10)
        #expect(model.adaptiveVelocityLimits(0, over: model.timeline.map(\.key)).isEmpty)
        model.rangeOverrides[ScaleGroup(.dealiasedVelocity)] = nil
        model.renderLoopKeys = nil
        model.rebuildDerived()
        #expect(limit() == 8)
    }

    // MARK: Lightning in the view document and the caption

    final class TestHost: MCPViewerHost {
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

    /// A toolbox over an empty model (nil without Metal).
    static func makeBox() throws -> (MCPToolbox, ViewerModel)? {
        guard let context = try? RenderContext() else { return nil }
        let renderer = try Renderer(context: context, uiScale: 1)
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(800, 600), scale: 1)
        let output = OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("radarview-test-\(UUID().uuidString)"))
        return (MCPToolbox(host: TestHost(model: model, renderer: renderer), output: output), model)
    }

    @Test func viewSchemaTakesLightning() throws {
        let good = try json(#"{"overlays": {"lightning": {"on": true, "window_minutes": 2.5, "age_colours": true}}}"#)
        #expect(SchemaValidator.validate(good, against: MCPToolbox.viewSchema, path: "view").isEmpty)
        for bad in [#"{"overlays": {"lightning": {"window_minutes": 90}}}"#, #"{"overlays": {"lightning": {"on": "yes"}}}"#,
                    #"{"overlays": {"lightning": {"colour": "red"}}}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(bad)")
        }
    }

    /// overlays.lightning turns the overlay on with its window and age colours; once the fetch has settled the view
    /// document reports it and the caption credits the provider beside the data credit, also in a rendered image.
    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func lightningInTheViewAndTheCaption() async throws {
        let fixture = LightningOverlayModelTests.fixture
        let (box, model) = try #require(try Self.makeBox())
        let volume = try ODIMReader.read(url: fixture)
        model.add(LoadedVolume(key: fixture.path, reference: .local(fixture), gpu: try GPUVolume.upload(volume, context: model.context),
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        let site = volume.site
        let strokes = [-1.0, 0, 1].map { m in
            LightningStroke(time: volume.nominalTime.addingTimeInterval(m * 60), latitude: site.latitude + 0.1, longitude: site.longitude,
                            peakCurrent: nil, isCloudToGround: m == 0)
        }
        model.lightning.source = LightningOverlayModelTests.FakeSource(strokes: strokes)
        let notes = try box.applyView(json(#"{"overlays": {"lightning": {"on": true, "window_minutes": 2.5, "age_colours": true}}}"#))
        #expect(notes.isEmpty)
        #expect(await box.settleLightning(nil).isEmpty)
        let state = box.lightningState()
        #expect(state["on"]?.boolValue == true && state["age_colours"]?.boolValue == true)
        #expect(state["window_minutes"]?.doubleValue == 2.5 && state["status"]?.stringValue == "ready")
        #expect(box.viewState()["overlays"]?["lightning"]?["on"]?.boolValue == true)
        #expect(box.creditLine().contains("Lightning: fake (test)"))
        #expect(box.creditLine().hasPrefix("Data: ") || box.creditLine().hasPrefix("Lightning: "))
        #expect(box.captionLines(width: 1600).contains { $0.text.contains("Lightning: fake (test)") })
        // A narrow image breaks the credits between their parts rather than cutting them off.
        let narrow = box.captionLines(width: 400)
        #expect(narrow.contains { $0.text.contains("Lightning: fake (test)") } && narrow.count > box.captionLines(width: 1600).count)
        let image = try await box.renderCaptioned(width: 800, height: 600)
        #expect(image.width == 800 && image.height == 600)
        // Off again: no credit.
        _ = try box.applyView(json(#"{"overlays": {"lightning": {"on": false}}}"#))
        #expect(!box.creditLine().contains("Lightning"))
    }

    @Test func captionWrapKeepsEveryPart() {
        let line = "Data: Finnish Meteorological Institute (CC BY 4.0) · Lightning: FMI open data (CC BY 4.0) · Map: Natural Earth, OpenStreetMap"
        let wrapped = MCPImaging.wrap([(line, false)], width: 420, scale: 1)
        #expect(wrapped.count >= 2)
        #expect(wrapped.map(\.text).joined(separator: " · ") == line)
        #expect(MCPImaging.wrap([(line, false)], width: 3000, scale: 1).count == 1)
    }
}
