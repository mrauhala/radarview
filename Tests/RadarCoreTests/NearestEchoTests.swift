import Foundation
import RadarCore
import Testing

/// column_history's nearest echo (`NearestEcho`): the gate at or above a threshold nearest to a point, on the lowest
/// 500 m sweep by default, point targets left out.
@Suite("Nearest echo")
struct NearestEchoTests {
    @Test func rainDiscNorthOfThePoint() throws {
        // Rain of 45 dBZ within 6 km of (0, 40 km) on 0.5° and 1.5° 500 m sweeps and a 0.4° 125 m sweep.
        let volume = PointTargetTests.shipVolume(rain: 45, spot: 45)
        let site = LatLon(volume.site)
        let point = site.destination(azimuth: 0, distance: 20_000)
        // Default: the lowest 500 m sweep, not the lower 125 m one.
        let s = try #require(NearestEcho.sweep(volume))
        #expect(volume.sweeps[s].elevation == 0.5 && volume.sweeps[s].rangeStep == 500)
        let r = try #require(NearestEcho.search(volume: volume, sweep: s, point: point, threshold: 35))
        // The disc's near edge is 34 km from the radar: 14 km north of the point, to within half a gate.
        #expect(abs(r.distance - 14_000) <= 300, "\(r.distance)")
        #expect(abs(remainder(r.bearing, 360)) < 2, "\(r.bearing)")
        #expect(!r.isAtPoint && r.gateLength == 500 && abs(r.value - 45) < 0.6)
        // Asked for 0.4°: the 125 m sweep.
        let short = try #require(NearestEcho.sweep(volume, elevation: 0.4))
        #expect(volume.sweeps[short].rangeStep == 125)
        // Nothing that strong: nil.
        #expect(NearestEcho.search(volume: volume, sweep: s, point: point, threshold: 50).map(\.value) == nil)
        // In the rain: at the point.
        let inside = try #require(NearestEcho.search(volume: volume, sweep: s, point: site.destination(azimuth: 0, distance: 40_000), threshold: 35))
        #expect(inside.isAtPoint && inside.distance < 450, "\(inside.distance)")
    }

    @Test func shipLeftOutHailCoreKept() throws {
        // A one-gate 62 dBZ spot with RHOHV 0.7 (a ship) in 40 dBZ rain is not echo ≥ 50; a 3 × 5 gate hail core is.
        for hail in [false, true] {
            let volume = PointTargetTests.dualPolVolume(hailCore: hail)
            let point = LatLon(volume.site).destination(azimuth: 90, distance: 20_000)
            let s = try #require(NearestEcho.sweep(volume))
            let r = NearestEcho.search(volume: volume, sweep: s, point: point, threshold: 50)
            if hail {
                let r = try #require(r)
                #expect(abs(r.value - 62) < 0.6 && r.pointTargetsNearer == 0)
            } else {
                #expect(r.map(\.value) == nil)
                // Without the filter the ship would be the answer.
                #expect(NearestEcho.search(volume: volume, sweep: s, point: point, threshold: 50, pointTargets: false) != nil)
            }
        }
    }
}
