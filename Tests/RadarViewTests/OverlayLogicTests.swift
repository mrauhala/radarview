import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The velocity colour range of weak flow: the 99th percentile of |V| in tidy steps.
struct VelocityRangeTests {
    @Test func tidyStepsRoundUpWithinFloorAndCap() {
        #expect(VelocityRange.tidy(0.3) == 8, "floor ±8")
        #expect(VelocityRange.tidy(8) == 8)
        #expect(VelocityRange.tidy(8.1) == 10)
        #expect(VelocityRange.tidy(13) == 16)
        #expect(VelocityRange.tidy(33) == 40)
        #expect(VelocityRange.tidy(250) == 100, "cap ±100")
    }

    @Test func quantileOfAHistogram() {
        // 100 values in bins 0…99 of width 0.1: the 99th percentile lies in bin 98 (upper edge 9.9).
        let histogram = [Int](repeating: 1, count: 100)
        let q = VelocityRange.quantile(histogram, binWidth: 0.1, q: 0.99)
        #expect(q != nil)
        #expect(abs((q ?? 0) - 9.9) < 0.11)
        #expect(VelocityRange.quantile([Int](repeating: 0, count: 10), binWidth: 0.1, q: 0.99) == nil, "empty")
    }

    @Test func oneOutlierDoesNotStretchTheRange() {
        // Weak flow: 2000 gates within ±6 m/s and a single 60 m/s outlier (a folded or clutter gate).
        var values = (0..<2000).map { Double($0 % 120) / 10 - 6 }
        values.append(60)
        #expect(VelocityRange.limit(of: values) == 8)
        // A strong storm: |V| spread to 35 m/s gets ±40.
        let strong = (0..<2000).map { Double($0 % 700) / 10 - 35 }
        #expect(VelocityRange.limit(of: strong) == 40)
    }

    @Test func tooFewGatesGiveNoRange() {
        #expect(VelocityRange.limit(of: [1, 2, 3]) == nil)
    }
}

/// Section auto-placement: the strongest echo of the lowest sweep in ~3° blocks.
struct SectionPlacementTests {
    /// Uniform 30 dBZ, 55 dBZ on the last ray at 50–52 km (1 km gates); `n` rays with measured azimuths.
    private static func volume(rays n: Int) -> RadarVolume {
        let bins = 60
        let plane = PlaneBuffer(rays: n, bins: bins) { b in
            for r in 0..<n { for k in 0..<bins { b[r * bins + k] = UInt16(((r == n - 1 && (50...51).contains(k) ? 55 : 30) + 32) / 0.5) } }
        }
        let z = Moment(quantity: .dbzh, sourceName: "DBZH", encoding: MomentEncoding(gain: 0.5, offset: -32),
                       sourceEncoding: SourceEncoding(dataType: "uint8", gain: 0.5, offset: -32, nodata: 255, undetect: 0),
                       plane: plane)
        let width = 360 / Float(n)
        let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: n, binCount: bins, rangeStart: 0, rangeStep: 1000,
                          azimuthStart: (0..<n).map { Float($0) * width }, azimuthStop: (0..<n).map { Float($0 + 1) * width },
                          hasMeasuredAzimuths: true, moments: [.dbzh: z])
        let site = RadarSite(id: "test", name: "Test", latitude: 62.86, longitude: 27.38, height: 200)
        return RadarVolume(site: site, nominalTime: Date(timeIntervalSince1970: 1_246_200_000), sweeps: [sweep],
                           beamWidthH: 1, beamWidthV: 1)
    }

    /// Regression: the last block of a ray count not divisible by the block size (241 rays in blocks of 2, the
    /// 1999 KTLX legacy sweeps) read the azimuth of a ray past the end and trapped.
    @Test func everyRayCountFrom241To723() throws {
        for n in 241...723 {
            let volume = Self.volume(rays: n)
            let hit = try #require(ViewerModel.strongestEcho(volume, near: nil, radius: 0), "\(n) rays")
            // The maximum is in the last (possibly short) block: its azimuth lies within that block.
            let block = max(1, n / 120), r0 = (n - 1) / block * block
            let lo = Double(volume.sweeps[0].azimuthStart[r0])
            #expect(hit.azimuth >= lo - 1e-6 && hit.azimuth < 360, "\(n) rays: \(hit.azimuth) outside [\(lo), 360)")
            #expect(abs(hit.range - 51_000) < 1500, "\(n) rays: range \(hit.range)")
        }
    }
}

/// The observer form and the geometry of rays and rings on the sphere.
struct AnnotationGeometryTests {
    static let tahmela = GeoPoint(latitude: 61.497, longitude: 23.725)

    @Test func rayEndsAtItsLengthAlongItsBearing() {
        for bearing in [215.0, 229, 248, 0, 90] {
            let points = AnnotationDrawing.rayPoints(from: Self.tahmela, bearing: bearing, length: 50_000)
            #expect(points.count == 51, "one vertex per km")
            let end = Sphere.distanceAndBearing(from: Self.tahmela, to: points.last!)
            #expect(abs(end.distance - 50_000) < 1)
            let db = abs(((end.bearing - bearing).truncatingRemainder(dividingBy: 360) + 540).truncatingRemainder(dividingBy: 360) - 180)
            #expect(db < 0.01)
            // Every vertex lies on the great circle: its distance grows by 1 km a step.
            let mid = Sphere.distanceAndBearing(from: Self.tahmela, to: points[25])
            #expect(abs(mid.distance - 25_000) < 1)
        }
    }

    @Test func ringIsItsRadiusFromTheCentreAllRound() {
        for radius in [10_000.0, 20_000, 30_000] {
            let ring = AnnotationDrawing.ringPoints(around: Self.tahmela, radius: radius)
            #expect(ring.count == 180)
            for p in ring { #expect(abs(Sphere.distanceAndBearing(from: Self.tahmela, to: p).distance - radius) < 1) }
        }
    }

    @Test func observerAnnotationsAreRaysAndRings() {
        let spec = ObserverSpec(label: "Tahmela", bearings: [215, 229, 248], length: 50_000, radii: [10_000, 20_000, 30_000])
        let annotations = spec.annotations(at: Self.tahmela)
        #expect(annotations.map(\.id) == ["observer", "observer-rings"])
        let lines = annotations.flatMap(AnnotationDrawing.mapAnnotations)
        // Marker + (line + label) per ray; (ring + label) per ring.
        #expect(lines.count == 1 + 2 * 3 + 2 * 3)
        let rays = lines.filter { !$0.closed && $0.points.count > 2 }
        #expect(rays.count == 3)
        let rings = lines.filter(\.closed)
        #expect(rings.count == 3)
        #expect(lines.contains { $0.label == ["229°"] && !$0.labelCandidates.isEmpty })
        #expect(lines.contains { $0.label == ["10 km"] })
    }

    @Test func formFieldsParse() throws {
        let spec = try ObserverSpec.parse(label: " Tahmela ", bearings: "215, 229 248°", length: "50", rings: "10 20 30").get()
        #expect(spec.label == "Tahmela")
        #expect(spec.bearings == [215, 229, 248])
        #expect(spec.length == 50_000)
        #expect(spec.radii == [10_000, 20_000, 30_000])
        let empty = try ObserverSpec.parse(label: "", bearings: "", length: "", rings: "").get()
        #expect(empty.label == "Observer" && empty.bearings.isEmpty && empty.radii.isEmpty)
        #expect((try? ObserverSpec.parse(label: "", bearings: "215 x", length: "", rings: "").get()) == nil)
        #expect((try? ObserverSpec.parse(label: "", bearings: "400", length: "", rings: "").get()) == nil)
        #expect((try? ObserverSpec.parse(label: "", bearings: "", length: "-3", rings: "").get()) == nil)
    }
}

/// The lightning overlay's window, request and cache rules.
struct LightningPlannerTests {
    static let t0 = Date(timeIntervalSince1970: 1_786_887_000)   // 2026-08-16 13:30Z

    static func stroke(_ minutes: Double, ground: Bool = false, lat: Double = 61.4, lon: Double = 23.5) -> LightningStroke {
        LightningStroke(time: t0.addingTimeInterval(minutes * 60), latitude: lat, longitude: lon, peakCurrent: nil,
                        isCloudToGround: ground)
    }

    @Test func windowIsHalfTheCadenceUnlessSet() {
        let five = (0..<12).map { Self.t0.addingTimeInterval(Double($0) * 300) }
        #expect(LightningPlanner.windowMinutes(user: nil, times: five) == 2.5)
        let ten = (0..<6).map { Self.t0.addingTimeInterval(Double($0) * 600) }
        #expect(LightningPlanner.windowMinutes(user: nil, times: ten) == 5)
        #expect(LightningPlanner.windowMinutes(user: nil, times: [Self.t0]) == 2.5, "one volume")
        #expect(LightningPlanner.windowMinutes(user: 7, times: five) == 7)
        let minute = (0..<6).map { Self.t0.addingTimeInterval(Double($0) * 60) }
        #expect(LightningPlanner.windowMinutes(user: nil, times: minute) == 1, "at least 1 min")
        // A gap in the series does not change the typical interval.
        #expect(LightningPlanner.windowMinutes(user: nil, times: five + [Self.t0.addingTimeInterval(7200)]) == 2.5)
    }

    @Test func strokesWithinTheHalfOpenWindow() {
        let strokes = [-3.0, -2.5, -1, 0, 2.49, 2.5, 4].map { Self.stroke($0) }
        let box = LatLonBox(south: 60, west: 20, north: 63, east: 27)
        let data = LightningData(sourceID: "test", attribution: "test", box: box,
                                 interval: DateInterval(start: Self.t0.addingTimeInterval(-600), end: Self.t0.addingTimeInterval(600)),
                                 coverage: .covered, strokes: strokes)
        let shown = LightningPlanner.strokes(data, around: Self.t0, minutes: 2.5)
        #expect(shown.map { $0.time.timeIntervalSince(Self.t0).rounded() } == [-150, -60, 0, 149], "seconds")
        #expect(LightningPlanner.age(of: shown[0], around: Self.t0, minutes: 2.5) == 0)
        #expect(LightningPlanner.age(of: shown[2], around: Self.t0, minutes: 2.5) == 0.5)
    }

    @Test func requestCoversTheRadarsAndTheLoadedSpan() throws {
        let sites = [(centre: LatLon(latitude: 61.81, longitude: 22.50), radiusKm: 250.0)]
        let times = [Self.t0, Self.t0.addingTimeInterval(3600)]
        let request = try #require(LightningPlanner.request(sites: sites, times: times, minutes: 2.5))
        #expect(request.box.contains(LatLon(latitude: 61.497, longitude: 23.725)))
        #expect(request.box.south < 59.7 && request.box.north > 64)
        #expect(request.interval.start == Self.t0.addingTimeInterval(-12.5 * 60))
        #expect(request.interval.end == Self.t0.addingTimeInterval(3600 + 12.5 * 60))
        #expect(LightningPlanner.request(sites: sites, times: [], minutes: 2.5) == nil)
    }

    @Test func fetchedDataCoversSmallerRequestsAndFreshLiveOnes() throws {
        let sites = [(centre: LatLon(latitude: 61.81, longitude: 22.50), radiusKm: 250.0)]
        let all = try #require(LightningPlanner.request(sites: sites, times: [Self.t0, Self.t0.addingTimeInterval(3600)], minutes: 2.5))
        let part = try #require(LightningPlanner.request(sites: sites, times: [Self.t0.addingTimeInterval(600)], minutes: 2.5))
        let later = try #require(LightningPlanner.request(sites: sites, times: [Self.t0.addingTimeInterval(7200)], minutes: 2.5))
        let archive = Self.t0.addingTimeInterval(86400 * 30)
        #expect(LightningPlanner.covers(all, fetchedAt: archive, part, now: archive))
        #expect(!LightningPlanner.covers(all, fetchedAt: archive, later, now: archive), "a span beyond the fetch")
        // Live: fetched at the last volume's time, the window's end is still to come. Fresh: covered; a minute on: asked again.
        let live = Self.t0.addingTimeInterval(3600)
        #expect(LightningPlanner.covers(all, fetchedAt: live, all, now: live.addingTimeInterval(30)))
        #expect(!LightningPlanner.covers(all, fetchedAt: live, all, now: live.addingTimeInterval(300)))
        // The same case grows; another case (a month later, or another continent) replaces it.
        #expect(LightningPlanner.joinable(all, later))
        let month = try #require(LightningPlanner.request(sites: sites, times: [Self.t0.addingTimeInterval(86400 * 30)], minutes: 2.5))
        #expect(!LightningPlanner.joinable(all, month))
        let oklahoma = try #require(LightningPlanner.request(sites: [(LatLon(latitude: 35.33, longitude: -97.28), 230)],
                                                             times: [Self.t0], minutes: 2.5))
        #expect(!LightningPlanner.joinable(all, oklahoma))
        let union = LightningPlanner.union(all, later)
        #expect(LightningPlanner.covers(union, fetchedAt: archive, later, now: archive))
        #expect(LightningPlanner.covers(union, fetchedAt: archive, all, now: archive))
    }

    @Test func legendText() {
        #expect(LightningPlanner.legend(minutes: 2.5, ground: 11, cloud: 84, partial: false)
                == "Lightning ±2.5 min: 11 × ground, 84 + cloud")
        #expect(LightningPlanner.window(5) == "±5 min")
    }
}

/// The overlay in the model: one fetch per loaded span (not per frame), off the main thread, the window of each
/// viewport's time, and "no lightning coverage" outside the provider's area.
@MainActor struct LightningOverlayModelTests {
    final class FakeSource: LightningSource, @unchecked Sendable {
        let id = "fake", name = "Fake", attribution = "Lightning: fake (test)"
        let servedRegion = LatLonBox(south: 50, west: 5, north: 72, east: 42)
        let coreRegion = LatLonBox(south: 55, west: 15, north: 71, east: 33)
        var retention: SourceRetention { FMILightningSource.shared.retention }
        let lock = NSLock()
        var calls: [DateInterval] = []
        var onMain: [Bool] = []
        let strokes: [LightningStroke]
        let covered: Bool
        init(strokes: [LightningStroke], covered: Bool = true) { self.strokes = strokes; self.covered = covered }
        func coverage(of box: LatLonBox) -> ObservationCoverage { covered ? .covered : .none("Fake has no data there") }
        func strokes(in box: LatLonBox, during interval: DateInterval) async throws -> LightningData {
            lock.withLock { calls.append(interval); onMain.append(Thread.isMainThread) }
            return LightningData(sourceID: id, attribution: attribution, box: box, interval: interval,
                                 coverage: coverage(of: box), strokes: strokes)
        }
    }

    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5")

    func model() throws -> ViewerModel? {
        guard let context = try? RenderContext(), FileManager.default.fileExists(atPath: Self.fixture.path) else { return nil }
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1200, 900), scale: 1)
        let volume = try ODIMReader.read(url: Self.fixture)
        let gpu = try GPUVolume.upload(volume, context: context)
        model.add(LoadedVolume(key: Self.fixture.path, reference: .local(Self.fixture), gpu: gpu,
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        return model
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func fetchesOncePerLoadedSpanAndDrawsTheWindow() async throws {
        let model = try #require(try self.model())
        let time = try #require(model.current?.time)
        let site = model.current!.volume.site
        let strokes = [-4.0, -2, 0, 1, 2, 3].enumerated().map { k, m in
            LightningStroke(time: time.addingTimeInterval(m * 60), latitude: site.latitude + 0.1, longitude: site.longitude,
                            peakCurrent: nil, isCloudToGround: k % 2 == 0)
        }
        let source = FakeSource(strokes: strokes)
        model.lightning.source = source
        model.lightning.windowMinutes = 2.5
        model.toggleLightning()
        await model.lightningSettled()
        #expect(model.lightning.status == .ready)
        #expect(source.calls.count == 1)
        #expect(source.onMain == [false], "the request runs off the main thread")
        // Frames, pointer moves and list changes within the span: no new request.
        for _ in 0..<5 { model.refreshLightning(); _ = model.lightningLayer(0) }
        model.notify(.list)
        await model.lightningSettled()
        #expect(source.calls.count == 1)
        let layer = try #require(model.lightningLayer(0))
        // −2, 0, 1 and 2 min are inside ±2.5 min; −4 and 3 are not.
        #expect(layer.marks.count == 4)
        #expect(layer.groundCount == 2 && layer.cloudCount == 2)
        #expect(layer.legend.hasPrefix("Lightning ±2.5 min: 2 × ground, 2 + cloud"))
        #expect(model.overlayCredits == ["Lightning: fake (test)"])
        model.toggleLightning()
        #expect(model.lightningLayer(0) == nil)
        #expect(model.overlayCredits.isEmpty)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func outsideCoverageSaysSo() async throws {
        let model = try #require(try self.model())
        let source = FakeSource(strokes: [], covered: false)
        model.lightning.source = source
        model.toggleLightning()
        await model.lightningSettled()
        #expect(source.calls.isEmpty, "no request where the provider has no data")
        #expect(model.lightningLayer(0)?.legend == "No lightning coverage")
        #expect(model.lightningStatusText == "No lightning coverage here")
        #expect(model.overlayCredits.isEmpty)
    }
}
