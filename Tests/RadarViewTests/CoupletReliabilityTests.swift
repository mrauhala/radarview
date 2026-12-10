import Foundation
@testable import RadarCore
import Testing
@testable import RadarView

/// find_couplets reliability: "moderate" needs a supporting couplet (same sense within 6 km on another sweep or
/// in another volume within ±15 min, at least half the ΔV/2, extremes not suspected dual-PRF errors). Kuopio,
/// 28 June 2009: a 33.4 m/s "couplet" at 14:50 on the 2.0° 250 m sweep (a block of dual-PRF unfolding errors) had
/// weak cyclonic couplets near it in other volumes and was rated moderate.
@Suite struct CoupletReliabilityTests {
    static let t0 = Date(timeIntervalSince1970: 1_246_200_600)   // 2009-06-28 14:50 UTC
    static let site = LatLon(latitude: 62.86, longitude: 27.38)

    static func couplet(_ key: String, minutes: Double, sweep: Int, vrot: Double, km: Double = 0,
                        suspect: Bool = false) -> MCPCouplet {
        let p = site.point(x: 40_000 + km * 1000, y: 40_000)
        let gate = CoupletCaliper.GatePick(ray: 45, bin: 200, velocity: vrot, azimuth: 45, range: 57_000, position: p)
        let m = CoupletCaliper.Measurement(sweepIndex: sweep, elevation: 2, outbound: gate, inbound: gate, deltaV: 2 * vrot,
                                           rotationalVelocity: vrot, separation: 2000, shear: vrot / 1000, range: 57_000,
                                           groundRange: 57_000, beamHeight: 2000, beamWidthAcross: 1000, gateToGate: false,
                                           sense: .cyclonic, resolution: 2, velocityQuantity: .dealiasedVelocity)
        var c = MCPCouplet(key: key, time: t0.addingTimeInterval(minutes * 60), measurement: m, midpoint: p, reflectivity: 30)
        if suspect {
            c.outboundCheck = CoupletCaliper.PeakCheck(background: 1.8, deviation: 31.6, dualPRFStep: 31.9, gates: 200)
        }
        return c
    }

    @Test func strongSuspectNeedsComparableSupport() {
        let spike = Self.couplet("1450", minutes: 0, sweep: 7, vrot: 33.4, suspect: true)
        let weakLater = Self.couplet("1505", minutes: 15, sweep: 2, vrot: 9, km: 2)
        let weakBelow = Self.couplet("1450", minutes: 0, sweep: 2, vrot: 9, km: 1)
        var found = [spike, weakLater, weakBelow]
        // Weak same-sense couplets around it count as continuity, not as support.
        #expect(MCPToolbox.continuity(spike, among: found)
                == CoupletContinuity(volumes: 1, sweeps: 1, supportingVolumes: 0, supportingSweeps: 0))
        // A comparable couplet that is itself one unfolding step off its surroundings does not support it either.
        found.append(Self.couplet("1445", minutes: -5, sweep: 6, vrot: 20, km: 1, suspect: true))
        #expect(MCPToolbox.continuity(spike, among: found).supporting == 0)
        // Nor does one on a 125 m dual-PRF sweep, whose velocity is noisy: the 16.9 m/s pair 5.9 km away on the 14:55
        // 2.0° 125 m sweep, which rated the spike moderate once pairs of other senses no longer hid it.
        var noisy = Self.couplet("1455", minutes: 5, sweep: 8, vrot: 16.9, km: 5.9)
        noisy.noisySweep = true
        found.append(noisy)
        #expect(MCPToolbox.continuity(spike, among: found) == CoupletContinuity(volumes: 3, sweeps: 1, supportingVolumes: 0, supportingSweeps: 0))
        // A comparable, unsuspected one does.
        found.append(Self.couplet("1455", minutes: 5, sweep: 1, vrot: 18, km: -2))
        #expect(MCPToolbox.continuity(spike, among: found).supportingVolumes == 1)
        // The weak couplets support each other (half of 9 m/s), but not through the suspect spike.
        let later = MCPToolbox.continuity(weakLater, among: [spike, weakLater, weakBelow])
        #expect(later.volumes == 1 && later.supportingVolumes == 1)
        // Too far (7 km) or too late (20 min): neither continuity nor support.
        let far = [spike, Self.couplet("1455", minutes: 5, sweep: 1, vrot: 30, km: 7), Self.couplet("1510", minutes: 20, sweep: 1, vrot: 30)]
        #expect(MCPToolbox.continuity(spike, among: far) == CoupletContinuity())
    }
}
