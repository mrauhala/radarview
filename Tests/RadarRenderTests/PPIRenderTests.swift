import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// Renders synthetic sweeps on the GPU and compares every pixel with the double-precision CPU reference.
@Suite(.serialized) struct PPIRenderTests {
    static let context: RenderContext? = try? RenderContext()

    struct Comparison: CustomStringConvertible {
        var checked = 0
        var skipped = 0
        var mismatches: [String] = []
        var statesSeen: [GateState: Int] = [:]
        /// Largest distance (m) from an edge of any mismatching pixel: the GPU's worst geometric error.
        var worstEdgeDistance = 0.0
        var description: String {
            "checked \(checked), skipped \(skipped) near edges, mismatches \(mismatches.count), worst \(String(format: "%.3f", worstEdgeDistance)) m \(mismatches.prefix(3))"
        }
    }

    /// Nearest-boundary distance in degrees (sorted boundaries, circular).
    static func angularDistance(_ azimuth: Double, boundaries: [Double]) -> Double {
        guard !boundaries.isEmpty else { return .infinity }
        var lo = 0, hi = boundaries.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if boundaries[mid] < azimuth { lo = mid + 1 } else { hi = mid }
        }
        var best = Double.infinity
        for i in [lo - 1, lo, 0, boundaries.count - 1] where boundaries.indices.contains(i) {
            var d = abs(azimuth - boundaries[i])
            d = min(d, 360 - d)
            best = min(best, d)
        }
        return best
    }

    /// GPU gate lookup vs `PolarSampler` for every pixel, skipping pixels within `tolerance` metres of an edge.
    static func compare(_ volume: RadarVolume, sweep index: Int = 0, quantity: Quantity = .dbzh, camera: Camera,
                        width: Int, height: Int, tolerance: Double) throws -> Comparison {
        let context = try #require(Self.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let gpuVolume = try GPUVolume.upload(volume, context: context)
        let sweep = volume.sweeps[index]
        let layer = PPILayer(volume: gpuVolume, sweepIndex: index, quantity: quantity,
                             scale: ColorScales.scale(for: quantity))
        let pixels = try renderer.renderGateIndices(layer, camera: camera, width: width, height: height)
        let lut = gpuVolume.sweeps[index].lut
        let boundaries = lut.boundaries
        let plane = try #require(sweep.moments[quantity]).plane
        let centre = SIMD2(Double(width) / 2, Double(height) / 2)
        var result = Comparison()
        for y in 0..<height {
            for x in 0..<width {
                let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5), centrePixel: centre)
                let polar = PolarSampler.polar(of: point, from: volume.site)
                let located = PolarSampler.locate(groundRange: polar.groundRange, azimuth: polar.azimuth, sweep: sweep, lut: lut)
                // Skip pixels whose centre is within `tolerance` of a bin edge or a ray edge.
                if let bp = located.binPosition, abs(bp - bp.rounded()) * sweep.rangeStep < tolerance {
                    result.skipped += 1; continue
                }
                let angular = angularDistance(polar.azimuth, boundaries: boundaries) * .pi / 180 * polar.groundRange
                if located.state != .outside, angular < tolerance {
                    result.skipped += 1; continue
                }
                var expected = SIMD4<UInt32>(UInt32(located.state.rawValue), .max, .max, 0)
                if located.state == .noRay, let bin = located.bin { expected.z = UInt32(bin) }
                if located.state == .value, let ray = located.ray, let bin = located.bin {
                    let code = plane[ray, bin]
                    let state = PolarSampler.state(of: code, encoding: sweep.moments[quantity]?.encoding)
                    expected = SIMD4(UInt32(state.rawValue), UInt32(ray), UInt32(bin), UInt32(code))
                }
                let got = pixels[y * width + x]
                result.checked += 1
                if got != expected {
                    let binEdge = located.binPosition.map { abs($0 - $0.rounded()) * sweep.rangeStep } ?? .infinity
                    result.worstEdgeDistance = max(result.worstEdgeDistance, min(binEdge, angular))
                }
                result.statesSeen[GateState(rawValue: Int32(expected.x)) ?? .outside, default: 0] += 1
                if got != expected, result.mismatches.count < 50 {
                    result.mismatches.append("(\(x),\(y)) expected \(expected) got \(got) az \(polar.azimuth) s \(polar.groundRange)")
                } else if got != expected {
                    result.mismatches.append("")
                }
            }
        }
        return result
    }

    static func cameraOnRadar(_ volume: RadarVolume, metresPerPixel: Double) -> Camera {
        Camera(centre: GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude), metresPerPixel: metresPerPixel)
    }

    @Test func nearestLookupMatchesReference() throws {
        let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 500, rangeStart: 0, rangeStep: 500)])
        let r = try Self.compare(volume, camera: Self.cameraOnRadar(volume, metresPerPixel: 1100), width: 480, height: 480,
                                 tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        #expect(r.checked > 200_000)
        #expect((r.statesSeen[.value] ?? 0) > 100_000 && (r.statesSeen[.outside] ?? 0) > 10_000)
    }

    @Test func coveragePolygonWhenTheRadarIsOffCentre() throws {
        // Camera 330 km east of a 250 km radar: the draw is the circumscribed polygon, not the viewport.
        let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 500, rangeStart: 0, rangeStep: 500)])
        let site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let camera = Camera(centre: Sphere.destination(from: site, bearing: 90, distance: 330_000), metresPerPixel: 1000)
        let r = try Self.compare(volume, camera: camera, width: 512, height: 512, tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        #expect((r.statesSeen[.value] ?? 0) > 30_000 && (r.statesSeen[.outside] ?? 0) > 100_000)
        // Far away: nothing drawn at all.
        var count = 0
        var vertices = [SIMD2<Float>](repeating: .zero, count: Renderer.coverageCapacity)
        let far = Camera(centre: Sphere.destination(from: site, bearing: 90, distance: 2_000_000), metresPerPixel: 1000)
        vertices.withUnsafeMutableBufferPointer { buffer in
            if let base = buffer.baseAddress {
                count = Renderer.writeCoverage(site: site, sweep: volume.sweeps[0], camera: far, centrePixel: SIMD2(256, 256),
                                               clip: CGRect(x: 0, y: 0, width: 512, height: 512), into: base)
            }
        }
        #expect(count == 0)
    }

    @Test func nonUniformAzimuthsAndNorthWrap() throws {
        // Jittered widths, ray 0 wraps through north (starts at 359.6°), rays stored from azimuth ~200°.
        var start: [Float] = [], stop: [Float] = []
        var a: Float = 359.6
        for k in 0..<360 {
            let w: Float = 1 + 0.15 * sin(Float(k) * 0.7)
            start.append(Synthetic.wrap(a)); a += w; stop.append(Synthetic.wrap(a))
        }
        let scale: Float = 360 / (a - 359.6)   // make the widths sum to 360°
        a = 359.6
        for k in 0..<360 {
            let w = (stop[k] - start[k] + (stop[k] < start[k] ? 360 : 0)) * scale
            start[k] = Synthetic.wrap(a); a += w; stop[k] = Synthetic.wrap(a)
        }
        let rotated = (0..<360).map { ($0 + 200) % 360 }
        let sweep = Synthetic.sweep(rays: 360, bins: 400, rangeStart: 1000, rangeStep: 500,
                                    azimuths: (rotated.map { start[$0] }, rotated.map { stop[$0] }))
        let volume = Synthetic.volume([sweep])
        let r = try Self.compare(volume, camera: Self.cameraOnRadar(volume, metresPerPixel: 900), width: 480, height: 480,
                                 tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        // Near north just inside the first ray: pixel straight above the radar.
        let lut = AzimuthLUT(azimuthStart: sweep.azimuthStart, azimuthStop: sweep.azimuthStop)
        #expect(lut.ray(atAzimuth: 359.9) == lut.ray(atAzimuth: 0.1))
    }

    @Test func sentinelsAndGaps() throws {
        let rays = 360, bins = 300
        let plane = Synthetic.plane(rays: rays, bins: bins) { r, b in
            if r % 10 == 3 { return MomentEncoding.undetectCode }
            if r % 10 == 7 || b > 250 { return MomentEncoding.nodataCode }
            return Synthetic.code(ray: r, bin: b)
        }
        // Rays 100…119 missing (gap).
        var az = Synthetic.uniformAzimuths(rays: rays)
        for k in 100..<120 { az.start[k] = Float(k) + 0.45; az.stop[k] = Float(k) + 0.55 }
        let sweep = Synthetic.sweep(rays: rays, bins: bins, rangeStep: 1000, azimuths: az,
                                    moments: [.dbzh: Synthetic.moment(.dbzh, plane: plane)])
        let volume = Synthetic.volume([sweep])
        let r = try Self.compare(volume, camera: Self.cameraOnRadar(volume, metresPerPixel: 1400), width: 480, height: 480,
                                 tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        #expect((r.statesSeen[.undetect] ?? 0) > 1000)
        #expect((r.statesSeen[.nodata] ?? 0) > 1000)
        #expect((r.statesSeen[.noRay] ?? 0) > 1000)
    }

    @Test func halfDegreeRaysAnd250mGates() throws {
        let sweep = Synthetic.sweep(rays: 720, bins: 2000, rangeStart: 0, rangeStep: 250, elevation: 0.3)
        let volume = Synthetic.volume([sweep])
        let r = try Self.compare(volume, camera: Self.cameraOnRadar(volume, metresPerPixel: 600), width: 512, height: 512,
                                 tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
    }

    @Test func elevatedSweepCompressesGroundRange() throws {
        // 20° elevation: slant range 120 km reaches only about 112 km over the ground.
        let sweep = Synthetic.sweep(rays: 360, bins: 240, rangeStart: 0, rangeStep: 500, elevation: 20)
        let volume = Synthetic.volume([sweep])
        let camera = Self.cameraOnRadar(volume, metresPerPixel: 600)
        let r = try Self.compare(volume, camera: camera, width: 480, height: 480, tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        let context = try #require(Self.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let gpu = try GPUVolume.upload(volume, context: context)
        let pixels = try renderer.renderGateIndices(PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh,
                                                             scale: ColorScales.reflectivity),
                                                    camera: camera, width: 480, height: 480)
        // Along the row through the radar, data ends at the ground range of the last bin.
        let row = 240
        let lastCovered: Int = (240..<480).last(where: { pixels[row * 480 + $0].x != 0 }) ?? 0
        let groundEdge = BeamGeometry.standard.groundDistance(range: 120_000, elevation: 20)
        let coveredDistance = Double(lastCovered - 240) * 600
        #expect(abs(coveredDistance - groundEdge) < 1300)
        #expect(groundEdge < 114_000)
    }

    @Test func precisionWhenZoomedFarFromTheCentre() throws {
        // Camera up to 230 km from the radar, a few hundred metres across the screen: the GPU's gate edges
        // must agree with double precision to within 8 cm (fp32 radar-relative coordinates have an ulp of
        // ~2.4 cm there; measured worst case ~5 cm). At 300 m across 7680 px that is about 2 px.
        let sweep = Synthetic.sweep(rays: 720, bins: 1000, rangeStart: 0, rangeStep: 250)
        let volume = Synthetic.volume([sweep])
        let radar = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        for (bearing, distance, mpp) in [(67.0, 150_000.0, 0.6), (200.0, 60_000.0, 0.3), (5.0, 230_000.0, 1.2)] {
            let camera = Camera(centre: Sphere.destination(from: radar, bearing: bearing, distance: distance), metresPerPixel: mpp)
            let r = try Self.compare(volume, camera: camera, width: 512, height: 512, tolerance: 0.08)
            print("precision bearing \(bearing) distance \(distance) m/px \(mpp): worst mismatch \(String(format: "%.3f", r.worstEdgeDistance)) m from an edge")
            #expect(r.mismatches.isEmpty, "bearing \(bearing) distance \(distance): \(r)")
            #expect(r.checked > 200_000)
        }
    }

    @Test func coloursAndPixelStates() throws {
        let context = try #require(Self.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rays = 360, bins = 200
        let plane = Synthetic.plane(rays: rays, bins: bins) { r, b in
            switch r {
            case 0..<90: UInt16(1 + b * 45)           // −19.99 … +69.6 dBZ (gain 0.01, offset −20)
            case 90..<180: MomentEncoding.undetectCode
            case 180..<270: MomentEncoding.nodataCode
            default: 9000                              // 70 dBZ
            }
        }
        let moment = Synthetic.moment(.dbzh, plane: plane, gain: 0.01, offset: -20)
        let volume = Synthetic.volume([Synthetic.sweep(rays: rays, bins: bins, rangeStep: 1000,
                                                       moments: [.dbzh: moment])])
        let gpu = try GPUVolume.upload(volume, context: context)
        let scale = ColorScales.reflectivity
        let camera = Self.cameraOnRadar(volume, metresPerPixel: 1000)
        var overlays = OverlayOptions()
        overlays.basemap = false; overlays.placeLabels = false; overlays.rangeRings = false
        overlays.siteMarker = false; overlays.colorBar = false; overlays.titleStrip = false
        let viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 512, height: 512), camera: camera,
                                layers: [PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: scale)], overlays: overlays)
        let image = try renderer.renderImage(Scene(viewports: [viewport]), width: 512, height: 512)
        let pixels = try ImagePixels(image)
        let theme = Theme.dark
        let centre = SIMD2<Double>(256, 256)
        let lut = gpu.sweeps[0].lut
        var checked = 0
        for (x, y) in [(300, 200), (400, 100), (330, 240), (200, 400), (100, 300), (150, 150), (400, 400), (256, 20)] {
            let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5), centrePixel: centre)
            let sample = try #require(PolarSampler.sample(volume: volume, sweepIndex: 0, lut: lut, at: point, primary: .dbzh))
            let got = pixels[x, y]
            switch sample.state {
            case .value:
                let expected = scale.color(for: try #require(sample.values.first?.value))
                #expect(got.close(to: expected, tolerance: 2), "(\(x),\(y)) value: expected \(expected) got \(got)")
            case .undetect:
                #expect(got.close(to: theme.undetect, tolerance: 1), "(\(x),\(y)) undetect")
            case .nodata, .noRay:
                #expect(got.close(to: theme.background, tolerance: 1) || got.close(to: theme.nodataHatch, tolerance: 1),
                        "(\(x),\(y)) nodata")
            case .outside:
                #expect(got.close(to: theme.background, tolerance: 1), "(\(x),\(y)) outside")
            case .rangeFolded:
                #expect(got.close(to: theme.rangeFolded, tolerance: 1), "(\(x),\(y)) range folded")
            }
            checked += 1
        }
        #expect(checked == 8)
        // Above-range extend colour: 70 dBZ is inside −15…75, so use a narrower range to test it.
        let narrow = PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: scale.withRange(-10...40))
        var v2 = viewport
        v2.layers = [narrow]
        let image2 = try ImagePixels(renderer.renderImage(Scene(viewports: [v2]), width: 512, height: 512))
        #expect(image2[150, 150].close(to: scale.above, tolerance: 1), "above-range colour")
        // Nodata hatch: some pixels in the nodata quadrant are hatch-coloured, the rest background.
        var hatch = 0, background = 0
        for x in 120..<200 {
            let p = pixels[x, 330]
            if p.close(to: theme.nodataHatch, tolerance: 1) { hatch += 1 }
            if p.close(to: theme.background, tolerance: 1) { background += 1 }
        }
        #expect(hatch > 5 && background > 40, "hatch \(hatch) background \(background)")
    }

    @Test func overlaysDrawOnlyWhereTheyBelong() throws {
        // Every pass shares the frame uniforms at vertex buffer 1; a pass that rebinds it misplaces all
        // later overlays (this once darkened the whole frame with the title band).
        let context = try #require(Self.context)
        let renderer = try Renderer(context: context, uiScale: 2)
        try renderer.setBasemap(polylines: [BasemapPolylines(kind: .coastline, vertices: [SIMD2(23.0, 61.0), SIMD2(23.1, 61.05)],
                                                             strips: [0..<2])],
                                labels: [])
        let rays = 360, bins = 250
        let plane = Synthetic.plane(rays: rays, bins: bins) { _, _ in 4000 }   // 20 dBZ everywhere
        let volume = Synthetic.volume([Synthetic.sweep(rays: rays, bins: bins, rangeStep: 1000,
                                                       moments: [.dbzh: Synthetic.moment(.dbzh, plane: plane, gain: 0.01, offset: -20)])])
        let gpu = try GPUVolume.upload(volume, context: context)
        let camera = Self.cameraOnRadar(volume, metresPerPixel: 300)
        let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: ColorScales.reflectivity)
        let viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 800, height: 600), camera: camera, layers: [layer],
                                title: "test · DBZH", titleDetail: "detail")
        let cursor = SceneCursor(cursor: Cursor4D(point: camera.centre), pinned: true, sourceViewport: 0)
        let pixels = try ImagePixels(renderer.renderImage(Scene(viewports: [viewport], cursor: cursor), width: 800, height: 600))
        let expected = ColorScales.reflectivity.color(for: 20)
        // Between the rings, away from labels, the bar and the crosshair: the data colour, untouched.
        for (x, y) in [(330, 330), (470, 270), (300, 420), (180, 250)] {
            #expect(pixels[x, y].close(to: expected, tolerance: 2), "(\(x),\(y)) \(pixels[x, y]) expected \(expected)")
        }
        // The title band covers the top 44 px only.
        #expect(!pixels[400, 20].close(to: expected, tolerance: 8), "title band drawn")
        #expect(pixels[400, 60].close(to: expected, tolerance: 2), "nothing below the band")
        // The crosshair at the centre is drawn.
        #expect(!pixels[400 + 14, 300].close(to: expected, tolerance: 8) || !pixels[400, 300 + 14].close(to: expected, tolerance: 8))
    }

    @Test func smoothingOnlyForContinuousFields() throws {
        let context = try #require(Self.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rays = 360, bins = 100
        let plane = Synthetic.plane(rays: rays, bins: bins) { r, b in UInt16(1000 + 400 * ((r + b) % 2)) }
        let volume = Synthetic.volume([Synthetic.sweep(rays: rays, bins: bins, rangeStep: 2000,
                                                       moments: [.dbzh: Synthetic.moment(.dbzh, plane: plane),
                                                                 .vradh: Synthetic.moment(.vradh, plane: plane)])])
        let gpu = try GPUVolume.upload(volume, context: context)
        let camera = Camera(centre: Sphere.destination(from: GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude),
                                                       bearing: 45, distance: 100_000), metresPerPixel: 50)
        func render(_ q: Quantity, smoothing: Bool) throws -> ImagePixels {
            var overlays = OverlayOptions()
            overlays.basemap = false; overlays.placeLabels = false; overlays.rangeRings = false
            overlays.siteMarker = false; overlays.colorBar = false; overlays.titleStrip = false
            let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: q, scale: ColorScales.scale(for: q, nyquist: 10),
                                 smoothing: smoothing)
            let viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 256, height: 256), camera: camera, layers: [layer], overlays: overlays)
            return try ImagePixels(renderer.renderImage(Scene(viewports: [viewport]), width: 256, height: 256))
        }
        let zNearest = try render(.dbzh, smoothing: false), zSmooth = try render(.dbzh, smoothing: true)
        let vNearest = try render(.vradh, smoothing: false), vSmooth = try render(.vradh, smoothing: true)
        #expect(vNearest.bytes == vSmooth.bytes, "velocity is never smoothed")
        #expect(zNearest.bytes != zSmooth.bytes, "reflectivity smoothing changes the image")
        // Nearest shows only the two code colours; smoothing produces intermediate colours.
        #expect(zSmooth.distinctColours > zNearest.distinctColours * 4)
    }
}

/// Pixel access for a rendered BGRA image.
struct ImagePixels {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        let data = try #require(image.dataProvider?.data) as Data
        bytes = [UInt8](data)
    }

    subscript(x: Int, y: Int) -> RGBA8 {
        let i = (y * width + x) * 4
        return RGBA8(bytes[i + 2], bytes[i + 1], bytes[i], 255)
    }

    var distinctColours: Int {
        var set = Set<UInt32>()
        for i in stride(from: 0, to: bytes.count, by: 4) {
            set.insert(UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]))
        }
        return set.count
    }
}

extension RGBA8 {
    func close(to other: RGBA8, tolerance: Int) -> Bool {
        abs(Int(r) - Int(other.r)) <= tolerance && abs(Int(g) - Int(other.g)) <= tolerance && abs(Int(b) - Int(other.b)) <= tolerance
    }
}

/// Low-confidence dimming (`PPIDim`): gates whose companion moment is below the threshold are darkened, others are
/// untouched, and without the companion nothing changes.
@Suite(.serialized) struct PPIDimTests {
    @Test func gatesBelowTheThresholdAreDimmed() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rays = 360, bins = 250
        let velocity = Synthetic.moment(.vradh, plane: Synthetic.plane(rays: rays, bins: bins) { _, _ in UInt16((15.0 + 100) / 0.01) },
                                        gain: 0.01, offset: -100)
        // Confidence 30 % in the eastern half (rays 0–179), 90 % in the western half.
        let confidence = Synthetic.moment(Quantity("VCONF"), plane: Synthetic.plane(rays: rays, bins: bins) { r, _ in r < 180 ? 60 : 180 },
                                          gain: 0.5, offset: 0)
        let volume = Synthetic.volume([Synthetic.sweep(rays: rays, bins: bins, rangeStep: 1000,
                                                       moments: [.vradh: velocity, Quantity("VCONF"): confidence])])
        let gpu = try GPUVolume.upload(volume, context: context)
        let camera = PPIRenderTests.cameraOnRadar(volume, metresPerPixel: 600)
        func render(_ dim: PPIDim?) throws -> ImagePixels {
            var viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 400, height: 300), camera: camera,
                                    layers: [PPILayer(volume: gpu, sweepIndex: 0, quantity: .vradh, scale: ColorScales.velocity(nyquist: 32, set: .cvdSafe), dim: dim)],
                                    title: "", titleDetail: "")
            viewport.overlays = OverlayOptions()
            viewport.overlays.basemap = false
            viewport.overlays.rangeRings = false
            viewport.overlays.colorBar = false
            return try ImagePixels(renderer.renderImage(Scene(viewports: [viewport]), width: 400, height: 300))
        }
        let plain = try render(nil)
        let dimmed = try render(PPIDim(quantity: Quantity("VCONF"), below: 50))
        let east = (300, 170), west = (100, 170)
        func luminance(_ c: RGBA8) -> Int { Int(c.r) + Int(c.g) + Int(c.b) }
        #expect(plain[east.0, east.1].close(to: plain[west.0, west.1], tolerance: 2))
        #expect(luminance(dimmed[east.0, east.1]) < luminance(plain[east.0, east.1]) * 2 / 3, "low confidence darkened")
        #expect(dimmed[west.0, west.1].close(to: plain[west.0, west.1], tolerance: 2), "high confidence untouched")
        // Without the companion moment the layer draws as before.
        let missing = try render(PPIDim(quantity: Quantity("NOPE"), below: 50))
        #expect(missing[east.0, east.1].close(to: plain[east.0, east.1], tolerance: 2))
    }
}
