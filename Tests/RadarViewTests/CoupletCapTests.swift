import Foundation
@testable import RadarCore
import Testing
@testable import RadarView

/// find_couplets' reliability caps: one jet read as rotation both ways, a pair at the echo edge, and a high-Nyquist
/// reference that is an outlier on its own sweep; the waterspout preset.
@Suite struct CoupletCapTests {
    static let site = LatLon(latitude: 59.783, longitude: 21.373)

    /// A couplet on a 500 m sweep with its extremes at (ray, bin).
    static func couplet(_ sense: CoupletCaliper.Sense, vrot: Double, outbound: (Int, Int), inbound: (Int, Int), sweep: Int = 3,
                        key: String = "1000", midpoint: LatLon = site) -> MCPCouplet {
        func pick(_ g: (Int, Int), _ v: Double) -> CoupletCaliper.GatePick {
            let azimuth = Double(g.0) + 0.5, range = (Double(g.1) + 0.5) * 500
            return CoupletCaliper.GatePick(ray: g.0, bin: g.1, velocity: v, azimuth: azimuth, range: range,
                                           position: site.destination(azimuth: azimuth, distance: range))
        }
        let m = CoupletCaliper.Measurement(sweepIndex: sweep, elevation: 2, outbound: pick(outbound, 2 * vrot - 9.4),
                                           inbound: pick(inbound, -9.4), deltaV: 2 * vrot, rotationalVelocity: vrot,
                                           separation: 3000, shear: 2 * vrot / 3000, range: 20_000, groundRange: 20_000,
                                           beamHeight: 700, beamWidthAcross: 350, gateToGate: false, sense: sense, resolution: 8,
                                           velocityQuantity: .dealiasedVelocity)
        return MCPCouplet(key: key, time: Date(timeIntervalSince1970: 1_500_372_000), measurement: m, midpoint: midpoint, reflectivity: 15)
    }

    /// Utö, 18 Jul 2017 10:00, 2.0°: one −9.4 m/s gate is the inbound extreme of a cyclonic (6.6 m/s) and an anticyclonic
    /// (5.9 m/s) pair. Neither is clearly stronger: both are capped.
    @Test func oneJetIsNotRotationBothWays() throws {
        let cyclonic = Self.couplet(.cyclonic, vrot: 6.6, outbound: (64, 40), inbound: (60, 40))
        let anticyclonic = Self.couplet(.anticyclonic, vrot: 5.9, outbound: (56, 41), inbound: (60, 41))
        let none = [CoupletContinuity](repeating: CoupletContinuity(), count: 2)
        let notes = MCPToolbox.jetNotes([cyclonic, anticyclonic], continuities: none)
        let c = try #require(notes[0]), a = try #require(notes[1])
        #expect(c.capped && a.capped)
        #expect(c.text.hasPrefix("shares its inbound extreme with an anticyclonic pair (ΔV/2 5.9 m/s): likely a single jet, not rotation"), "\(c.text)")
        #expect(a.text.hasPrefix("shares its inbound extreme with a cyclonic pair (ΔV/2 6.6 m/s)"), "\(a.text)")
        // One at least 1.5 times as strong and corroborated keeps its reliability; the weaker is capped.
        let strong = Self.couplet(.cyclonic, vrot: 9.0, outbound: (64, 40), inbound: (60, 40))
        let supported = [CoupletContinuity(volumes: 1, sweeps: 1, supportingVolumes: 1, supportingSweeps: 0), CoupletContinuity()]
        let ranked = MCPToolbox.jetNotes([strong, anticyclonic], continuities: supported)
        #expect(ranked[0]?.capped == false && ranked[0]?.text.hasSuffix("at least 1.5 times as strong and corroborated: not taken for a jet") == true
                && ranked[1]?.capped == true)
        // Uncorroborated, it is capped like the other.
        #expect(MCPToolbox.jetNotes([strong, anticyclonic], continuities: none)[0]?.capped == true)
        // An opposite-sense pair more than 6 km away does not share the maximum.
        let far = Self.couplet(.anticyclonic, vrot: 5.9, outbound: (56, 41), inbound: (60, 41),
                               midpoint: Self.site.destination(azimuth: 90, distance: 6500))
        #expect(MCPToolbox.jetNotes([cyclonic, far], continuities: none)[0] == nil)
    }

    /// Moore, 20 May 2013 20:12, 0.5°: the tornado's Vrot 41.9 m/s pair (8 supporting couplets) shares its inbound
    /// extreme with an anticyclonic 31.4 (1.33 times weaker, 2 anticyclonic supporters around it). Twice the support of
    /// the other sense is clearly stronger: the tornado keeps its reliability, the anticyclonic pair is capped.
    @Test func aBetterCorroboratedPairIsNotAJet() throws {
        let tornado = Self.couplet(.cyclonic, vrot: 41.9, outbound: (64, 40), inbound: (60, 40))
        let anticyclonic = Self.couplet(.anticyclonic, vrot: 31.4, outbound: (56, 41), inbound: (60, 41))
        let continuities = [CoupletContinuity(volumes: 4, sweeps: 4, supportingVolumes: 4, supportingSweeps: 4),
                            CoupletContinuity(volumes: 2, sweeps: 0, supportingVolumes: 2, supportingSweeps: 0)]
        // Anticyclonic support around the tornado: on other sweeps of its volume, at least half the partner's Vrot.
        func supporters(_ n: Int, vrot: Double = 20) -> [MCPCouplet] {
            (0..<n).map { Self.couplet(.anticyclonic, vrot: vrot, outbound: (56, 41), inbound: (60, 41), sweep: 4 + $0) }
        }
        let two = MCPToolbox.jetNotes([tornado, anticyclonic], continuities: continuities, pool: supporters(2))
        let kept = try #require(two[0])
        #expect(!kept.capped, "\(kept.text)")
        #expect(kept.text.hasSuffix("shares its inbound extreme with an anticyclonic pair (ΔV/2 31.4 m/s); this one is stronger and better corroborated (8 supporting couplets; 2 for the anticyclonic sense here): not taken for a jet"),
                "\(kept.text)")
        #expect(two[1]?.capped == true)
        // Weak anticyclonic pairs (below half of 31.4) do not support the other sense; five that do leave both capped.
        #expect(MCPToolbox.jetNotes([tornado, anticyclonic], continuities: continuities, pool: supporters(6, vrot: 15))[0]?.capped == false)
        #expect(MCPToolbox.jetNotes([tornado, anticyclonic], continuities: continuities, pool: supporters(5))[0]?.capped == true)
    }

    @Test func onlyOppositeSensesOnOneGateAreAJet() {
        let none = [CoupletContinuity](repeating: CoupletContinuity(), count: 2)
        let cyclonic = Self.couplet(.cyclonic, vrot: 6.6, outbound: (64, 40), inbound: (60, 40))
        // Two gates apart in range and azimuth still counts; three does not.
        #expect(MCPToolbox.jetNotes([cyclonic, Self.couplet(.anticyclonic, vrot: 5.9, outbound: (56, 42), inbound: (58, 42))],
                                    continuities: none)[0] != nil)
        #expect(MCPToolbox.jetNotes([cyclonic, Self.couplet(.anticyclonic, vrot: 5.9, outbound: (55, 43), inbound: (57, 43))],
                                    continuities: none)[0] == nil)
        // Same sense, another sweep or another volume: not a jet.
        #expect(MCPToolbox.jetNotes([cyclonic, Self.couplet(.cyclonic, vrot: 5.9, outbound: (66, 41), inbound: (60, 41))],
                                    continuities: none)[0] == nil)
        #expect(MCPToolbox.jetNotes([cyclonic, Self.couplet(.anticyclonic, vrot: 5.9, outbound: (56, 41), inbound: (60, 41), sweep: 2)],
                                    continuities: none)[0] == nil)
        #expect(MCPToolbox.jetNotes([cyclonic, Self.couplet(.anticyclonic, vrot: 5.9, outbound: (56, 41), inbound: (60, 41), key: "1005")],
                                    continuities: none)[0] == nil)
        // Convergent and divergent pairs sharing the outbound extreme, across north.
        let convergent = Self.couplet(.convergent, vrot: 6, outbound: (359, 30), inbound: (359, 36))
        let divergent = Self.couplet(.divergent, vrot: 6, outbound: (0, 31), inbound: (0, 25))
        #expect(MCPToolbox.jetNotes([convergent, divergent], continuities: none)[0]?.text.hasPrefix("shares its outbound extreme with a divergent pair") == true)
    }

    /// A stronger noise gate beside an extreme was left out: the pair is at the echo edge (moderate at most), unless both
    /// extremes are in echo of at least 35 dBZ (Moore 20:08: debris).
    @Test func echoEdgeCap() {
        var c = Self.couplet(.cyclonic, vrot: 6.6, outbound: (64, 40), inbound: (60, 40))
        #expect(MCPToolbox.echoEdgeCap(c) == nil)
        c.measurement.inboundNoise = CoupletCaliper.NoiseGate(gate: c.measurement.inbound, echo: CoupletGateEcho(dbz: -.infinity),
                                                              reason: "no echo")
        c.outboundEcho = CoupletGateEcho(dbz: 42, rhohv: 0.97)
        c.inboundEcho = CoupletGateEcho(dbz: 22, rhohv: 0.95)
        #expect(MCPToolbox.echoEdgeCap(c) == "extreme at the echo edge, a stronger noise gate beside it was left out: reliability at most moderate")
        c.inboundEcho = CoupletGateEcho(dbz: 38, rhohv: 0.6)
        #expect(MCPToolbox.echoEdgeCap(c) == nil)
    }

    /// A reference gate that is an outlier on its own sweep is not evidence against a couplet. Kuopio, 28 Jun 2009 14:55,
    /// 0.3° (NI 7.6): the 0.3° 125 m dual-PRF sweep reads −35.3 m/s at the +2.5 m/s outbound gate of a divergent (ΔV 14.9)
    /// and a convergent (ΔV 14.3) pair, a lone gate with no echo around it; and +5.4 m/s at the +4.5 outbound gate of the
    /// 8.4 m/s cyclonic pair, where its neighbours read −13.2.
    @Test func anOutlierReferenceIsNotComparable() {
        func check(_ low: (Double, Double), _ reference: (Double?, Double?), around: (Double?, Double?), isolated: (Bool, Bool) = (false, false))
            -> CoupletHighNyquistCheck {
            CoupletHighNyquistCheck(sweepIndex: 5, elevation: 0.3, elevationDifference: 0, timeDifference: 127,
                                    outbound: reference.0, inbound: reference.1, outboundDifference: reference.0.map { $0 - low.0 },
                                    inboundDifference: reference.1.map { $0 - low.1 }, moved: 0, nyquist: 7.6,
                                    outboundAround: around.0, inboundAround: around.1, outboundIsolated: isolated.0,
                                    inboundIsolated: isolated.1, noisyReference: true)
        }
        let lone = check((2.5, -12.4), (-35.3, nil), around: (nil, nil), isolated: (true, false))
        #expect(lone.outboundOutlier && !lone.disagrees)
        #expect(lone.verdict == "not comparable: reference gate is an outlier on its own sweep (-35.3 m/s at the outbound extreme, a lone "
                + "gate: fewer than 3 of its 8 neighbours have echo; a 125 m dual-PRF sweep)", "\(lone.verdict)")
        let spike = check((4.5, -12.4), (5.4, nil), around: (-13.2, nil))
        #expect(spike.verdict == "not comparable: reference gate is an outlier on its own sweep (+5.4 m/s at the outbound extreme "
                + "against -13.2 around it; a 125 m dual-PRF sweep)", "\(spike.verdict)")
        // A credible reference more than NI off at the other extreme still disagrees, and the outlier is said: the
        // anticyclonic pair (+2.5/−20.8 m/s) whose inbound extreme reads −11.3 there, among −12.2.
        let anticyclonic = check((2.5, -20.8), (-35.3, -11.3), around: (nil, -12.2), isolated: (true, false))
        #expect(anticyclonic.disagrees && anticyclonic.verdict.hasPrefix("disagrees; reference gate is an outlier on its own sweep (-35.3"),
                "\(anticyclonic.verdict)")
        // Within NI of its neighbours, the reference is credible: the one-sided rule holds.
        let credible = check((-3.9, -20.8), (nil, -11.3), around: (nil, -12.1))
        #expect(credible.disagrees && credible.verdict == "disagrees; no echo at the outbound extreme on the reference sweep")
        // Checks made without neighbourhoods (no reference sweep data around) are unchanged.
        let plain = check((4.7, -8.5), (-4.6, -6.3), around: (nil, nil))
        #expect(plain.verdict == "disagrees")
    }

    @Test func waterspoutPreset() throws {
        let preset = try #require(CoupletPreset(rawValue: "waterspout"))
        #expect(preset.radiusKm == 10 && preset.maximumElevation >= 2.0)
        #expect(preset.maximumSeparationKm < CoupletSearch.Options.minimumLimit / 1000)
        let settings = preset.settings(radius: 10_000, maxElevation: 3, minimumVrot: 3, minimumDBZ: 5)
        #expect(settings["name"] == "waterspout" && settings["max_separation_km"] == .number(2.5) && settings["min_dbz"] == .number(5))
        #expect(settings["sweeps"]?.stringValue?.contains("but the 125 m dual-PRF ones") == true)
    }

    /// Weak echo asked for (min_dbz 5, the waterspout preset) caps a couplet at moderate; it does not make it low. Its
    /// flag starts "weak" like the noise one, and a prefix test once rated every such couplet low, so min_reliability
    /// "moderate" dropped them all.
    @Test func weakEchoAskedForCapsAtModerate() throws {
        let kept = try #require(MCPToolbox.coupletEchoFlag(reflectivity: 15, minimumDBZ: 5))
        #expect(!kept.severe && kept.text == "weak echo at the couplet (15 dBZ < 20 dBZ, kept by min_dbz 5): reliability at most moderate")
        #expect(MCPToolbox.coupletReliabilityLevel(flags: [kept.text], informational: [], severeEcho: kept.severe) == 1)
        // With a corroborating continuity note only, still moderate; with a severe flag, low.
        #expect(MCPToolbox.coupletReliabilityLevel(flags: ["continuity not checked: …", kept.text], informational: [], severeEcho: false) == 1)
        #expect(MCPToolbox.coupletReliabilityLevel(flags: [kept.text, "isolated: no couplet of the same sense …"], informational: [],
                                                   severeEcho: false) == 0)
        // Weak echo not asked for (min_dbz 20), or no echo: low.
        let noise = try #require(MCPToolbox.coupletEchoFlag(reflectivity: 15, minimumDBZ: 20))
        #expect(noise.severe && noise.text.hasSuffix("likely noise or clear air"))
        #expect(MCPToolbox.coupletReliabilityLevel(flags: [noise.text], informational: [], severeEcho: noise.severe) == 0)
        #expect(MCPToolbox.coupletEchoFlag(reflectivity: -.infinity, minimumDBZ: 5)?.severe == true)
        // Echo of 20 dBZ or more: no flag; none measured: noted, not severe.
        #expect(MCPToolbox.coupletEchoFlag(reflectivity: 25, minimumDBZ: 5) == nil)
        #expect(MCPToolbox.coupletEchoFlag(reflectivity: nil, minimumDBZ: 5)?.severe == false)
        #expect(MCPToolbox.coupletReliabilityLevel(flags: [], informational: [], severeEcho: false) == 2)
    }

    /// Two independent caps stack once: likely one jet and in weak echo kept by min_dbz is low, with a flag naming both
    /// (Utö 10:00, 1.5°: the anticyclonic Vrot 4.4 m/s pair in 15 dBZ sharing its outbound extreme with a cyclonic one).
    /// Either alone stays at most moderate.
    @Test func jetInKeptWeakEchoIsLow() throws {
        let kept = try #require(MCPToolbox.coupletEchoFlag(reflectivity: 15, minimumDBZ: 5))
        let both = try #require(MCPToolbox.stackedCaps(jetCapped: true, echo: kept))
        #expect(both.contains("likely a single jet") && both.contains("weak echo kept by min_dbz") && both.hasSuffix("reliability low"))
        #expect(MCPToolbox.coupletReliabilityLevel(flags: [kept.text, both], informational: [], severeEcho: true) == 0)
        #expect(MCPToolbox.stackedCaps(jetCapped: false, echo: kept) == nil)
        #expect(MCPToolbox.stackedCaps(jetCapped: true, echo: MCPToolbox.coupletEchoFlag(reflectivity: 25, minimumDBZ: 5)) == nil)
        #expect(MCPToolbox.stackedCaps(jetCapped: true, echo: MCPToolbox.coupletEchoFlag(reflectivity: nil, minimumDBZ: 5)) == nil)
        // Weak echo not asked for is low on its own; no second flag.
        #expect(MCPToolbox.stackedCaps(jetCapped: true, echo: MCPToolbox.coupletEchoFlag(reflectivity: 15, minimumDBZ: 20)) == nil)
    }

    /// The moderate-or-higher picks never take a likely jet while an unflagged pair of moderate or higher reliability
    /// qualifies; with only jets, one is picked and marked. Ranking by reliability puts an unflagged pair first among
    /// equals, so "best at this time" follows the same rule.
    @Test func picksPreferUnflaggedPairs() throws {
        typealias P = (vrot: Double, reliability: String, jet: Bool)
        func pick(_ list: [P]) -> (pick: P, jetOnly: Bool)? {
            MCPToolbox.strongestTrusted(list.sorted { $0.vrot > $1.vrot }, reliability: \.reliability, jet: \.jet)
        }
        let jet44: P = (4.4, "moderate", true), plain38: P = (3.8, "moderate", false), low50: P = (5.0, "low", false)
        let a = try #require(pick([jet44, plain38, low50]))
        #expect(a.pick.vrot == 3.8 && !a.jetOnly)
        let b = try #require(pick([jet44, low50]))
        #expect(b.pick.vrot == 4.4 && b.jetOnly)
        #expect(pick([low50]) == nil)
        let t = Date(timeIntervalSince1970: 0)
        let keys = [CoupletRankKey(time: t, reliability: 1, halfDeltaV: 4.4, rotational: true, jet: true),
                    CoupletRankKey(time: t, reliability: 1, halfDeltaV: 3.8, rotational: true),
                    CoupletRankKey(time: t, reliability: 0, halfDeltaV: 5.0, rotational: true)]
        #expect(MCPToolbox.rankCouplets(keys, by: "reliability") == [1, 0, 2])
        // Asked by Vrot, the order is Vrot's.
        #expect(MCPToolbox.rankCouplets(keys, by: "vrot") == [2, 0, 1])
    }
}
