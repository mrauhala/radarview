import Foundation
import Metal
import RadarModel

extension Renderer {
    /// Analysis annotations of a plan view (`Viewport.annotations`): geographic lines (cell outlines, tracks,
    /// caliper lines) with a dark casing, square markers, and text labels (optionally on a dark panel).
    /// Everything is built from the scene's values; nothing is computed here but pixel positions.
    /// `labels` false: the lines and markers (under the place names); true: the label text and panels (over them).
    func encodeAnnotations(_ viewport: Viewport, pass: ViewportPass, labels drawsLabels: Bool) {
        let annotations = viewport.annotations
        guard !annotations.isEmpty else { return }
        if drawsLabels {
            encodeAnnotationLabels(viewport, pass: pass)
            return
        }
        let s = Float(pass.uiScale)
        var camera = Self.geoCamera(viewport.camera, centrePixel: viewport.centrePixel)
        // Lines: one batch per colour and width (cell outlines are hundreds of strips), casings under cores.
        struct Style: Hashable {
            var color: RGBA8
            var width: Double
        }
        var order: [Style] = []
        var batches: [Style: [GeoVertex]] = [:]
        for a in annotations where !a.vertices.isEmpty {
            let style = Style(color: a.color, width: a.width)
            if batches[style] == nil { order.append(style) }
            batches[style, default: []].append(contentsOf: a.vertices)
        }
        if !order.isEmpty {
            pass.encoder.setRenderPipelineState(context.linePipeline)
            pass.encoder.setVertexBytes(&camera, length: MemoryLayout<GeoCameraUniforms>.stride, index: 3)
        }
        for style in order {
            guard let vertices = batches[style], let offset = pass.arena.append(vertices) else { continue }
            pass.encoder.setVertexBuffer(pass.arena.buffer, offset: offset, index: 0)
            let casing = lineStyle(color: style.color.withAlpha(0), width: style.width, casing: 0.75, casingColor: RGBA8(0, 0, 0, 170))
            let core = lineStyle(color: style.color, width: style.width)
            for var uniforms in [casing, core] {
                pass.encoder.setVertexBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
                pass.encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
                pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: vertices.count - 1)
            }
        }

        let markerCount = annotations.reduce(0) { $0 + $1.markers.count }
        guard markerCount > 0 else { return }
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 2 * markerCount)
        let bounds = Self.annotationBounds(viewport)
        for a in annotations {
            for m in a.markers {
                let c = Self.annotationPixel(m, viewport)
                guard c.x >= bounds.x - 20, c.x <= bounds.z + 20, c.y >= bounds.y - 20, c.y <= bounds.w + 20 else { continue }
                let h = (Float(a.markerSize) * s).rounded(), o = max(1, s.rounded())
                rects.append(RectInstance(rect: SIMD4(c.x - h - o, c.y - h - o, c.x + h + o, c.y + h + o), color: RGBA8(0, 0, 0, 200).floats))
                rects.append(RectInstance(rect: SIMD4(c.x - h, c.y - h, c.x + h, c.y + h), color: a.color.withAlpha(255).floats))
            }
        }
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
    }

    private static func annotationBounds(_ viewport: Viewport) -> SIMD4<Float> {
        SIMD4(Float(viewport.rect.minX), Float(viewport.rect.minY), Float(viewport.rect.maxX), Float(viewport.rect.maxY))
    }

    private static func annotationPixel(_ p: GeoPoint, _ viewport: Viewport) -> SIMD2<Float> {
        let q = viewport.camera.pixel(for: p, centrePixel: viewport.centrePixel)
        return SIMD2(Float(q.x).rounded(), Float(q.y).rounded())
    }

    /// Where `a`'s label goes in `viewport`: the first of its candidates 10 points inside the viewport (below the
    /// title strip, above the credit lines), else none.
    static func labelAnchor(_ a: MapAnnotation, _ viewport: Viewport, scale s: Float) -> GeoPoint? {
        guard !a.labelCandidates.isEmpty else { return a.labelPoint }
        let b = annotationBounds(viewport)
        let inset = 10 * s
        // Clear of the title strip at the top and of the credit lines at the bottom.
        let top = b.y + Float(titleStripPoints) * s, bottom = b.w - 34 * s
        for p in a.labelCandidates {
            let c = annotationPixel(p, viewport)
            if c.x >= b.x + inset, c.x <= b.z - inset, c.y >= top + inset, c.y <= bottom { return p }
        }
        return nil
    }

    /// Label text (and readout panels), kept inside the map and clear of the colour bar.
    private func encodeAnnotationLabels(_ viewport: Viewport, pass: ViewportPass) {
        let labelled = viewport.annotations.filter { !$0.label.isEmpty && ($0.labelPoint != nil || !$0.labelCandidates.isEmpty) }
        // Plain labels first, then each readout with its panel, so no other text lands on a panel.
        var panels: [SIMD4<Float>] = []
        encodeAnnotationLabels(labelled.filter { !$0.labelPanel }, viewport: viewport, pass: pass, panels: &panels)
        for readout in labelled where readout.labelPanel {
            encodeAnnotationLabels([readout], viewport: viewport, pass: pass, panels: &panels)
        }
    }

    /// `lines` with each line wider than `width` broken between words (never between a number and its unit);
    /// continuation lines are indented.
    static func wrapLabel(_ lines: [String], width: Float, measure: (String) -> Float) -> [String] {
        var result: [String] = []
        for line in lines {
            guard measure(line) > width else { result.append(line); continue }
            var current = ""
            // A unit stays with its number ("48 %", "2 km").
            var words: [String] = []
            for word in line.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
                if let last = words.last, let c = word.first, "%°)".contains(c) || ["km", "m", "m/s", "dBZ"].contains(word),
                   last.last?.isNumber == true {
                    words[words.count - 1] = last + " " + word
                } else {
                    words.append(word)
                }
            }
            for word in words {
                let candidate = current.isEmpty ? word : current + " " + word
                if current.isEmpty || measure(candidate) <= width {
                    current = candidate
                } else {
                    result.append(current)
                    current = "  " + word
                }
            }
            if !current.isEmpty { result.append(current) }
        }
        return result
    }

    /// `panels`: the readout panels placed so far; a new one goes where it overlaps none (beside its point, above or
    /// below, right or left), else below the ones in the way.
    private func encodeAnnotationLabels(_ annotations: [MapAnnotation], viewport: Viewport, pass: ViewportPass,
                                        panels: inout [SIMD4<Float>]) {
        guard !annotations.isEmpty else { return }
        let s = Float(pass.uiScale)
        let panelCount = annotations.filter(\.labelPanel).count
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: panelCount + 1)
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena,
                                                   capacity: annotations.reduce(0) { $0 + $1.label.reduce(0) { $0 + $1.count + $1.count / 8 + 4 } } + 1)
        let bounds = Self.annotationBounds(viewport)
        let colorBar = colorBarPanel(viewport, clip: pass.clip)
        for a in annotations {
            guard let at = Self.labelAnchor(a, viewport, scale: s) else { continue }
            let measure = { (text: String) in self.textCache.run(text, atlas: self.labelAtlas).width }
            let lines = a.labelWrapWidth > 0 ? Self.wrapLabel(a.label, width: Float(a.labelWrapWidth) * s, measure: measure) : a.label
            let runs = lines.map { textCache.run($0, atlas: labelAtlas) }
            let lineHeight = ((runs.first.map { $0.ascent + $0.descent } ?? 10) + 3 * s).rounded()
            let width = runs.map(\.width).max() ?? 0
            let height = Float(runs.count) * lineHeight
            let c = Self.annotationPixel(at, viewport)
            // Only labels whose point is on the map (a clamped label would name something not shown).
            guard c.x >= bounds.x, c.x <= bounds.z, c.y >= bounds.y, c.y <= bounds.w else { continue }
            // Readout panels sit further off their point, clear of the markers at the caliper's ends.
            let gap = (a.labelPanel ? 14 : 8) * s
            let pad = (4 * s).rounded()
            let top = bounds.y + Float(titleStripPoints) * s + 4 * s
            // Keep the label inside the viewport, and left of the colour bar where they share rows.
            func place(above: Bool, left: Bool, y wanted: Float? = nil) -> SIMD2<Float> {
                var y = wanted ?? (above ? c.y - gap - height : c.y + gap)
                y = min(max(y, top), bounds.w - height - 4 * s)
                var right = bounds.z - 8 * s
                if let bar = colorBar, y < bar.w, y + height > bar.y { right = min(right, bar.x - 8 * s) }
                var x = left ? c.x - 8 * s - width : c.x + 8 * s
                if !left, x + width > right { x = c.x - 8 * s - width }   // flip to the left of the point
                x = min(max(x, bounds.x + 4 * s), right - width)
                return SIMD2(x, y)
            }
            func box(_ p: SIMD2<Float>) -> SIMD4<Float> { SIMD4(p.x - pad, p.y - pad, p.x + width + pad, p.y + height + pad) }
            var origin = place(above: a.labelAbove, left: false)
            if a.labelPanel, !a.labelAvoid.isEmpty {
                // Beside the points to keep clear (a caliper's gate pair), not over them.
                let points = a.labelAvoid.map { Self.annotationPixel($0, viewport) }
                let clearance = Float(a.labelClearance) * s
                let lo = points.reduce(SIMD2<Float>(repeating: .infinity)) { pointwiseMin($0, $1) } - clearance
                let hi = points.reduce(SIMD2<Float>(repeating: -.infinity)) { pointwiseMax($0, $1) } + clearance
                let keep = SIMD4(lo.x, lo.y, hi.x, hi.y)
                let mid = (lo + hi) / 2
                let r = hi.x + pad, l = lo.x - pad - width, b = hi.y + pad, t = lo.y - pad - height
                let options = [SIMD2(r, mid.y - height / 2), SIMD2(l, mid.y - height / 2), SIMD2(mid.x - width / 2, b),
                               SIMD2(mid.x - width / 2, t), SIMD2(r, b), SIMD2(l, b), SIMD2(r, t), SIMD2(l, t)]
                let bottom = bounds.w - 4 * s
                func fits(_ o: SIMD2<Float>) -> Bool {
                    let bx = box(o)
                    return bx.x >= bounds.x + 2 * s && bx.z <= bounds.z - 2 * s && bx.y >= top - pad && bx.w <= bottom
                        && !(colorBar.map { Self.overlaps($0, bx) } ?? false) && !panels.contains { Self.overlaps($0, bx) }
                }
                if let free = options.first(where: fits) {
                    origin = free
                } else {
                    // Nowhere fully clear: the option kept inside the map that covers the least of the pair's box.
                    func clamped(_ o: SIMD2<Float>) -> SIMD2<Float> {
                        SIMD2(min(max(o.x, bounds.x + 4 * s), bounds.z - 4 * s - width), min(max(o.y, top), bottom - height - pad))
                    }
                    func covered(_ o: SIMD2<Float>) -> Float {
                        let bx = box(o)
                        return max(0, min(bx.z, keep.z) - max(bx.x, keep.x)) * max(0, min(bx.w, keep.w) - max(bx.y, keep.y))
                    }
                    origin = options.map(clamped).min { covered($0) < covered($1) } ?? origin
                }
            } else if a.labelPanel, panels.contains(where: { Self.overlaps($0, box(origin)) }) {
                let options = [place(above: !a.labelAbove, left: false), place(above: a.labelAbove, left: true),
                               place(above: !a.labelAbove, left: true)]
                if let free = options.first(where: { o in !panels.contains { Self.overlaps($0, box(o)) } }) {
                    origin = free
                } else {
                    let below = panels.filter { Self.overlaps($0, box(origin)) }.map(\.w).max() ?? origin.y
                    origin = place(above: false, left: false, y: below + 2 * pad)
                }
            }
            let x = origin.x, y = origin.y
            if a.labelPanel {
                panels.append(box(origin))
                rects.append(RectInstance(rect: box(origin), color: RGBA8(hex: 0x101216, alpha: 215).floats))
            }
            for (i, run) in runs.enumerated() {
                let baseline = (y + Float(i) * lineHeight + run.ascent).rounded()
                appendRun(run, origin: SIMD2(x.rounded(), baseline), color: i == 0 ? a.color.withAlpha(255) : pass.theme.titleText,
                          halo: a.labelPanel ? RGBA8(0, 0, 0, 0) : pass.theme.textHalo, to: &labels)
            }
        }
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(labels, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }
}
