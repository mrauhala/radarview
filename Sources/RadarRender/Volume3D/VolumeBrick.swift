import Foundation
import Metal
import RadarModel
import simd
import Synchronization

/// Value coding of a brick: code = 8 + (value − lo) · codesPerUnit, clamped to the 65 527 value codes.
public struct BrickCoding: Hashable, Sendable {
    public var lo: Double
    public var hi: Double
    public var step: Double { (hi - lo) / BrickCode.valueCodes }

    /// Per family, wide enough for any realistic value; the undetect floor lies inside.
    public static func coding(for quantity: Quantity, floor: Double?) -> BrickCoding {
        var c: BrickCoding
        switch QuantityFamily(quantity) {
        case .reflectivity, .signalToNoise: c = BrickCoding(lo: -40, hi: 100)
        case .velocity: c = BrickCoding(lo: -150, hi: 150)
        case .spectrumWidth: c = BrickCoding(lo: 0, hi: 60)
        case .differentialReflectivity: c = BrickCoding(lo: -12, hi: 20)
        case .correlation, .signalQuality: c = BrickCoding(lo: 0, hi: 1.1)
        case .specificPhase: c = BrickCoding(lo: -20, hi: 40)
        case .differentialPhase: c = BrickCoding(lo: -400, hi: 400)
        case .hydroClass: c = BrickCoding(lo: 0, hi: 65_527)
        case .linearDepolarisation: c = BrickCoding(lo: -60, hi: 10)
        case .shear: c = BrickCoding(lo: -200, hi: 200)
        case .foldNumber: c = BrickCoding(lo: -20, hi: 20)
        case .confidence: c = BrickCoding(lo: -5, hi: 105)
        case .clutterCorrection: c = BrickCoding(lo: -40, hi: 100)
        case .other: c = BrickCoding(lo: -10_000, hi: 10_000)
        }
        if let floor { c.lo = min(c.lo, floor) }
        return c
    }

    public func code(_ value: Double) -> UInt16 {
        UInt16(Double(BrickCode.firstValue) + min(BrickCode.valueCodes, max(0, ((value - lo) / step).rounded())))
    }

    public func value(_ code: UInt16) -> Double? {
        code >= BrickCode.firstValue ? lo + Double(code - BrickCode.firstValue) * step : nil
    }
}

/// GPU time of a brick build, written by a command buffer's completion handler.
final class BuildTiming: Sendable {
    private let bits = Atomic<UInt64>(0)
    func store(_ ms: Double) { bits.store(ms.bitPattern, ordering: .relaxed) }
    var milliseconds: Double? {
        let v = Double(bitPattern: bits.load(ordering: .relaxed))
        return v > 0 ? v : nil
    }
}

/// What a brick was resampled from.
struct BrickKey: Hashable {
    /// The volume, or the composite sampler.
    var volume: ObjectIdentifier
    var quantity: Quantity
    var region: VolumeRegion
    var dims: SIMD3<Int>
    var sampling: VolumeSamplingMode
    /// Composites: their combination (method, weights, session centre); 0 for one radar.
    var variant: Int = 0
    /// Built with low-confidence dimming (the sampler's): a low-confidence brick beside the codes.
    var dimmed = false
}

/// A composite brick's inputs: the members and the combination, in the session frame (the brick's AEQD centre).
struct BrickComposite {
    let sampler: CompositeSampler
    let uniforms: CompositeBrickUniforms
}

/// The volume resampled to a Cartesian grid (R16Unorm codes), its macro-cell grid (min/max codes per 8³ cells
/// with a one-voxel apron), their visibility under the current transfer function, and the column maxima.
final class VolumeBrick {
    static let cellSize = 8

    let key: BrickKey
    /// The sampler (composites: the first member's, whose quantity, rules and coding they share).
    let sampler: VolumeSampler
    /// Set for a composite brick.
    let composite: BrickComposite?
    let coding: BrickCoding
    let texture: MTLTexture
    /// R8Unorm, 1 where the voxel's value came from a gate below the confidence threshold (only with `key.dimmed`).
    let lowConfidence: MTLTexture?
    /// The dimming strength the ray march applies with `lowConfidence` (0 without).
    let dimStrength: Float
    let macro: MTLTexture
    let visible: MTLTexture
    let shadow: MTLTexture
    var macroDims: SIMD3<Int> { SIMD3(macro.width, macro.height, macro.depth) }
    /// Transfer-function key the visibility was last computed for.
    var visibilityKey: Int?
    var lastUsed: UInt64 = 0
    /// GPU milliseconds of the build, when measured.
    let timing = BuildTiming()

    var region: VolumeRegion { key.region }
    var dims: SIMD3<Int> { key.dims }
    var spacing: SIMD3<Double> {
        let r = key.region
        return SIMD3(2 * r.halfSize / Double(dims.x), 2 * r.halfSize / Double(dims.y), (r.top - r.bottom) / Double(dims.z))
    }

    var byteCount: Int {
        texture.allocatedSize + (lowConfidence?.allocatedSize ?? 0) + macro.allocatedSize + visible.allocatedSize + shadow.allocatedSize
    }

    /// - Parameter dimStrength: low-confidence dimming (with `key.dimmed`; the composite's, or the sampler's).
    init?(key: BrickKey, sampler: VolumeSampler, composite: BrickComposite? = nil, dimStrength: Float = 0, device: MTLDevice) {
        self.key = key
        self.sampler = sampler
        self.composite = composite
        coding = .coding(for: key.quantity, floor: sampler.table.rules.undetectFloor)
        func texture3D(_ format: MTLPixelFormat, _ size: SIMD3<Int>, _ label: String) -> MTLTexture? {
            let d = MTLTextureDescriptor()
            d.textureType = .type3D
            d.pixelFormat = format
            d.width = size.x; d.height = size.y; d.depth = size.z
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            let t = device.makeTexture(descriptor: d)
            t?.label = label
            return t
        }
        let cells = (key.dims &+ (Self.cellSize - 1)) / Self.cellSize
        let s = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm, width: key.dims.x, height: key.dims.y, mipmapped: false)
        s.usage = [.shaderRead, .shaderWrite]
        s.storageMode = .private
        guard let texture = texture3D(.r16Unorm, key.dims, "Brick \(key.quantity.name)"),
              let macro = texture3D(.rg16Uint, cells, "Brick macro cells"),
              let visible = texture3D(.r8Uint, cells, "Brick visible cells"),
              let shadow = device.makeTexture(descriptor: s) else { return nil }
        shadow.label = "Brick shadow"
        if key.dimmed, dimStrength > 0 {
            guard let low = texture3D(.r8Unorm, key.dims, "Brick low confidence") else { return nil }
            lowConfidence = low
            self.dimStrength = dimStrength
        } else {
            lowConfidence = nil
            self.dimStrength = 0
        }
        self.texture = texture
        self.macro = macro
        self.visible = visible
        self.shadow = shadow
    }

    var uniforms: BrickUniforms {
        let r = key.region
        let sp = spacing
        return BrickUniforms(origin: SIMD4(Float(r.centre.x - r.halfSize), Float(r.centre.y - r.halfSize), Float(r.bottom), 0),
                             spacing: SIMD4(Float(sp.x), Float(sp.y), Float(sp.z), 0),
                             dims: SIMD4(Int32(dims.x), Int32(dims.y), Int32(dims.z), key.sampling.rawValue),
                             coding: SIMD4(Float(coding.lo), Float(1 / coding.step), Float(coding.hi), lowConfidence != nil ? 1 : 0))
    }

    func macroUniforms(mode: Int32 = 0, levels: [Double] = [], masked: Bool = false) -> MacroUniforms {
        var iso = SIMD4<Float>(repeating: 0)
        for (i, l) in levels.prefix(4).enumerated() { iso[i] = Float(l) }
        let m = macroDims
        return MacroUniforms(dims: SIMD4(Int32(dims.x), Int32(dims.y), Int32(dims.z), Int32(Self.cellSize)),
                             cells: SIMD4(Int32(m.x), Int32(m.y), Int32(m.z), mode),
                             coding: SIMD4(Float(coding.lo), Float(coding.step), 0, 0), iso: iso,
                             counts: SIMD4(Int32(min(4, levels.count)), masked ? 1 : 0, 0, 0))
    }
}

/// Compute pipelines of the brick and their encoding.
final class BrickBuilder {
    let build: MTLComputePipelineState
    let probe: MTLComputePipelineState
    let compositeBuild: MTLComputePipelineState
    let compositeProbe: MTLComputePipelineState
    let macro: MTLComputePipelineState
    let visibility: MTLComputePipelineState
    let shadow: MTLComputePipelineState
    /// Bound as the low-confidence output of builds without one (never written).
    let noLowConfidence: MTLTexture

    init(context: RenderContext) throws {
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let f = context.library.makeFunction(name: name) else { throw RenderError.shader("missing function \(name)") }
            return try context.device.makeComputePipelineState(function: f)
        }
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .r8Unorm
        d.width = 1; d.height = 1; d.depth = 1
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let dummy = context.device.makeTexture(descriptor: d) else { throw RenderError.resource("brick low-confidence placeholder") }
        dummy.label = "Brick low confidence (none)"
        noLowConfidence = dummy
        build = try pipeline("brickBuildKernel")
        probe = try pipeline("brickProbeKernel")
        compositeBuild = try pipeline("compositeBrickBuildKernel")
        compositeProbe = try pipeline("compositeBrickProbeKernel")
        macro = try pipeline("brickMacroKernel")
        visibility = try pipeline("brickVisibilityKernel")
        shadow = try pipeline("brickShadowKernel")
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ size: SIMD3<Int>) {
        encoder.setComputePipelineState(pipeline)
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w / (size.z > 1 ? 2 : 1))
        let group = MTLSize(width: w, height: min(h, 8), depth: size.z > 1 ? 2 : 1)
        encoder.dispatchThreads(MTLSize(width: size.x, height: size.y, depth: size.z), threadsPerThreadgroup: group)
    }

    /// Resampling, macro cells and shadow, in `commandBuffer`.
    func encodeBuild(_ brick: VolumeBrick, commandBuffer: MTLCommandBuffer) {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.label = "Brick \(brick.key.quantity.name) \(brick.dims.x)×\(brick.dims.y)×\(brick.dims.z)"
        var u = brick.uniforms
        encoder.setBytes(&u, length: MemoryLayout<BrickUniforms>.stride, index: 0)
        if let c = brick.composite {
            var cu = c.uniforms
            encoder.setBytes(&cu, length: MemoryLayout<CompositeBrickUniforms>.stride, index: 1)
            encoder.setBuffer(c.sampler.pointerBuffer, offset: 0, index: 2)
            encoder.useResources(c.sampler.resources, usage: .read)
            encoder.setTexture(brick.texture, index: 0)
            encoder.setTexture(brick.lowConfidence ?? noLowConfidence, index: 1)
            dispatch(encoder, compositeBuild, brick.dims)
        } else {
            encoder.setBuffer(brick.sampler.tableBuffer, offset: 0, index: 1)
            encoder.setBuffer(brick.sampler.argumentBuffer, offset: 0, index: 2)
            encoder.useResources(brick.sampler.resources, usage: .read)
            encoder.setTexture(brick.texture, index: 0)
            encoder.setTexture(brick.lowConfidence ?? noLowConfidence, index: 1)
            dispatch(encoder, build, brick.dims)
        }
        var m = brick.macroUniforms()
        encoder.setBytes(&m, length: MemoryLayout<MacroUniforms>.stride, index: 0)
        encoder.setTexture(brick.texture, index: 0)
        encoder.setTexture(brick.macro, index: 1)
        dispatch(encoder, macro, brick.macroDims)
        encoder.setTexture(brick.shadow, index: 1)
        dispatch(encoder, shadow, SIMD3(brick.dims.x, brick.dims.y, 1))
        encoder.endEncoding()
        brick.visibilityKey = nil
    }

    /// Visibility of the macro cells for a mode (0 opacity table, 1 any value, 2 levels).
    func encodeVisibility(_ brick: VolumeBrick, mode: Int32, scale: ScaleUniforms, opacity: [Float], levels: [IsoLevel],
                          masked: Bool = false, key: Int, commandBuffer: MTLCommandBuffer) {
        guard brick.visibilityKey != key, let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.label = "Brick visibility"
        var m = brick.macroUniforms(mode: mode, levels: levels.map(\.value), masked: masked)
        var s = scale
        encoder.setBytes(&m, length: MemoryLayout<MacroUniforms>.stride, index: 0)
        encoder.setBytes(&s, length: MemoryLayout<ScaleUniforms>.stride, index: 1)
        opacity.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
        encoder.setTexture(brick.macro, index: 0)
        encoder.setTexture(brick.visible, index: 1)
        dispatch(encoder, visibility, brick.macroDims)
        encoder.endEncoding()
        brick.visibilityKey = key
    }

    /// Codes the build kernel computes at arbitrary true-space points (tests).
    func probeCodes(_ brick: VolumeBrick, points: [SIMD3<Double>], context: RenderContext) -> [UInt16]? {
        probeCodesAndConfidence(brick, points: points, context: context)?.map(\.code)
    }

    /// Codes and low-confidence flags the build kernel computes at arbitrary true-space points (tests).
    func probeCodesAndConfidence(_ brick: VolumeBrick, points: [SIMD3<Double>], context: RenderContext) -> [(code: UInt16, low: Bool)]? {
        guard !points.isEmpty,
              let input = context.device.makeBuffer(bytes: points.map { SIMD4<Float>(Float($0.x), Float($0.y), Float($0.z), 0) },
                                                    length: points.count * 16, options: .storageModeShared),
              let output = context.device.makeBuffer(length: points.count * 4, options: .storageModeShared),
              let cb = context.queue.makeCommandBuffer(), let encoder = cb.makeComputeCommandEncoder() else { return nil }
        var u = brick.uniforms
        var count = UInt32(points.count)
        encoder.setBytes(&u, length: MemoryLayout<BrickUniforms>.stride, index: 0)
        if let c = brick.composite {
            var cu = c.uniforms
            encoder.setComputePipelineState(compositeProbe)
            encoder.setBytes(&cu, length: MemoryLayout<CompositeBrickUniforms>.stride, index: 1)
            encoder.setBuffer(c.sampler.pointerBuffer, offset: 0, index: 2)
            encoder.useResources(c.sampler.resources, usage: .read)
        } else {
            encoder.setComputePipelineState(probe)
            encoder.setBuffer(brick.sampler.tableBuffer, offset: 0, index: 1)
            encoder.setBuffer(brick.sampler.argumentBuffer, offset: 0, index: 2)
            encoder.useResources(brick.sampler.resources, usage: .read)
        }
        encoder.setBuffer(input, offset: 0, index: 3)
        encoder.setBuffer(output, offset: 0, index: 4)
        encoder.setBytes(&count, length: 4, index: 5)
        encoder.dispatchThreads(MTLSize(width: points.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(points.count, probe.threadExecutionWidth), height: 1, depth: 1))
        encoder.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let p = output.contents().bindMemory(to: UInt32.self, capacity: points.count)
        return (0..<points.count).map { (UInt16(truncatingIfNeeded: p[$0]), brick.composite == nil && p[$0] & 0x10000 != 0) }
    }

    /// Codes and deciding radars (session index, −1 none) of a composite brick at arbitrary points (tests).
    func probeComposite(_ brick: VolumeBrick, points: [SIMD3<Double>], context: RenderContext) -> [(code: UInt16, source: Int)]? {
        guard brick.composite != nil, let raw = probeRaw(brick, points: points, context: context) else { return nil }
        return raw.map { (UInt16(truncatingIfNeeded: $0), Int($0 >> 16) - 1) }
    }

    private func probeRaw(_ brick: VolumeBrick, points: [SIMD3<Double>], context: RenderContext) -> [UInt32]? {
        guard let c = brick.composite, !points.isEmpty,
              let input = context.device.makeBuffer(bytes: points.map { SIMD4<Float>(Float($0.x), Float($0.y), Float($0.z), 0) },
                                                    length: points.count * 16, options: .storageModeShared),
              let output = context.device.makeBuffer(length: points.count * 4, options: .storageModeShared),
              let cb = context.queue.makeCommandBuffer(), let encoder = cb.makeComputeCommandEncoder() else { return nil }
        var u = brick.uniforms
        var cu = c.uniforms
        var count = UInt32(points.count)
        encoder.setComputePipelineState(compositeProbe)
        encoder.setBytes(&u, length: MemoryLayout<BrickUniforms>.stride, index: 0)
        encoder.setBytes(&cu, length: MemoryLayout<CompositeBrickUniforms>.stride, index: 1)
        encoder.setBuffer(c.sampler.pointerBuffer, offset: 0, index: 2)
        encoder.useResources(c.sampler.resources, usage: .read)
        encoder.setBuffer(input, offset: 0, index: 3)
        encoder.setBuffer(output, offset: 0, index: 4)
        encoder.setBytes(&count, length: 4, index: 5)
        encoder.dispatchThreads(MTLSize(width: points.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(points.count, compositeProbe.threadExecutionWidth), height: 1, depth: 1))
        encoder.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let p = output.contents().bindMemory(to: UInt32.self, capacity: points.count)
        return (0..<points.count).map { p[$0] }
    }
}

/// Bricks by what they were resampled from, least recently used evicted beyond a byte budget.
final class BrickCache {
    private(set) var bricks: [BrickKey: VolumeBrick] = [:]
    let byteLimit: Int
    private var clock: UInt64 = 0

    init(byteLimit: Int = 1_600 << 20) {
        self.byteLimit = byteLimit
    }

    var byteCount: Int { bricks.values.reduce(0) { $0 + $1.byteCount } }

    func cached(_ key: BrickKey) -> VolumeBrick? {
        guard let b = bricks[key] else { return nil }
        clock += 1
        b.lastUsed = clock
        return b
    }

    /// The brick for `key`, created and its build encoded into `commandBuffer` when missing.
    func brick(_ key: BrickKey, sampler: VolumeSampler, composite: BrickComposite? = nil, dimStrength: Float = 0, builder: BrickBuilder,
               context: RenderContext, commandBuffer: MTLCommandBuffer, protecting: Set<BrickKey> = []) -> VolumeBrick? {
        if let b = cached(key) { return b }
        guard let b = VolumeBrick(key: key, sampler: sampler, composite: composite, dimStrength: dimStrength, device: context.device)
        else { return nil }
        builder.encodeBuild(b, commandBuffer: commandBuffer)
        clock += 1
        b.lastUsed = clock
        bricks[key] = b
        evict(protecting: protecting.union([key]))
        return b
    }

    /// The most recent brick of the same volume and quantity (any region): shown, clipped, while a region drag
    /// is in progress.
    func latest(volume: ObjectIdentifier, quantity: Quantity) -> VolumeBrick? {
        bricks.values.filter { $0.key.volume == volume && $0.key.quantity == quantity }.max { $0.lastUsed < $1.lastUsed }
    }

    private func evict(protecting: Set<BrickKey>) {
        var total = byteCount
        while total > byteLimit {
            guard let victim = bricks.values.filter({ !protecting.contains($0.key) }).min(by: { $0.lastUsed < $1.lastUsed }) else { break }
            total -= victim.byteCount
            bricks[victim.key] = nil
        }
    }

    func removeAll() { bricks.removeAll() }
}
