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

    /// An annotation label left out although its point is on the map, and why.
    public struct AnnotationLabelLeftOut: Sendable, Equatable {
        /// The viewport's index in the scene.
        public var viewport: Int
        public var annotation: Int
        /// The label's first line.
        public var label: String
        public var reason: String
    }

    /// The labels of `viewport`'s annotations, laid out once for everything that must agree on where they are: place
    /// names keep clear of them (reserved before the names are placed), the labels are drawn there, and the gate loupe
    /// keeps clear of the readout panels. See `annotationLabels`.
    func annotationLabelLayout(_ viewport: Viewport, clip: CGRect, avoiding credit: SIMD4<Float>?) -> [AnnotationLabelPlacement] {
        annotationLabels(viewport, clip: clip, avoiding: credit).placements
    }

    /// The labels of `viewport`'s annotations and those left out. Plain labels first (`placePlainLabels`): beside
    /// their point, inside the map, clear of the colour bar, the legends, `credit` (an exported image's credit lines in
    /// this viewport), each other and the other annotations' markers; a label with no such spot within `labelLeader`
    /// of its point is left out (and reported), as is one whose point lies under the colour bar, a legend or the
    /// credit. A label with candidate points takes the first that is inside the map (below the title strip, above the
    /// credit) with its label clear of the credit; without one it is left out. Then each readout panel, beside its
    /// point, clear of the earlier panels, the plain labels, the legends, the colour bar and the credit.
    func annotationLabels(_ viewport: Viewport, clip: CGRect, avoiding credit: SIMD4<Float>?)
        -> (placements: [AnnotationLabelPlacement], leftOut: [AnnotationLabelLeftOut]) {
        let all = viewport.annotations
        let labelled = all.indices.filter { !all[$0].label.isEmpty && (all[$0].labelPoint != nil || !all[$0].labelCandidates.isEmpty) }
        guard !labelled.isEmpty else { return ([], []) }
        let s = Float(uiScale)
        let bounds = Self.annotationBounds(viewport)
        let colorBar = colorBarPanel(viewport, clip: clip)
        let top = bounds.y + Float(titleStripPoints) * s + 4 * s
        let measure = { (text: String) in self.textCache.run(text, atlas: self.labelAtlas).width }
        let pad = (4 * s).rounded()
        var placements: [AnnotationLabelPlacement] = []
        var leftOut: [AnnotationLabelLeftOut] = []
        var panels: [SIMD4<Float>] = []
        func hitsCredit(_ b: SIMD4<Float>) -> Bool { credit.map { Self.overlaps($0, b) } ?? false }
        let legends = [lightningLegendBox(viewport, clip: clip, uiScale: uiScale), stationLegendBox(viewport, clip: clip, uiScale: uiScale)]
            .compactMap { $0 }
        // Keep the label inside the viewport, and left of the colour bar where they share rows.
        func place(_ c: SIMD2<Float>, size: SIMD2<Float>, gap: Float, above: Bool, left: Bool, y wanted: Float? = nil) -> SIMD2<Float> {
            let (width, height) = (size.x, size.y)
            var y = wanted ?? (above ? c.y - gap - height : c.y + gap)
            y = min(max(y, top), bounds.w - height - 4 * s)
            var right = bounds.z - 8 * s
            if let bar = colorBar, y < bar.w, y + height > bar.y { right = min(right, bar.x - 8 * s) }
            var x = left ? c.x - 8 * s - width : c.x + 8 * s
            if !left, x + width > right { x = c.x - 8 * s - width }   // flip to the left of the point
            x = min(max(x, bounds.x + 4 * s), right - width)
            return SIMD2(x, y)
        }
        func box(_ p: SIMD2<Float>, _ size: SIMD2<Float>) -> SIMD4<Float> { SIMD4(p.x - pad, p.y - pad, p.x + size.x + pad, p.y + size.y + pad) }

        struct Prepared {
            var index: Int
            var runs: [TextRun]
            var lineHeight: Float
            var size: SIMD2<Float>
            var point: SIMD2<Float>
        }
        func prepare(_ index: Int) -> Prepared? {
            let a = all[index]
            let lines = a.labelWrapWidth > 0 ? Self.wrapLabel(a.label, width: Float(a.labelWrapWidth) * s, measure: measure) : a.label
            let runs = lines.map { textCache.run($0, atlas: labelAtlas) }
            let lineHeight = ((runs.first.map { $0.ascent + $0.descent } ?? 10) + 3 * s).rounded()
            let size = SIMD2(runs.map(\.width).max() ?? 0, Float(runs.count) * lineHeight)
            // Readout panels sit further off their point, clear of the markers at the caliper's ends.
            let gap = (a.labelPanel ? 14 : 8) * s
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
                          !hitsCredit(box(place(c, size: size, gap: gap, above: a.labelAbove, left: false), size)) else { continue }
                    anchor = p
                    break
                }
            }
            guard let anchor else { return nil }
            let c = Self.annotationPixel(anchor, viewport)
            // Only labels whose point is on the map (a clamped label would name something not shown).
            guard c.x >= bounds.x, c.x <= bounds.z, c.y >= bounds.y, c.y <= bounds.w else { return nil }
            return Prepared(index: index, runs: runs, lineHeight: lineHeight, size: size, point: c)
        }
        func leave(_ index: Int, _ reason: String) {
            leftOut.append(AnnotationLabelLeftOut(viewport: 0, annotation: index, label: all[index].label.first ?? "", reason: reason))
        }

        // Plain labels. A marker's point under the colour bar, a legend or the credit is not seen: no label for it.
        var plain: [Prepared] = []
        for index in labelled where !all[index].labelPanel {
            guard let p = prepare(index) else { continue }
            if all[index].labelCandidates.isEmpty {
                let dot = SIMD4(p.point.x, p.point.y, p.point.x + 0.5, p.point.y + 0.5)
                if let bar = colorBar, Self.overlaps(bar, dot) { leave(index, "its point is under the colour bar"); continue }
                if legends.contains(where: { Self.overlaps($0, dot) }) { leave(index, "its point is under a legend"); continue }
                if hitsCredit(dot) { leave(index, "its point is under the credit"); continue }
            }
            plain.append(p)
        }
        var markers: [LabelMarker] = []
        for (j, a) in all.enumerated() where !a.markers.isEmpty {
            // As `encodeAnnotations` draws them (outline included), and a point of space.
            let half = (Float(a.markerSize) * s).rounded() + max(1, s.rounded()) + s
            // A marker its annotation names (a labelled point), which another label must not read as naming.
            let named = !a.label.isEmpty && a.labelPoint != nil && !a.labelPanel
            for m in a.markers {
                let c = Self.annotationPixel(m, viewport)
                guard c.x >= bounds.x - half, c.x <= bounds.z + half, c.y >= bounds.y - half, c.y <= bounds.w + half else { continue }
                markers.append(LabelMarker(owner: j, box: SIMD4(c.x - half, c.y - half, c.x + half, c.y + half), named: named))
            }
        }
        let labels = plain.map { p in
            PlainLabel(owner: p.index, point: p.point, size: p.size,
                       preferred: place(p.point, size: p.size, gap: 8 * s, above: all[p.index].labelAbove, left: false),
                       markerHalf: (Float(all[p.index].markerSize) * s).rounded() + max(1, s.rounded()), above: all[p.index].labelAbove)
        }
        // The area a padded label box must stay in: as `place` keeps the text (inside the viewport, below the title strip).
        let area = SIMD4(bounds.x, top - pad, bounds.z - 8 * s + pad, bounds.w - 4 * s + pad)
        let spots = Self.placePlainLabels(labels, markers: markers, obstacles: (colorBar.map { [$0] } ?? []) + legends + (credit.map { [$0] } ?? []),
                                          area: area, pad: pad, scale: s)
        for (p, spot) in zip(plain, spots) {
            guard let origin = spot else {
                leave(p.index, "no room beside its point clear of the other labels and markers, the colour bar and the map's edges")
                continue
            }
            placements.append(AnnotationLabelPlacement(annotation: p.index, runs: p.runs, lineHeight: p.lineHeight, origin: origin,
                                                       box: box(origin, p.size), isPanel: false))
        }
        let plainBoxes = placements.map(\.box)

        // Readout panels: what they keep clear of besides the colour bar and the map's edges.
        func blocked(_ b: SIMD4<Float>) -> Bool {
            panels.contains { Self.overlaps($0, b) } || plainBoxes.contains { Self.overlaps($0, b) } || legends.contains { Self.overlaps($0, b) }
                || hitsCredit(b)
        }
        for index in labelled where all[index].labelPanel {
            guard let p = prepare(index) else { continue }
            let a = all[index]
            let (width, height) = (p.size.x, p.size.y)
            let c = p.point
            let gap = 14 * s
            var origin = place(c, size: p.size, gap: gap, above: a.labelAbove, left: false)
            if !a.labelAvoid.isEmpty {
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
                    let bx = box(o, p.size)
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
                        let bx = box(o, p.size)
                        return max(0, min(bx.z, keep.z) - max(bx.x, keep.x)) * max(0, min(bx.w, keep.w) - max(bx.y, keep.y))
                    }
                    origin = options.map(clamped).min { covered($0) < covered($1) } ?? origin
                }
            } else if blocked(box(origin, p.size)) {
                let options = [place(c, size: p.size, gap: gap, above: !a.labelAbove, left: false),
                               place(c, size: p.size, gap: gap, above: a.labelAbove, left: true),
                               place(c, size: p.size, gap: gap, above: !a.labelAbove, left: true)]
                if let free = options.first(where: { !blocked(box($0, p.size)) }) {
                    origin = free
                } else {
                    let below = (panels + plainBoxes).filter { Self.overlaps($0, box(origin, p.size)) }.map(\.w).max() ?? origin.y
                    origin = place(c, size: p.size, gap: gap, above: false, left: false, y: below + 2 * pad)
                }
            }
            panels.append(box(origin, p.size))
            placements.append(AnnotationLabelPlacement(annotation: index, runs: p.runs, lineHeight: p.lineHeight, origin: origin,
                                                       box: box(origin, p.size), isPanel: true))
        }
        return (placements, leftOut)
    }

    /// A marker a plain label keeps clear of (pixels, as drawn and a point of space): the annotation it belongs to, and
    /// whether that annotation names it (a labelled point).
    struct LabelMarker {
        var owner: Int
        var box: SIMD4<Float>
        var named: Bool
    }

    /// A plain label to place (pixels): the annotation it belongs to, the point it names, its text's size, its usual
    /// spot (right of the point, below it or above with `above`; flipped left at the colour bar or the edge) and the
    /// half-size of its own marker.
    struct PlainLabel {
        var owner: Int
        var point: SIMD2<Float>
        var size: SIMD2<Float>
        var preferred: SIMD2<Float>
        var markerHalf: Float
        var above: Bool
    }

    /// Where each of `labels` goes (the text's top-left corner; nil: left out). Each label takes the first free spot of:
    /// its usual one, then its point's four corners (the usual vertical side first), right, left, above and below it,
    /// at 0, 5 and 10 points farther out. Free: the padded box inside `area`, within `labelLeader` of the point, clear
    /// of `obstacles` (colour bar, legends, credit), of the labels placed before it and of the other annotations'
    /// `markers`, and nearer to its point than to any other named marker (a labelled point), from its edge and from
    /// its middle (its own markers may be covered: a track's label sits on its track). Labels go in their order; when
    /// some have no spot, each of them in turn (at most 4) is placed first instead, kept when fewer are left out. A
    /// label far from its marker would name whatever it lands beside, so it is left out rather than drawn with a
    /// leader line across the data. Deterministic: the same input gives the same spots.
    static func placePlainLabels(_ labels: [PlainLabel], markers: [LabelMarker], obstacles: [SIMD4<Float>],
                                 area: SIMD4<Float>, pad: Float, scale s: Float) -> [SIMD2<Float>?] {
        guard !labels.isEmpty else { return [] }
        let leader = labelLeader * s, slack: Float = 0.5
        func box(_ o: SIMD2<Float>, _ l: PlainLabel) -> SIMD4<Float> { SIMD4(o.x - pad, o.y - pad, o.x + l.size.x + pad, o.y + l.size.y + pad) }
        func candidates(_ l: PlainLabel) -> [SIMD2<Float>] {
            let c = l.point, w = l.size.x, h = l.size.y
            var list = [l.preferred]
            for step in 0..<3 {
                let e = Float(step) * 5 * s
                let g = 8 * s + e                          // a corner: the text 8 points off the point both ways
                let side = l.markerHalf + pad + 2 * s + e  // beside, above or below: the box 2 points clear of the marker
                let right = c.x + g, left = c.x - g - w, below = c.y + g, above = c.y - g - h
                list += l.above ? [SIMD2(right, above), SIMD2(right, below), SIMD2(left, above), SIMD2(left, below)]
                                : [SIMD2(right, below), SIMD2(right, above), SIMD2(left, below), SIMD2(left, above)]
                list += [SIMD2(c.x + side, c.y - h / 2), SIMD2(c.x - side - w, c.y - h / 2), SIMD2(c.x - w / 2, c.y - side - h),
                         SIMD2(c.x - w / 2, c.y + side)]
            }
            return list
        }
        func free(_ b: SIMD4<Float>, _ l: PlainLabel, placed: [SIMD4<Float>]) -> Bool {
            b.x >= area.x - slack && b.z <= area.z + slack && b.y >= area.y - slack && b.w <= area.w + slack
                && distance(l.point, to: b) <= leader + slack
                && !obstacles.contains { overlaps($0, b) } && !placed.contains { overlaps($0, b) }
                && !markers.contains { m in
                    // Not over another marker, and nearer to its own point than to any other named one, both from the
                    // box's edge and from its middle (a wide label centred over the other marker reads as naming it).
                    guard m.owner != l.owner else { return false }
                    guard m.named else { return overlaps(m.box, b) }
                    let centre = SIMD2((m.box.x + m.box.z) / 2, (m.box.y + m.box.w) / 2), middle = SIMD2((b.x + b.z) / 2, (b.y + b.w) / 2)
                    func length(_ v: SIMD2<Float>) -> Float { (v * v).sum().squareRoot() }
                    return overlaps(m.box, b) || distance(centre, to: b) < distance(l.point, to: b)
                        || length(centre - middle) < length(l.point - middle)
                }
        }
        func run(_ order: [Int]) -> (spots: [SIMD2<Float>?], left: [Int]) {
            var spots = [SIMD2<Float>?](repeating: nil, count: labels.count), placed: [SIMD4<Float>] = [], left: [Int] = []
            for k in order {
                if let o = candidates(labels[k]).first(where: { free(box($0, labels[k]), labels[k], placed: placed) }) {
                    spots[k] = o
                    placed.append(box(o, labels[k]))
                } else {
                    left.append(k)
                }
            }
            return (spots, left)
        }
        var order = Array(labels.indices)
        var best = run(order)
        var promoted: Set<Int> = []
        while promoted.count < 4, let k = best.left.first(where: { !promoted.contains($0) }) {
            promoted.insert(k)
            let tried = [k] + order.filter { $0 != k }
            let result = run(tried)
            if result.left.count < best.left.count { best = result; order = tried }
        }
        return best.spots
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
