import Foundation
import Metal
import RadarModel

extension Renderer {
    /// Analysis annotations of a plan view (`Viewport.annotations`): geographic lines (cell outlines, tracks,
    /// caliper lines) with a dark casing, square markers, and text labels (optionally on a dark panel).
    /// Everything is built from the scene's values; nothing is computed here but pixel positions.
    /// This draws the lines and markers (under the place names); `encodeAnnotationLabels` the label text and panels
    /// (over them).
    func encodeAnnotations(_ viewport: Viewport, pass: ViewportPass) {
        let annotations = viewport.annotations
        guard !annotations.isEmpty else { return }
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

    /// Where an annotation's label is drawn: its laid-out lines, the text's top-left corner and the box it covers
    /// (pixels; panels: with their padding).
    struct AnnotationLabelPlacement {
        var annotation: Int
        var runs: [TextRun]
        var lineHeight: Float
        var origin: SIMD2<Float>
        var box: SIMD4<Float>
        var isPanel: Bool
    }

    /// The labels of `viewport`'s annotations, laid out once for everything that must agree on where they are: place
    /// names keep clear of them (reserved before the names are placed), the labels are drawn there, and the gate loupe
    /// keeps clear of the readout panels. Plain labels first, then each readout panel clear of the earlier ones and
    /// of the lightning and station legends; beside their point, inside the map, left of the colour bar, and clear of
    /// `credit` (an exported image's credit lines in this viewport). A label with candidate points takes the first that is inside the map (below the title
    /// strip, above the credit) with its label clear of the credit; without one it is left out. A plain label stays
    /// within `labelLeader` of its point (another side when an edge pushes it off), else it is left out.
    func annotationLabelLayout(_ viewport: Viewport, clip: CGRect, avoiding credit: SIMD4<Float>?) -> [AnnotationLabelPlacement] {
        let all = viewport.annotations
        let labelled = all.indices.filter { !all[$0].label.isEmpty && (all[$0].labelPoint != nil || !all[$0].labelCandidates.isEmpty) }
        guard !labelled.isEmpty else { return [] }
        let s = Float(uiScale)
        let bounds = Self.annotationBounds(viewport)
        let colorBar = colorBarPanel(viewport, clip: clip)
        let top = bounds.y + Float(titleStripPoints) * s + 4 * s
        let measure = { (text: String) in self.textCache.run(text, atlas: self.labelAtlas).width }
        var placements: [AnnotationLabelPlacement] = []
        var panels: [SIMD4<Float>] = []
        func hitsCredit(_ b: SIMD4<Float>) -> Bool { credit.map { Self.overlaps($0, b) } ?? false }
        let legends = [lightningLegendBox(viewport, clip: clip, uiScale: uiScale), stationLegendBox(viewport, clip: clip, uiScale: uiScale)]
            .compactMap { $0 }
        // What a readout panel keeps clear of besides the colour bar and the map's edges.
        func blocked(_ b: SIMD4<Float>) -> Bool {
            panels.contains { Self.overlaps($0, b) } || legends.contains { Self.overlaps($0, b) } || hitsCredit(b)
        }
        for index in labelled.filter({ !all[$0].labelPanel }) + labelled.filter({ all[$0].labelPanel }) {
            let a = all[index]
            let lines = a.labelWrapWidth > 0 ? Self.wrapLabel(a.label, width: Float(a.labelWrapWidth) * s, measure: measure) : a.label
            let runs = lines.map { textCache.run($0, atlas: labelAtlas) }
            let lineHeight = ((runs.first.map { $0.ascent + $0.descent } ?? 10) + 3 * s).rounded()
            let width = runs.map(\.width).max() ?? 0
            let height = Float(runs.count) * lineHeight
            // Readout panels sit further off their point, clear of the markers at the caliper's ends.
            let gap = (a.labelPanel ? 14 : 8) * s
            let pad = (4 * s).rounded()
            // Keep the label inside the viewport, and left of the colour bar where they share rows.
            func place(_ c: SIMD2<Float>, above: Bool, left: Bool, y wanted: Float? = nil) -> SIMD2<Float> {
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
            // The point the label belongs to: the first candidate 10 points inside the viewport whose label keeps clear
            // of the credit, else the label point.
            var anchor = a.labelPoint
            if !a.labelCandidates.isEmpty {
                anchor = nil
                let inset = 10 * s
                let candidateTop = bounds.y + Float(titleStripPoints) * s, candidateBottom = bounds.w - 34 * s
                for p in a.labelCandidates {
                    let c = Self.annotationPixel(p, viewport)
                    guard c.x >= bounds.x + inset, c.x <= bounds.z - inset, c.y >= candidateTop + inset, c.y <= candidateBottom,
                          !hitsCredit(box(place(c, above: a.labelAbove, left: false))) else { continue }
                    anchor = p
                    break
                }
            }
            guard let anchor else { continue }
            let c = Self.annotationPixel(anchor, viewport)
            // Only labels whose point is on the map (a clamped label would name something not shown).
            guard c.x >= bounds.x, c.x <= bounds.z, c.y >= bounds.y, c.y <= bounds.w else { continue }
            var origin = place(c, above: a.labelAbove, left: false)
            if !a.labelPanel, Self.distance(c, to: box(origin)) > Self.labelLeader * s {
                // Pushed off its point by the map's edges or the colour bar: another side, else no label (a label far
                // from its marker names whatever it lands beside).
                let options = [place(c, above: !a.labelAbove, left: false), place(c, above: a.labelAbove, left: true),
                               place(c, above: !a.labelAbove, left: true)]
                guard let near = options.first(where: { Self.distance(c, to: box($0)) <= Self.labelLeader * s }) else { continue }
                origin = near
            }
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
                        && !(colorBar.map { Self.overlaps($0, bx) } ?? false) && !blocked(bx)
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
            } else if a.labelPanel, blocked(box(origin)) {
                let options = [place(c, above: !a.labelAbove, left: false), place(c, above: a.labelAbove, left: true),
                               place(c, above: !a.labelAbove, left: true)]
                if let free = options.first(where: { !blocked(box($0)) }) {
                    origin = free
                } else {
                    let below = panels.filter { Self.overlaps($0, box(origin)) }.map(\.w).max() ?? origin.y
                    origin = place(c, above: false, left: false, y: below + 2 * pad)
                }
            }
            if a.labelPanel { panels.append(box(origin)) }
            placements.append(AnnotationLabelPlacement(annotation: index, runs: runs, lineHeight: lineHeight, origin: origin,
                                                       box: box(origin), isPanel: a.labelPanel))
        }
        return placements
    }

    /// Farthest a plain label's box may be from its point (points): beside it, about 6 points off, with room for a
    /// nudge at the map's edge.
    static let labelLeader: Float = 24

    /// Distance from `p` to the nearest point of `box` (0 inside).
    static func distance(_ p: SIMD2<Float>, to box: SIMD4<Float>) -> Float {
        let dx = max(box.x - p.x, 0, p.x - box.z), dy = max(box.y - p.y, 0, p.y - box.w)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Label text (and readout panels) where `layout` puts them.
    func encodeAnnotationLabels(_ viewport: Viewport, layout: [AnnotationLabelPlacement], pass: ViewportPass) {
        guard !layout.isEmpty else { return }
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: layout.count + 1)
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena,
                                                   capacity: layout.reduce(0) { $0 + $1.runs.reduce(0) { $0 + $1.quads.count } } + 1)
        for placement in layout {
            let a = viewport.annotations[placement.annotation]
            if placement.isPanel { rects.append(RectInstance(rect: placement.box, color: Self.readoutPanelColor.floats)) }
            for (i, run) in placement.runs.enumerated() {
                let baseline = (placement.origin.y + Float(i) * placement.lineHeight + run.ascent).rounded()
                appendRun(run, origin: SIMD2(placement.origin.x.rounded(), baseline), color: i == 0 ? a.color.withAlpha(255) : pass.theme.titleText,
                          halo: a.labelPanel ? RGBA8(0, 0, 0, 0) : pass.theme.textHalo, to: &labels)
            }
        }
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(labels, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }

    /// The readout panels' background: the data shows faintly through it; place names are kept out from under it.
    static let readoutPanelColor = RGBA8(hex: 0x101216, alpha: 215)
}
