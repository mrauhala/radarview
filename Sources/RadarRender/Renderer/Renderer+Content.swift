import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

/// What a content drawer gets for one viewport in the frame's render pass.
struct ViewportPass {
    let renderer: Renderer
    let encoder: MTLRenderCommandEncoder
    /// Per-frame bump allocator for vertex and instance data (never write memory the GPU may still read).
    let arena: FrameArena
    /// The viewport rectangle clipped to the target, framebuffer pixels; the scissor is already set to it.
    let clip: CGRect
    let theme: Theme
    let uiScale: Double
    /// Render target size in pixels.
    let targetSize: SIMD2<Int>
}

/// Draws the data of one non-PPI content kind (vertical section, CAPPI, MAX, 3D). Register an instance
/// with `Renderer.register(_:for:)`. The renderer draws everything else of the viewport afterwards: map
/// overlays (plan views), the section axes, localizer traces, the cursor, the loupe and the chrome.
protocol ViewportContentEncoder: AnyObject {
    /// GPU work that must run before the frame's render pass (compute resampling, offscreen targets).
    /// Called once per frame for each viewport of this kind, before `encodeContent`.
    func prepare(_ viewport: Viewport, index: Int, commandBuffer: MTLCommandBuffer, renderer: Renderer)
    /// Draws the viewport's data into `pass.clip` (vertical sections: into `viewport.sectionView(uiScale:)`'s
    /// rect with exactly that mapping; MAX: the plan into `viewport.mapRect`). Return false to show the
    /// placeholder instead.
    func encodeContent(_ viewport: Viewport, index: Int, pass: ViewportPass) -> Bool
    /// Why viewport `index` was not drawn this frame, for the placeholder (nil: no particular reason known).
    func placeholderReason(index: Int) -> String?
}

extension ViewportContentEncoder {
    func prepare(_ viewport: Viewport, index: Int, commandBuffer: MTLCommandBuffer, renderer: Renderer) {}
    func placeholderReason(index: Int) -> String? { nil }
}

extension Renderer {
    // MARK: Placeholders

    func encodePlaceholderBackground(_ viewport: Viewport, pass: ViewportPass) {
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 1)
        let c = pass.clip
        rects.append(RectInstance(rect: SIMD4(Float(c.minX), Float(c.minY), Float(c.maxX), Float(c.maxY)),
                                  color: pass.theme.placeholderBackground.floats))
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
    }

    /// What the view would show, and why it does not (no data of its quantity in its sweep set; 3D not built).
    /// Not drawn when the viewport has a message: that says why, in the same place.
    func encodePlaceholderLabel(_ viewport: Viewport, index: Int, pass: ViewportPass) {
        guard viewport.message == nil else { return }
        let line1: String
        let line2 = drawer(for: viewport)?.placeholderReason(index: index) ?? "No data for this view"
        switch viewport.content {
        case .ppi: return
        case .verticalSection(let p):
            line1 = String(format: "Vertical section · %.0f km · %.0f–%.0f km", p.length / 1000, p.bottom / 1000, p.top / 1000)
        case .cappi(let p):
            line1 = String(format: "CAPPI · %.1f km ASL", p.height / 1000)
        case .max(let p):
            line1 = String(format: "MAX · %.0f–%.0f km", p.bottom / 1000, p.top / 1000)
        case .echoTop(let p):
            line1 = String(format: "Echo top · ≥ %.0f dBZ", p.threshold)
        case .vil:
            line1 = "VIL"
        case .hail(let p):
            line1 = p.product.title
        case .rotationTrack(let p):
            line1 = "Rotation track · " + p.layer.title
        case .volume3D:
            line1 = "3D volume"
        case .hodograph:
            line1 = "Hodograph"
        }
        // On plan views the map centre stays visible: the note sits at the bottom.
        encodeCentredPanel([line1, line2], viewport: viewport, pass: pass, emphasised: false,
                           atBottom: viewport.content.isPlanView)
    }

    /// A small panel with lines of text, centred in the viewport below the title strip (or near its bottom).
    func encodeCentredPanel(_ lines: [String], viewport: Viewport, pass: ViewportPass, emphasised: Bool,
                            atBottom: Bool = false) {
        let s = Float(pass.uiScale)
        let runs = lines.enumerated().map { i, text in
            i == 0 ? titleCache.run(text, atlas: titleAtlas) : textCache.run(text, atlas: labelAtlas)
        }
        guard let first = runs.first else { return }
        let lineHeight = (first.ascent + first.descent + 5 * s).rounded()
        let width = (runs.map(\.width).max() ?? 0) + 24 * s
        let height = Float(runs.count) * lineHeight + 14 * s
        let c = pass.clip
        let top = Float(c.minY) + Float(titleStripPoints) * s
        let cx = Float(c.midX), cy = atBottom ? Float(c.maxY) - 14 * s - height / 2 : (top + Float(c.maxY)) / 2
        let x0 = (cx - width / 2).rounded(), y0 = (cy - height / 2).rounded()
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 1)
        rects.append(RectInstance(rect: SIMD4(x0, y0, x0 + width, y0 + height), color: pass.theme.titleBand.floats))
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        var titles = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 256)
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 512)
        let noHalo = RGBA8(0, 0, 0, 0)
        for (i, run) in runs.enumerated() {
            let baseline = (y0 + 7 * s + Float(i) * lineHeight + run.ascent).rounded()
            let origin = SIMD2((cx - run.width / 2).rounded(), baseline)
            if i == 0 {
                appendRun(run, origin: origin, color: emphasised ? pass.theme.messageText : pass.theme.titleText, halo: noHalo,
                          to: &titles)
            } else {
                appendRun(run, origin: origin, color: pass.theme.placeholderText, halo: noHalo, to: &labels)
            }
        }
        drawGlyphs(titles, atlas: titleAtlas, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(labels, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }

    // MARK: Focus

    func encodeFocusRing(pass: ViewportPass) {
        let s = Float(pass.uiScale)
        let w = max(1, (1.5 * s).rounded())
        let c = pass.clip
        let x0 = Float(c.minX), y0 = Float(c.minY), x1 = Float(c.maxX), y1 = Float(c.maxY)
        let color = pass.theme.focusRing.floats
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 4)
        rects.append(RectInstance(rect: SIMD4(x0, y0, x1, y0 + w), color: color))
        rects.append(RectInstance(rect: SIMD4(x0, y1 - w, x1, y1), color: color))
        rects.append(RectInstance(rect: SIMD4(x0, y0 + w, x0 + w, y1 - w), color: color))
        rects.append(RectInstance(rect: SIMD4(x1 - w, y0 + w, x1, y1 - w), color: color))
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
    }

    // MARK: Screen-space polylines

    /// Draws connected polylines (framebuffer pixels); each inner array is one strip.
    func drawScreenPolylines(_ strips: [[SIMD2<Double>]], style: LineStyleUniforms, pass: ViewportPass) {
        let total = strips.reduce(0) { $0 + $1.count }
        guard total >= 2, let slot = pass.arena.allocate(SIMD4<Float>.self, count: total) else { return }
        var n = 0
        for strip in strips {
            for (i, p) in strip.enumerated() {
                slot.pointer[n] = SIMD4(Float(p.x), Float(p.y), i < strip.count - 1 ? 1 : 0, 0)
                n += 1
            }
        }
        var style = style
        pass.encoder.setRenderPipelineState(screenLinePipeline)
        pass.encoder.setVertexBuffer(pass.arena.buffer, offset: slot.offset, index: 0)
        pass.encoder.setVertexBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
        pass.encoder.setFragmentBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
        pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: total - 1)
    }

    // MARK: Localizers on plan views

    /// Section ground tracks of the other viewports (with endpoint handles) and slab edges.
    func encodeGroundTracks(_ viewport: Viewport, pass: ViewportPass) {
        let tracks = viewport.localizers.compactMap { l -> (Localizer, [GeoPoint], Bool)? in
            switch l.trace {
            case .groundTrack(let points) where points.count >= 2: return (l, points, true)
            case .slabEdge(let points) where points.count >= 2: return (l, points, false)
            case .regionOutline(let points) where points.count >= 2: return (l, points, false)
            default: return nil
            }
        }
        guard !tracks.isEmpty else { return }
        var camera = Self.geoCamera(viewport.camera, centrePixel: viewport.centrePixel)
        pass.encoder.setRenderPipelineState(context.linePipeline)
        pass.encoder.setVertexBytes(&camera, length: MemoryLayout<GeoCameraUniforms>.stride, index: 3)
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 64 * tracks.count)
        var handles = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 4 * tracks.count)
        let s = Float(pass.uiScale)
        for (localizer, points, isLine) in tracks {
            let vertices = points.enumerated().map { i, p in
                GeoVertex(unitVector: Sphere.unitVector(p), startsSegment: i < points.count - 1)
            }
            guard let offset = pass.arena.append(vertices) else { continue }
            pass.encoder.setVertexBuffer(pass.arena.buffer, offset: offset, index: 0)
            let isRegion: Bool = if case .regionOutline = localizer.trace { true } else { false }
            var style = isLine || isRegion
                ? lineStyle(color: localizer.color.withAlpha(isRegion ? 200 : 255), width: isRegion ? 1.2 : 1.6, casing: 0.75,
                            casingColor: RGBA8(0, 0, 0, 170))
                : lineStyle(color: localizer.color.withAlpha(150), width: 0.9)
            pass.encoder.setVertexBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
            pass.encoder.setFragmentBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
            pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: vertices.count - 1)
            if isRegion {
                // Corner handles (drag a corner to resize, an edge to move) and the label.
                let side = max(1, (points.count - 1) / 4)
                for k in 0..<4 {
                    guard let corner = points[safe: k * side] else { continue }
                    let p = viewport.camera.pixel(for: corner, centrePixel: viewport.centrePixel)
                    let c = SIMD2(Float(p.x).rounded(), Float(p.y).rounded())
                    let h = (3.5 * s).rounded(), o = max(1, s.rounded())
                    handles.append(RectInstance(rect: SIMD4(c.x - h - o, c.y - h - o, c.x + h + o, c.y + h + o),
                                                color: RGBA8(0, 0, 0, 200).floats))
                    handles.append(RectInstance(rect: SIMD4(c.x - h, c.y - h, c.x + h, c.y + h), color: localizer.color.withAlpha(255).floats))
                }
                if !localizer.label.isEmpty, let first = points.first {
                    let p = viewport.camera.pixel(for: first, centrePixel: viewport.centrePixel)
                    let run = textCache.run(localizer.label, atlas: labelAtlas)
                    appendRun(run, origin: SIMD2(Float(p.x).rounded() + 6 * s, Float(p.y).rounded() - 6 * s),
                              color: localizer.color.withAlpha(255), halo: pass.theme.textHalo, to: &labels)
                }
                continue
            }
            guard isLine, let first = points.first, let last = points.last else { continue }
            // Endpoint handles (drag to move an end), the start one filled.
            for (end, filled) in [(first, true), (last, false)] {
                let p = viewport.camera.pixel(for: end, centrePixel: viewport.centrePixel)
                let c = SIMD2(Float(p.x).rounded(), Float(p.y).rounded())
                let h = (4 * s).rounded(), o = max(1, s.rounded())
                handles.append(RectInstance(rect: SIMD4(c.x - h - o, c.y - h - o, c.x + h + o, c.y + h + o),
                                            color: RGBA8(0, 0, 0, 200).floats))
                handles.append(RectInstance(rect: SIMD4(c.x - h, c.y - h, c.x + h, c.y + h),
                                            color: (filled ? localizer.color.withAlpha(255) : pass.theme.background).floats))
            }
            // The label (source viewport and what it is) at the start of the line, where the section's x axis begins.
            if !localizer.label.isEmpty {
                let p = viewport.camera.pixel(for: first, centrePixel: viewport.centrePixel)
                let run = textCache.run(localizer.label, atlas: labelAtlas)
                let origin = SIMD2(Float(p.x).rounded() - run.width / 2, Float(p.y).rounded() - 9 * s)
                appendRun(run, origin: origin, color: localizer.color.withAlpha(255), halo: pass.theme.textHalo, to: &labels)
            }
        }
        drawRects(handles, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(labels, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }

    // MARK: Vertical section frame and localizers

    /// Height and distance labels (at the grid steps the section shader draws), the frame, the radar's id, CAPPI /
    /// MAX height lines and sweep cones of the other views. Without data the grid lines are drawn here.
    func encodeSectionFrame(_ viewport: Viewport, pass: ViewportPass, drawsGrid: Bool) {
        guard let view = viewport.sectionView(uiScale: pass.uiScale) else { return }
        let s = Float(pass.uiScale)
        let plot = view.rect
        let steps = view.gridSteps(uiScale: pass.uiScale)
        var grid: [[SIMD2<Double>]] = []
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 1024)
        for h in AxisFormat.ticks(view.altitudeRange, step: steps.altitude) {
            let y = view.pixel(distance: 0, altitude: h).y
            if drawsGrid { grid.append([SIMD2(Double(plot.minX), y), SIMD2(Double(plot.maxX), y)]) }
            let run = textCache.run(AxisFormat.kilometres(h), atlas: labelAtlas)
            appendRun(run, origin: SIMD2(Float(plot.minX) - run.width - 6 * s, (Float(y) + run.ascent * 0.36).rounded()),
                      color: pass.theme.ringLabel, halo: pass.theme.textHalo, to: &labels)
        }
        let distances = AxisFormat.ticks(view.distanceRange, step: steps.distance)
        for (n, d) in distances.enumerated() {
            let x = view.pixel(distance: d, altitude: 0).x
            if drawsGrid { grid.append([SIMD2(x, Double(plot.minY)), SIMD2(x, Double(plot.maxY))]) }
            // The last label carries the unit; it is right-aligned so it stays inside the plot's width.
            let last = n == distances.count - 1
            let run = textCache.run(String(format: "%.0f", d / 1000) + (last ? " km" : ""), atlas: labelAtlas)
            let x0 = last ? min(Float(x) - run.width / 2, Float(plot.maxX) - run.width) : Float(x) - run.width / 2
            appendRun(run, origin: SIMD2(x0.rounded(), Float(plot.maxY) + run.ascent + 4 * s),
                      color: pass.theme.ringLabel, halo: pass.theme.textHalo, to: &labels)
        }
        if !grid.isEmpty { drawScreenPolylines(grid, style: lineStyle(color: pass.theme.axisLines, width: 0.8), pass: pass) }
        let frame: [SIMD2<Double>] = [SIMD2(Double(plot.minX), Double(plot.minY)), SIMD2(Double(plot.maxX), Double(plot.minY)),
                                      SIMD2(Double(plot.maxX), Double(plot.maxY)), SIMD2(Double(plot.minX), Double(plot.maxY)),
                                      SIMD2(Double(plot.minX), Double(plot.minY))]
        drawScreenPolylines([frame], style: lineStyle(color: pass.theme.rings, width: 0.9), pass: pass)
        // Localizers: CAPPI/MAX heights as horizontal lines, PPI sweeps as beam-centre cones. A cone's label moves up
        // past height labels it would cover.
        var placed: [CGRect] = []
        // The radar's id above its marker when the line passes near it, inside the plot (a radar at the section's
        // start would put it over the height labels left of the frame).
        if let volume = viewport.volumeLayers.first?.volume.volume, let marker = view.radarMarker(site: volume.site),
           !volume.site.id.isEmpty {
            let run = textCache.run(volume.shownSiteID, atlas: labelAtlas)
            let origin = Self.sectionSiteLabelOrigin(marker: SIMD2(Float(marker.pixel.x), Float(marker.pixel.y)), width: run.width,
                                                     plot: plot, scale: s)
            appendRun(run, origin: origin, color: pass.theme.ringLabel, halo: pass.theme.textHalo, to: &labels)
            placed.append(CGRect(x: CGFloat(origin.x), y: CGFloat(origin.y - run.ascent), width: CGFloat(run.width),
                                 height: CGFloat(run.ascent + run.descent)))
        }
        func place(_ run: TextRun, x: Float, baseline: Float) -> Float {
            var b = baseline
            for _ in 0..<4 {
                let box = CGRect(x: CGFloat(x), y: CGFloat(b - run.ascent), width: CGFloat(run.width), height: CGFloat(run.ascent + run.descent))
                guard let hit = placed.first(where: { $0.intersects(box) }) else { break }
                b = Float(hit.minY) - run.descent - 2 * s
            }
            placed.append(CGRect(x: CGFloat(x), y: CGFloat(b - run.ascent), width: CGFloat(run.width),
                                 height: CGFloat(run.ascent + run.descent)))
            return b
        }
        for localizer in viewport.localizers where localizer.isDrawn(in: .verticalSection) {
            switch localizer.trace {
            case .height(let height):
                guard view.altitudeRange.contains(height) else { continue }
                let y = view.pixel(distance: 0, altitude: height).y
                drawScreenPolylines([[SIMD2(Double(plot.minX), y), SIMD2(Double(plot.maxX), y)]],
                                    style: lineStyle(color: localizer.color, width: 1.4, casing: 0.6,
                                                     casingColor: RGBA8(0, 0, 0, 160)), pass: pass)
                let run = textCache.run(localizer.label, atlas: labelAtlas)
                // Above the line, or below it near the top of the plot.
                let below = Float(y) - run.ascent - 6 * s < Float(plot.minY)
                let x = Float(plot.maxX) - run.width - 4 * s
                let baseline = place(run, x: x, baseline: below ? Float(y) + run.ascent + 4 * s : Float(y) - 4 * s)
                appendRun(run, origin: SIMD2(x, baseline),
                          color: localizer.color.withAlpha(255), halo: pass.theme.textHalo, to: &labels)
            case .sweepCone(let site, let elevation):
                let trace = view.beamCentreTrace(site: site, elevation: elevation)
                    .filter { $0.y >= Double(plot.minY) - 2 && $0.y <= Double(plot.maxY) + 2 }
                guard trace.count >= 2 else { continue }
                drawScreenPolylines([trace], style: lineStyle(color: localizer.color, width: 1.4, casing: 0.6,
                                                              casingColor: RGBA8(0, 0, 0, 160)), pass: pass)
                if let end = trace.last {
                    let run = textCache.run(localizer.label, atlas: labelAtlas)
                    let below = Float(end.y) - run.ascent - 7 * s < Float(plot.minY)
                    let x = min(Float(end.x), Float(plot.maxX)) - run.width - 4 * s
                    let baseline = place(run, x: x, baseline: below ? Float(end.y) + run.ascent + 5 * s : Float(end.y) - 5 * s)
                    appendRun(run, origin: SIMD2(x, baseline),
                              color: localizer.color.withAlpha(255), halo: pass.theme.textHalo, to: &labels)
                }
            case .groundTrack, .slabEdge, .regionOutline:
                continue
            }
        }
        // Sloping isotherms (environment): one polyline through the samples that have a value, labelled above its
        // right end (below when that would leave the plot).
        for isotherm in viewport.isotherms {
            let points = isotherm.points.filter { view.altitudeRange.contains($0.y) }.map { view.pixel(distance: $0.x, altitude: $0.y) }
            guard points.count >= 2, let end = points.last else { continue }
            drawScreenPolylines([points], style: lineStyle(color: isotherm.color, width: 1.6, casing: 0.6,
                                                           casingColor: RGBA8(0, 0, 0, 160)), pass: pass)
            let run = textCache.run(isotherm.label, atlas: labelAtlas)
            let below = Float(end.y) - run.ascent - 6 * s < Float(plot.minY)
            let x = min(Float(end.x), Float(plot.maxX)) - run.width - 4 * s
            let baseline = place(run, x: x, baseline: below ? Float(end.y) + run.ascent + 5 * s : Float(end.y) - 6 * s)
            appendRun(run, origin: SIMD2(x, baseline), color: isotherm.color.withAlpha(255), halo: pass.theme.textHalo, to: &labels)
        }
        drawGlyphs(labels, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }

    /// Where the radar's id goes in a section (baseline origin, pixels): centred 12 points above its marker, moved
    /// inside the plot's width so it never reaches the height labels left of the frame or past its right edge.
    static func sectionSiteLabelOrigin(marker: SIMD2<Float>, width: Float, plot: CGRect, scale s: Float) -> SIMD2<Float> {
        let low = Float(plot.minX) + 3 * s, high = Float(plot.maxX) - 3 * s - width
        let x = min(max(marker.x - width / 2, low), max(low, high))
        return SIMD2(x.rounded(), (marker.y - 12 * s).rounded())
    }

    // MARK: Message, cursor and loupe

    /// `loupeObstacles`: what the gate loupe keeps clear of (a caliper's readout panel, an exported image's credit).
    func encodeOverlayText(_ viewport: Viewport, index: Int, scene: Scene, pass: ViewportPass, loupeObstacles: [SIMD4<Float>] = []) {
        if let message = viewport.message {
            encodeCentredPanel([message], viewport: viewport, pass: pass, emphasised: true)
        } else if let hint = viewport.hint {
            encodeCentredPanel([hint], viewport: viewport, pass: pass, emphasised: true, atBottom: true)
        }
        if let cursor = scene.cursor, cursor.pinned || cursor.sourceViewport != index {
            for mark in viewport.cursorMarks(for: cursor.cursor, uiScale: pass.uiScale) {
                encodeCrosshair(mark, viewport: viewport, pinned: cursor.pinned, pass: pass)
            }
        }
        if let loupe = viewport.loupe {
            encodeLoupe(loupe, viewport: viewport, pass: pass, avoiding: loupeObstacles)
        }
    }

    func encodeCrosshair(_ mark: CursorMark, viewport: Viewport, pinned: Bool, pass: ViewportPass) {
        let s = Float(pass.uiScale)
        let c = SIMD2(Float(mark.pixel.x).rounded(), Float(mark.pixel.y).rounded())
        let clip = pass.clip
        guard c.x >= Float(clip.minX) - 20, c.x <= Float(clip.maxX) + 20, c.y >= Float(clip.minY) - 20,
              c.y <= Float(clip.maxY) + 20 else { return }
        let arm = (16 * s).rounded(), gap = (4 * s).rounded(), half = max(1, (0.75 * s).rounded())
        let color = pinned ? pass.theme.crosshair : pass.theme.hoverCrosshair
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 16)
        func cross(outline o: Float, color: RGBA8) {
            let w = half + o
            let f = color.floats
            if mark.hasHeight {
                rects.append(RectInstance(rect: SIMD4(c.x - arm - o, c.y - w, c.x - gap + o, c.y + w), color: f))
                rects.append(RectInstance(rect: SIMD4(c.x + gap - o, c.y - w, c.x + arm + o, c.y + w), color: f))
                rects.append(RectInstance(rect: SIMD4(c.x - w, c.y - arm - o, c.x + w, c.y - gap + o), color: f))
                rects.append(RectInstance(rect: SIMD4(c.x - w, c.y + gap - o, c.x + w, c.y + arm + o), color: f))
            } else if let line = mark.line {
                // No height (a MAX column): a line through the whole vertical view.
                switch line {
                case .vertical(let r):
                    rects.append(RectInstance(rect: SIMD4(c.x - w, Float(r.minY), c.x + w, Float(r.maxY)), color: f))
                case .horizontal(let r):
                    rects.append(RectInstance(rect: SIMD4(Float(r.minX), c.y - w, Float(r.maxX), c.y + w), color: f))
                }
            }
        }
        cross(outline: max(1, s.rounded()), color: pass.theme.crosshairOutline)
        cross(outline: 0, color: color)
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        if mark.offPlane > 500 {
            var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 32)
            let run = textCache.run(String(format: "%.1f km off the plane", mark.offPlane / 1000), atlas: labelAtlas)
            appendRun(run, origin: SIMD2(c.x + arm + 4 * s, c.y - 4 * s), color: color, halo: pass.theme.textHalo, to: &glyphs)
            drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
        }
    }

    /// The loupe's header: the quantity and how the table reads. The cells are the sweep's own gates (not
    /// resampled), of the quantity shown: "raw gates" read as unprocessed velocity over dealiased VRADDH.
    static func loupeTitle(_ loupe: GateLoupe) -> String {
        let dimNote = loupe.dim.map { String(format: " · 2nd line: %@ %%, < %.0f dimmed", $0.quantity.name, $0.below) } ?? ""
        return "\(loupe.quantity.name) gate values · rows: rays, columns: bins" + dimNote
    }

    /// The loupe's box (pixels, x0 y0 x1 y1) of `size` beside the pointer at `anchor`: below right, else flipped left
    /// and up to stay inside `clip` and left of `right` (the colour bar), below `top` (the title strip). Of those
    /// corners, the first that keeps clear of `obstacles` (readout panels) is taken; when each covers one, the one
    /// covering the least of them.
    static func loupeFrame(anchor: SIMD2<Float>, size: SIMD2<Float>, offset: Float, clip: CGRect, right: Float, top: Float,
                           obstacles: [SIMD4<Float>]) -> SIMD4<Float> {
        let (w, h) = (size.x, size.y)
        func frame(_ x0: Float, _ y0: Float) -> SIMD4<Float> {
            let x = max(Float(clip.minX) + 2, x0).rounded(), y = max(top, y0).rounded()
            return SIMD4(x, y, x + w, y + h)
        }
        // As before panels were considered: right unless that leaves the view, below unless that does.
        var x0 = anchor.x + offset, y0 = anchor.y + offset
        if x0 + w > right { x0 = anchor.x - offset - w }
        if y0 + h > Float(clip.maxY) { y0 = anchor.y - offset - h }
        let preferred = frame(x0, y0)
        guard !obstacles.isEmpty else { return preferred }
        func covered(_ f: SIMD4<Float>) -> Float {
            obstacles.reduce(0) { sum, o in sum + max(0, min(f.z, o.z) - max(f.x, o.x)) * max(0, min(f.w, o.w) - max(f.y, o.y)) }
        }
        let fitting = [(anchor.x + offset, anchor.y + offset), (anchor.x - offset - w, anchor.y + offset),
                       (anchor.x + offset, anchor.y - offset - h), (anchor.x - offset - w, anchor.y - offset - h)]
            .filter { $0.0 >= Float(clip.minX) + 2 && $0.0 + w <= right && $0.1 >= top && $0.1 + h <= Float(clip.maxY) }
            .map { frame($0.0, $0.1) }
        let options = [preferred] + fitting
        return options.first { covered($0) == 0 } ?? options.min { covered($0) < covered($1) } ?? preferred
    }

    /// The gate loupe: a grid of the gates' values next to the pointer, rays down, bins across; clear of `obstacles`
    /// (readout panels) where a corner beside the pointer allows.
    func encodeLoupe(_ loupe: GateLoupe, viewport: Viewport, pass: ViewportPass, avoiding obstacles: [SIMD4<Float>] = []) {
        let s = Float(pass.uiScale)
        let rows = loupe.rays.count, columns = loupe.bins.count
        guard rows > 0, columns > 0 else { return }
        let cellW = (50 * s).rounded(), cellH = (30 * s).rounded()
        let axisW = (54 * s).rounded(), headerH = (32 * s).rounded(), pad = (6 * s).rounded()
        // With dimming the second line of a value gate is its confidence (as the PPI: low ones dimmed).
        let title = textCache.run(Self.loupeTitle(loupe), atlas: labelAtlas)
        let width = max(axisW + Float(columns) * cellW, title.width.rounded(.up)) + 2 * pad
        let height = headerH + Float(rows) * cellH + 2 * pad
        let clip = pass.clip
        let anchor = SIMD2(Float(loupe.anchor.x), Float(loupe.anchor.y))
        // Keep clear of the colour bar on the right edge as well as the viewport edge.
        let right = colorBarPanel(viewport, clip: clip).map { $0.x - 4 * s } ?? Float(clip.maxX)
        let box = Self.loupeFrame(anchor: anchor, size: SIMD2(width, height), offset: 24 * s, clip: clip, right: right,
                                  top: Float(clip.minY) + Float(titleStripPoints) * s + 2, obstacles: obstacles)
        let x0 = box.x, y0 = box.y

        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 8 + 2 * rows * columns)
        var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 24 * (rows * columns + rows + columns + 4))
        let noHalo = RGBA8(0, 0, 0, 0)
        rects.append(RectInstance(rect: SIMD4(x0, y0, x0 + width, y0 + height), color: pass.theme.loupeBackground.floats))
        let gridX = x0 + pad + axisW, gridY = y0 + pad + headerH
        rects.append(RectInstance(rect: SIMD4(gridX - 1, gridY - 1, gridX + Float(columns) * cellW + 1, gridY + Float(rows) * cellH + 1),
                                  color: pass.theme.loupeGrid.floats))
        // Header: quantity, then bin ranges across.
        appendRun(title, origin: SIMD2(x0 + pad, y0 + pad + title.ascent), color: pass.theme.titleDetailText, halo: noHalo, to: &glyphs)
        for (c, range) in loupe.binRanges.enumerated() {
            guard let range, let bin = loupe.bins[c] else { continue }
            let text = textCache.run(String(format: "%.2f", range / 1000), atlas: labelAtlas)
            let cx = gridX + (Float(c) + 0.5) * cellW
            appendRun(text, origin: SIMD2((cx - text.width / 2).rounded(), gridY - 4 * s),
                      color: c == loupe.centreColumn ? pass.theme.titleText : pass.theme.titleDetailText, halo: noHalo, to: &glyphs)
            _ = bin
        }
        let kmRun = textCache.run("km", atlas: labelAtlas)
        appendRun(kmRun, origin: SIMD2(x0 + pad, gridY - 4 * s), color: pass.theme.titleDetailText, halo: noHalo, to: &glyphs)
        for (r, azimuth) in loupe.rayAzimuths.enumerated() {
            guard let azimuth else { continue }
            let text = textCache.run(String(format: "%.1f°", azimuth), atlas: labelAtlas)
            let cy = gridY + (Float(r) + 0.5) * cellH
            appendRun(text, origin: SIMD2(gridX - 6 * s - text.width, (cy + text.ascent * 0.36).rounded()),
                      color: r == loupe.centreRow ? pass.theme.titleText : pass.theme.titleDetailText, halo: noHalo, to: &glyphs)
        }
        for r in 0..<rows {
            for c in 0..<columns {
                let cx0 = gridX + Float(c) * cellW, cy0 = gridY + Float(r) * cellH
                let inner = SIMD4(cx0 + 1, cy0 + 1, cx0 + cellW - 1, cy0 + cellH - 1)
                guard let cell = loupe.cells[r][c] else {
                    rects.append(RectInstance(rect: inner, color: pass.theme.background.floats))
                    continue
                }
                var fill: RGBA8
                let text: String
                var second = String(cell.code)
                switch cell.state {
                case .value:
                    let v = cell.value ?? 0
                    fill = loupe.scale.color(for: v)
                    text = GateLoupe.format(v, quantity: loupe.quantity)
                    if let dim = loupe.dim {
                        second = cell.confidence.map { String(format: "c %.0f", $0) } ?? "c –"
                        if cell.lowConfidence { fill = RGBA8.mix(fill, pass.theme.background, dim.strength) }
                    }
                case .undetect:
                    fill = pass.theme.undetect
                    text = "undet"
                case .rangeFolded:
                    fill = pass.theme.rangeFolded
                    text = "RF"
                default:
                    fill = pass.theme.nodataHatch
                    text = "nodata"
                }
                rects.append(RectInstance(rect: inner, color: fill.floats))
                let ink: RGBA8 = ColorMath.lightness(fill) > 60 ? RGBA8(0, 0, 0) : RGBA8(255, 255, 255)
                let valueRun = textCache.run(text, atlas: labelAtlas)
                let codeRun = textCache.run(second, atlas: labelAtlas)
                let mid = cx0 + cellW / 2
                appendRun(valueRun, origin: SIMD2((mid - valueRun.width / 2).rounded(), (cy0 + cellH * 0.48).rounded()),
                          color: ink, halo: noHalo, to: &glyphs)
                appendRun(codeRun, origin: SIMD2((mid - codeRun.width / 2).rounded(), (cy0 + cellH - 4 * s).rounded()),
                          color: ink.withAlpha(150), halo: noHalo, to: &glyphs)
            }
        }
        // Centre gate outline.
        let ccx = gridX + Float(loupe.centreColumn) * cellW, ccy = gridY + Float(loupe.centreRow) * cellH
        let o = max(1, (1.5 * s).rounded())
        let white = RGBA8(255, 255, 255).floats
        rects.append(RectInstance(rect: SIMD4(ccx - o, ccy - o, ccx + cellW + o, ccy), color: white))
        rects.append(RectInstance(rect: SIMD4(ccx - o, ccy + cellH, ccx + cellW + o, ccy + cellH + o), color: white))
        rects.append(RectInstance(rect: SIMD4(ccx - o, ccy, ccx, ccy + cellH), color: white))
        rects.append(RectInstance(rect: SIMD4(ccx + cellW, ccy, ccx + cellW + o, ccy + cellH), color: white))
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }
}
