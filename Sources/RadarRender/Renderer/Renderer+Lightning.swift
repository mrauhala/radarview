import CoreGraphics
import Foundation
import Metal
import simd

extension Renderer {
    /// Lightning strokes of a plan view (`Viewport.lightning`): a ground stroke as a bold ×, a cloud pulse as a thin +,
    /// both cased dark so they read over any echo colour; white, or coloured by age. Positions are projected here
    /// (the marks carry unit vectors); a frame writes 4 screen-line vertices per stroke in view and draws one batch
    /// per kind and age class.
    func encodeLightning(_ viewport: Viewport, pass: ViewportPass) {
        guard let layer = viewport.lightning, !layer.marks.isEmpty else { return }
        let camera = viewport.camera
        let centre = viewport.centrePixel
        let frame = LocalFrame(origin: camera.centre)
        let s = Float(pass.uiScale)
        let clip = pass.clip
        let margin: Float = 8 * s
        let x0 = Float(clip.minX) - margin, x1 = Float(clip.maxX) + margin
        let y0 = Float(clip.minY) - margin, y1 = Float(clip.maxY) + margin
        guard let slot = pass.arena.allocate(SIMD4<Float>.self, count: 4 * layer.marks.count) else { return }
        // The view's cap: strokes beyond it are skipped before projecting.
        let halfDiagonal = 0.5 * Double(hypot(clip.width, clip.height)) * camera.metresPerPixel * 1.05 + 10_000
        let minDot = cos(min(.pi / 2, halfDiagonal / Sphere.radius))
        let mpp = camera.metresPerPixel
        var written = 0
        var runs: [(start: Int, count: Int, cloudToGround: Bool, ageClass: Int)] = []
        runs.reserveCapacity(layer.groups.count)
        for group in layer.groups {
            let start = written
            let h = (group.cloudToGround ? 4.5 : 3.5) * s
            for i in group.range {
                let v = layer.marks[i].unitVector
                let local = frame.local(v)
                guard local.z >= minDot else { continue }
                let hh = (local.x * local.x + local.y * local.y).squareRoot()
                let rho = atan2(hh, local.z) * Sphere.radius
                let xy = hh > 0 ? SIMD2(local.x, local.y) * (rho / hh) : .zero
                let px = Float(centre.x + xy.x / mpp), py = Float(centre.y - xy.y / mpp)
                guard px > x0, px < x1, py > y0, py < y1 else { continue }
                let c = SIMD2(px.rounded(), py.rounded())
                if group.cloudToGround {
                    slot.pointer[written] = SIMD4(c.x - h, c.y - h, 1, 0)
                    slot.pointer[written + 1] = SIMD4(c.x + h, c.y + h, 0, 0)
                    slot.pointer[written + 2] = SIMD4(c.x - h, c.y + h, 1, 0)
                    slot.pointer[written + 3] = SIMD4(c.x + h, c.y - h, 0, 0)
                } else {
                    slot.pointer[written] = SIMD4(c.x - h, c.y, 1, 0)
                    slot.pointer[written + 1] = SIMD4(c.x + h, c.y, 0, 0)
                    slot.pointer[written + 2] = SIMD4(c.x, c.y - h, 1, 0)
                    slot.pointer[written + 3] = SIMD4(c.x, c.y + h, 0, 0)
                }
                written += 4
            }
            if written > start { runs.append((start, written - start, group.cloudToGround, group.ageClass)) }
        }
        guard !runs.isEmpty else { return }
        pass.encoder.setRenderPipelineState(screenLinePipeline)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        for run in runs {
            let color = layer.color(ageClass: run.ageClass)
            let width = run.cloudToGround ? 2.0 : 1.3
            let casing = lineStyle(color: color.withAlpha(0), width: width, casing: run.cloudToGround ? 0.9 : 0.75,
                                   casingColor: RGBA8(0, 0, 0, 200))
            let core = lineStyle(color: color, width: width)
            pass.encoder.setVertexBuffer(pass.arena.buffer, offset: slot.offset + run.start * stride, index: 0)
            for var uniforms in [casing, core] {
                pass.encoder.setVertexBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
                pass.encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
                pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: run.count - 1)
            }
        }
    }

    /// The lightning legend in the lower right of the map: the window and counts (or why nothing is drawn), with the
    /// age colours when they are on.
    /// The legend panel of `viewport`'s lightning (lower right of the map; the credit line wraps short of it).
    func lightningLegendBox(_ viewport: Viewport, clip: CGRect, uiScale: Double) -> SIMD4<Float>? {
        guard let layer = viewport.lightning, !layer.legend.isEmpty else { return nil }
        let s = Float(uiScale)
        let map = viewport.mapRect.intersection(clip)
        guard !map.isNull else { return nil }
        let run = textCache.run(layer.legend, atlas: labelAtlas)
        let pad = (5 * s).rounded()
        let swatch = (8 * s).rounded()
        let swatches = layer.ageColours ? LightningLayer.agePalette.count : 0
        let swatchWidth = swatches > 0 ? Float(swatches) * swatch + 6 * s : 0
        let width = run.width + swatchWidth + 2 * pad
        let height = run.ascent + run.descent + 2 * pad
        let xMax = Float(map.maxX) - 10 * s, yMax = Float(map.maxY) - 8 * s
        let box = SIMD4((xMax - width).rounded(), (yMax - height).rounded(), xMax.rounded(), yMax.rounded())
        return box.x > Float(map.minX) + 4 * s ? box : nil
    }

    func encodeLightningLegend(_ viewport: Viewport, pass: ViewportPass) {
        guard let layer = viewport.lightning, let box = lightningLegendBox(viewport, clip: pass.clip, uiScale: pass.uiScale) else { return }
        let s = Float(pass.uiScale)
        let run = textCache.run(layer.legend, atlas: labelAtlas)
        let pad = (5 * s).rounded()
        let swatch = (8 * s).rounded()
        let swatches = layer.ageColours ? LightningLayer.agePalette.count : 0
        let swatchWidth = swatches > 0 ? Float(swatches) * swatch + 6 * s : 0
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 1 + swatches)
        rects.append(RectInstance(rect: box, color: pass.theme.titleBand.floats))
        // Oldest → newest, left to right, before the text.
        for k in 0..<swatches {
            let x = box.x + pad + Float(k) * swatch
            let y = ((box.y + box.w) / 2 - swatch / 2).rounded()
            rects.append(RectInstance(rect: SIMD4(x, y, x + swatch - 1, y + swatch), color: LightningLayer.agePalette[k].floats))
        }
        var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: layer.legend.count + 1)
        appendRun(run, origin: SIMD2((box.x + pad + swatchWidth).rounded(), (box.y + pad + run.ascent).rounded()),
                  color: pass.theme.titleText, halo: RGBA8(0, 0, 0, 0), to: &glyphs)
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }
}
