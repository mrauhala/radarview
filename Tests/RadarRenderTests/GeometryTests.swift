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

    /// Regression: the probe gave a terrain-following sweep's heights from its placeholder elevation. Rays here
    /// rise from 0.5° to about 1.7° with azimuth; the heights follow the ray under the point.
    @Test func probeUsesTheRaysElevationOnATerrainFollowingSweep() throws {
        var sweep = Synthetic.sweep(rays: 360, bins: 500, rangeStart: 0, rangeStep: 500, elevation: 0.8)
        sweep.rayElevationStart = (0..<360).map { Float(0.5 + 1.2 * sin(Double($0) * .pi / 360)) }
        sweep.rayElevationStop = sweep.rayElevationStart
        #expect(sweep.isTerrainFollowing)
        let volume = Synthetic.volume([sweep])
        let lut = AzimuthLUT(azimuthStart: sweep.azimuthStart, azimuthStop: sweep.azimuthStop)
        let radar = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let g = BeamGeometry.standard
        let point = Sphere.destination(from: radar, bearing: 180.5, distance: 100_000)
        let sample = try #require(PolarSampler.sample(volume: volume, sweepIndex: 0, lut: lut, at: point))
        let ray = try #require(sample.ray), slant = try #require(sample.slantRange)
        let e = sweep.rayElevation(ray)
        #expect(e > 1.6 && sample.terrainFollowing && sample.beamElevation == e)
        let centre = try #require(sample.beamCentreHeight)
        #expect(abs(centre - (volume.site.height + g.heightAboveAntenna(range: slant, elevation: e))) < 1e-6)
        #expect(centre - (volume.site.height + g.heightAboveAntenna(range: slant, elevation: 0.8)) > 1000)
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

/// Regression: a layer "mean" (MAX/slab operator and the multi-radar method) was captioned "mean" with nothing to
/// say what it averages. One radar's mean averages the echo gates' values (dB for reflectivity; undetect gates are
/// left out), and a composite mean averages reflectivity in linear Z across radars: the captions say so now.
@Suite struct LayerMeanTitleTests {
    @Test func meanSaysWhatItAverages() {
        let site = RadarSite(id: "t", name: "T", latitude: 60, longitude: 25, height: 0)
        let rays = 360, bins = 400
        func sweep(_ i: Int, _ elevation: Double, code: UInt16) -> Sweep {
            let plane = PlaneBuffer(rays: rays, bins: bins) { $0.update(repeating: code) }
            let m = Moment(quantity: .dbzh, sourceName: "DBZH", encoding: MomentEncoding(gain: 0.5, offset: -32),
                           sourceEncoding: SourceEncoding(dataType: "uint8", gain: 0.5, offset: -32, nodata: 255, undetect: 0),
                           plane: plane)
            return Sweep(sourceIndex: i + 1, elevation: elevation, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: 250,
                         azimuthStart: (0..<rays).map { Float($0) }, azimuthStop: (0..<rays).map { Float($0 + 1) },
                         hasMeasuredAzimuths: true, moments: [.dbzh: m])
        }
        // One 45 dBZ sweep under four with no echo: the mean of the echo gates is 45, not lowered by the undetects.
        let volume = RadarVolume(site: site, nominalTime: Date(),
                                 sweeps: [sweep(0, 0.5, code: 154), sweep(1, 2, code: 0), sweep(2, 4, code: 0),
                                          sweep(3, 6, code: 0), sweep(4, 8, code: 0)],
                                 beamWidthH: 1, beamWidthV: 1)
        let mean = VolumeSamplerReference(volume: volume, quantity: .dbzh)
            .layer(groundDistance: 40_000, azimuth: 45, bottom: 0, top: 12_000, operator: .mean)
        #expect(mean.state == .value && abs((mean.value ?? 0) - 45) < 0.01)
        #expect(VolumeOperator.mean.title(for: .dbzh) == "dB mean of echo gates")
        #expect(VolumeOperator.mean.title(for: .rhohv) == "mean of echo gates")
        #expect(VolumeOperator.max.title(for: .dbzh) == VolumeOperator.max.title)
        #expect(CompositeMethod.mean.title(for: .dbzh) == "linear-Z mean across radars")
        #expect(CompositeMethod.mean.title(for: .dbzh, pointProduct: false) == "mean across radars")
        #expect(CompositeMethod.mean.title(for: .rhohv) == "mean across radars")
    }
}
