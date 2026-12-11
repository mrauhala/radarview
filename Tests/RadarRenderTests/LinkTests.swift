import Foundation
import RadarModel
import Testing
@testable import RadarRender

@Suite struct LinkTests {
    static func sweep(_ index: Int, elevation: Double, step: Double, nyquist: Double?, _ quantities: [Quantity]) -> Sweep {
        let rays = 36, bins = 20
        let az = Synthetic.uniformAzimuths(rays: rays)
        var moments: [Quantity: Moment] = [:]
        for q in quantities {
            moments[q] = Synthetic.moment(q, plane: Synthetic.plane(rays: rays, bins: bins, fill: Synthetic.code))
        }
        return Sweep(sourceIndex: index, elevation: elevation, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: step,
                     azimuthStart: az.start, azimuthStop: az.stop, hasMeasuredAzimuths: true, nyquistVelocity: nyquist,
                     moments: moments)
    }

    /// FMI-like: low-PRF reflectivity sweeps and Doppler sweeps share elevations; a birdbath scan on top.
    static let fmi: RadarVolume = {
        let all: [Quantity] = [.dbzh, .vradh, .zdr]
        return Synthetic.volume([
            sweep(1, elevation: 0.3, step: 500, nyquist: 7.6, all),     // 0
            sweep(2, elevation: 0.7, step: 500, nyquist: 7.6, all),     // 1  low PRF
            sweep(3, elevation: 1.5, step: 500, nyquist: 7.6, all),     // 2
            sweep(7, elevation: 0.7, step: 250, nyquist: 32.1, all),    // 3  Doppler
            sweep(8, elevation: 2.0, step: 250, nyquist: 40.1, all),    // 4  Doppler
            sweep(9, elevation: 90, step: 250, nyquist: 40.1, [.dbzh, .zdr]),  // 5  birdbath
        ])
    }()

    @Test func birdbathIsNotAPPI() {
        #expect(SweepMatching.birdbathSweeps(Self.fmi) == [5])
        let order = SweepMatching.ppiOrder(Self.fmi, quantity: .zdr)
        #expect(!order.contains(5))
        #expect(order.map { Self.fmi.sweeps[$0].elevation } == order.map { Self.fmi.sweeps[$0].elevation }.sorted())
        // A quantity only in the birdbath scan has no PPI sweep.
        let only = Synthetic.volume([Self.sweep(1, elevation: 90, step: 250, nyquist: nil, [.zdr])])
        #expect(SweepMatching.match(in: only, quantity: .zdr, like: nil) == nil)
    }

    @Test func velocityTakesTheDopplerSweepAtTheSameElevation() {
        let lowPRF = Self.fmi.sweeps[1]
        #expect(SweepMatching.match(in: Self.fmi, quantity: .vradh, like: lowPRF) == 3, "highest Nyquist at 0.7°")
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: lowPRF) == 1, "the same sweep for reflectivity")
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: Self.fmi.sweeps[3]) == 3)
        // Without a reference: the lowest elevation.
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: nil) == 0)
    }

    /// FMI's 0.4° 125 m dual-PRF sweep (Nyquist 48 m/s) lies within 0.1° of the 0.5° 500 m one: a viewport on 0.5°
    /// stays there when the time steps (render_animation showed 0.4° 125 m for a view asking 0.5°), and one on 0.4°
    /// stays on 0.4°.
    @Test func nearestOfTheSameElevationsStays() {
        let all: [Quantity] = [.dbzh, .vradh]
        let uto = Synthetic.volume([
            Self.sweep(1, elevation: 0.5, step: 500, nyquist: 16, all),     // 0
            Self.sweep(2, elevation: 0.7, step: 500, nyquist: 16, all),     // 1
            Self.sweep(13, elevation: 0.4, step: 125, nyquist: 48, all),    // 2
        ])
        #expect(SweepMatching.match(in: uto, quantity: .vradh, like: uto.sweeps[0]) == 0)
        #expect(SweepMatching.match(in: uto, quantity: .vradh, like: uto.sweeps[2]) == 2)
        #expect(SweepMatching.match(in: uto, quantity: .dbzh, like: uto.sweeps[0]) == 0)
        // Halfway between: both are the nearest, and velocity takes the higher Nyquist.
        let between = Self.sweep(99, elevation: 0.45, step: 250, nyquist: 8, all)
        #expect(SweepMatching.match(in: uto, quantity: .vradh, like: between) == 2)
    }

    @Test func nearestElevationWhenNoneMatches() {
        let reference = Self.sweep(99, elevation: 1.8, step: 250, nyquist: nil, [.dbzh])
        // 1.5° (500 m) and 2.0° (250 m): 2.0 is nearer.
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: reference) == 4)
        let tie = Self.sweep(99, elevation: 1.75, step: 250, nyquist: nil, [.dbzh])
        // Equidistant: the same gate spacing (250 m) wins.
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: tie) == 4)
        let tie500 = Self.sweep(99, elevation: 1.75, step: 500, nyquist: nil, [.dbzh])
        #expect(SweepMatching.match(in: Self.fmi, quantity: .dbzh, like: tie500) == 2)
    }

    @Test func linkedElevationMovesEveryPPI() {
        let kinds: [ViewportContentKind] = [.ppi, .ppi, .ppi, .verticalSection]
        let volumes: [RadarVolume?] = [Self.fmi, Self.fmi, Self.fmi, Self.fmi]
        let quantities: [Quantity?] = [.dbzh, .vradh, .zdr, .dbzh]
        let result = LinkLogic.sweeps([0, 0, 0, nil], volumes: volumes, quantities: quantities, kinds: kinds, source: 0,
                                      newSweep: 1, links: .all)
        #expect(result == [1, 3, 1, nil])
        let unlinked = LinkLogic.sweeps([0, 0, 0, nil], volumes: volumes, quantities: quantities, kinds: kinds, source: 0,
                                        newSweep: 1, links: [.camera, .time])
        #expect(unlinked == [1, 0, 0, nil])
    }

    @Test func linkedCamerasFollowOnPlanViewsOnly() {
        let a = Camera(centre: GeoPoint(latitude: 60, longitude: 25), metresPerPixel: 300)
        let b = Camera(centre: GeoPoint(latitude: 61, longitude: 24), metresPerPixel: 120)
        let kinds: [ViewportContentKind] = [.ppi, .cappi, .verticalSection, .max]
        let linked = LinkLogic.cameras([a, a, a, a], kinds: kinds, source: 1, camera: b, links: .all)
        #expect(linked == [b, b, a, b])
        let unlinked = LinkLogic.cameras([a, a, a, a], kinds: kinds, source: 0, camera: b, links: [.time])
        #expect(unlinked == [b, a, a, a])
    }

    @Test func linkedTime() {
        #expect(LinkLogic.times(["t1", "t1", nil], source: 1, key: "t2", links: .all) == ["t2", "t2", "t2"])
        #expect(LinkLogic.times(["t1", "t1", nil], source: 1, key: "t2", links: [.camera]) == ["t1", "t2", nil])
    }
}
