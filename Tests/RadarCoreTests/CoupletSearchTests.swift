import Foundation
@testable import RadarCore
import Testing

/// `CoupletSearch`, find_couplets' search: the same couplets for any circle that covers them (Utö, 18 Jul 2017 10:00:
/// a 15 km circle missed the 5.9 m/s pair a 6 km circle 0.6 km away found), a separation limit with broad shear beyond
/// it, and opposite-sense pairs on one jet kept apart.
@Suite struct CoupletSearchTests {
    /// Reflectivity 30 dBZ and RHOHV 0.98 everywhere (no gate is noise), velocity from `field`.
    static func volume(_ field: @escaping Synthetic.Field, bins: Int = 480, rangeStep: Double = 250) -> RadarVolume {
        Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: bins, rangeStep: rangeStep, nyquist: 48, moments: [
            .dealiasedVelocity: Synthetic.moment(.dealiasedVelocity, rays: 360, bins: bins, rangeStep: rangeStep, elevation: 0.5, field: field),
            .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: rangeStep, elevation: 0.5,
                                    encoding: MomentEncoding(gain: 0.5, offset: -32)) { _, _, _ in 30 },
            .rhohv: Synthetic.moment(.rhohv, rays: 360, bins: bins, rangeStep: rangeStep, elevation: 0.5,
                                     encoding: MomentEncoding(gain: 0.005, offset: 0)) { _, _, _ in 0.98 },
        ])])
    }

    static let site = LatLon(Synthetic.site)

    /// A compact Rankine vortex (core 0.75 km, 20 m/s) at 40 km, azimuth 60°, and broad storm-scale shear (±4 m/s over
    /// 7 km across the beam) at 40 km, azimuth 150°.
    static func vortexAndBroadShear() -> RadarVolume {
        let c = Synthetic.xy(60, 40_000, 0.5)
        let vortex = Synthetic.radial(Synthetic.rankine(cx: c.x, cy: c.y, radius: 750, vmax: 20))
        return volume { a, r, e in
            if abs(a - 60) < 8, abs(r - 40_000) < 6000 { return vortex(a, r, e) }
            let across = SweepGeometry.angleDifference(a, 150) * .pi / 180 * r   // m along the arc
            if abs(SweepGeometry.angleDifference(a, 150)) < 10, abs(r - 40_000) < 4000 { return -4 * max(-1, min(1, across / 3500)) }
            return 0
        }
    }

    @Test func compactCoupletsAndBroadShear() throws {
        let volume = Self.vortexAndBroadShear()
        var options = CoupletSearch.Options()
        options.minimumDeltaV = 6
        let near = Self.site.destination(azimuth: 60, distance: 40_000)
        let found = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: near, radius: 10_000, options: options).pairs
        let vortex = try #require(found.first { $0.measurement.sense == .cyclonic })
        // 1° rays are 0.7 km apart there: the sampled peaks are 14.3 m/s, 1.05 km from the centre.
        #expect(!vortex.broad && vortex.measurement.rotationalVelocity > 13 && vortex.measurement.separation < 2500, "\(vortex.measurement)")
        #expect(found.filter { $0.measurement.sense == .cyclonic }.count == 1, "one couplet per vortex")
        // 8 m/s over 7 km (1.1 m/s per km): beyond max(3 km, 4 beam widths) and below 2.5 m/s per km, so broad shear,
        // returned only when asked.
        let shearZone = Self.site.destination(azimuth: 150, distance: 40_000)
        let quiet = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: shearZone, radius: 8000, options: options).pairs
        #expect(quiet.isEmpty, "\(quiet.map(\.measurement.separation))")
        options.includeBroad = true
        let broad = try #require(CoupletSearch.find(volume: volume, sweepIndex: 0, centre: shearZone, radius: 8000, options: options).pairs.first)
        #expect(broad.broad && broad.measurement.separation > 6000 && broad.measurement.deltaV >= 6 && broad.measurement.deltaV <= 8.1)
        #expect(broad.measurement.deltaV / broad.measurement.separation < CoupletSearch.Options.mesocycloneShear)
        // A fixed limit wide enough makes it a candidate; the vortex keeps its numbers.
        options.includeBroad = false
        options.maximumSeparation = 8000
        let wide = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: shearZone, radius: 8000, options: options).pairs
        #expect(wide.contains { !$0.broad && $0.measurement.separation > 6000 })
    }

    /// The automatic limit: max(3 km, 4 beam widths, ΔV / 2.5 m/s per km up to 8 km). Ahti's 13.5 m/s mesocyclone pair
    /// over 7.04 km (shear 3.8 m/s per km) stays a candidate; Utö's 3.6 m/s pair over 7.33 km does not.
    @Test func automaticLimit() {
        #expect(CoupletSearch.limit(deltaV: 7.2, beamWidthAcross: 1000) == 4000)
        #expect(CoupletSearch.limit(deltaV: 27, beamWidthAcross: 800) == 8000)
        #expect(CoupletSearch.limit(deltaV: 10, beamWidthAcross: 300) == 4000)
        #expect(CoupletSearch.limit(deltaV: 2, beamWidthAcross: 300) == 3000)
        #expect(7330 > CoupletSearch.limit(deltaV: 7.2, beamWidthAcross: 1100))
        #expect(7040 <= CoupletSearch.limit(deltaV: 27, beamWidthAcross: 1100))
    }

    /// Several vortices of different sizes and strengths, a jet, noise spikes: the pairs whose midpoints lie in both of two
    /// circles are the same, number for number.
    static func busy() -> RadarVolume {
        let vortices: [(az: Double, r: Double, radius: Double, vmax: Double)] = [
            (40, 30_000, 600, 18), (44, 33_000, 1500, 9), (48, 29_000, 900, -12), (52, 36_000, 400, 25), (37, 37_000, 2500, 11),
        ]
        let fields = vortices.map { v -> Synthetic.Field in
            let c = Synthetic.xy(v.az, v.r, 0.5)
            return Synthetic.radial(Synthetic.rankine(cx: c.x, cy: c.y, radius: v.radius, vmax: v.vmax))
        }
        return volume { a, r, e in
            var sum = 0.0
            for f in fields { sum += f(a, r, e) ?? 0 }
            // A deterministic texture, and spikes the support test removes.
            sum += 1.5 * sin(a * 7.3) * cos(r / 900)
            if Int(a * 10) % 37 == 0, Int(r / 250) % 11 == 0 { sum += 30 }
            return sum
        }
    }

    @Test func anyCircleThatCoversACoupletReturnsIt() {
        let volume = Self.busy()
        var options = CoupletSearch.Options()
        options.minimumDeltaV = 6
        func key(_ p: CoupletSearch.Pair) -> String {
            let m = p.measurement
            return "\(m.sense) \(m.outbound.ray)/\(m.outbound.bin) \(m.inbound.ray)/\(m.inbound.bin) \(m.deltaV) \(m.separation) \(p.broad)"
        }
        let a = (centre: Self.site.destination(azimuth: 44, distance: 32_000), radius: 9000.0)
        let b = (centre: Self.site.destination(azimuth: 47, distance: 31_000), radius: 4000.0)
        let c = (centre: Self.site.destination(azimuth: 45, distance: 30_000), radius: 25_000.0)
        for includeBroad in [false, true] {
            options.includeBroad = includeBroad
            let searches = [a, b, c].map { circle in
                (circle, CoupletSearch.find(volume: volume, sweepIndex: 0, centre: circle.centre, radius: circle.radius, options: options).pairs)
            }
            for i in searches.indices {
                for j in searches.indices where j > i {
                    func shared(_ pairs: [CoupletSearch.Pair]) -> Set<String> {
                        Set(pairs.filter { p in [searches[i].0, searches[j].0].allSatisfy { p.midpoint.distanceAndAzimuth(to: $0.centre).distance <= $0.radius - 1 } }.map(key))
                    }
                    let left = shared(searches[i].1), right = shared(searches[j].1)
                    #expect(left == right, "circles \(i), \(j) (broad \(includeBroad)): \(left.symmetricDifference(right))")
                    #expect(!left.isEmpty || i == 1 || j == 1)
                }
            }
        }
        // A margin adds the pairs just outside the circle and changes none inside it.
        options.includeBroad = false
        let plain = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: b.centre, radius: b.radius, options: options).pairs
        options.margin = 6000
        let wider = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: b.centre, radius: b.radius, options: options).pairs
        #expect(Set(wider.filter(\.inside).map(key)) == Set(plain.map(key)) && wider.count > plain.count)
        #expect(wider.filter { !$0.inside }.allSatisfy { $0.midpoint.distanceAndAzimuth(to: b.centre).distance > b.radius - 1 })
    }

    /// The same on a real sweep: Kuopio, 28 June 2009 14:55, the 0.3° sweep's raw velocity.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: kuopio.path)), .timeLimit(.minutes(5)))
    func realSweepIsTheSameForAnyCircle() async throws {
        let volume = try ODIMReader.read(url: Self.kuopio)
        let s = try #require(volume.sweeps.indices.first { $0 == volume.sweeps.indices.min { abs(volume.sweeps[$0].elevation - 0.3) < abs(volume.sweeps[$1].elevation - 0.3) } })
        var options = CoupletSearch.Options()
        options.minimumDeltaV = 10
        options.minimumDBZ = 20
        let storm = LatLon(latitude: 63.351, longitude: 27.336)
        let wide = CoupletSearch.find(volume: volume, sweepIndex: s, centre: storm, radius: 30_000, options: options).pairs
        let small = (centre: storm.destination(azimuth: 120, distance: 4000), radius: 8000.0)
        let narrow = CoupletSearch.find(volume: volume, sweepIndex: s, centre: small.centre, radius: small.radius, options: options).pairs
        func inside(_ p: CoupletSearch.Pair) -> Bool { p.midpoint.distanceAndAzimuth(to: small.centre).distance <= small.radius - 1 }
        func key(_ p: CoupletSearch.Pair) -> String {
            let m = p.measurement
            return "\(m.sense) \(m.outbound.ray)/\(m.outbound.bin) \(m.inbound.ray)/\(m.inbound.bin) \(m.deltaV)"
        }
        let fromWide = Set(wide.filter(inside).map(key)), fromNarrow = Set(narrow.filter(inside).map(key))
        #expect(!fromNarrow.isEmpty)
        #expect(fromWide == fromNarrow, "\(fromWide.symmetricDifference(fromNarrow))")
    }

    static let kuopio = Fixtures.root.appendingPathComponent("fmi-supercell-2009/200906281455_fikuo_PVOL.h5")

    /// One inbound jet beside weak outbound flow on both sides: a cyclonic and an anticyclonic pair on the same inbound
    /// gate, both returned (find_couplets flags them as one jet).
    @Test func oneJetGivesPairsOfBothSenses() throws {
        let volume = Self.volume { a, r, _ in
            let da = SweepGeometry.angleDifference(a, 100), dr = r - 30_000
            if abs(da) < 1.2, abs(dr) < 400 { return -10 }
            if abs(dr) < 600, abs(da) < 6 { return 3 }
            return 0
        }
        var options = CoupletSearch.Options()
        options.minimumDeltaV = 8
        let pairs = CoupletSearch.find(volume: volume, sweepIndex: 0, centre: Self.site.destination(azimuth: 100, distance: 30_000),
                                       radius: 6000, options: options).pairs
        let cyclonic = try #require(pairs.first { $0.measurement.sense == .cyclonic })
        let anticyclonic = try #require(pairs.first { $0.measurement.sense == .anticyclonic })
        #expect(abs(cyclonic.measurement.inbound.ray - anticyclonic.measurement.inbound.ray) <= 2
                && abs(cyclonic.measurement.inbound.bin - anticyclonic.measurement.inbound.bin) <= 2)
    }
}
