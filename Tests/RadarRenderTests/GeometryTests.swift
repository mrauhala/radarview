import Foundation
import RadarModel
import Testing
@testable import RadarRender

@Suite struct GeometryTests {
    let helsinki = GeoPoint(latitude: 60.1699, longitude: 24.9384)

    @Test func distanceAndBearing() {
        let north = Sphere.destination(from: helsinki, bearing: 0, distance: 100_000)
        let r = Sphere.distanceAndBearing(from: helsinki, to: north)
        #expect(abs(r.distance - 100_000) < 1e-6)
        #expect(abs(r.bearing) < 1e-9 || abs(r.bearing - 360) < 1e-9)
        let east = Sphere.distanceAndBearing(from: helsinki, to: Sphere.destination(from: helsinki, bearing: 90, distance: 250_000))
        #expect(abs(east.distance - 250_000) < 1e-6 && abs(east.bearing - 90) < 1e-9)
    }

    @Test func projectionRoundTripAndEquidistance() {
        let camera = Camera(centre: helsinki, metresPerPixel: 100)
        for bearing in stride(from: 0.0, to: 360, by: 37) {
            let p = Sphere.destination(from: helsinki, bearing: bearing, distance: 180_000)
            let xy = camera.project(p)
            #expect(abs((xy.x * xy.x + xy.y * xy.y).squareRoot() - 180_000) < 1e-6, "equidistant from the centre")
            let back = camera.unproject(xy)
            #expect(abs(back.latitude - p.latitude) < 1e-10 && abs(back.longitude - p.longitude) < 1e-10)
        }
        // North up, east right.
        let px = camera.pixel(for: Sphere.destination(from: helsinki, bearing: 90, distance: 10_000), centrePixel: SIMD2(500, 500))
        #expect(abs(px.x - 600) < 1e-6 && abs(px.y - 500) < 1e-6)
        let pn = camera.pixel(for: Sphere.destination(from: helsinki, bearing: 0, distance: 10_000), centrePixel: SIMD2(500, 500))
        #expect(abs(pn.x - 500) < 1e-6 && abs(pn.y - 400) < 1e-6)
    }

    @Test func zoomKeepsThePointUnderThePointer() {
        let camera = Camera(centre: helsinki, metresPerPixel: 500)
        let centre = SIMD2<Double>(800, 600)
        let pointer = SIMD2<Double>(1300, 200)
        let anchor = camera.geoPoint(atPixel: pointer, centrePixel: centre)
        let zoomed = camera.zoomed(by: 7.3, aboutPixel: pointer, centrePixel: centre)
        let after = zoomed.pixel(for: anchor, centrePixel: centre)
        #expect(abs(after.x - pointer.x) < 1e-3 && abs(after.y - pointer.y) < 1e-3)
        #expect(abs(zoomed.metresPerPixel - 500 / 7.3) < 1e-9)
    }

    @Test func probeMatchesBeamGeometry() throws {
        let sweep = Synthetic.sweep(rays: 360, bins: 500, rangeStart: 0, rangeStep: 500, elevation: 2)
        let volume = Synthetic.volume([sweep])
        let lut = AzimuthLUT(azimuthStart: sweep.azimuthStart, azimuthStop: sweep.azimuthStop)
        let radar = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let g = BeamGeometry.standard
        let slant = 100_250.0
        let s = g.groundDistance(range: slant, elevation: 2)
        let point = Sphere.destination(from: radar, bearing: 123.45, distance: s)
        let sample = try #require(PolarSampler.sample(volume: volume, sweepIndex: 0, lut: lut, at: point))
        #expect(sample.ray == 123)
        #expect(sample.bin == 200)
        #expect(abs((sample.slantRange ?? 0) - slant) < 1e-3)
        #expect(abs(sample.azimuth - 123.45) < 1e-9)
        let centre = try #require(sample.beamCentreHeight)
        #expect(abs(centre - (200 + g.heightAboveAntenna(range: slant, elevation: 2))) < 1e-6)
        #expect((sample.beamBottomHeight ?? 0) < centre && centre < (sample.beamTopHeight ?? 0))
        #expect(sample.values.first?.code == Synthetic.code(ray: 123, bin: 200))
    }
}
