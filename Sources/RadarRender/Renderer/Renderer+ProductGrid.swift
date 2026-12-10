import CoreGraphics
import Foundation
import Metal
import simd

extension Renderer {
    /// Uniforms for drawing `layer` with `camera` (the PPI's camera-to-radar frame, with the grid's site).
    static func productGridUniforms(_ layer: ProductGridLayer, camera: Camera, centrePixel: SIMD2<Double>, theme: Theme,
                                    uiScale: Double, paletteRow: Int) -> ProductGridUniforms {
        let grid = layer.grid
        let rotation = LocalFrame(origin: camera.centre).rotation(to: LocalFrame(origin: grid.site))
        let cameraInRadar = rotation.columns.2
        let chord = Sphere.unitVector(camera.centre) - Sphere.unitVector(grid.site)
        let zMinusOne = -simd_length_squared(chord) / 2
        var style: Int32 = 0, strength = 0.0
        switch layer.lowReliability {
        case .dim(let s): strength = min(max(s, 0), 1)
        case .hatch: style = 1
        }
        return ProductGridUniforms(
            cameraInRadar: SIMD4(Float(cameraInRadar.x), Float(cameraInRadar.y), Float(cameraInRadar.z), Float(zMinusOne)),
            rotation0: SIMD4(SIMD3<Float>(rotation.columns.0), 0),
            rotation1: SIMD4(SIMD3<Float>(rotation.columns.1), 0),
            rotation2: SIMD4(SIMD3<Float>(rotation.columns.2), 0),
            projection: SIMD4(Float(centrePixel.x), Float(centrePixel.y), Float(camera.metresPerPixel), Float(1 / Sphere.radius)),
            grid: SIMD4(Float(grid.originX), Float(grid.originY), Float(1 / grid.spacing), Float(Sphere.radius)),
            size: SIMD4(Int32(grid.nx), Int32(grid.ny), grid.reliability != nil ? 1 : 0, style),
            style: SIMD4(Float(layer.reliableAbove), Float(strength), Float(max(4, (6 * uiScale).rounded())),
                         Float(max(1, (1.5 * uiScale).rounded()))),
            background: theme.background.floats,
            scale: ScaleUniforms(scale: layer.scale, paletteRow: paletteRow))
    }

    func encodeProductGrid(_ layer: ProductGridLayer, viewport: Viewport, clip: CGRect, theme: Theme, encoder: MTLRenderCommandEncoder,
                           arena: FrameArena) {
        let map = viewport.mapRect.integral.intersection(clip)
        guard !map.isNull, map.width > 0, map.height > 0, let textures = layer.grid.textures(device: context.device),
              let slot = arena.allocate(SIMD2<Float>.self, count: 6) else { return }
        let (x0, y0, x1, y1) = (Float(map.minX), Float(map.minY), Float(map.maxX), Float(map.maxY))
        for (i, corner) in [SIMD2(x0, y0), SIMD2(x1, y0), SIMD2(x0, y1), SIMD2(x1, y0), SIMD2(x1, y1), SIMD2(x0, y1)].enumerated() {
            slot.pointer[i] = corner
        }
        var uniforms = Self.productGridUniforms(layer, camera: viewport.camera, centrePixel: viewport.centrePixel, theme: theme,
                                                uiScale: uiScale, paletteRow: context.palettes.row(for: layer.scale))
        encoder.setRenderPipelineState(context.productGridPipeline)
        encoder.setVertexBuffer(arena.buffer, offset: slot.offset, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ProductGridUniforms>.stride, index: 0)
        encoder.setFragmentTexture(textures.values, index: 0)
        encoder.setFragmentTexture(textures.reliability ?? textures.values, index: 1)
        encoder.setFragmentTexture(context.palettes.texture, index: 3)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
}
