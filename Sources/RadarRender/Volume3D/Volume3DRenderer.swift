import Foundation
import Metal
import RadarModel
import simd

/// One ray-marched image of a brick.
struct MarchInput {
    var brick: VolumeBrick
    var fusion: VolumeBrick?
    /// 0 none, 1 quantity (`fusion`), 2 height.
    var fusionKind: Int32 = 0
    var geometry: Volume3DGeometry
    var mode: Volume3DMode
    /// Minimum instead of maximum intensity (correlation coefficient).
    var minimum = false
    /// Crop box (true space), intersected with the brick.
    var clipLow: SIMD3<Double>
    var clipHigh: SIMD3<Double>
    var cutFloor = false
    var cutCeiling = false
    var plane: ClipPlane3D?
    var levels: [IsoLevel] = []
    var scale: ScaleUniforms
    var fusionScale: ScaleUniforms
    var opacity: [Float]
    /// Sample spacing in voxels.
    var step = 1.0
    var skipping = true
    var jitter = true
    var frame = 0
    var subpixel = SIMD2<Double>(0, 0)
    var maxSteps = 4096
    /// Reflectivity brick and threshold: data shows only inside echo at least this strong (ZDR, RHOHV presets).
    var mask: VolumeBrick?
    var maskThreshold = 0.0
    /// 0 image; 1 raw values; 2 ray intervals (tests, with `encodeDebugMarch`).
    var debug: Int32 = 0
    /// What low-confidence colours are mixed towards (the background); the strengths are the bricks'.
    var dimColour = SIMD4<Float>(0, 0, 0, 1)
}

/// Pipelines of the 3D view and the ray-march pass (shared by the content encoder, offscreen tools and tests).
final class Volume3DRenderer {
    static let colourFormat = MTLPixelFormat.rgba16Float
    static let depthFormat = MTLPixelFormat.r16Float
    /// Idle frames accumulated (jittered) before the view converges and stops drawing.
    static let accumulationFrames = 8

    let context: RenderContext
    let builder: BrickBuilder
    let march: MTLRenderPipelineState
    let line: MTLRenderPipelineState
    let geoLine: MTLRenderPipelineState
    let fill: MTLRenderPipelineState
    let shadow: MTLRenderPipelineState
    let quad: MTLRenderPipelineState

    init(context: RenderContext) throws {
        self.context = context
        builder = try BrickBuilder(context: context)
        let d = MTLRenderPipelineDescriptor()
        d.label = "Ray march"
        guard let v = context.library.makeFunction(name: "marchVertex"), let f = context.library.makeFunction(name: "marchFragment") else {
            throw RenderError.shader("missing ray-march functions")
        }
        d.vertexFunction = v
        d.fragmentFunction = f
        let c = d.colorAttachments[0]!
        c.pixelFormat = Self.colourFormat
        c.isBlendingEnabled = true
        c.rgbBlendOperation = .add
        c.alphaBlendOperation = .add
        c.sourceRGBBlendFactor = .blendColor
        c.destinationRGBBlendFactor = .oneMinusBlendColor
        c.sourceAlphaBlendFactor = .blendAlpha
        c.destinationAlphaBlendFactor = .oneMinusBlendAlpha
        d.colorAttachments[1].pixelFormat = Self.depthFormat
        march = try context.device.makeRenderPipelineState(descriptor: d)
        line = try context.makeBlendedPipeline("3D lines", vertex: "scene3DLineVertex", fragment: "scene3DLineFragment")
        geoLine = try context.makeBlendedPipeline("3D basemap", vertex: "scene3DGeoLineVertex", fragment: "scene3DLineFragment")
        fill = try context.makeBlendedPipeline("3D fills", vertex: "scene3DFillVertex", fragment: "scene3DFillFragment")
        shadow = try context.makeBlendedPipeline("3D shadow", vertex: "scene3DFillVertex", fragment: "scene3DShadowFragment")
        quad = try context.makeBlendedPipeline("3D image", vertex: "textureQuadVertex", fragment: "textureQuadFragment")
        context.palettes.register(VolumeColorScales.all)
    }

    /// Reference length of the opacities (true metres): about one horizontal voxel of the standard brick.
    static func referenceLength(_ region: VolumeRegion) -> Double {
        max(250, 2 * region.halfSize / 512)
    }

    func uniforms(_ i: MarchInput, targetSize: SIMD2<Int>) -> MarchUniforms {
        let g = i.geometry, e = g.exaggeration
        let r = i.brick.region
        let boxMin = g.world(r.minimum), boxMax = g.world(r.maximum)
        let lo = g.world(simd_max(i.clipLow, r.minimum)), hi = g.world(simd_min(i.clipHigh, r.maximum))
        var plane = SIMD4<Float>(0, 0, 1, 0)
        var planeOn: Int32 = 0
        if let p = i.plane {
            let nw = SIMD3(p.normal.x, p.normal.y, p.normal.z / e)
            let n = nw / max(1e-12, simd_length(nw))
            plane = SIMD4(SIMD3<Float>(n), Float(-simd_dot(n, g.world(p.point))))
            planeOn = 1
        }
        let mode: Int32 = switch i.mode {
        case .dvr: 0
        case .mip: i.minimum ? 2 : 1
        case .isosurface: 3
        }
        var iso = SIMD4<Float>(repeating: 0), isoAlpha = SIMD4<Float>(repeating: 0)
        for (k, l) in i.levels.prefix(4).enumerated() {
            iso[k] = Float(l.value)
            isoAlpha[k] = Float(l.opacity)
        }
        let trilinear: Int32 = i.brick.sampler.table.rules.interpolable ? 1 : 0
        let fusionTrilinear: Int32 = (i.fusion?.sampler.table.rules.interpolable ?? false) ? 1 : 0
        let cuts: Int32 = (i.plane != nil ? 1 : 0) | (i.cutFloor ? 2 : 0) | (i.cutCeiling ? 4 : 0)
        let light = simd_normalize(-g.forward * 0.35 + g.up * 0.75 - g.right * 0.45)
        let m = i.brick.macroDims, dims = i.brick.dims
        let fc = i.fusion?.coding ?? i.brick.coding
        return MarchUniforms(
            eye: SIMD4(SIMD3<Float>(g.eye), Float(g.tanHalfFieldOfView)),
            right: SIMD4(SIMD3<Float>(g.right), Float(g.aspect)),
            up: SIMD4(SIMD3<Float>(g.up), Float(i.frame % 4096)),
            forward: SIMD4(SIMD3<Float>(g.forward), Float(g.far)),
            boxMin: SIMD4(SIMD3<Float>(boxMin), Float(e)),
            boxMax: SIMD4(SIMD3<Float>(boxMax), Float(Self.referenceLength(r))),
            clipMin: SIMD4(SIMD3<Float>(lo), 0), clipMax: SIMD4(SIMD3<Float>(hi), 0),
            plane: plane,
            options: SIMD4(mode, trilinear, i.skipping ? 1 : 0, cuts),
            flags: SIMD4(planeOn, i.fusionKind, Int32(min(4, i.levels.count)), fusionTrilinear),
            coding: SIMD4(Float(i.brick.coding.lo), Float(i.brick.coding.step), Float(i.step), i.jitter ? 1 : 0),
            fusionCoding: SIMD4(Float(fc.lo), Float(fc.step), 0, 0),
            iso: iso, isoAlpha: isoAlpha,
            target: SIMD4(Float(targetSize.x), Float(targetSize.y), Float(i.subpixel.x), Float(i.subpixel.y)),
            dims: SIMD4(Float(dims.x), Float(dims.y), Float(dims.z), Float(VolumeBrick.cellSize)),
            macroDims: SIMD4(Float(m.x), Float(m.y), Float(m.z), Float(i.maxSteps)),
            light: SIMD4(SIMD3<Float>(light), 0.3),
            mask: i.mask.map { SIMD4(Float(i.maskThreshold), Float($0.coding.lo), Float($0.coding.step), 1) } ?? .zero,
            debug: SIMD4(i.debug, 0, 0, 0),
            dim: SIMD4(i.brick.lowConfidence != nil ? i.brick.dimStrength : 0,
                       i.fusionKind == 1 && i.fusion?.lowConfidence != nil ? (i.fusion?.dimStrength ?? 0) : 0, 0, 0),
            dimColour: i.dimColour)
    }

    /// Visibility of the macro cells for the input's mode and transfer function (skipped when unchanged).
    func encodeVisibility(_ i: MarchInput, brick: VolumeBrick, commandBuffer: MTLCommandBuffer) {
        let mode: Int32 = i.mode == .dvr ? 0 : (i.mode == .mip ? 1 : 2)
        var h = Hasher()
        h.combine(mode)
        h.combine(i.opacity)
        for l in i.levels { h.combine(l.value) }
        h.combine(i.scale.axis)
        h.combine(i.scale.modes)
        h.combine(i.mask != nil)
        builder.encodeVisibility(brick, mode: mode, scale: i.scale, opacity: i.opacity, levels: i.levels,
                                 masked: i.mask != nil, key: h.finalize(), commandBuffer: commandBuffer)
    }

    /// Ray marches into `colour` (blended: new = weight · frame + (1 − weight) · old) and `depth`.
    func encodeMarch(_ i: MarchInput, colour: MTLTexture, depth: MTLTexture, weight: Double, commandBuffer: MTLCommandBuffer) {
        encodeVisibility(i, brick: i.brick, commandBuffer: commandBuffer)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colour
        pass.colorAttachments[0].loadAction = weight >= 1 ? .clear : .load
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[1].texture = depth
        pass.colorAttachments[1].loadAction = .dontCare
        pass.colorAttachments[1].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "3D ray march"
        encoder.setRenderPipelineState(march)
        let w = Double(min(1, max(0, weight)))
        encoder.setBlendColor(red: Float(w), green: Float(w), blue: Float(w), alpha: Float(w))
        bindMarch(i, encoder: encoder, targetSize: SIMD2(colour.width, colour.height))
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private var debugPipeline: MTLRenderPipelineState?

    /// Tests: the ray march into rgba32Float without blending (raw values with `input.debug`).
    func encodeDebugMarch(_ i: MarchInput, colour: MTLTexture, depth: MTLTexture, commandBuffer: MTLCommandBuffer) throws {
        if debugPipeline == nil {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = context.library.makeFunction(name: "marchVertex")
            d.fragmentFunction = context.library.makeFunction(name: "marchFragment")
            d.colorAttachments[0].pixelFormat = .rgba32Float
            d.colorAttachments[1].pixelFormat = Self.depthFormat
            debugPipeline = try context.device.makeRenderPipelineState(descriptor: d)
        }
        guard let pipeline = debugPipeline else { return }
        encodeVisibility(i, brick: i.brick, commandBuffer: commandBuffer)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colour
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[1].texture = depth
        pass.colorAttachments[1].loadAction = .clear
        pass.colorAttachments[1].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        bindMarch(i, encoder: encoder, targetSize: SIMD2(colour.width, colour.height))
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private func bindMarch(_ i: MarchInput, encoder: MTLRenderCommandEncoder, targetSize: SIMD2<Int>) {
        var u = uniforms(i, targetSize: targetSize)
        var s = i.scale, fs = i.fusionScale
        encoder.setFragmentBytes(&u, length: MemoryLayout<MarchUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&s, length: MemoryLayout<ScaleUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&fs, length: MemoryLayout<ScaleUniforms>.stride, index: 2)
        i.opacity.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
        encoder.setFragmentTexture(i.brick.texture, index: 0)
        encoder.setFragmentTexture(i.brick.visible, index: 1)
        encoder.setFragmentTexture(context.palettes.texture, index: 2)
        encoder.setFragmentTexture(i.fusion?.texture ?? i.brick.texture, index: 3)
        encoder.setFragmentTexture(i.brick.macro, index: 4)
        encoder.setFragmentTexture(i.mask?.texture ?? i.brick.texture, index: 5)
        // Low-confidence bricks (placeholders are never read: their strengths are 0).
        encoder.setFragmentTexture(i.brick.lowConfidence ?? i.brick.texture, index: 6)
        encoder.setFragmentTexture(i.fusion?.lowConfidence ?? i.brick.texture, index: 7)
    }

    /// Colour and depth targets of a 3D image.
    func makeTargets(width: Int, height: Int, label: String) -> (colour: MTLTexture, depth: MTLTexture)? {
        func make(_ format: MTLPixelFormat) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, width), height: max(1, height), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            let t = context.device.makeTexture(descriptor: d)
            t?.label = label
            return t
        }
        guard let c = make(Self.colourFormat), let d = make(Self.depthFormat) else { return nil }
        return (c, d)
    }
}
