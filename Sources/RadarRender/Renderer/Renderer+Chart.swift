import CoreGraphics
import Foundation
import Metal

/// A chart drawn on the CPU with Core Graphics into a viewport (`ViewportContent.hodograph`): `draw` paints it into a
/// context of the chart area's size in points, top-left origin, y down (the area below the title strip). The renderer
/// rasterises it at the viewport's pixel size and keeps the image until `key` or the size changes, so the app builds
/// the chart's data once per change, not per frame.
public struct ViewportChart {
    /// Equal keys draw the same chart (the data it shows; not the size, which the renderer adds).
    public var key: AnyHashable
    public var draw: (CGContext, CGRect) -> Void

    public init(key: AnyHashable, draw: @escaping (CGContext, CGRect) -> Void) {
        self.key = key
        self.draw = draw
    }
}

/// Draws `Viewport.chart` below the title strip with the texture-quad pipeline the volume views use for their images.
final class ChartContentEncoder: ViewportContentEncoder {
    private let quadPipeline: MTLRenderPipelineState
    private let device: MTLDevice

    private struct Image {
        var texture: MTLTexture
        var key: AnyHashable
        var width: Int
        var height: Int
    }
    private var images: [Int: Image] = [:]

    init(context: RenderContext) throws {
        device = context.device
        quadPipeline = try context.makeBlendedPipeline("Chart", vertex: "textureQuadVertex", fragment: "textureQuadFragment")
    }

    var byteCount: Int { images.values.reduce(0) { $0 + $1.texture.allocatedSize } }

    /// Frees the images of viewports that are gone or no longer show a chart.
    func dropImages(keeping scene: Scene) {
        for index in images.keys where index >= scene.viewports.count || scene.viewports[index].chart == nil {
            images[index] = nil
        }
    }

    /// The chart's area in framebuffer pixels: the viewport below its title strip.
    static func chartRect(_ clip: CGRect, uiScale: Double) -> CGRect {
        let top = clip.minY + (titleStripPoints * uiScale).rounded()
        return CGRect(x: clip.minX, y: top, width: clip.width, height: max(0, clip.maxY - top)).integral
    }

    func encodeContent(_ viewport: Viewport, index: Int, pass: ViewportPass) -> Bool {
        guard let chart = viewport.chart else { return false }
        let rect = Self.chartRect(pass.clip, uiScale: pass.uiScale)
        let width = Int(rect.width), height = Int(rect.height)
        guard width >= 16, height >= 16 else { return false }
        if let image = images[index], image.key == chart.key, image.width == width, image.height == height {
            // Drawn already.
        } else {
            guard let texture = Self.rasterise(chart, width: width, height: height, scale: pass.uiScale, device: device) else { return false }
            images[index] = Image(texture: texture, key: chart.key, width: width, height: height)
        }
        guard let texture = images[index]?.texture else { return false }
        var corners = SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY))
        pass.encoder.setRenderPipelineState(quadPipeline)
        pass.encoder.setVertexBytes(&corners, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        pass.encoder.setFragmentTexture(texture, index: 0)
        pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        return true
    }

    /// The chart in a premultiplied RGBA texture of `width` × `height` pixels (`scale` pixels per point).
    static func rasterise(_ chart: ViewportChart, width: Int, height: Int, scale: Double, device: MTLDevice) -> MTLTexture? {
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            chart.draw(ctx, CGRect(x: 0, y: 0, width: CGFloat(Double(width) / scale), height: CGFloat(Double(height) / scale)))
            return true
        }
        guard drawn else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.label = "Chart"
        bytes.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: buffer.baseAddress!,
                            bytesPerRow: bytesPerRow)
        }
        return texture
    }
}
