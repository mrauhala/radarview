import Foundation
import Metal

public enum RenderError: Error, CustomStringConvertible {
    case noDevice
    case resource(String)
    case shader(String)

    public var description: String {
        switch self {
        case .noDevice: "No Metal device available"
        case .resource(let what): "Could not create \(what)"
        case .shader(let what): "Shader library: \(what)"
        }
    }
}

/// Long-lived GPU state shared by every renderer and upload: device, queue, compiled pipelines.
/// Immutable after creation and safe to share across threads.
public final class RenderContext: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let colorPixelFormat: MTLPixelFormat
    let library: MTLLibrary

    let ppiPipeline: MTLRenderPipelineState
    let ppiDebugPipeline: MTLRenderPipelineState
    let productGridPipeline: MTLRenderPipelineState
    let linePipeline: MTLRenderPipelineState
    let rectPipeline: MTLRenderPipelineState
    let glyphPipeline: MTLRenderPipelineState
    let colorBarPipeline: MTLRenderPipelineState
    public let palettes: PaletteAtlas
    /// Volume samplers shared by the renderer and the app's probe.
    public let volumeSamplers: VolumeSamplerCache
    /// Multi-radar composites' samplers (shared by views and probes).
    public let compositeSamplers = CompositeSamplerCache()

    /// Debug output format of `ppiDebugFragment`: (state, ray, bin, code) as 32-bit unsigned integers.
    public static let debugPixelFormat: MTLPixelFormat = .rgba32Uint

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), colorPixelFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let device else { throw RenderError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw RenderError.resource("command queue") }
        queue.label = "RadarRender"
        self.device = device
        self.queue = queue
        self.colorPixelFormat = colorPixelFormat
        volumeSamplers = VolumeSamplerCache(device: device)
        let library = try Self.loadLibrary(device: device)
        self.library = library

        func pipeline(_ label: String, vertex: String, fragment: String, format: MTLPixelFormat,
                      blending: Bool) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = label
            guard let v = library.makeFunction(name: vertex), let f = library.makeFunction(name: fragment) else {
                throw RenderError.shader("missing function \(vertex) or \(fragment)")
            }
            d.vertexFunction = v
            d.fragmentFunction = f
            let attachment = d.colorAttachments[0]!
            attachment.pixelFormat = format
            if blending {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .add
                attachment.alphaBlendOperation = .add
                attachment.sourceRGBBlendFactor = .one
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
                attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        ppiPipeline = try pipeline("PPI", vertex: "ppiVertex", fragment: "ppiFragment", format: colorPixelFormat, blending: false)
        ppiDebugPipeline = try pipeline("PPI debug", vertex: "ppiVertex", fragment: "ppiDebugFragment",
                                        format: Self.debugPixelFormat, blending: false)
        productGridPipeline = try pipeline("Product grid", vertex: "productGridVertex", fragment: "productGridFragment",
                                           format: colorPixelFormat, blending: false)
        linePipeline = try pipeline("Lines", vertex: "geoLineVertex", fragment: "geoLineFragment", format: colorPixelFormat, blending: true)
        rectPipeline = try pipeline("Rects", vertex: "rectVertex", fragment: "rectFragment", format: colorPixelFormat, blending: true)
        glyphPipeline = try pipeline("Glyphs", vertex: "glyphVertex", fragment: "glyphFragment", format: colorPixelFormat, blending: true)
        colorBarPipeline = try pipeline("Colour bar", vertex: "colorBarVertex", fragment: "colorBarFragment",
                                        format: colorPixelFormat, blending: true)
        palettes = try PaletteAtlas(device: device)
        palettes.register(ColorScales.allLUTScales)
    }

    /// The shaders are compiled by SwiftPM into `default.metallib` inside the module's resource bundle.
    static func loadLibrary(device: MTLDevice) throws -> MTLLibrary {
        do {
            return try device.makeDefaultLibrary(bundle: .module)
        } catch {
            throw RenderError.shader("default.metallib not found in \(Bundle.module.bundlePath): \(error)")
        }
    }
}
