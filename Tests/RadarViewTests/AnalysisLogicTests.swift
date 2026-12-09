import Foundation
import RadarCore
import Testing
@testable import RadarView

/// The analysis rules of the app: previous-volume chaining, the dealiasing grade, the LLSD confidence mask, the
/// settings file, the caliper's gate checks.
struct ChainPlannerTests {
    private static let t0 = Date(timeIntervalSince1970: 1_246_200_000)

    private static func node(_ key: String, minutes: Double, site: String = "fikuo", generation: Int,
                             chain: DealiasChainLink? = nil) -> DealiasChainPlanner.Node {
        .init(key: key, site: site, time: t0.addingTimeInterval(60 * minutes), generation: generation, chain: chain,
              productsCurrent: true)
    }

    private static func link(_ previous: String?, generation: Int = 0, provisional: Bool = false) -> DealiasChainLink {
        DealiasChainLink(previousKey: previous, previousTime: nil, previousGeneration: generation, provisional: provisional)
    }

    @Test func predecessorIsTheNewestEarlierVolumeOfTheRadarWithin15Minutes() {
        let nodes = [Self.node("a", minutes: 0, generation: 1), Self.node("b", minutes: 5, generation: 2),
                     Self.node("c", minutes: 10, generation: 3), Self.node("x", minutes: 8, site: "fiuta", generation: 4),
                     Self.node("late", minutes: 26, generation: 5)]
        var planner = DealiasChainPlanner(nodes: Dictionary(uniqueKeysWithValues: nodes.map { ($0.key, $0) }), chaining: true)
        #expect(planner.predecessor(of: "a") == nil)
        #expect(planner.predecessor(of: "b") == "a")
        #expect(planner.predecessor(of: "c") == "b")
        #expect(planner.predecessor(of: "x") == nil, "another radar's volume never")
        #expect(planner.predecessor(of: "late") == nil, "16 min after c: a new run")
        planner.chaining = false
        #expect(planner.predecessor(of: "c") == nil)
    }

    @Test func aChainIsFinalOnlyWhenEveryLinkIsCurrent() {
        // a first of its run; b chained from a's current generation; c provisional (b was not final then).
        var nodes = ["a": Self.node("a", minutes: 0, generation: 1, chain: Self.link(nil)),
                     "b": Self.node("b", minutes: 5, generation: 2, chain: Self.link("a", generation: 1)),
                     "c": Self.node("c", minutes: 10, generation: 3, chain: Self.link(nil, provisional: true)),
                     "d": Self.node("d", minutes: 15, generation: 4)]
        var planner = DealiasChainPlanner(nodes: nodes, chaining: true)
        var finals = planner.finality()
        #expect(finals["a"] == true && finals["b"] == true)
        #expect(finals["c"] == false)
        // c is redone chained from b; d (never analysed) is waiting on c: a provisional result first.
        #expect(planner.job(for: "c", finals: finals) == .full(previous: "b"))
        #expect(planner.job(for: "d", finals: finals) == .provisional)
        #expect(planner.job(for: "a", finals: finals) == nil)
        #expect(planner.job(for: "b", finals: finals) == nil)

        // a is recomputed (a replaced live volume): b is stale and redone from a; c then waits for b.
        nodes["a"]?.generation = 7
        nodes["c"]?.chain = Self.link("b", generation: 2)
        planner = DealiasChainPlanner(nodes: nodes, chaining: true)
        finals = planner.finality()
        #expect(finals["a"] == true && finals["b"] == false && finals["c"] == false)
        #expect(planner.job(for: "b", finals: finals) == .full(previous: "a"))
        #expect(planner.job(for: "c", finals: finals) == nil, "waits for b; it already has a result to show")

        // Chaining off: every chained result is redone without the previous volume.
        planner.chaining = false
        finals = planner.finality()
        #expect(finals["a"] == true && finals["b"] == false)
        #expect(planner.job(for: "b", finals: finals) == .full(previous: nil))
    }

    @Test func aResultChainedFromAVolumeNoLongerLoadedStaysFinal() {
        // Live mode drops the oldest volume: the new first of the run keeps its chained result.
        let nodes = ["b": Self.node("b", minutes: 5, generation: 2, chain: Self.link("a", generation: 1))]
        let planner = DealiasChainPlanner(nodes: nodes, chaining: true)
        #expect(planner.finality()["b"] == true)
        #expect(planner.job(for: "b", finals: planner.finality()) == nil)
    }

    @Test func newMotionOrMaskRedoesTheProductsOnly() {
        var a = Self.node("a", minutes: 0, generation: 1, chain: Self.link(nil))
        a.productsCurrent = false
        let planner = DealiasChainPlanner(nodes: ["a": a], chaining: true)
        #expect(planner.job(for: "a", finals: planner.finality()) == .products)
    }
}

struct DealiasGradeTests {
    private static func info(nyquist: Double = 7.6, confidence: Double = 0.95, unresolved: Int = 10, valid: Int = 1000,
                             refined: Bool = false, previous: Bool = false) -> SweepDealiasInfo {
        var i = SweepDealiasInfo(nyquist: nyquist, origin: .here)
        i.meanConfidence = confidence
        i.unresolvedGates = unresolved
        i.validGates = valid
        i.refinementStatus = refined ? .refined : .noCoincidentReference
        i.previousVolumeUsed = previous
        return i
    }

    @Test func gradeFollowsTheDealiasersEvidence() {
        #expect(Self.info(refined: true).grade == .good)
        #expect(Self.info(nyquist: 26.1).grade == .good, "high NI needs no reference")
        // Low NI checked against nothing: poor; against the previous volume only: fair.
        #expect(Self.info().grade == .poor)
        #expect(Self.info(previous: true).grade == .fair)
        #expect(Self.info(previous: true).gradeReasons == ["low NI, no coincident high-NI reference; previous volume used"])
        // Confidence and unresolved gates.
        #expect(Self.info(confidence: 0.70, refined: true).grade == .fair)
        #expect(Self.info(confidence: 0.45, refined: true).grade == .poor)
        #expect(Self.info(unresolved: 150, refined: true).grade == .fair)
        #expect(Self.info(unresolved: 300, refined: true).grade == .poor)
        // The worst finding decides, and every finding is listed (Kuopio 15:05 0.3° unchained).
        let kuopio = Self.info(confidence: 0.56, unresolved: 490, refined: true)
        #expect(kuopio.grade == .poor)
        #expect(kuopio.gradeReasons == ["49 % unresolved", "mean confidence 56 %"])
        // A provider's trusted VRADDH is shown as it is.
        var kept = Self.info()
        kept.origin = .providerKept
        #expect(kept.grade == .good)
    }
}

struct ShearMaskAndSettingsTests {
    @Test func maskIsOnBelowNyquist25() {
        #expect(ShearConfidenceMask.automatic.applies(nyquist: 7.6))     // FMI low-PRF
        #expect(!ShearConfidenceMask.automatic.applies(nyquist: 26.1))   // KTLX Doppler cuts
        #expect(!ShearConfidenceMask.automatic.applies(nyquist: 25))
        #expect(ShearConfidenceMask.on.applies(nyquist: 48))
        #expect(!ShearConfidenceMask.off.applies(nyquist: 7.6))
        #expect(ShearConfidenceMask.automatic.next == .on && ShearConfidenceMask.on.next == .off
                && ShearConfidenceMask.off.next == .automatic)
    }

    @Test func oldSettingsFilesDecodeWithTheNewDefaults() throws {
        let old = #"{"dealiased": false, "cellsShown": true, "cellThreshold": 40}"#
        let s = try JSONDecoder().decode(AnalysisSettings.self, from: Data(old.utf8))
        #expect(!s.dealiased && s.cellsShown && s.cellThreshold == 40)
        #expect(s.chainVolumes && !s.dimLowConfidence && !s.dealiasPanel && s.shearMask == .automatic && s.adaptiveVelocityRange)
        var changed = s
        changed.chainVolumes = false
        changed.shearMask = .off
        changed.adaptiveVelocityRange = false
        let back = try JSONDecoder().decode(AnalysisSettings.self, from: JSONEncoder().encode(changed))
        #expect(back == changed)
    }
}

struct CaliperCheckTests {
    /// 360 rays × 200 bins of 500 m: VRADDH, VCONF and VFOLD, zero except where `fill` says.
    private static func volume(_ fill: (Int, Int) -> (v: Double, conf: Double, fold: Double)?) -> RadarVolume {
        let rays = 360, bins = 200
        func plane(_ value: (Int, Int) -> UInt16) -> PlaneBuffer {
            PlaneBuffer(rays: rays, bins: bins) { b in
                for r in 0..<rays { for k in 0..<bins { b[r * bins + k] = value(r, k) } }
            }
        }
        func moment(_ q: Quantity, gain: Double, offset: Double, _ value: (Int, Int) -> UInt16) -> Moment {
            Moment(quantity: q, sourceName: q.name, encoding: MomentEncoding(gain: gain, offset: offset),
                   sourceEncoding: SourceEncoding(dataType: "derived", gain: gain, offset: offset, nodata: 65535, undetect: 0),
                   plane: plane(value))
        }
        let v = moment(.dealiasedVelocity, gain: 0.01, offset: -100) { r, k in UInt16(((fill(r, k)?.v ?? 0) + 100) / 0.01) }
        let c = moment(.dealiasingConfidence, gain: 0.5, offset: 0) { r, k in UInt16((fill(r, k)?.conf ?? 100) / 0.5) }
        let f = moment(.velocityFoldNumber, gain: 1, offset: -10) { r, k in UInt16((fill(r, k)?.fold ?? 0) + 10) }
        let start = (0..<rays).map { Float($0) }, stop = (0..<rays).map { Float(($0 + 1) % 360) }
        let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: 500,
                          azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true, nyquistVelocity: 7.6,
                          moments: [.dealiasedVelocity: v, .dealiasingConfidence: c, .velocityFoldNumber: f])
        let site = RadarSite(id: "test", name: "Test", latitude: 62.86, longitude: 27.38, height: 200)
        return RadarVolume(site: site, nominalTime: Date(timeIntervalSince1970: 1_246_200_000), sweeps: [sweep],
                           beamWidthH: 1, beamWidthV: 1)
    }

    private static func point(_ volume: RadarVolume, azimuth: Double, range: Double) -> LatLon {
        LatLon(volume.site).destination(azimuth: azimuth, distance: range)
    }

    @Test func rotationReportsEachExtremesFoldAndConfidence() throws {
        // Outbound at 89–90°, inbound at 91–92°, 50 km: an azimuthal couplet.
        let volume = Self.volume { r, k in
            guard (99...101).contains(k) else { return nil }
            if r == 89 { return (18, 95, 0) }
            if r == 91 { return (-22, 40, -1) }
            return nil
        }
        let request = CaliperRequest(volumeKey: "v", sweepIndex: 0, from: Self.point(volume, azimuth: 89.5, range: 50_250),
                                     to: Self.point(volume, azimuth: 91.5, range: 50_250))
        let r = AnalysisStore.measure(request, volume: volume)
        let m = try #require(r.measurement)
        #expect(m.deltaV > 39.9)
        #expect(r.isRotational)
        #expect(r.outbound.fold == 0 && r.outbound.confidence == 95)
        #expect(r.inbound.fold == -1 && r.inbound.confidence == 40)
        #expect(r.warnings.first?.hasPrefix("an extreme gate has low dealiasing confidence (40 %)") == true)
    }

    @Test func extremesAlongTheBeamAreNotRotation() {
        // Inbound nearer the radar, outbound beyond it on the same ray: divergent; reversed: convergent.
        for (near, far, sense) in [(-12.0, 13.0, CoupletCaliper.Sense.divergent), (14.0, -11.0, .convergent)] {
            let volume = Self.volume { r, k in
                guard r == 45 else { return nil }
                if k == 100 { return (near, 90, 0) }
                if k == 110 { return (far, 90, 0) }
                return nil
            }
            let request = CaliperRequest(volumeKey: "v", sweepIndex: 0, from: Self.point(volume, azimuth: 45.5, range: 50_250),
                                         to: Self.point(volume, azimuth: 45.5, range: 55_250))
            let r = AnalysisStore.measure(request, volume: volume)
            #expect(r.measurement?.sense == sense)
            #expect(!r.isRotational)
            #expect(r.warnings.first?.contains("not rotation, Vrot does not apply") == true, "\(r.warnings)")
        }
    }
}
