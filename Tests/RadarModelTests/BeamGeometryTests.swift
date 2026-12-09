import Testing
@testable import RadarModel

@Test func beamHeightMatchesReferenceTable() {
    // 0.3° beam: about 1.1 km at 100 km and 5.0 km at 250 km (4/3 earth).
    let g = BeamGeometry.standard
    #expect(abs(g.heightAboveAntenna(range: 100_000, elevation: 0.3) - 1_112) < 15)
    #expect(abs(g.heightAboveAntenna(range: 250_000, elevation: 0.3) - 4_985) < 40)
}

@Test func slantRangeInvertsGroundDistance() {
    let g = BeamGeometry.standard
    for elevation in [0.0, 0.3, 2.0, 8.0, 25.0, 45.0] {
        for range in [1_000.0, 50_000, 150_000, 250_000] {
            let s = g.groundDistance(range: range, elevation: elevation)
            let back = g.slantRange(groundDistance: s, elevation: elevation)
            #expect(back != nil && abs(back! - range) < 0.01)
        }
    }
}
