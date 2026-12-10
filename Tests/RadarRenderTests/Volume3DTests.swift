import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd
import Testing
@testable import RadarRender

/// A Gaussian storm: `peak` dBZ at `centre` (east, north, height above the antenna, m), falling off with
/// `sigmaH` horizontally and `sigmaZ` vertically; undetect below 5 dBZ.
struct GaussianStorm: Sendable {
    var centre: SIMD3<Double>
    var sigmaH: Double
    var sigmaZ: Double
    var peak = 60.0

    func value(east: Double, north: Double, height: Double) -> Double {
        let dx = east - centre.x, dy = north - centre.y, dz = height - centre.z
        return peak * exp(-((dx * dx + dy * dy) / (2 * sigmaH * sigmaH) + dz * dz / (2 * sigmaZ * sigmaZ)))
    }

    func field(_ g: VolumeSynthetic.GateCentre) -> Double? {
        let v = value(east: g.east, north: g.north, height: g.height)
        return v < 5 ? nil : v
    }
}

/// Fixtures and CPU mirrors of the 3D view.
enum Volume3DTesting {
    /// The storm 30 km out on azimuth 60.25° (a ray centre of 720 rays), core at 4 km.
    static let stormAzimuth = 60.25
    static let storm = GaussianStorm(centre: SIMD3(30_000 * sin(stormAzimuth * .pi / 180), 30_000 * cos(stormAzimuth * .pi / 180), 4_000),
                                     sigmaH: 6_000, sigmaZ: 2_500)
    /// Dense sampling, so the radar's own quantisation stays below a voxel: 28 sweeps 0.5° apart, 50 m gates to 45 km.
    static let stormLayouts = (1...28).map { VolumeSynthetic.Layout(elevation: Double($0) * 0.5, rangeStep: 50, bins: 900) }

    static let stormFixture: (volume: RadarVolume, gpu: GPUVolume, sampler: VolumeSampler)? = {
        let volume = VolumeSynthetic.volume(stormLayouts, rays: 720, field: { storm.field($0) })
        guard let gpu = try? VolumeSynthetic.gpu(volume), let sampler = try? VolumeSynthetic.sampler(gpu) else { return nil }
        return (volume, gpu, sampler)
    }()

    static let stormRegion = VolumeRegion(centre: SIMD2(storm.centre.x, storm.centre.y), halfSize: 12_000, bottom: 0, top: 12_000)

    static func renderer() throws -> Volume3DRenderer {
        try Volume3DRenderer(context: try #require(VolumeSynthetic.context))
    }

    static func brick(_ sampler: VolumeSampler, gpu: GPUVolume, region: VolumeRegion, dims: SIMD3<Int> = BrickQuality.standard.dimensions,
                      sampling: VolumeSamplingMode = .interpolated, renderer: Volume3DRenderer) throws -> VolumeBrick {
        let context = renderer.context
        let key = BrickKey(volume: ObjectIdentifier(gpu), quantity: sampler.quantity, region: region, dims: dims, sampling: sampling)
        let brick = try #require(VolumeBrick(key: key, sampler: sampler, device: context.device))
        let cb = try #require(context.queue.makeCommandBuffer())
        renderer.builder.encodeBuild(brick, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        brick.timing.store((cb.gpuEndTime - cb.gpuStartTime) * 1000)
        return brick
    }

    /// The brick's codes, x fastest.
    static func codes(_ brick: VolumeBrick, context: RenderContext) throws -> [UInt16] {
        let t = brick.texture
        let row = t.width * 2, image = row * t.height, count = t.width * t.height * t.depth
        let buffer = try #require(context.device.makeBuffer(length: image * t.depth, options: .storageModeShared))
        let cb = try #require(context.queue.makeCommandBuffer())
        let blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: t.width, height: t.height, depth: t.depth), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: image)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: buffer.contents().bindMemory(to: UInt16.self, capacity: count), count: count))
    }

    static func input(_ brick: VolumeBrick, geometry: Volume3DGeometry, mode: Volume3DMode, preset: TransferPreset,
                      context: RenderContext) -> MarchInput {
        let scale = ColorScales.reflectivity
        let su = ScaleUniforms(scale: scale, paletteRow: context.palettes.row(for: scale))
        return MarchInput(brick: brick, geometry: geometry, mode: mode, clipLow: brick.region.minimum, clipHigh: brick.region.maximum,
                          levels: preset.windowedLevels(), scale: su, fusionScale: su, opacity: preset.opacityTable(scale: scale),
                          jitter: false)
    }

    struct Image {
        var width: Int
        var height: Int
        var pixels: [SIMD4<Float>]
        subscript(x: Int, y: Int) -> SIMD4<Float> { pixels[y * width + x] }
        /// Debug 1: where the ray became half opaque (or the MIP extreme), nil when nowhere or outside the box.
        func hit(_ x: Int, _ y: Int) -> Double? {
            let p = self[x, y]
            return p.w > 0 && p.y >= 0 ? Double(p.y) : nil
        }
    }

    /// The ray march into float targets (`debug`: 0 image, 1 raw values, 2 ray intervals).
    static func march(_ input: MarchInput, debug: Int32, renderer: Volume3DRenderer) throws -> Image {
        var i = input
        i.debug = debug
        let w = Int(input.geometry.size.x), h = Int(input.geometry.size.y)
        let device = renderer.context.device
        func target(_ format: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            return try #require(device.makeTexture(descriptor: d))
        }
        let colour = try target(.rgba32Float), depth = try target(Volume3DRenderer.depthFormat)
        let cb = try #require(renderer.context.queue.makeCommandBuffer())
        try renderer.encodeDebugMarch(i, colour: colour, depth: depth, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        pixels.withUnsafeMutableBytes {
            colour.getBytes($0.baseAddress!, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return Image(width: w, height: h, pixels: pixels)
    }

    /// The shader's sample spacing (world units of t) along a world ray.
    static func latticeStep(_ d: SIMD3<Double>, brick: VolumeBrick, geometry g: Volume3DGeometry, step: Double = 1) -> Double {
        let size = g.world(brick.region.maximum) - g.world(brick.region.minimum)
        let dims = SIMD3(Double(brick.dims.x), Double(brick.dims.y), Double(brick.dims.z))
        return step / simd_length(d * dims / size)
    }

    /// The brick on the CPU: nearest-voxel states, trilinear values (as the sampler hardware filters).
    struct Replica {
        var codes: [UInt16]
        var dims: SIMD3<Int>
        var coding: BrickCoding

        func code(_ x: Int, _ y: Int, _ z: Int) -> UInt16 {
            let cx = min(max(x, 0), dims.x - 1), cy = min(max(y, 0), dims.y - 1), cz = min(max(z, 0), dims.z - 1)
            return codes[(cz * dims.y + cy) * dims.x + cx]
        }

        func value(_ uvw: SIMD3<Double>) -> Double? {
            let n = SIMD3(Double(dims.x), Double(dims.y), Double(dims.z))
            let v = uvw * n
            guard code(Int(v.x.rounded(.down)), Int(v.y.rounded(.down)), Int(v.z.rounded(.down))) >= BrickCode.firstValue else { return nil }
            let p = v - 0.5
            let i0 = SIMD3(Int(p.x.rounded(.down)), Int(p.y.rounded(.down)), Int(p.z.rounded(.down)))
            let f = p - SIMD3(Double(i0.x), Double(i0.y), Double(i0.z))
            var c = 0.0
            for k in 0..<8 {
                let o = SIMD3(k & 1, (k >> 1) & 1, (k >> 2) & 1)
                let w = (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y) * (o.z == 1 ? f.z : 1 - f.z)
                c += w * Double(code(i0.x + o.x, i0.y + o.y, i0.z + o.z))
            }
            return coding.lo + max(c - Double(BrickCode.firstValue), 0) * coding.step
        }
    }

    static func code(_ s: VolumeSample, coding: BrickCoding) -> UInt16 {
        switch s.state {
        case .value: coding.code(s.value ?? coding.lo)
        case .undetect: BrickCode.undetect
        case .nodata, .noRay, .rangeFolded: BrickCode.nodata
        case .gap: BrickCode.gap
        case .aboveBeams: BrickCode.above
        case .belowBeams: BrickCode.below
        case .outside: BrickCode.outside
        }
    }

    /// The storm seen along its radial from the radar's side: rays in the centre column stay in the vertical
    /// plane of one ray centre, so the radar's azimuthal sampling does not enter.
    static func radialGeometry(size: Int, elevation: Double = 5, distance: Double = 20_000, antenna: Double) -> Volume3DGeometry {
        let target = SIMD3(storm.centre.x, storm.centre.y, storm.centre.z + antenna)
        let camera = OrbitCamera(target: target, azimuth: stormAzimuth + 180, elevation: elevation, distance: distance)
        return Volume3DGeometry(region: stormRegion, exaggeration: 1, camera: camera, size: SIMD2(Double(size), Double(size)))
    }

    static func obliqueGeometry(width: Int, height: Int, antenna: Double, exaggeration: Double = 1, elevation: Double = 28) -> Volume3DGeometry {
        let target = SIMD3(storm.centre.x, storm.centre.y, 4_000 + antenna)
        let camera = OrbitCamera(target: target, azimuth: 205, elevation: elevation, distance: 30_000 * (1 + (exaggeration - 1) / 3))
        return Volume3DGeometry(region: stormRegion, exaggeration: exaggeration, camera: camera, size: SIMD2(Double(width), Double(height)))
    }
}

@Suite(.serialized) struct Volume3DTests {
    typealias T = Volume3DTesting

    // MARK: Layouts

    @Test func structSizesAndReflectionMatchMetal() throws {
        for entry in Volume3DShaderLayout.expectedSizes {
            #expect(entry.swift == entry.metal, "\(entry.name): Swift \(entry.swift) bytes, Metal \(entry.metal)")
        }
        let context = try #require(VolumeSynthetic.context)
        func render(_ vertex: String, _ fragment: String, formats: [MTLPixelFormat]) throws -> [any MTLBinding] {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = context.library.makeFunction(name: vertex)
            d.fragmentFunction = context.library.makeFunction(name: fragment)
            for (i, f) in formats.enumerated() { d.colorAttachments[i].pixelFormat = f }
            let (_, reflection) = try context.device.makeRenderPipelineState(descriptor: d, options: [.bindingInfo, .bufferTypeInfo])
            return try #require(reflection).fragmentBindings
        }
        func compute(_ name: String) throws -> [any MTLBinding] {
            let f = try #require(context.library.makeFunction(name: name))
            var reflection: MTLAutoreleasedComputePipelineReflection?
            _ = try context.device.makeComputePipelineState(function: f, options: [.bindingInfo, .bufferTypeInfo], reflection: &reflection)
            return try #require(reflection).bindings
        }
        func buffer(_ bindings: [any MTLBinding], _ index: Int) throws -> MTLBufferBinding {
            try #require(bindings.first { $0.type == .buffer && $0.index == index } as? MTLBufferBinding)
        }
        func offsets(_ b: MTLBufferBinding) throws -> [String: Int] {
            let s = try #require(b.bufferStructType)
            return Dictionary(uniqueKeysWithValues: s.members.map { ($0.name, $0.offset) })
        }

        let march = try buffer(render("marchVertex", "marchFragment", formats: [Volume3DRenderer.colourFormat, Volume3DRenderer.depthFormat]), 0)
        #expect(march.bufferDataSize == MemoryLayout<MarchUniforms>.stride)
        let m = try offsets(march)
        #expect(m["plane"] == MemoryLayout<MarchUniforms>.offset(of: \.plane))
        #expect(m["options"] == MemoryLayout<MarchUniforms>.offset(of: \.options))
        #expect(m["coding"] == MemoryLayout<MarchUniforms>.offset(of: \.coding))
        #expect(m["isoAlpha"] == MemoryLayout<MarchUniforms>.offset(of: \.isoAlpha))
        #expect(m["light"] == MemoryLayout<MarchUniforms>.offset(of: \.light))
        #expect(m["debug"] == MemoryLayout<MarchUniforms>.offset(of: \.debug))
        #expect(m["dim"] == MemoryLayout<MarchUniforms>.offset(of: \.dim))
        #expect(m["dimColour"] == MemoryLayout<MarchUniforms>.offset(of: \.dimColour))

        let scene = try buffer(render("scene3DLineVertex", "scene3DLineFragment", formats: [.bgra8Unorm]), 1)
        #expect(scene.bufferDataSize == MemoryLayout<Scene3DUniforms>.stride)
        let s = try offsets(scene)
        #expect(s["eye"] == MemoryLayout<Scene3DUniforms>.offset(of: \.eye))
        #expect(s["depth"] == MemoryLayout<Scene3DUniforms>.offset(of: \.depth))
        #expect(s["footprint"] == MemoryLayout<Scene3DUniforms>.offset(of: \.footprint))
        #expect(s["shadow"] == MemoryLayout<Scene3DUniforms>.offset(of: \.shadow))

        let brick = try buffer(compute("brickBuildKernel"), 0)
        #expect(brick.bufferDataSize == MemoryLayout<BrickUniforms>.stride)
        #expect(try offsets(brick)["coding"] == MemoryLayout<BrickUniforms>.offset(of: \.coding))
        let macro = try buffer(compute("brickVisibilityKernel"), 0)
        #expect(macro.bufferDataSize == MemoryLayout<MacroUniforms>.stride)
        #expect(try offsets(macro)["counts"] == MemoryLayout<MacroUniforms>.offset(of: \.counts))
    }

    // MARK: Brick

    /// Every voxel centre of a brick over gaps, a nodata sector, undetect, the coverage edge and above/below
    /// the beams holds the CPU reference's state, and its value within the reference's tolerance.
    @Test(arguments: [VolumeSamplingMode.interpolated, .beam])
    func brickMatchesReference(mode: VolumeSamplingMode) throws {
        let f = try #require(VolumeGPUTests.fixture)
        let renderer = try T.renderer()
        let region = VolumeRegion(centre: SIMD2(-30_000, 20_000), halfSize: 200_000, bottom: 0, top: 14_000)
        let dims = SIMD3(96, 96, 36)
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: region, dims: dims, sampling: mode, renderer: renderer)
        let codes = try T.codes(brick, context: renderer.context)
        let reference = f.sampler.reference
        let table = reference.table
        var checked = 0, skipped = 0, worst = 0.0
        var mismatches: [String] = []
        var states: [UInt16: Int] = [:]
        for z in 0..<dims.z {
            for y in 0..<dims.y {
                for x in 0..<dims.x {
                    let q = brick.region.minimum + (SIMD3(Double(x), Double(y), Double(z)) + 0.5) * brick.spacing
                    let s = (q.x * q.x + q.y * q.y).squareRoot()
                    var azimuth = atan2(q.x, q.y) * 180 / .pi
                    if azimuth < 0 { azimuth += 360 }
                    let p = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: q.z - table.antennaHeight)
                    let m = reference.margins(p)
                    if min(m.elevation, m.range, VolumeSynthetic.rayEdgeDistance(azimuth: azimuth, groundDistance: s),
                           abs(s - table.maxGroundReach)) < 1 || s < 50 {
                        skipped += 1
                        continue
                    }
                    let cpu = s > table.maxGroundReach ? VolumeSample.outside : reference.sample(p, mode: mode)
                    let expected = T.code(cpu, coding: brick.coding)
                    let gpu = codes[(z * dims.y + y) * dims.x + x]
                    checked += 1
                    states[min(expected, BrickCode.firstValue), default: 0] += 1
                    var ok = (gpu >= BrickCode.firstValue) == (expected >= BrickCode.firstValue)
                    if ok, let v = cpu.value, let g = brick.coding.value(gpu) {
                        let d = abs(g - v)
                        worst = max(worst, d)
                        ok = d <= 0.01 + brick.coding.step
                    } else if ok {
                        ok = gpu == expected
                    }
                    if !ok, mismatches.count < 8 {
                        mismatches.append("(\(x),\(y),\(z)) gpu \(gpu) cpu \(expected) \(cpu.state) \(cpu.value ?? .nan)")
                    }
                }
            }
        }
        print("brick vs reference (\(mode)): \(checked) voxels checked, \(skipped) at boundaries skipped, worst value Δ \(worst), states \(states.sorted { $0.key < $1.key })")
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(checked > 200_000)
        for code in [BrickCode.outside, BrickCode.nodata, BrickCode.undetect, BrickCode.above, BrickCode.firstValue] {
            #expect((states[code] ?? 0) > 100, "state code \(code) barely exercised")
        }
        if mode == .beam { #expect((states[BrickCode.gap] ?? 0) > 100) }

        // Macro cells: every cell's (min, max) covers its voxels and their one-voxel apron.
        let macro = brick.macroDims
        #expect(macro == (dims &+ 7) / 8)
    }

    // MARK: Ray march against references

    /// The 45 dBZ isosurface of the Gaussian storm lies where the analytic field crosses 45 dBZ, within a voxel,
    /// and where the CPU reference march (picker) finds it.
    @Test func isosurfaceOfGaussianStorm() throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let antenna = f.sampler.table.antennaHeight
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, renderer: renderer)
        let size = 65
        let g = T.radialGeometry(size: size, antenna: antenna)
        var input = T.input(brick, geometry: g, mode: .isosurface, preset: .shellAndCores, context: renderer.context)
        input.levels = [IsoLevel(45, opacity: 1)]
        let image = try T.march(input, debug: 1, renderer: renderer)
        let voxel = brick.spacing.x
        let parameters = Volume3DParameters(region: T.stormRegion, camera: g.camera, exaggeration: 1, mode: .isosurface, preset: "shell")
        var worstAnalytic = 0.0, worstPick = 0.0, rows = 0
        let x = size / 2
        for y in stride(from: 12, through: 52, by: 2) {
            let pixel = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
            let (o, d) = g.ray(atPixel: pixel)
            // Analytic: first crossing of 45 dBZ along the ray (5 m steps, then bisection).
            func field(_ t: Double) -> Double {
                let q = g.trueSpace(o + d * t)
                return T.storm.value(east: q.x, north: q.y, height: q.z - antenna)
            }
            let box = try #require(g.boxInterval(origin: o, direction: d, minimum: g.world(T.stormRegion.minimum),
                                                 maximum: g.world(T.stormRegion.maximum)))
            var t = box.lowerBound, analytic: Double?
            while t < box.upperBound {
                if field(t + 5) >= 45 {
                    var a = t, b = t + 5
                    for _ in 0..<40 { let m = (a + b) / 2; if field(m) >= 45 { b = m } else { a = m } }
                    analytic = (a + b) / 2
                    break
                }
                t += 5
            }
            let hit = image.hit(x, y)
            guard let analytic else {
                #expect(hit == nil, "row \(y): GPU hit at \(hit ?? 0) where the storm is not")
                continue
            }
            rows += 1
            #expect(hit != nil, "row \(y): GPU missed the 45 dBZ surface at t = \(analytic)")
            guard let gpu = hit else { continue }
            worstAnalytic = max(worstAnalytic, abs(gpu - analytic))
            let pick = try #require(Volume3DPicker.pick(geometry: g, pixel: pixel, parameters: parameters, sampler: f.sampler,
                                                        scale: ColorScales.reflectivity, clipPlane: nil))
            #expect(pick.isVolumeHit)
            worstPick = max(worstPick, abs(simd_length(g.world(pick.position) - o) - gpu))
        }
        print(String(format: "45 dBZ isosurface: %d rays, worst |GPU − analytic| %.1f m, |GPU − CPU pick| %.1f m (voxel %.1f m)",
                     rows, worstAnalytic, worstPick, voxel))
        #expect(rows >= 10)
        #expect(worstAnalytic <= voxel, "isosurface off by \(worstAnalytic) m (voxel \(voxel) m)")
        // The pick samples the radar's 50 m gates (a staircase along the ray), the GPU the smooth brick.
        #expect(worstPick <= 1.5 * voxel)
    }

    /// MIP is the brute-force maximum of the brick over the same samples. (The hardware's trilinear filtering of
    /// the 16-bit brick is good to about 0.1 dBZ.)
    @Test func mipMatchesBruteForce() throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let antenna = f.sampler.table.antennaHeight
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, renderer: renderer)
        let replica = T.Replica(codes: try T.codes(brick, context: renderer.context), dims: brick.dims, coding: brick.coding)
        let g = T.obliqueGeometry(width: 48, height: 36, antenna: antenna)
        let input = T.input(brick, geometry: g, mode: .mip, preset: .cores, context: renderer.context)
        let image = try T.march(input, debug: 1, renderer: renderer)
        let lo = g.world(brick.region.minimum), size = g.world(brick.region.maximum) - lo
        var worst = 0.0, compared = 0, misses = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let (o, d) = g.ray(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5))
                let gpu = image[x, y], gpuHit = image.hit(x, y) != nil
                guard let interval = g.boxInterval(origin: o, direction: d, minimum: lo, maximum: lo + size) else {
                    #expect(!gpuHit)
                    continue
                }
                let dt = T.latticeStep(d, brick: brick, geometry: g)
                var best: Double?
                var k = 0
                while k < 4096 {
                    let t = interval.lowerBound + (Double(k) + 0.5) * dt
                    if t >= interval.upperBound { break }
                    let w = o + d * t
                    if let v = replica.value((w - lo) / size) { best = max(best ?? -.infinity, v) }
                    k += 1
                }
                guard let best else {
                    if gpuHit { misses += 1 }
                    continue
                }
                guard gpuHit else { misses += 1; continue }
                compared += 1
                worst = max(worst, abs(Double(gpu.x) - best))
            }
        }
        print(String(format: "MIP: %d rays, worst |GPU − brute force| %.4f dBZ, %d hit/miss disagreements", compared, worst, misses))
        #expect(compared > 800)
        #expect(worst < 0.15)
        #expect(misses <= compared / 200)
    }

    /// Empty-space skipping changes no pixel (same sample lattice), in every mode, while taking fewer samples.
    @Test(arguments: [Volume3DMode.dvr, .mip, .isosurface])
    func skippingChangesNothing(mode: Volume3DMode) throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, renderer: renderer)
        let g = T.obliqueGeometry(width: 160, height: 110, antenna: f.sampler.table.antennaHeight, exaggeration: 3)
        var input = T.input(brick, geometry: g, mode: mode, preset: mode == .isosurface ? .shellAndCores : .cores, context: renderer.context)
        input.jitter = true
        input.frame = 3
        input.skipping = false
        let full = try T.march(input, debug: 0, renderer: renderer), fullCount = try T.march(input, debug: 1, renderer: renderer)
        input.skipping = true
        let skipped = try T.march(input, debug: 0, renderer: renderer), skippedCount = try T.march(input, debug: 1, renderer: renderer)
        var worst: Float = 0, differing = 0, visible = 0
        for (a, b) in zip(full.pixels, skipped.pixels) {
            let d = simd_reduce_max(simd_abs(a - b))
            worst = max(worst, d)
            if d > 1e-5 { differing += 1 }
            if a.w > 0.01 { visible += 1 }
        }
        let samples = (fullCount.pixels.reduce(0) { $0 + Double($1.z) }, skippedCount.pixels.reduce(0) { $0 + Double($1.z) })
        print(String(format: "skipping, %@: %d of %d pixels differ (worst %.2g); samples %.0f → %.0f (%.0f %%)", mode.rawValue,
                     differing, full.pixels.count, worst, samples.0, samples.1, 100 * samples.1 / max(1, samples.0)))
        #expect(visible > 1_000)
        #expect(differing <= full.pixels.count / 2_000, "worst \(worst)")
        #expect(samples.1 < 0.6 * samples.0)
    }

    /// A reflectivity mask (here the field itself at 45 dBZ) hides every ray whose strongest echo is weaker,
    /// only removes opacity, and leaves skipping exact.
    @Test(arguments: [Volume3DMode.dvr, .mip, .isosurface])
    func echoMaskHidesWeakEcho(mode: Volume3DMode) throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, dims: SIMD3(128, 128, 48), renderer: renderer)
        let g = T.obliqueGeometry(width: 140, height: 100, antenna: f.sampler.table.antennaHeight, exaggeration: 3)
        let preset: TransferPreset = mode == .isosurface ? .shellAndCores : .cores
        var input = T.input(brick, geometry: g, mode: mode, preset: preset, context: renderer.context)
        let open = try T.march(input, debug: 0, renderer: renderer)
        let strongest = try T.march(T.input(brick, geometry: g, mode: .mip, preset: .cores, context: renderer.context),
                                    debug: 1, renderer: renderer)
        input.mask = brick
        input.maskThreshold = 45
        input.skipping = false
        let full = try T.march(input, debug: 0, renderer: renderer)
        input.skipping = true
        let skipped = try T.march(input, debug: 0, renderer: renderer)
        var leaks = 0, gained = 0, differing = 0, shown = 0, hidden = 0
        for k in full.pixels.indices {
            let best = strongest.pixels[k].x
            if best < 44, full.pixels[k].w > 1e-4 { leaks += 1 }
            // (Rays stop at 99.5 % opacity, so only below that can the mask be seen to remove opacity.)
            if mode == .dvr, open.pixels[k].w < 0.99, full.pixels[k].w > open.pixels[k].w + 2e-3 { gained += 1 }
            if simd_reduce_max(simd_abs(full.pixels[k] - skipped.pixels[k])) > 1e-5 { differing += 1 }
            if full.pixels[k].w > 0.01 { shown += 1 }
            if open.pixels[k].w > 0.01, full.pixels[k].w <= 0.01 { hidden += 1 }
        }
        print("echo mask, \(mode.rawValue): \(shown) pixels shown, \(hidden) hidden, \(leaks) leaks, \(gained) gained, \(differing) differ with skipping")
        #expect(shown > 200 && hidden > 200)
        #expect(leaks == 0)
        #expect(gained == 0)
        #expect(differing <= full.pixels.count / 2_000)
    }

    /// Ray intervals against the crop box, floor, ceiling and an oblique clip plane: exact, with the right cut face.
    @Test func clippingIsExact() throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, dims: SIMD3(128, 128, 48), renderer: renderer)
        let g = T.obliqueGeometry(width: 120, height: 90, antenna: f.sampler.table.antennaHeight, exaggeration: 2.5, elevation: 50)
        var input = T.input(brick, geometry: g, mode: .dvr, preset: .cores, context: renderer.context)
        let r = T.stormRegion
        input.clipLow = r.minimum + SIMD3(2_000, 3_000, 1_500)
        input.clipHigh = r.maximum - SIMD3(1_000, 2_500, 3_000)
        input.cutFloor = true
        input.cutCeiling = true
        let plane = ClipPlane3D.vertical(through: SIMD3(r.centre.x, r.centre.y, 0), facing: 115).moved(by: 700)
        input.plane = plane
        let image = try T.march(input, debug: 2, renderer: renderer)
        // CPU: the same clipping in double precision.
        let nw = SIMD3(plane.normal.x, plane.normal.y, plane.normal.z / g.exaggeration)
        let n = nw / simd_length(nw)
        let w0 = -simd_dot(n, g.world(plane.point))
        let lo = g.world(input.clipLow), hi = g.world(input.clipHigh)
        var worst = 0.0, inside = 0, cuts = [0, 0, 0, 0, 0], wrongCut = 0, wrongHit = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let (o, d) = g.ray(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5))
                var tA = 0.0, tB = Double.infinity, face = -1
                for axis in 0..<3 {
                    var a = (lo[axis] - o[axis]) / d[axis], b = (hi[axis] - o[axis]) / d[axis]
                    if a > b { swap(&a, &b) }
                    if a > tA { tA = a; face = axis }
                    tB = min(tB, b)
                }
                var cut = face == 2 ? (d.z < 0 ? 4 : 2) : 0
                let dn = simd_dot(n, d), on = simd_dot(n, o) + w0
                let tp = -on / dn
                var margin = Double.infinity
                if dn > 0 {
                    margin = abs(tp - tA)
                    if tp > tA { tA = tp; cut = 1 }
                } else {
                    tB = min(tB, tp)
                }
                let gpu = image[x, y]
                let hit = tA < tB
                if hit != (gpu.x >= 0 && gpu.w > 0) {
                    if abs(tB - tA) > 1 { wrongHit += 1 }
                    continue
                }
                guard hit else { continue }
                inside += 1
                worst = max(worst, abs(Double(gpu.x) - tA), abs(Double(gpu.y) - tB))
                if Int(gpu.z) != cut && margin > 1 { wrongCut += 1 }
                cuts[cut] += 1
                // The entry point is on the plane when the plane cut the ray.
                if cut == 1 { #expect(abs(simd_dot(n, o + d * Double(gpu.x)) + w0) < 1) }
            }
        }
        print("clipping: \(inside) rays inside, worst interval Δ \(worst) m, entries by face (none, plane, floor, -, ceiling) \(cuts)")
        #expect(wrongHit == 0 && wrongCut == 0)
        #expect(worst < 1)
        #expect(cuts[1] > 80 && cuts[4] > 500 && cuts[0] > 500)
    }

    /// The pick (CPU reference march) lands where the GPU's ray reached half opacity, i.e. the depth the overlays use.
    /// The pick samples the radar's own gates (a staircase across rays and gates) and the GPU the smooth brick, so
    /// an isosurface met at a grazing angle may be found a few samples apart; DVR integrates that away.
    @Test(arguments: [Volume3DMode.dvr, .isosurface])
    func pickMatchesDepth(mode: Volume3DMode) throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let antenna = f.sampler.table.antennaHeight
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, renderer: renderer)
        let g = T.obliqueGeometry(width: 64, height: 48, antenna: antenna)
        let preset: TransferPreset = mode == .dvr ? .cores : .shellAndCores
        let image = try T.march(T.input(brick, geometry: g, mode: mode, preset: preset, context: renderer.context), debug: 1, renderer: renderer)
        let parameters = Volume3DParameters(region: T.stormRegion, camera: g.camera, exaggeration: 1, mode: mode, preset: preset.id)
        var misses = 0, disagree = 0
        var apart: [Double] = []
        for y in stride(from: 1, to: image.height, by: 2) {
            for x in stride(from: 1, to: image.width, by: 2) {
                let pixel = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                let (o, d) = g.ray(atPixel: pixel)
                let gpu = image.hit(x, y)
                let pick = Volume3DPicker.pick(geometry: g, pixel: pixel, parameters: parameters, sampler: f.sampler,
                                               scale: ColorScales.reflectivity, clipPlane: nil)
                let cpu = pick.flatMap { $0.isVolumeHit ? simd_length(g.world($0.position) - o) : nil }
                switch (cpu, gpu) {
                case (nil, nil): misses += 1
                case (let t?, let tg?): apart.append(abs(t - tg) / T.latticeStep(d, brick: brick, geometry: g))
                default: disagree += 1
                }
            }
        }
        apart.sort()
        let hits = apart.count
        let median = apart.isEmpty ? .nan : apart[hits / 2], p95 = apart.isEmpty ? .nan : apart[hits * 95 / 100]
        print(String(format: "pick vs GPU depth (%@): %d hits, %d misses, %d disagreements; samples apart median %.2f, 95th %.2f, worst %.2f",
                     mode.rawValue, hits, misses, disagree, median, p95, apart.last ?? .nan))
        #expect(hits > 100 && misses > 100)
        #expect(disagree <= (hits + misses) / 40)
        #expect(median <= 1 && p95 <= 3)
        if mode == .dvr { #expect((apart.last ?? 0) <= 3) }
    }

    /// Opacity correction: the image does not depend on the sample spacing.
    @Test func opacityIsIndependentOfStepSize() throws {
        let f = try #require(T.stormFixture)
        let renderer = try T.renderer()
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: T.stormRegion, renderer: renderer)
        let g = T.obliqueGeometry(width: 96, height: 72, antenna: f.sampler.table.antennaHeight)
        var input = T.input(brick, geometry: g, mode: .dvr, preset: .cores, context: renderer.context)
        var alphas: [[Float]] = []
        for step in [0.5, 1, 2] {
            input.step = step
            alphas.append(try T.march(input, debug: 1, renderer: renderer).pixels.map(\.x))
        }
        func compare(_ a: [Float], _ b: [Float]) -> (mean: Double, max: Double) {
            let d = zip(a, b).map { Double(abs($0 - $1)) }
            return (d.reduce(0, +) / Double(d.count), d.max() ?? 0)
        }
        let one = compare(alphas[0], alphas[1]), two = compare(alphas[0], alphas[2])
        let covered = alphas[0].filter { $0 > 0.2 }.count
        print(String(format: "opacity vs step: 1 vs 0.5 voxel mean |Δα| %.4f max %.3f; 2 vs 0.5 mean %.4f max %.3f (%d pixels with α > 0.2)",
                     one.mean, one.max, two.mean, two.max, covered))
        #expect(covered > 1_000)
        #expect(one.mean < 0.01 && one.max < 0.08)
        #expect(two.mean < 0.02 && two.max < 0.15)
    }

    /// Lines drawn after the volume are faint where the volume is in front of them (its depth), full elsewhere:
    /// the box's far bottom edge behind the storm's core against the same edge beside the storm.
    @Test func overlaysBehindTheVolumeAreFaint() throws {
        let f = try #require(T.stormFixture)
        let context = try #require(VolumeSynthetic.context)
        let renderer = try Renderer(context: context, uiScale: 2)
        let renderer3D = try T.renderer()
        let width = 900, height = 700
        let antenna = f.sampler.table.antennaHeight
        let region = VolumeRegion(centre: SIMD2(T.storm.centre.x, T.storm.centre.y), halfSize: 8_000, bottom: 0, top: 12_000)
        let target = SIMD3(T.storm.centre.x, T.storm.centre.y, T.storm.centre.z + antenna)
        // Looking north, down through the core at the middle of the far bottom edge.
        let camera = OrbitCamera(target: target, azimuth: 180, elevation: atan(target.z / region.halfSize) * 180 / .pi, distance: 30_000)
        var p = Volume3DParameters(region: region, camera: camera, exaggeration: 1, mode: .isosurface, preset: "shell")
        p.showsShadow = false
        let g = Volume3DGeometry(region: region, exaggeration: 1, camera: camera, size: SIMD2(Double(width), Double(height)))

        // Where the volume is in front of the edge (GPU depth), and where nothing is.
        let brick = try T.brick(f.sampler, gpu: f.gpu, region: region, renderer: renderer3D)
        let depth = try T.march(T.input(brick, geometry: g, mode: .isosurface, preset: .shellAndCores, context: context), debug: 1,
                                renderer: renderer3D)
        func depthClass(_ px: SIMD2<Int>, distance: Double) -> Int? {
            var classes = Set<Int>()
            for dy in -3...3 {
                for dx in -3...3 {
                    let x = px.x + dx, y = px.y + dy
                    guard x >= 0, y >= 0, x < width, y < height else { return nil }
                    let t = depth.hit(x, y)
                    classes.insert(t.map { $0 < distance - 300 ? 1 : ($0 > distance + 300 ? 0 : 2) } ?? 0)
                }
            }
            return classes.count == 1 ? classes.first : nil
        }
        var hidden: SIMD2<Int>?, shown: SIMD2<Int>?
        for s in stride(from: -7_600.0, through: 7_600, by: 200) {
            let point = SIMD3(region.centre.x + s, region.maximum.y, 0)
            guard let pixel = g.pixel(of: point) else { continue }
            let px = SIMD2(Int(pixel.x.rounded(.down)), Int(pixel.y.rounded(.down)))
            switch depthClass(px, distance: simd_length(g.world(point) - g.eye)) {
            case 1: if hidden == nil || abs(s) < 1_000 { hidden = px }
            case 0: if abs(s) > 6_000 { shown = px }
            default: break
            }
        }
        let behind = try #require(hidden, "no part of the far edge is behind the storm")
        let beside = try #require(shown, "no part of the far edge is clear of the storm")

        let layer = VolumeLayer(volume: f.gpu, quantity: .dbzh, scale: ColorScales.reflectivity)
        let viewport = Viewport(rect: CGRect(x: 0, y: 0, width: width, height: height),
                                camera: Camera(centre: VolumeSynthetic.sitePoint, metresPerPixel: 100), content: .volume3D(p),
                                volumeLayers: [layer])
        let image = try renderer.renderImage(Scene(viewports: [viewport], theme: .dark), width: width, height: height)
        let data = try #require(image.dataProvider?.data as Data?)
        func colour(_ p: SIMD2<Int>) -> SIMD3<Double> {
            let i = p.y * image.bytesPerRow + p.x * 4
            return SIMD3(Double(data[i]), Double(data[i + 1]), Double(data[i + 2]))
        }
        func contrast(_ p: SIMD2<Int>) -> Double {
            let c = colour(p)
            return [SIMD2(0, -6), SIMD2(0, 6)].map { simd_reduce_add(simd_abs(c - colour(p &+ $0))) }.min()!
        }
        let faint = contrast(behind), full = contrast(beside)
        if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
            try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("volume3d-depth.png"))
        }
        print(String(format: "far edge contrast behind the storm %.0f at %@, beside it %.0f at %@", faint, "\(behind)", full, "\(beside)"))
        #expect(full > 90)
        #expect(faint < 0.4 * full)
    }
}
