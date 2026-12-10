import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd
import Testing
@testable import RadarRender

/// Low-confidence dimming beyond the PPI: the combination rule (`GateConfidence`), the CPU reference, the GPU
/// sampling paths against it (sections, slabs, plan products, 3D bricks), drawn images with dimming on and off,
/// and the gate loupe.
@Suite(.serialized) struct ConfidenceDimTests {
    static let vconf = Quantity("VCONF")
    static let dim = PPIDim(quantity: vconf, below: 50)

    /// `volume` with a VCONF moment (integer %, gain 1) from `confidence` at every gate of every sweep.
    static func withConfidence(_ volume: RadarVolume, layouts: [VolumeSynthetic.Layout], rays: Int = 360,
                               confidence: @escaping (VolumeSynthetic.GateCentre) -> Double) -> RadarVolume {
        let c = VolumeSynthetic.volume(layouts, rays: rays, quantity: vconf, encoding: { _ in MomentEncoding(gain: 1, offset: 0) },
                                       field: confidence)
        var v = volume
        for i in v.sweeps.indices { v.sweeps[i].moments[vconf] = c.sweeps[i].moments[vconf] }
        return v
    }

    // MARK: The rule

    @Test func combinationIsTheMinimumOverWeightedGates() {
        #expect(GateConfidence.combined([(90, 0.5), (30, 0.5)]) == 30)
        #expect(GateConfidence.combined([(90, 1), (30, 0)]) == 90, "a gate without weight does not count")
        #expect(GateConfidence.combined([(nil, 0.5), (70, 0.5)]) == 70, "a gate without confidence (undetect floor) adds none")
        #expect(GateConfidence.combined([(nil, 1)]) == nil)
        #expect(GateConfidence.interpolated(80, 20, weight: 0.01) == 20, "a little weight on a low gate is enough")
        #expect(GateConfidence.interpolated(80, 20, weight: 0) == 80)
        #expect(GateConfidence.interpolated(80, 20, weight: 1) == 20)
    }

    /// Two sweeps, the upper one low-confidence: interpolation between them is low; the lower sweep alone is not;
    /// a layer's max / min follows the gate it shows, its mean every gate.
    @Test func referenceCombinesConfidenceByTheRule() throws {
        let layouts = [VolumeSynthetic.Layout(elevation: 0.5, rangeStep: 500, bins: 400),
                       VolumeSynthetic.Layout(elevation: 1.5, rangeStep: 500, bins: 400)]
        // Reflectivity (interpolable): 10 on the lower sweep, 20 on the upper; confidence 90 below, 30 above.
        let base = VolumeSynthetic.volume(layouts, field: { $0.sweep == 0 ? 10 : 20 })
        let volume = Self.withConfidence(base, layouts: layouts) { $0.sweep == 0 ? 90 : 30 }
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh, dim: Self.dim)
        let s = 60_000.0, azimuth = 45.5
        func at(_ elevation: Double) -> VolumePolarPoint {
            reference.point(groundDistance: s, azimuth: azimuth,
                            heightAboveAntenna: reference.rayHeight(elevation: elevation * .pi / 180, groundDistance: s))
        }
        let mid = reference.sample(at(1.0), mode: .interpolated)
        #expect(mid.state == .value && abs((mid.value ?? 0) - 15) < 0.5)
        #expect(mid.lowConfidence && mid.confidence == 30, "interpolation does not launder the upper gate")
        let low = reference.sample(at(0.6), mode: .beam)
        #expect(!low.lowConfidence && low.confidence == 90)
        let high = reference.sample(at(1.4), mode: .nearest)
        #expect(high.lowConfidence && high.confidence == 30)

        let maximum = reference.layer(groundDistance: s, azimuth: azimuth, bottom: 0, top: 10_000, operator: .max)
        #expect(maximum.value == 20 && maximum.lowConfidence, "the max shows the upper gate")
        let minimum = reference.layer(groundDistance: s, azimuth: azimuth, bottom: 0, top: 10_000, operator: .min)
        #expect(minimum.value == 10 && !minimum.lowConfidence && minimum.confidence == 90, "the min shows the lower gate")
        let mean = reference.layer(groundDistance: s, azimuth: azimuth, bottom: 0, top: 10_000, operator: .mean)
        #expect(mean.lowConfidence && mean.confidence == 30, "the mean rests on both")

        // Without dimming nothing is reported.
        let plain = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        #expect(plain.sample(at(1.0), mode: .interpolated).confidence == nil)
        #expect(!plain.sample(at(1.0), mode: .interpolated).lowConfidence)
    }

    // MARK: GPU against the reference

    /// The GPU fixture's tilted reflectivity with confidence low on every third sweep and in the sector 90–180°.
    static func confidence(_ g: VolumeSynthetic.GateCentre) -> Double {
        g.sweep % 3 == 1 || (g.azimuth > 90 && g.azimuth < 180) ? 30 : 90
    }

    static let fixture: (volume: RadarVolume, gpu: GPUVolume, sampler: VolumeSampler)? = {
        let base = VolumeSynthetic.volume(field: VolumeGPUTests.tilted)
        let volume = withConfidence(base, layouts: VolumeSynthetic.fmi, confidence: confidence)
        guard let gpu = try? VolumeSynthetic.gpu(volume), let context = VolumeSynthetic.context,
              let sampler = VolumeSampler(volume: gpu, quantity: .dbzh, dim: dim, device: context.device) else { return nil }
        return (volume, gpu, sampler)
    }()

    @Test func samplerAppliesTheDimmingOnlyWithTheCompanion() throws {
        let f = try #require(Self.fixture)
        let device = try #require(VolumeSynthetic.context).device
        #expect(f.sampler.dimsLowConfidence && f.sampler.dimStrength == Float(Self.dim.strength))
        #expect(f.sampler.reference.dim == Self.dim)
        let missing = try #require(VolumeSampler(volume: f.gpu, quantity: .dbzh, dim: PPIDim(quantity: Quantity("NOPE"), below: 50),
                                                 device: device))
        #expect(!missing.dimsLowConfidence, "no companion: nothing dimmed, nothing claimed")
        #expect(missing.reference.dim == nil)
        let plain = try #require(VolumeSampler(volume: f.gpu, quantity: .dbzh, device: device))
        #expect(!plain.dimsLowConfidence)
        // The cache keeps dimmed and plain samplers apart.
        let cache = VolumeSamplerCache(device: device)
        let a = cache.sampler(f.gpu, quantity: .dbzh), b = cache.sampler(f.gpu, quantity: .dbzh, dim: Self.dim)
        #expect(a !== b && a?.dimsLowConfidence == false && b?.dimsLowConfidence == true)
        #expect(cache.sampler(f.gpu, quantity: .dbzh, dim: Self.dim) === b)
    }

    /// Section pixels (beam, interpolated, slabs with every operator): the GPU's low-confidence flag (state + 32 in
    /// the debug output) equals the CPU reference's, and both kinds occur.
    @Test(arguments: [(VolumeSamplingMode.beam, nil), (.interpolated, nil), (.interpolated, VolumeOperator.max),
                      (.interpolated, .mean), (.nearest, .min)] as [(VolumeSamplingMode, VolumeOperator?)])
    func sectionFlagsMatchReference(mode: VolumeSamplingMode, slab op: VolumeOperator?) throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 420, height = 220
        let view = SectionView(section: VolumeGPUTests.path(), rect: CGRect(x: 0, y: 0, width: width, height: height),
                               altitudeRange: 0...14_000)
        var options = SectionOptions(mode: mode)
        if let op {
            // Fixed samples, per pixel: what the CPU mirror evaluates (the adaptive count is the GPU's own).
            options.slab = SectionSlab(halfWidth: 4_000, operator: op, maxSamples: 5, adaptive: false, perPixel: true)
        }
        let pixels = try renderer.debugSection(view, options: options, sampler: f.sampler, width: width, height: height)
        var low = 0, clean = 0
        var mismatches: [String] = []
        for y in 0..<height {
            for x in 0..<width {
                let (cpu, skip) = VolumeGPUTests.cpuSection(view, options: options, reference: f.sampler.reference, x: x, y: y)
                guard !skip, cpu.state == .value else { continue }
                let gpu = pixels[y * width + x]
                let state = Int(gpu.y.rounded())
                guard state & 31 == Int(VolumeSampleState.value.rawValue) else { continue }   // state mismatches: VolumeGPUTests
                if (state >= 32) != cpu.lowConfidence, mismatches.count < 8 {
                    mismatches.append("(\(x),\(y)) gpu \(gpu) cpu low \(cpu.lowConfidence) conf \(cpu.confidence ?? .nan)")
                }
                if cpu.lowConfidence { low += 1 } else { clean += 1 }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(low > 2_000 && clean > 2_000, "low \(low), clean \(clean)")
    }

    /// CAPPI and layer MAX / mean on the plan: the GPU's flag equals the reference's.
    @Test(arguments: [PlanProduct.cappi(altitude: 2_500, mode: .interpolated, pseudoFill: false),
                      .layer(bottom: 0, top: 8_000, operator: .max), .layer(bottom: 0, top: 8_000, operator: .mean)])
    func planFlagsMatchReference(product: PlanProduct) throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 360, height = 360
        let camera = VolumeGPUTests.planCamera(width)
        let pixels = try renderer.debugPlan(product, sampler: f.sampler, camera: camera, width: width, height: height)
        let reference = f.sampler.reference
        var low = 0, clean = 0
        var mismatches: [String] = []
        for y in 0..<height {
            for x in 0..<width {
                let (s, azimuth, _) = VolumeGPUTests.planPolar(camera, width: width, height: height, x: x, y: y, site: f.volume.site)
                guard s < reference.table.maxGroundReach - 2_000 else { continue }
                let cpu: VolumeSample
                switch product {
                case .cappi(let altitude, let mode, _):
                    let p = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: altitude - reference.table.antennaHeight)
                    let m = reference.margins(p)
                    if min(m.elevation, m.range, VolumeGPUTests.columnMargin(reference, s: s, azimuth: azimuth)) < 1 { continue }
                    cpu = reference.sample(p, mode: mode)
                case .layer(let bottom, let top, let op):
                    if VolumeGPUTests.columnMargin(reference, s: s, azimuth: azimuth, layer: bottom...top) < 1 { continue }
                    cpu = reference.layer(groundDistance: s, azimuth: azimuth, bottom: bottom, top: top, operator: op)
                default: continue
                }
                guard cpu.state == .value else { continue }
                let state = Int(pixels[y * width + x].y.rounded())
                guard state & 31 == Int(VolumeSampleState.value.rawValue) else { continue }
                if (state >= 32) != cpu.lowConfidence, mismatches.count < 8 {
                    mismatches.append("(\(x),\(y)) gpu \(pixels[y * width + x]) cpu low \(cpu.lowConfidence)")
                }
                if cpu.lowConfidence { low += 1 } else { clean += 1 }
            }
        }
        #expect(mismatches.isEmpty, "\(product): \(mismatches)")
        #expect(low > 1_000 && clean > 1_000, "\(product): low \(low), clean \(clean)")
    }

    /// The 3D brick's low-confidence voxels are the reference's (the build kernel samples as the sections do).
    @Test func brickFlagsMatchReference() throws {
        let f = try #require(Self.fixture)
        let context = try #require(VolumeSynthetic.context)
        let renderer3D = try Volume3DRenderer(context: context)
        let region = VolumeRegion(centre: SIMD2(20_000, -10_000), halfSize: 150_000, bottom: 0, top: 12_000)
        let dims = SIMD3(64, 64, 24)
        var key = BrickKey(volume: ObjectIdentifier(f.gpu), quantity: .dbzh, region: region, dims: dims, sampling: .interpolated)
        key.dimmed = true
        let brick = try #require(VolumeBrick(key: key, sampler: f.sampler, dimStrength: f.sampler.dimStrength, device: context.device))
        let lowTexture = try #require(brick.lowConfidence)
        let cb = try #require(context.queue.makeCommandBuffer())
        renderer3D.builder.encodeBuild(brick, commandBuffer: cb)
        let count = dims.x * dims.y * dims.z
        let buffer = try #require(context.device.makeBuffer(length: count, options: .storageModeShared))
        let blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: lowTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: dims.x, height: dims.y, depth: dims.z), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: dims.x, destinationBytesPerImage: dims.x * dims.y)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let flags = buffer.contents().bindMemory(to: UInt8.self, capacity: count)
        let reference = f.sampler.reference
        let table = reference.table
        var low = 0, clean = 0
        var mismatches: [String] = []
        for z in 0..<dims.z {
            for y in 0..<dims.y {
                for x in 0..<dims.x {
                    let q = brick.region.minimum + (SIMD3(Double(x), Double(y), Double(z)) + 0.5) * brick.spacing
                    let s = (q.x * q.x + q.y * q.y).squareRoot()
                    var azimuth = atan2(q.x, q.y) * 180 / .pi
                    if azimuth < 0 { azimuth += 360 }
                    guard s < table.maxGroundReach - 1_000, s > 50 else { continue }
                    let p = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: q.z - table.antennaHeight)
                    let m = reference.margins(p)
                    if min(m.elevation, m.range, VolumeSynthetic.rayEdgeDistance(azimuth: azimuth, groundDistance: s)) < 1 { continue }
                    let cpu = reference.sample(p, mode: .interpolated)
                    guard cpu.state == .value else { continue }
                    let gpu = flags[(z * dims.y + y) * dims.x + x] > 127
                    if gpu != cpu.lowConfidence, mismatches.count < 8 { mismatches.append("(\(x),\(y),\(z)) gpu \(gpu) cpu \(cpu.lowConfidence)") }
                    if cpu.lowConfidence { low += 1 } else { clean += 1 }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(low > 500 && clean > 500, "low \(low), clean \(clean)")
    }

    // MARK: Drawn images, dimming on and off

    /// Uniform outbound velocity on three sweeps; confidence 30 % east of north–south (azimuth 0–180°), 90 % west.
    static let velocityLayouts = [VolumeSynthetic.Layout(elevation: 0.5, rangeStep: 500, bins: 400),
                                  VolumeSynthetic.Layout(elevation: 1.5, rangeStep: 500, bins: 400),
                                  VolumeSynthetic.Layout(elevation: 3.0, rangeStep: 500, bins: 400)]
    static let vraddh = Quantity("VRADDH")

    static func velocityVolume(confidence: @escaping (VolumeSynthetic.GateCentre) -> Double) -> RadarVolume {
        let base = VolumeSynthetic.volume(velocityLayouts, quantity: vraddh, encoding: { _ in MomentEncoding(gain: 0.01, offset: -100) },
                                          field: { _ in 15 })
        return withConfidence(base, layouts: velocityLayouts, confidence: confidence)
    }

    static func luminance(_ c: RGBA8) -> Int { Int(c.r) + Int(c.g) + Int(c.b) }

    /// Mean luminance of the pixels in `rect` (every second one).
    static func meanLuminance(_ image: ImagePixels, _ rect: CGRect) -> Double {
        var sum = 0, n = 0
        for y in stride(from: Int(rect.minY), to: Int(rect.maxY), by: 2) {
            for x in stride(from: Int(rect.minX), to: Int(rect.maxX), by: 2) {
                sum += luminance(image[x, y])
                n += 1
            }
        }
        return n == 0 ? 0 : Double(sum) / Double(n)
    }

    /// Sections, CAPPI and MAX: the low-confidence half is darkened, the other half is unchanged, and without the
    /// companion quantity nothing changes.
    @Test func volumeViewsDimTheLowConfidenceHalf() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let volume = Self.velocityVolume { $0.azimuth < 180 ? 30 : 90 }
        let gpu = try GPUVolume.upload(volume, context: context)
        let scale = ColorScales.velocity(nyquist: 32, set: .cvdSafe)
        let site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let camera = Camera(centre: site, metresPerPixel: 400)
        let east = VerticalSectionParameters.radial(site: volume.site, azimuth: 90.5, range: 150_000)
        let west = VerticalSectionParameters.radial(site: volume.site, azimuth: 270.5, range: 150_000)
        var westSlab = west
        westSlab.slabHalfWidth = 3_000
        var eastSlab = east
        eastSlab.slabHalfWidth = 3_000
        let contents: [ViewportContent] = [.verticalSection(east), .verticalSection(west), .verticalSection(eastSlab),
                                           .verticalSection(westSlab), .cappi(CAPPIParameters(height: 1_500)), .max(MAXParameters())]
        let size = CGSize(width: 1200, height: 900)
        let rects = (0..<6).map { i in CGRect(x: Double(i % 3) * 400, y: Double(i / 3) * 450, width: 400, height: 450) }
        func render(_ dim: PPIDim?) throws -> ImagePixels {
            let layer = VolumeLayer(volume: gpu, quantity: Self.vraddh, scale: scale, dim: dim)
            let viewports = zip(rects, contents).map { rect, content in
                var v = Viewport(rect: rect, camera: camera, content: content, volumeLayers: [layer])
                v.overlays = OverlayOptions()
                v.overlays.basemap = false
                v.overlays.rangeRings = false
                v.overlays.colorBar = false
                return v
            }
            let image = try renderer.renderImage(Scene(viewports: viewports, theme: .dark), width: Int(size.width), height: Int(size.height))
            if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
                let name = dim == nil ? "off" : dim?.quantity == Self.vconf ? "on" : "missing"
                try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("confidence-views-\(name).png"))
            }
            return try ImagePixels(image)
        }
        let plain = try render(nil), dimmed = try render(Self.dim), missing = try render(PPIDim(quantity: Quantity("NOPE"), below: 50))
        // Inside each section: the band below 2 km over the middle of the range (data on every sweep there).
        func band(_ r: CGRect) -> CGRect { CGRect(x: r.minX + r.width * 0.35, y: r.minY + r.height * 0.55, width: r.width * 0.3, height: r.height * 0.2) }
        for (i, isLow) in [(0, true), (1, false), (2, true), (3, false)] {
            let a = Self.meanLuminance(plain, band(rects[i])), b = Self.meanLuminance(dimmed, band(rects[i]))
            if isLow {
                #expect(b < a * 0.7, "viewport \(i): \(a) → \(b)")
            } else {
                #expect(abs(b - a) < 1, "viewport \(i): \(a) → \(b)")
            }
            #expect(abs(Self.meanLuminance(missing, band(rects[i])) - a) < 1)
        }
        // CAPPI and MAX: east and west of the radar (the centres of their maps are on it).
        for i in [4, 5] {
            let r = Viewport.mapRect(rect: rects[i], content: contents[i])
            let eastBox = CGRect(x: r.midX + 30, y: r.midY - 20, width: 40, height: 40)
            let westBox = CGRect(x: r.midX - 70, y: r.midY - 20, width: 40, height: 40)
            #expect(Self.meanLuminance(dimmed, eastBox) < Self.meanLuminance(plain, eastBox) * 0.7, "viewport \(i) east")
            #expect(abs(Self.meanLuminance(dimmed, westBox) - Self.meanLuminance(plain, westBox)) < 1, "viewport \(i) west")
        }
    }

    /// The 3D view: low confidence everywhere darkens the image; high confidence everywhere leaves it as it was.
    @Test(arguments: [Volume3DMode.dvr, .mip])
    func volume3DDimsLowConfidence(mode: Volume3DMode) throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let scale = ColorScales.velocity(nyquist: 32, set: .cvdSafe)
        let width = 500, height = 400
        let region = VolumeRegion(centre: SIMD2(0, 0), halfSize: 80_000, bottom: 0, top: 8_000)
        let camera = OrbitCamera(target: SIMD3(0, 0, 2_000), azimuth: 200, elevation: 35, distance: 260_000)
        func render(confidence: Double, dim: PPIDim?) throws -> ImagePixels {
            let gpu = try GPUVolume.upload(Self.velocityVolume { _ in confidence }, context: context)
            let p = Volume3DParameters(region: region, camera: camera, exaggeration: 3, mode: mode)
            var v = Viewport(rect: CGRect(x: 0, y: 0, width: width, height: height), camera: Camera(centre: VolumeSynthetic.sitePoint, metresPerPixel: 100),
                             content: .volume3D(p), volumeLayers: [VolumeLayer(volume: gpu, quantity: Self.vraddh, scale: scale, dim: dim)])
            v.overlays.colorBar = false
            let image = try renderer.renderImage(Scene(viewports: [v], theme: .dark), width: width, height: height)
            if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
                try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("confidence-3d-\(mode)-\(Int(confidence))-\(dim == nil ? "off" : "on").png"))
            }
            return try ImagePixels(image)
        }
        let whole = CGRect(x: 0, y: 40, width: width, height: height - 40)
        let lowOff = try render(confidence: 30, dim: nil), lowOn = try render(confidence: 30, dim: Self.dim)
        let highOn = try render(confidence: 90, dim: Self.dim)
        let off = Self.meanLuminance(lowOff, whole), on = Self.meanLuminance(lowOn, whole), high = Self.meanLuminance(highOn, whole)
        let background = Double(Self.luminance(Theme.dark.background))
        #expect(off - background > 40, "the volume shows: \(off) vs background \(background)")
        #expect(on - background < 0.6 * (off - background), "low confidence dimmed: \(off) → \(on)")
        #expect(abs(high - off) < 1, "high confidence untouched: \(off) vs \(high)")
    }

    // MARK: Gate loupe

    @Test func loupeCarriesTheConfidenceOfEachGate() throws {
        let context = try #require(PPIRenderTests.context)
        let volume = Self.velocityVolume { $0.azimuth < 180 ? 30 : 90 }
        let gpu = try GPUVolume.upload(volume, context: context)
        let scale = ColorScales.velocity(nyquist: 32, set: .cvdSafe)
        let site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        func loupe(_ azimuth: Double, dim: PPIDim?) throws -> GateLoupe {
            let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: Self.vraddh, scale: scale, dim: dim)
            return try #require(GateLoupe.make(layer: layer, at: Sphere.destination(from: site, bearing: azimuth, distance: 50_000),
                                               anchor: SIMD2(100, 100)))
        }
        let east = try loupe(90.5, dim: Self.dim)
        let centre = try #require(east.cells[east.centreRow][east.centreColumn])
        #expect(east.dim == Self.dim)
        #expect(centre.confidence == 30 && centre.lowConfidence)
        let west = try loupe(270.5, dim: Self.dim)
        let w = try #require(west.cells[west.centreRow][west.centreColumn])
        #expect(w.confidence == 90 && !w.lowConfidence)
        let off = try loupe(90.5, dim: nil)
        #expect(off.dim == nil && off.cells[off.centreRow][off.centreColumn]?.confidence == nil)
        // Drawn: the low gate's fill is darker with dimming than without.
        let renderer = try Renderer(context: context, uiScale: 1)
        func draw(_ l: GateLoupe) throws -> ImagePixels {
            var v = Viewport(rect: CGRect(x: 0, y: 0, width: 700, height: 500), camera: Camera(centre: site, metresPerPixel: 400),
                             layers: [PPILayer(volume: gpu, sweepIndex: 0, quantity: Self.vraddh, scale: scale)], title: "", titleDetail: "")
            v.overlays = OverlayOptions()
            v.overlays.basemap = false
            v.loupe = l
            return try ImagePixels(renderer.renderImage(Scene(viewports: [v]), width: 700, height: 500))
        }
        let a = try draw(off), b = try draw(east)
        var darker = 0, total = 0
        for y in stride(from: 130, to: 330, by: 3) {
            for x in stride(from: 130, to: 560, by: 3) where a[x, y] != b[x, y] {
                total += 1
                if Self.luminance(b[x, y]) < Self.luminance(a[x, y]) { darker += 1 }
            }
        }
        #expect(total > 200 && darker > total / 2, "\(darker) of \(total) changed pixels darker")
    }
}
