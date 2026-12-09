import Foundation
import RadarCore
import Testing

@Suite("Products: support")
struct ProductsSupportTests {
    @Test func encoderRoundTripAndSentinels() {
        let values: [Float] = [1.25, -3.5, MomentEncoder.undetect, MomentEncoder.nodata, .nan, 327.66, -327.67, 500]
        let m = MomentEncoder.encode(values, rays: 2, bins: 4, quantity: .stormRelativeVelocity,
                                     encoding: DerivedEncoding.velocity)
        #expect(approx(m.encoding.value(m.plane[0, 0]), 1.25, 0.005))
        #expect(approx(m.encoding.value(m.plane[0, 1]), -3.5, 0.005))
        #expect(m.plane[0, 2] == MomentEncoding.undetectCode)
        #expect(m.plane[0, 3] == MomentEncoding.nodataCode)
        #expect(m.plane[1, 0] == MomentEncoding.nodataCode)          // NaN without sentinel source
        #expect(approx(m.encoding.value(m.plane[1, 1]), 327.66, 0.005))
        #expect(approx(m.encoding.value(m.plane[1, 2]), -327.67, 0.005))
        #expect(m.plane[1, 3] != MomentEncoding.undetectCode && m.plane[1, 3] != MomentEncoding.nodataCode)
        #expect(m.sourceEncoding.dataType == "derived")
        // NaN copies the sentinel of the source plane.
        let source = MomentEncoder.encode([MomentEncoder.undetect, MomentEncoder.nodata], rays: 1, bins: 2,
                                          quantity: .vradh, encoding: DerivedEncoding.velocity)
        let copy = MomentEncoder.encode([.nan, .nan], rays: 1, bins: 2, quantity: .stormRelativeVelocity,
                                        encoding: DerivedEncoding.velocity, sentinels: source.plane)
        #expect(copy.plane[0, 0] == MomentEncoding.undetectCode && copy.plane[0, 1] == MomentEncoding.nodataCode)
    }

    @Test func windConventions() {
        let w = WindVector(speed: 10, directionFrom: 270)       // westerly: blows toward the east
        #expect(approx(w.u, 10, 1e-9) && approx(w.v, 0, 1e-9))
        #expect(approx(w.heading, 90, 1e-9))
        // Toward the radar's east the westerly is outbound (positive), toward the west inbound.
        #expect(approx(w.radialComponent(azimuth: 90, elevation: 0), 10, 1e-9))
        #expect(approx(w.radialComponent(azimuth: 270, elevation: 0), -10, 1e-9))
        #expect(approx(w.radialComponent(azimuth: 90, elevation: 60), 5, 1e-9))
        let profile = WindProfile(levels: [.init(height: 0, wind: WindVector(u: 0, v: 0)),
                                           .init(height: 1000, wind: WindVector(u: 10, v: 0))])
        #expect(approx(profile.wind(atHeight: 500)?.u, 5, 1e-9))
        #expect(approx(profile.wind(atHeight: 5000)?.u, 10, 1e-9))
    }

    @Test func latLonRoundTrip() {
        let origin = LatLon(latitude: 61.9, longitude: 25.0)
        let p = origin.destination(azimuth: 37, distance: 123_000)
        let (d, a) = origin.distanceAndAzimuth(to: p)
        #expect(approx(d, 123_000, 1) && approx(a, 37, 1e-6))
        let xy = origin.planeCoordinates(of: p)
        let back = origin.point(x: xy.x, y: xy.y)
        #expect(approx(back.latitude, p.latitude, 1e-9) && approx(back.longitude, p.longitude, 1e-9))
    }

    @Test func sweepGeometryNarrowRaysStillCoverTheCircle() {
        // FMI 2009 files give 0.66–0.79° start/stop intervals for rays 1° apart: the rays must still
        // tile the circle (wrap at north, no lookup gaps between rays).
        var s = Synthetic.sweep(elevation: 0.5, bins: 10, rangeStep: 500)
        s.azimuthStart = (0..<360).map { Float($0) }
        s.azimuthStop = (0..<360).map { Float($0) + 0.7 }
        let g = SweepGeometry(s)
        #expect(g.isFullCircle && g.isAzimuthOrdered)
        #expect(approx(g.typicalRayWidth, 1, 1e-6))
        for k in 0..<3600 { #expect(g.ray(azimuth: Double(k) / 10) != nil) }
        #expect(g.neighbourRay(359, 1) == 0 && g.neighbourRay(0, -1) == 359)
        // A 90° sector scan does not wrap.
        var sector = Synthetic.sweep(elevation: 0.5, rays: 90, bins: 10, rangeStep: 500)
        sector.azimuthStart = (0..<90).map { Float($0) }
        sector.azimuthStop = (0..<90).map { Float($0 + 1) }
        let gs = SweepGeometry(sector)
        #expect(!gs.isFullCircle)
        #expect(gs.ray(azimuth: 200) == nil)
        #expect(gs.neighbourRay(89, 1) == nil)
    }

    @Test func elevationGroupsFollowTheRenderer() {
        let z = { (rays: Int, bins: Int, step: Double, el: Double) in
            Synthetic.moment(.dbzh, rays: rays, bins: bins, rangeStep: step, elevation: el,
                             encoding: DerivedEncoding.decibel) { _, _, _ in 10 }
        }
        let volume = Synthetic.volume([
            Synthetic.sweep(elevation: 0.7, bins: 500, rangeStep: 500, moments: [.dbzh: z(360, 500, 500, 0.7)]),
            Synthetic.sweep(elevation: 0.72, bins: 748, rangeStep: 250, moments: [.dbzh: z(360, 748, 250, 0.72)]),
            Synthetic.sweep(elevation: 3, bins: 500, rangeStep: 500, moments: [.dbzh: z(360, 500, 500, 3)]),
            Synthetic.sweep(elevation: 90, bins: 100, rangeStep: 100, moments: [.dbzh: z(360, 100, 100, 90)]),
        ])
        let groups = ElevationGroups(volume: volume, quantity: .dbzh)
        #expect(groups.groups.count == 2)
        #expect(groups.excluded == [3])
        #expect(groups.groups[0].map(\.sweepIndex) == [1, 0])          // finer gates first
        #expect(groups.member(group: 0, slantRange: 100_000)?.sweepIndex == 1)
        #expect(groups.member(group: 0, slantRange: 200_000)?.sweepIndex == 0)
    }

    @Test func providerVRADDHThatNeverUnfoldsIsNotTrusted() {
        let ni = 7.6
        let wind = WindVector(speed: 20, directionFrom: 240)
        let truth = Synthetic.radial { _, _, _ in wind }
        let raw = Synthetic.moment(.vradh, rays: 360, bins: 200, rangeStep: 500, elevation: 0.5) { a, r, e in
            truth(a, r, e).map { Synthetic.fold($0, nyquist: ni) }
        }
        // FMI 2021-style "VRADDH": raw plus a small offset, never beyond the Nyquist interval.
        var fake = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 200, rangeStep: 500, elevation: 0.5) { a, r, e in
            truth(a, r, e).map { Synthetic.fold($0, nyquist: ni) + 1.2 }
        }
        fake.sourceEncoding = SourceEncoding(dataType: "int16", gain: 0.01, offset: 0, nodata: -32768, undetect: -32767)
        let sweep = Synthetic.sweep(elevation: 0.5, bins: 200, rangeStep: 500, nyquist: ni,
                                    moments: [.vradh: raw, .dealiasedVelocity: fake])
        let choice = VelocityInput.choose(sweep)
        #expect(choice?.quantity == .vradh && choice?.rejectedProviderField == true && choice?.dealiased == false)
        // A real dealiased field is trusted.
        var real = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 200, rangeStep: 500, elevation: 0.5, field: truth)
        real.sourceEncoding = fake.sourceEncoding
        #expect(VelocityInput.trusted(real, nyquist: ni))
    }
}

@Suite("Products: storm-relative velocity")
struct StormRelativeVelocityTests {
    @Test func exactWithElevationCosineAndSentinels() throws {
        let ni = 30.0
        let wind = WindVector(speed: 18, directionFrom: 225)
        let motion = WindVector(speed: 12, heading: 60)
        let field: Synthetic.Field = { a, r, e in
            if r < 2000 { return nil }
            if a > 100 && a < 110 { return -.infinity }
            return wind.radialComponent(azimuth: a, elevation: e)
        }
        let el = 8.0
        let v = Synthetic.moment(.vradh, rays: 360, bins: 100, rangeStep: 500, elevation: el, field: field)
        let sweep = Synthetic.sweep(elevation: el, bins: 100, rangeStep: 500, nyquist: ni, moments: [.vradh: v])
        let srv = try StormRelativeVelocity.compute(sweep: sweep, motion: motion)
        #expect(srv.quantity == .stormRelativeVelocity)
        var checked = 0
        for ray in 0..<360 {
            let a = (Double(ray) + 0.5)
            for bin in 0..<100 {
                let code = srv.plane[ray, bin]
                guard let x = field(a, (Double(bin) + 0.5) * 500, el) else {
                    #expect(code == MomentEncoding.nodataCode); continue
                }
                if x == -.infinity {
                    #expect(code == MomentEncoding.undetectCode)
                } else {
                    let expected = x - motion.radialComponent(azimuth: a, elevation: el)
                    #expect(approx(srv.encoding.value(code), expected, 0.02))
                    checked += 1
                }
            }
        }
        #expect(checked > 30_000)
    }

    @Test func rawLowNyquistInputIsRefolded() throws {
        let ni = 7.6
        let v = Synthetic.moment(.vradh, rays: 36, bins: 4, rangeStep: 500, elevation: 0.5) { _, _, _ in 7.0 }
        let sweep = Synthetic.sweep(elevation: 0.5, rays: 36, bins: 4, rangeStep: 500, nyquist: ni, moments: [.vradh: v])
        // Subtracting −5 m/s (motion away from the gate) gives 12, refolded to 12 − 15.2 = −3.2.
        let motion = WindVector(u: 0, v: -5)
        let srv = try StormRelativeVelocity.compute(sweep: sweep, motion: motion)
        #expect(approx(srv.encoding.value(srv.plane[0, 0]), 7 - motion.radialComponent(azimuth: 5, elevation: 0.5) - 2 * ni, 0.02))
        let kept = try StormRelativeVelocity.compute(sweep: sweep, motion: motion, aliasing: .keep)
        #expect(approx(kept.encoding.value(kept.plane[0, 0]), 7 - motion.radialComponent(azimuth: 5, elevation: 0.5), 0.02))
    }
}

@Suite("Products: quality control")
struct QualityControlTests {
    @Test func flagsMaskAndClutterDifference() throws {
        let rays = 4, bins = 3
        let th = Synthetic.moment(.th, rays: rays, bins: bins, rangeStep: 500, elevation: 0.5,
                                  encoding: DerivedEncoding.decibel) { a, r, _ in
            r < 500 ? -.infinity : (a < 90 ? 40 : 25)
        }
        let dbzh = Synthetic.moment(.dbzh, rays: rays, bins: bins, rangeStep: 500, elevation: 0.5,
                                    encoding: DerivedEncoding.decibel) { a, r, _ in
            r < 500 ? -.infinity : (a < 90 ? 20 : (r > 1000 ? -.infinity : 25))
        }
        let rho = Synthetic.moment(.rhohv, rays: rays, bins: bins, rangeStep: 500, elevation: 0.5,
                                   encoding: MomentEncoding(gain: 0.001, offset: 0)) { a, _, _ in a < 180 ? 0.98 : 0.7 }
        let sweep = Synthetic.sweep(elevation: 0.5, rays: rays, bins: bins, rangeStep: 500,
                                    moments: [.th: th, .dbzh: dbzh, .rhohv: rho])
        let conditions = [QualityControl.Condition(quantity: .rhohv, minimum: 0.8),
                          QualityControl.Condition(quantity: .dbzh, minimum: 22, passWhenMissing: true)]
        let flags = try QualityControl.flags(sweep: sweep, conditions: conditions)
        #expect(flags.plane[0, 1] == 2)       // DBZH 20 < 22
        #expect(flags.plane[1, 1] == 0)       // RHOHV .98, DBZH 25
        #expect(flags.plane[2, 1] == 1)       // RHOHV .7
        #expect(flags.plane[2, 2] == 1)       // DBZH undetect passes when missing
        let masked = try QualityControl.masked(sweep: sweep, quantity: .dbzh, conditions: conditions)
        #expect(masked.plane[0, 1] == MomentEncoding.nodataCode && masked.plane[1, 1] == dbzh.plane[1, 1])
        let removed = try QualityControl.clutterRemoved(sweep: sweep)
        #expect(approx(removed.encoding.value(removed.plane[0, 1]), 20, 0.02))      // 40 − 20
        #expect(approx(removed.encoding.value(removed.plane[1, 1]), 0, 0.02))
        #expect(approx(removed.encoding.value(removed.plane[1, 2]), 25 + 32, 0.02)) // DBZH undetect: TH − (−32)
        #expect(removed.plane[0, 0] == MomentEncoding.undetectCode)
    }

    @Test func solarPositionMatchesNRELExample() {
        // Reda & Andreas (2004) SPA example: 2003-10-17 12:30:30 local (UTC−7), 39.742476 N, 105.1786 W:
        // topocentric zenith 50.11162°, azimuth 194.34024° (their refraction for 820 hPa, 11 °C).
        let date = utc(2003, 10, 17, 19, 30, 30)
        let p = QualityControl.solarPosition(date: date, latitude: 39.742476, longitude: -105.1786)
        #expect(abs(p.zenith - 50.11162) < 0.02)
        #expect(abs(p.azimuth - 194.34024) < 0.02)
    }

    @Test func helsinkiWinterSolsticeNoon() {
        // Highest sun on 21 Dec 2026 at Helsinki (60.17 N, 24.94 E): 90 − 60.17 − 23.44 ≈ 6.4° (geometric).
        var best = -90.0
        for minute in 0..<240 {
            let date = utc(2026, 12, 21, 8, 30).addingTimeInterval(Double(minute) * 60)
            best = max(best, QualityControl.solarPosition(date: date, latitude: 60.17, longitude: 24.94,
                                                          refraction: false).elevation)
        }
        #expect(abs(best - 6.39) < 0.05)
    }

    @Test func sunContaminatedRaysUseInterpolatedRayTimes() throws {
        let site = RadarSite(id: "fivan", name: "Helsinki", latitude: 60.27, longitude: 24.87, height: 80)
        let t = utc(2026, 3, 20, 15, 0)
        let sun = QualityControl.solarPosition(date: t, latitude: site.latitude, longitude: site.longitude)
        // A 24 s sweep starting at ray 100 at t − 12 s: the ray under the sun is radiated around t.
        let el = (sun.elevation * 10).rounded() / 10
        let dbz = Synthetic.moment(.dbzh, rays: 360, bins: 200, rangeStep: 500, elevation: el,
                                   encoding: DerivedEncoding.decibel) { a, _, _ in abs(a - sun.azimuth) < 1 ? 5 : nil }
        let sweep = Synthetic.sweep(elevation: el, bins: 200, rangeStep: 500, startTime: t.addingTimeInterval(-12),
                                    endTime: t.addingTimeInterval(12), firstRayIndex: 100, moments: [.dbzh: dbz])
        let hits = QualityControl.sunContaminatedRays(volume: Synthetic.volume([sweep], site: site), tolerance: 0.6)
        #expect(!hits.isEmpty)
        #expect(hits.contains { abs($0.rayAzimuth - sun.azimuth) < 0.6 })
        #expect(hits.allSatisfy { $0.offset <= 0.6 })
        #expect(hits.first?.farValidFraction ?? 0 > 0.9)
    }

    @Test func zZdrHistogram() throws {
        let z = Synthetic.moment(.dbzh, rays: 10, bins: 10, rangeStep: 500, elevation: 0.5,
                                 encoding: DerivedEncoding.decibel) { a, _, _ in a < 180 ? 30.5 : 45.5 }
        let zdr = Synthetic.moment(.zdr, rays: 10, bins: 10, rangeStep: 500, elevation: 0.5,
                                   encoding: DerivedEncoding.decibel) { a, r, _ in r > 4000 ? nil : (a < 180 ? 0.5 : 2.5) }
        let volume = Synthetic.volume([Synthetic.sweep(elevation: 0.5, rays: 10, bins: 10, rangeStep: 500,
                                                       moments: [.dbzh: z, .zdr: zdr])])
        let h = try QualityControl.histogram(volume: volume)
        #expect(h.total == 80)
        #expect(h.count(xBin: 40, yBin: 22) == 40)     // 30.5 dBZ, 0.5 dB
        #expect(h.count(xBin: 55, yBin: 32) == 40)     // 45.5 dBZ, 2.5 dB
    }
}

@Suite("Products: QVP")
struct QVPTests {
    @Test func averagingRules() throws {
        let el = 15.0
        let z = Synthetic.moment(.dbzh, rays: 360, bins: 40, rangeStep: 250, elevation: el,
                                 encoding: DerivedEncoding.decibel) { a, r, _ in
            if r > 8000 { return a < 90 ? 30 : nil }          // only a quarter valid beyond 8 km
            return a < 180 ? 20 : 40
        }
        let phi = Synthetic.moment(.phidp, rays: 360, bins: 40, rangeStep: 250, elevation: el,
                                   encoding: MomentEncoding(gain: 0.01, offset: 0)) { a, _, _ in a < 180 ? 350 : 10 }
        let rho = Synthetic.moment(.rhohv, rays: 360, bins: 40, rangeStep: 250, elevation: el,
                                   encoding: MomentEncoding(gain: 0.0001, offset: 0)) { a, _, _ in a < 180 ? 0.99 : 0.95 }
        let zdr = Synthetic.moment(.zdr, rays: 360, bins: 40, rangeStep: 250, elevation: el,
                                   encoding: DerivedEncoding.decibel) { a, _, _ in a < 180 ? 0 : 3 }
        let volume = Synthetic.volume([
            Synthetic.sweep(elevation: 0.5, bins: 40, rangeStep: 250, moments: [.dbzh: z]),
            Synthetic.sweep(elevation: el, bins: 40, rangeStep: 250, moments: [.dbzh: z, .phidp: phi, .rhohv: rho, .zdr: zdr]),
        ])
        let p = try QuasiVerticalProfile.compute(volume: volume)
        #expect(p.sweepIndex == 1)
        let k = try #require(p.heights.indices.first { p.groundRanges[$0] > 3000 })
        #expect(approx(Double(p.values[.dbzh]?[k] ?? .nan), 10 * log10((100 + 10_000) / 2), 0.01))
        let phiMean = Double(p.values[.phidp]?[k] ?? .nan)
        #expect(min(phiMean, 360 - phiMean) < 0.01)
        #expect(approx(Double(p.values[.rhohv]?[k] ?? .nan), 0.97, 1e-4))
        #expect(approx(Double(p.values[.zdr]?[k] ?? .nan), 10 * log10((1 + pow(10, 0.3)) / 2), 0.01))
        // Beyond 8 km only 25 % of rays have values: below the 50 % minimum.
        let far = try #require(p.heights.indices.last)
        #expect(p.values[.dbzh]?[far].isNaN == true)
        #expect(approx(Double(p.validFraction[.dbzh]?[far] ?? 0), 0.25, 0.01))
        let table = QuasiVerticalProfile.timeHeight(volumes: [volume, volume], heightStep: 200, top: 3000)
        #expect(table.times.count == 2 && table.values[.dbzh]?.first?.count == table.heights.count)
    }
}
