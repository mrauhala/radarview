import Foundation
@testable import RadarCore
import RadarModel
import Testing
@testable import RadarView

/// find_couplets' per-gate noise test and high-Nyquist cross-check. FMI Vihti, 24 Aug 2023 14:00Z: the 0.7° (NI 7.6)
/// couplet at 60.1939 N 24.8497 E was rated "higher"; its inbound extreme (ray 153, bin 89, −1.3 m/s) is a gate of
/// 7.5 dBZ with RHOHV 0.63, which the median of the two extremes and the midpoint (25.9 dBZ) let through, and the
/// volume's 0.4° 125 m sweep (NI 48) reads a flat +2 to +3 m/s where the outbound extreme reads +7.1.
@Suite struct CoupletNoiseTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    @Test func noiseIsJudgedPerGate() {
        // The Vihti extremes: inbound noise, outbound echo.
        #expect(CoupletGateEcho(dbz: 7.5, rhohv: 0.63).noise(minimumDBZ: 20) == "7.5 dBZ, RHOHV 0.63")
        #expect(CoupletGateEcho(dbz: 26.6, rhohv: 0.89).noise(minimumDBZ: 20) == nil)
        #expect(CoupletGateEcho(dbz: -.infinity).noise(minimumDBZ: 20) == "no echo")
        #expect(CoupletGateEcho(dbz: 3, rhohv: 0.98).noise(minimumDBZ: 20) == "3.0 dBZ")
        // Low RHOHV in strong echo is hail or debris (a tornadic debris signature), not noise.
        #expect(CoupletGateEcho(dbz: 52, rhohv: 0.55).noise(minimumDBZ: 20) == nil)
        // Single polarisation: SQI when measured, else reflectivity only.
        #expect(CoupletGateEcho(dbz: 12, sqi: 0.3).noise(minimumDBZ: 20) == "12.0 dBZ, SQI 0.30")
        #expect(CoupletGateEcho(dbz: 12).noise(minimumDBZ: 20) == nil)
        // min_dbz -40 (clear air asked for) keeps weak echo, not low RHOHV.
        #expect(CoupletGateEcho(dbz: -8, rhohv: 0.95).noise(minimumDBZ: -40) == nil)
        #expect(CoupletGateEcho(dbz: -8, rhohv: 0.4).noise(minimumDBZ: -40) == "-8.0 dBZ, RHOHV 0.40")
        // No reflectivity to test: not judged.
        #expect(CoupletGateEcho().noise(minimumDBZ: 20) == nil)
    }

    @Test func aCoupletOnNoiseDoesNotSupportAnother() {
        let c = CoupletReliabilityTests.couplet("1400", minutes: 0, sweep: 1, vrot: 4.2)
        var noisy = CoupletReliabilityTests.couplet("1355", minutes: -5, sweep: 2, vrot: 8, km: 1)
        #expect(MCPToolbox.continuity(c, among: [c, noisy]).supportingVolumes == 1)
        noisy.inboundEcho = CoupletGateEcho(dbz: 5.4, rhohv: 0.17)
        let continuity = MCPToolbox.continuity(c, among: [c, noisy])
        #expect(continuity.volumes == 1 && continuity.supporting == 0, "\(continuity)")
    }

    /// The Vihti geometry: a 0.7° 500 m sweep (NI 7.6) and a 0.4° 125 m sweep (NI 48, flat +2.5 m/s with one
    /// dual-PRF spike) of the same volume, 95 s apart. `moved`: the outbound core is on the 0.4° sweep too, 1 km
    /// farther out along the beam (where a storm moving outward at 10.5 m/s takes it in 95 s).
    /// A 360-ray moment: `value` nil writes undetect (no echo), `.nan` no data.
    static func moment(_ q: Quantity, bins: Int, gain: Double, offset: Double, _ value: (Int, Int) -> Double?) -> Moment {
        let rays = 360
        let plane = PlaneBuffer(rays: rays, bins: bins) { b in
            for r in 0..<rays {
                for k in 0..<bins {
                    b[r * bins + k] = value(r, k).map { $0.isNaN ? MomentEncoding.nodataCode : UInt16((($0 - offset) / gain).rounded()) }
                        ?? MomentEncoding.undetectCode
                }
            }
        }
        return Moment(quantity: q, sourceName: q.name, encoding: MomentEncoding(gain: gain, offset: offset),
                      sourceEncoding: SourceEncoding(dataType: "derived", gain: gain, offset: offset, nodata: 65535, undetect: 0),
                      plane: plane)
    }

    static func vihti(moved: Bool = false) -> RadarVolume {
        let rays = 360
        func moment(_ q: Quantity, bins: Int, gain: Double, offset: Double, _ value: (Int, Int) -> Double?) -> Moment {
            Self.moment(q, bins: bins, gain: gain, offset: offset, value)
        }
        let start = (0..<rays).map { Float($0) }, stop = (0..<rays).map { Float(($0 + 1) % 360) }
        let t0 = Date(timeIntervalSince1970: 1_692_885_600)   // 2023-08-24 14:00 UTC
        let gates: [Int: (v: Double, z: Double, rho: Double)] = [155: (7.1, 26.6, 0.89), 153: (-1.3, 7.5, 0.63)]
        let low = Sweep(sourceIndex: 1, elevation: 0.7, rayCount: rays, binCount: 200, rangeStart: 0, rangeStep: 500,
                        azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true, startTime: t0.addingTimeInterval(20),
                        nyquistVelocity: 7.6, moments: [
                            .dealiasedVelocity: moment(.dealiasedVelocity, bins: 200, gain: 0.01, offset: -100) { r, k in k == 89 ? gates[r]?.v ?? 1.3 : 1.3 },
                            .dbzh: moment(.dbzh, bins: 200, gain: 0.5, offset: -32) { r, k in k == 89 ? gates[r]?.z ?? 25 : 25 },
                            .rhohv: moment(.rhohv, bins: 200, gain: 0.005, offset: 0) { r, k in k == 89 ? gates[r]?.rho ?? 0.97 : 0.97 },
                        ])
        // 125 m gates: +2.5 m/s, one spike of +30 under the outbound gate (44.5–45 km slant).
        let high = Sweep(sourceIndex: 12, elevation: 0.4, rayCount: rays, binCount: 800, rangeStart: 0, rangeStep: 125,
                         azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true, startTime: t0.addingTimeInterval(115),
                         nyquistVelocity: 48, moments: [
                            .dealiasedVelocity: moment(.dealiasedVelocity, bins: 800, gain: 0.01, offset: -100) { r, k in
                                r == 155 && k == 357 ? 30 : moved && r == 155 && (362...369).contains(k) ? 7 : 2.5
                            },
                         ])
        let site = RadarSite(id: "fivih", name: "Vihti", latitude: 60.5562, longitude: 24.4956, height: 181)
        return RadarVolume(site: site, nominalTime: t0, sweeps: [low, high], beamWidthH: 1, beamWidthV: 1)
    }

    static func pick(_ volume: RadarVolume, ray: Int, bin: Int, velocity: Double) -> CoupletCaliper.GatePick {
        let slant = (Double(bin) + 0.5) * 500
        let ground = BeamGeometry.standard.groundDistance(range: slant, elevation: 0.7)
        let azimuth = Double(ray) + 0.5
        return CoupletCaliper.GatePick(ray: ray, bin: bin, velocity: velocity, azimuth: azimuth, range: slant,
                                       position: LatLon(volume.site).destination(azimuth: azimuth, distance: ground))
    }

    @Test func extremeGatesAndTheHighNyquistSweep() throws {
        let volume = Self.vihti()
        let outbound = Self.pick(volume, ray: 155, bin: 89, velocity: 7.1), inbound = Self.pick(volume, ray: 153, bin: 89, velocity: -1.3)
        let o = MCPToolbox.gateEcho(volume: volume, sweepIndex: 0, gate: outbound)
        let i = MCPToolbox.gateEcho(volume: volume, sweepIndex: 0, gate: inbound)
        #expect(abs((o.dbz ?? 0) - 26.5) < 0.3 && abs((o.rhohv ?? 0) - 0.89) < 0.01 && o.noise(minimumDBZ: 20) == nil)
        #expect(abs((i.dbz ?? 0) - 7.5) < 0.3 && abs((i.rhohv ?? 0) - 0.63) < 0.01 && i.noise(minimumDBZ: 20) != nil)

        let m = CoupletCaliper.Measurement(sweepIndex: 0, elevation: 0.7, outbound: outbound, inbound: inbound, deltaV: 8.4,
                                           rotationalVelocity: 4.2, separation: 1560, shear: 0.0054, range: 44_750,
                                           groundRange: 44_700, beamHeight: 850, beamWidthAcross: 780, gateToGate: false,
                                           sense: .cyclonic, resolution: 2, velocityQuantity: .dealiasedVelocity)
        let check = try #require(MCPToolbox.highNyquistCheck(volume: volume, sweepIndex: 0, measurement: m))
        #expect(check.sweepIndex == 1 && check.elevation == 0.4 && check.timeDifference == 95)
        // The median over the 500 m gate's four 125 m gates ignores the spike.
        #expect(check.outbound == 2.5 && check.inbound == 2.5, "\(check)")
        // 4.6 m/s apart is within NI 7.6: the same fold, a difference the sweeps' heights and times make.
        #expect(abs((check.outboundDifference ?? 0) + 4.6) < 0.01 && abs(check.limit - 7.6) < 0.01 && !check.disagrees)
        // One fold off (an outbound unfolded to +17.7 where the reference reads +2.5): a disagreement.
        var folded = m
        folded.outbound.velocity = 17.7
        #expect(MCPToolbox.highNyquistCheck(volume: volume, sweepIndex: 0, measurement: folded)?.disagrees == true)
        // The storm motion moves the extremes to where the later sweep saw them: the core reads +7 there, not +2.5.
        let movedVolume = Self.vihti(moved: true)
        #expect(MCPToolbox.highNyquistCheck(volume: movedVolume, sweepIndex: 0, measurement: m)?.outbound == 2.5, "not moved")
        let motion = WindVector(speed: 1000.0 / 95, heading: 155.5)
        let followed = try #require(MCPToolbox.highNyquistCheck(volume: movedVolume, sweepIndex: 0, measurement: m, motion: motion))
        #expect(followed.outbound == 7 && !followed.disagrees && abs(followed.moved - 1000) < 1, "\(followed)")
        // A couplet on the high-Nyquist sweep itself is not checked.
        var onHigh = m
        onHigh.sweepIndex = 1
        #expect(MCPToolbox.highNyquistCheck(volume: volume, sweepIndex: 1, measurement: onHigh) == nil)
    }

    /// The high-Nyquist verdict with the values find_couplets read (low sweep NI 7.6 m/s): more than NI apart at an
    /// extreme disagrees; smaller differences agree; no echo at an extreme on the reference, or gates moved more than
    /// 5 km by the storm motion, is not comparable.
    @Test func highNyquistVerdicts() {
        func check(low: (Double, Double), reference: (Double?, Double?), movedKm: Double) -> CoupletHighNyquistCheck {
            CoupletHighNyquistCheck(sweepIndex: 1, elevation: 0.4, elevationDifference: 0, timeDifference: 200,
                                    outbound: reference.0, inbound: reference.1, outboundDifference: reference.0.map { $0 - low.0 },
                                    inboundDifference: reference.1.map { $0 - low.1 }, moved: movedKm * 1000, nyquist: 7.6)
        }
        // Vihti 24 Aug 2023 13:50, 1.5°: the 2.0° sweep reads −4.6 where the outbound extreme is +4.7 (9.3 apart).
        #expect(check(low: (4.7, -8.5), reference: (-4.6, -6.3), movedKm: 0.4).verdict == "disagrees")
        // Utajärvi 21 Jun 2021 11:45, 0.3° (the caliper's 16.1 m/s couplet): +8.0 against +12.3, the inbound the same.
        #expect(check(low: (12.3, -19.9), reference: (8.0, -19.9), movedKm: 4.5).verdict == "agrees")
        // 11:30, 0.7°: the outbound extreme unfolded to +8.2 where the 0.4° sweep reads −12.5, one fold off.
        #expect(check(low: (8.2, -22.2), reference: (-12.5, -16.9), movedKm: 4.1).verdict == "disagrees")
        // Vihti 14:00, 0.7°: no echo at the inbound extreme on the 0.4° sweep.
        let noEcho = check(low: (7.1, -1.3), reference: (4.2, nil), movedKm: 0.9)
        #expect(noEcho.verdict == "not comparable: no echo at the inbound extreme on the reference sweep" && !noEcho.disagrees)
        // Moved beyond 5 km: not the same air, even one fold off.
        let far = check(low: (8.2, -22.2), reference: (-12.5, -16.9), movedKm: 5.6)
        #expect(far.verdict == "not comparable: the gates were moved 5.6 km with the storm" && !far.disagrees)
    }

    /// FMI removes echo it judges non-meteorological from DBZH (no data there): TH, the unfiltered reflectivity, is
    /// read instead. Kankaanpää 16 Aug 2026 13:35, 0.3°: the inbound extreme of the Vrot 7.6 m/s couplet has DBZH
    /// removed, TH −6.0 dBZ, RHOHV 0.39, SQI 0.05; it passed as echo before.
    @Test func removedReflectivityIsReadFromTH() {
        var volume = Self.vihti()
        volume.sweeps[0].moments[.dbzh] = Self.moment(.dbzh, bins: 200, gain: 0.5, offset: -32) { r, k in
            k == 89 && r == 153 ? .nan : k == 89 && r == 154 ? nil : 25
        }
        volume.sweeps[0].moments[.th] = Self.moment(.th, bins: 200, gain: 0.5, offset: -32) { r, k in k == 89 && r == 153 ? -6 : 25 }
        volume.sweeps[0].moments[.rhohv] = Self.moment(.rhohv, bins: 200, gain: 0.005, offset: 0) { r, k in k == 89 && r == 153 ? 0.39 : 0.97 }
        let removed = MCPToolbox.gateEcho(volume: volume, sweepIndex: 0, gate: Self.pick(volume, ray: 153, bin: 89, velocity: -11.7))
        #expect(removed.dbz == -6 && removed.noise(minimumDBZ: 20) == "-6.0 dBZ", "\(removed)")
        // Undetect in DBZH is no echo, whatever TH says; echo in DBZH is read from DBZH.
        #expect(MCPToolbox.gateEcho(volume: volume, sweepIndex: 0, gate: Self.pick(volume, ray: 154, bin: 89, velocity: 0)).dbz == -.infinity)
        #expect(MCPToolbox.gateEcho(volume: volume, sweepIndex: 0, gate: Self.pick(volume, ray: 155, bin: 89, velocity: 7.1)).dbz == 25)
    }

    /// KTLX, Moore 2013-05-20 20:08: the tornado couplet on the 0.5° Doppler cut keeps clear of the noise test (RHOHV
    /// from the surveillance cut at the same elevation, low in the debris but in strong echo) and, at NI 26 m/s, has
    /// no high-Nyquist check.
    /// Off the main actor: reading and dealiasing the whole volume takes about a minute in a debug build under the
    /// full suite, and every other test of this target (MainActor by default) waits for the main thread meanwhile.
    @Test(.timeLimit(.minutes(5))) func mooreTornadoCoupletIsNotNoise() async throws {
        let url = Self.fixtures.appendingPathComponent("nexrad/KTLX20130520_200811_V06.gz")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let (found, upper) = try await Task.detached(priority: .userInitiated) { () throws -> ([MCPCouplet], [MCPCouplet]) in
            let raw = try NEXRADReader.read(url: url)
            let volume = VelocityDealiaser.dealias(volume: raw).applied(to: raw)
            let lowest = try #require(volume.sweeps.firstIndex { $0.moments[.vradh] != nil })
            let cut24 = try #require(volume.sweeps.firstIndex { abs($0.elevation - 2.42) < 0.05 && $0.moments[.vradh] != nil })
            // The grid of the manual's search (35.33 N 97.49 W, 25 km), near the hook.
            let centres = MCPToolbox.coupletCentres(site: LatLon(volume.site), centre: LatLon(latitude: 35.33, longitude: -97.49),
                                                    radius: 25_000)
                .filter { $0.distanceAndAzimuth(to: LatLon(latitude: 35.31, longitude: -97.55)).distance < 9000 }
            let scan = { (s: Int) in
                MCPToolbox.scanCouplets(key: "ktlx", time: volume.nominalTime, volume: volume, sweeps: [s], centres: centres,
                                        minimumVrot: 20, minimumDBZ: 20).couplets
            }
            return (scan(lowest), scan(cut24))
        }.value
        // 2.4°: the tornado's cyclonic pair (−45.7/+25.5 m/s, Vrot 35.6) shares its inbound gate with a convergent pair
        // of Vrot 36.2 whose midpoint is weak echo. That pair, dropped for the weak echo, must not take the tornado with it.
        let tornado24 = try #require(upper.first { $0.measurement.sense == .cyclonic && $0.measurement.rotationalVelocity > 35 },
                                     "\(upper.map { ($0.measurement.sense, $0.measurement.rotationalVelocity) })")
        #expect(abs(tornado24.measurement.rotationalVelocity - 35.6) < 0.1)
        #expect(tornado24.measurement.inbound.ray == 265 && tornado24.measurement.inbound.bin == 96)
        #expect(!upper.contains { $0.measurement.sense == .convergent && $0.measurement.inbound.ray == 265 && $0.measurement.inbound.bin == 96 },
                "the weak-echo convergent pair is dropped")
        let tornado = try #require(found.filter { $0.measurement.sense == .cyclonic }.max { $0.measurement.rotationalVelocity < $1.measurement.rotationalVelocity })
        print(String(format: "[couplet noise] Moore 20:08: Vrot %.1f at %.3f %.3f; outbound %@ dBZ RHOHV %@, inbound %@ dBZ RHOHV %@",
                     tornado.measurement.rotationalVelocity, tornado.midpoint.latitude, tornado.midpoint.longitude,
                     String(describing: tornado.outboundEcho.dbz), String(describing: tornado.outboundEcho.rhohv),
                     String(describing: tornado.inboundEcho.dbz), String(describing: tornado.inboundEcho.rhohv)))
        #expect(tornado.measurement.rotationalVelocity > 35)
        #expect(tornado.outboundEcho.rhohv != nil && tornado.inboundEcho.rhohv != nil, "RHOHV from the surveillance cut")
        #expect(tornado.noiseGates(minimumDBZ: 20).isEmpty, "\(tornado.outboundEcho) \(tornado.inboundEcho)")
        #expect(tornado.highNyquist == nil)
    }
}
