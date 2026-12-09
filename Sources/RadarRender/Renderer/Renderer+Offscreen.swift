import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

extension Renderer {
    /// Renders `scene` into a new texture of `width × height` pixels and returns it as an sRGB image.
    /// Blocks until the GPU finishes.
    public func renderImage(_ scene: Scene, width: Int, height: Int) throws -> CGImage {
        let texture = try makeTarget(width: width, height: height, format: context.colorPixelFormat)
        // Frames until every view has converged (the 3D view accumulates jittered frames when still).
        for _ in 0..<32 {
            guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.resource("command buffer") }
            guard encode(scene, commandBuffer: commandBuffer, target: texture) else { throw RenderError.resource("frame slot") }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw RenderError.resource("render: \(error.localizedDescription)") }
            if !wantsFollowUpFrame { break }
        }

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

    /// Debug render of one layer: per pixel (state, ray, bin, code), row-major, for exact comparison with
    /// `PolarSampler`. Pixels the layer does not cover read as state 0 (`GateState.outside`).
    public func renderGateIndices(_ layer: PPILayer, camera: Camera, width: Int, height: Int) throws -> [SIMD4<UInt32>] {
        let texture = try makeTarget(width: width, height: height, format: RenderContext.debugPixelFormat)
        let clip = CGRect(x: 0, y: 0, width: width, height: height)
        let centre = SIMD2(Double(width) / 2, Double(height) / 2)
        guard var uniforms = Self.ppiUniforms(layer: layer, camera: camera, centrePixel: centre, theme: .dark,
                                              uiScale: uiScale, paletteRow: context.palettes.row(for: layer.scale)),
              let sweep = layer.sweep, let gpuSweep = layer.volume.sweeps[safe: layer.sweepIndex],
              let plane = gpuSweep.planes[layer.quantity] else {
            return Array(repeating: .zero, count: width * height)
        }
        let site = layer.volume.volume.site
        var coverage = [SIMD2<Float>](repeating: .zero, count: Self.coverageCapacity)
        let vertexCount = coverage.withUnsafeMutableBufferPointer { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return Self.writeCoverage(site: GeoPoint(latitude: site.latitude, longitude: site.longitude), sweep: sweep,
                                      camera: camera, centrePixel: centre, clip: clip, into: base)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        // Pixels outside the coverage polygon read like the shader's own "outside" result.
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: Double(UInt32.max), blue: Double(UInt32.max), alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let commandBuffer = context.queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RenderError.resource("command buffer")
        }
        var frame = FrameUniforms(screen: SIMD4(Float(width), Float(height), Float(uiScale), 0))
        encoder.setRenderPipelineState(context.ppiDebugPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PPIUniforms>.stride, index: 0)
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        encoder.setVertexBytes(&coverage, length: MemoryLayout<SIMD2<Float>>.stride * coverage.count, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PPIUniforms>.stride, index: 0)
        encoder.setFragmentBuffer(plane.buffer, offset: 0, index: 1)
        encoder.setFragmentTexture(gpuSweep.azimuthTexture, index: 1)
        if vertexCount > 0 { encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount) }
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        var result = [SIMD4<UInt32>](repeating: .zero, count: width * height)
        result.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                texture.getBytes(base, bytesPerRow: width * 16, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        return result
    }

    func makeTarget(width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let texture = context.device.makeTexture(descriptor: d) else { throw RenderError.resource("render target") }
        return texture
    }

    /// Average GPU time (ms) of `frames` renders of `scene` into a `width × height` target.
    /// GPU time per frame of a changing scene (`scene(n)` for frame n, e.g. a drag), and the CPU time to encode it.
    public func measureFrameTimes(width: Int, height: Int, frames: Int = 60, scene: (Int) -> Scene) throws -> FrameTimeStatistics {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: context.colorPixelFormat, width: width, height: height,
                                                         mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: d) else { throw RenderError.resource("render target") }
        var gpu: [Double] = [], cpu: [Double] = []
        let warmUp = 20
        for n in 0..<(frames + warmUp) {
            let s = scene(n)
            guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.resource("command buffer") }
            let t0 = ContinuousClock.now
            guard encode(s, commandBuffer: commandBuffer, target: texture) else { continue }
            let t1 = ContinuousClock.now
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            guard n >= warmUp else { continue }
            gpu.append((commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
            let c = t0.duration(to: t1).components
            cpu.append(Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15)
        }
        return FrameTimeStatistics(gpu: gpu, cpu: cpu)
    }

    public func measureGPUTime(_ scene: Scene, width: Int, height: Int, frames: Int = 20) throws -> Double {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: context.colorPixelFormat, width: width, height: height,
                                                         mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: d) else { throw RenderError.resource("render target") }
        var times: [Double] = []
        let warmUp = 30
        for _ in 0..<(frames + warmUp) {
            guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.resource("command buffer") }
            guard encode(scene, commandBuffer: commandBuffer, target: texture) else { continue }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            times.append((commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
        }
        let measured = times.dropFirst(warmUp)   // let the GPU clock ramp up
        return measured.isEmpty ? .nan : measured.reduce(0, +) / Double(measured.count)
    }
}

/// Frame times of `Renderer.measureFrameTimes` (milliseconds).
public struct FrameTimeStatistics: Sendable {
    public var mean: Double
    public var p95: Double
    public var max: Double
    public var cpuMean: Double
    public var cpuMax: Double

    init(gpu: [Double], cpu: [Double]) {
        cpuMax = cpu.max() ?? .nan
        let sorted = gpu.sorted()
        mean = sorted.isEmpty ? .nan : sorted.reduce(0, +) / Double(sorted.count)
        p95 = sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        max = sorted.last ?? .nan
        cpuMean = cpu.isEmpty ? .nan : cpu.reduce(0, +) / Double(cpu.count)
    }
}

/// Writes `image` as a PNG file.
public func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw RenderError.resource("PNG destination \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw RenderError.resource("PNG \(url.path)") }
}
