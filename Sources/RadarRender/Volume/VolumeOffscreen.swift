import CoreGraphics
import Foundation
import Metal

/// Offscreen rendering of the volume views: PNG output for the debug tool, raw sample readback for tests,
/// GPU timing for the performance tests.
extension VolumeRenderer {
    /// Renders `draw` into a new `width × height` target cleared to `background` and returns an sRGB image.
    /// `prepare` runs on the command buffer before the render pass (e.g. `prepareMaxPanels`). Blocks until done.
    public func renderImage(width: Int, height: Int, background: RGBA8 = Theme.dark.background,
                            prepare: (MTLCommandBuffer) -> Void = { _ in },
                            draw: (MTLRenderCommandEncoder) -> Void) throws -> CGImage {
        let texture = try makeTarget(width: width, height: height, format: context.colorPixelFormat, storage: .shared)
        let bg = background.floats
        try run(target: texture, clear: MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1),
                prepare: prepare, draw: draw)
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        let isBGRA = context.colorPixelFormat == .bgra8Unorm || context.colorPixelFormat == .bgra8Unorm_srgb
        let info: UInt32 = isBGRA
            ? CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw RenderError.resource("image")
        }
        return image
    }

    /// Debug render of a section: per pixel (value, state, entry + 64·(entry2 + 1), weight), row-major.
    func debugSection(_ view: SectionView, options: SectionOptions, sampler: VolumeSampler, width: Int, height: Int)
        throws -> [SIMD4<Float>] {
        let style = VolumeStyle(scale: ColorScales.reflectivity, context: context)
        return try renderDebug(width: width, height: height) { encoder in
            encodeSection(view, options: options, sampler: sampler, style: style, targetSize: SIMD2(width, height),
                          encoder: encoder, debug: true)
        }
    }

    /// Debug render of a plan product (see `planDebugFragment`); uncovered pixels read (−1, 0, −1, 0).
    func debugPlan(_ product: PlanProduct, sampler: VolumeSampler, camera: Camera, width: Int, height: Int)
        throws -> [SIMD4<Float>] {
        let style = VolumeStyle(scale: ColorScales.reflectivity, context: context)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        return try renderDebug(width: width, height: height) { encoder in
            encodePlan(product, sampler: sampler, style: style, camera: camera,
                       centrePixel: SIMD2(Double(width) / 2, Double(height) / 2), rect: rect,
                       targetSize: SIMD2(width, height), encoder: encoder, debug: true)
        }
    }

    func renderDebug(width: Int, height: Int, draw: (MTLRenderCommandEncoder) -> Void) throws -> [SIMD4<Float>] {
        let texture = try makeTarget(width: width, height: height, format: Self.debugPixelFormat, storage: .shared)
        try run(target: texture, clear: MTLClearColor(red: -2, green: 0, blue: -1, alpha: 0), prepare: { _ in }, draw: draw)
        var result = [SIMD4<Float>](repeating: .zero, count: width * height)
        result.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                texture.getBytes(base, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        return result
    }

    /// Median GPU time (ms) of `frames` renders (after a warm-up) into a private `width × height` target.
    public func measureGPUTime(width: Int, height: Int, frames: Int = 20, prepare: (MTLCommandBuffer) -> Void = { _ in },
                               draw: (MTLRenderCommandEncoder) -> Void) throws -> Double {
        let texture = try makeTarget(width: width, height: height, format: context.colorPixelFormat, storage: .private)
        var times: [Double] = []
        let warmUp = 20
        for _ in 0..<(frames + warmUp) {
            let t = try run(target: texture, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1), prepare: prepare, draw: draw)
            times.append(t)
        }
        let measured = times.dropFirst(warmUp).sorted()
        return measured.isEmpty ? .nan : measured[measured.count / 2]
    }

    /// GPU time (ms) of one compute-only command buffer (e.g. a side-panel refresh).
    public func measureComputeTime(_ encode: (MTLCommandBuffer) -> Void) throws -> Double {
        guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.resource("command buffer") }
        encode(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw RenderError.resource("compute: \(error.localizedDescription)") }
        return (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
    }

    @discardableResult
    private func run(target: MTLTexture, clear: MTLClearColor, prepare: (MTLCommandBuffer) -> Void,
                     draw: (MTLRenderCommandEncoder) -> Void) throws -> Double {
        guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.resource("command buffer") }
        prepare(commandBuffer)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = clear
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RenderError.resource("render encoder")
        }
        draw(encoder)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw RenderError.resource("render: \(error.localizedDescription)") }
        return (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
    }

    private func makeTarget(width: Int, height: Int, format: MTLPixelFormat, storage: MTLStorageMode) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = storage
        guard let texture = context.device.makeTexture(descriptor: d) else { throw RenderError.resource("render target") }
        return texture
    }
}
