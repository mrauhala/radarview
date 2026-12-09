import Foundation
import Testing
@testable import RadarRender

@Suite struct AzimuthLUTTests {
    @Test func uniformRays() {
        let az = Synthetic.uniformAzimuths(rays: 360)
        let lut = AzimuthLUT(azimuthStart: az.start, azimuthStop: az.stop)
        #expect(lut.ray(atAzimuth: 0.0) == 0)
        #expect(lut.ray(atAzimuth: 0.5) == 0)
        #expect(lut.ray(atAzimuth: 1.0) == 1)
        #expect(lut.ray(atAzimuth: 179.99) == 179)
        #expect(lut.ray(atAzimuth: 359.99) == 359)
        #expect(lut.rays[10].x == 10.5)
        #expect(lut.rays[10].y == 11 && lut.rays[10].z == 9)
        #expect(lut.rays[359].y == 0 && lut.rays[0].z == 359)
    }

    @Test func halfDegreeRays() {
        let az = Synthetic.uniformAzimuths(rays: 720)
        let lut = AzimuthLUT(azimuthStart: az.start, azimuthStop: az.stop)
        for k in stride(from: 0, to: 720, by: 7) {
            let centre = Double(k) * 0.5 + 0.25
            #expect(lut.ray(atAzimuth: centre) == k)
        }
        #expect(lut.ray(atAzimuth: 0.49) == 0)
        #expect(lut.ray(atAzimuth: 0.51) == 1)
    }

    @Test func rayWrappingThroughNorth() {
        // Rays offset by half a degree: ray 0 spans 359.5 … 0.5.
        let az = Synthetic.uniformAzimuths(rays: 360, offset: -0.5)
        #expect(az.start[0] == 359.5 && az.stop[0] == 0.5)
        let lut = AzimuthLUT(azimuthStart: az.start, azimuthStop: az.stop)
        #expect(lut.ray(atAzimuth: 359.6) == 0)
        #expect(lut.ray(atAzimuth: 0.0) == 0)
        #expect(lut.ray(atAzimuth: 0.4) == 0)
        #expect(lut.ray(atAzimuth: 0.6) == 1)
        #expect(lut.ray(atAzimuth: 359.4) == 359)
        #expect(abs(lut.rays[0].x - 0) < 1e-4 || abs(lut.rays[0].x - 360) < 1e-4)
    }

    @Test func nonUniformEdgesAreExact() {
        // Antenna speed varies: widths alternate 0.8° and 1.2°, contiguous.
        var start: [Float] = [], stop: [Float] = []
        var a: Float = 0.3
        for k in 0..<360 {
            let w: Float = k % 2 == 0 ? 0.8 : 1.2
            start.append(Synthetic.wrap(a)); a += w; stop.append(Synthetic.wrap(a))
        }
        let lut = AzimuthLUT(azimuthStart: start, azimuthStop: stop)
        for k in 1..<359 {
            let edge = Double(start[k])
            #expect(lut.ray(atAzimuth: edge - 0.01) == k - 1, "just before ray \(k)")
            #expect(lut.ray(atAzimuth: edge + 0.01) == k, "just after ray \(k)")
        }
        // The wrap: ray 359 ends at 360.3 → 0.3.
        #expect(lut.ray(atAzimuth: 0.29) == 359)
        #expect(lut.ray(atAzimuth: 0.31) == 0)
    }

    @Test func smallGapsAndOverlapsShareTheMidpoint() {
        // Ray 0: 10.00 – 11.02, ray 1: 10.98 – 12.00 (overlap 0.04°): boundary at 11.00.
        var az = Synthetic.uniformAzimuths(rays: 360)
        az.stop[10] = 11.02
        az.start[11] = 10.98
        let lut = AzimuthLUT(azimuthStart: az.start, azimuthStop: az.stop)
        #expect(lut.ray(atAzimuth: 10.99) == 10)
        #expect(lut.ray(atAzimuth: 11.01) == 11)
    }

    @Test func staggeredRaysWithAntennaTravelAreContiguous() {
        // FMI staggered-PRF sweep: rays alternately 0.93° and 0.68° wide on a 1° grid, ~0.32° and ~0.03°
        // of antenna travel between them. No gaps; boundaries midway.
        let start = (0..<360).map { k in Float(k) + (k % 2 == 0 ? -0.406 : -0.149) }
        let stop = (0..<360).map { k in Float(k) + (k % 2 == 0 ? 0.527 : 0.533) }
        let lut = AzimuthLUT(azimuthStart: start.map { $0 < 0 ? $0 + 360 : $0 }, azimuthStop: stop)
        for k in 0..<360 {
            #expect(lut.ray(atAzimuth: Double(k) + 0.05) == k)
        }
        #expect(lut.ray(atAzimuth: 0.68) == 0, "first half of the 0.527–0.851° travel belongs to ray 0")
        #expect(lut.ray(atAzimuth: 0.70) == 1)
        #expect(lut.cells.allSatisfy { $0.x != AzimuthLUT.noRay && $0.y != AzimuthLUT.noRay })
    }

    @Test func singleMissingRayIsAGap() {
        let az = Synthetic.uniformAzimuths(rays: 360)
        // Ray 50 absent from the file: 359 rays with a 1° hole.
        let start = az.start.enumerated().filter { $0.offset != 50 }.map(\.element)
        let stop = az.stop.enumerated().filter { $0.offset != 50 }.map(\.element)
        let lut = AzimuthLUT(azimuthStart: start, azimuthStop: stop)
        #expect(lut.ray(atAzimuth: 50.5) == nil)
        #expect(lut.ray(atAzimuth: 49.5) == 49)
        #expect(lut.ray(atAzimuth: 51.5) == 50)
    }

    @Test func missingRaysLeaveAGap() {
        // A 90° sector scan.
        let start = (0..<90).map { Float($0) + 45 }
        let stop = start.map { $0 + 1 }
        let lut = AzimuthLUT(azimuthStart: start, azimuthStop: stop)
        #expect(lut.ray(atAzimuth: 44.9) == nil)
        #expect(lut.ray(atAzimuth: 45.1) == 0)
        #expect(lut.ray(atAzimuth: 134.9) == 89)
        #expect(lut.ray(atAzimuth: 135.1) == nil)
        #expect(lut.ray(atAzimuth: 300) == nil)
        #expect(lut.rays[89].y == -1, "no neighbour across the gap")
        #expect(lut.rays[0].z == -1)
    }

    @Test func unsortedRayOrderAndFirstRayIndex() {
        // Rays stored starting at azimuth 200° (a1gate-style rotation of the order).
        let base = Synthetic.uniformAzimuths(rays: 360)
        let start = (0..<360).map { base.start[($0 + 200) % 360] }
        let stop = (0..<360).map { base.stop[($0 + 200) % 360] }
        let lut = AzimuthLUT(azimuthStart: start, azimuthStop: stop)
        #expect(lut.ray(atAzimuth: 200.5) == 0)
        #expect(lut.ray(atAzimuth: 0.5) == 160)
    }
}
