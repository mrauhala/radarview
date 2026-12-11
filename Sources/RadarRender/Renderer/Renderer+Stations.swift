import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

extension Renderer {
    /// Where a station plot is drawn: its station pixel, the direction of north there (the projection turns it away
    /// from the view's vertical off the centre), its numbers and the box everything covers (pixels).
    struct StationPlacement {
        var plot: Int
        var centre: SIMD2<Float>
        var north: SIMD2<Float>
        var texts: [(run: TextRun, origin: SIMD2<Float>, color: RGBA8)]
        var box: SIMD4<Float>
    }

    /// Temperature, dew point, gust, precipitation and the observation's age when it is not at the view's time.
    static let stationTemperatureColor = RGBA8(hex: 0xff8a78)
    static let stationDewPointColor = RGBA8(hex: 0x86e08a)
    static let stationGustColor = RGBA8(hex: 0xffd75e)
    static let stationPrecipitationColor = RGBA8(hex: 0x86ccff)
    static let stationTimeColor = RGBA8(hex: 0xc4c8cc)

    /// The segments of a station's circle and wind barb (pixels, y down), passed to `body` in drawing order: the
    /// station circle; with a calm wind a second circle round it; else the staff from the circle towards where the
    /// wind comes from, with pennants (25 m/s, filled), full barbs (5 m/s) and a half barb (2.5 m/s) from its end, on
    /// the low-pressure side (right of the staff seen from the station in the northern hemisphere, left in the
    /// southern). `north` is the unit direction of north at the station on screen.
    static func forEachBarbSegment(_ plot: StationPlot, centre c: SIMD2<Float>, north: SIMD2<Float>, scale s: Float,
                                   _ body: (SIMD2<Float>, SIMD2<Float>) -> Void) {
        func circle(_ r: Float) {
            var previous = c + SIMD2(r, 0)
            for k in 1...12 {
                let a = Float(k) * .pi / 6
                let next = c + SIMD2(r * cos(a), r * sin(a))
                body(previous, next)
                previous = next
            }
        }
        let r = 2.6 * s
        circle(r)
        guard let speed = plot.windSpeed else { return }
        let barb = StationLayer.barb(metresPerSecond: speed)
        if barb.calm {
            circle(5.5 * s)
            return
        }
        guard let direction = plot.windDirection else { return }
        let east = SIMD2(-north.y, north.x)
        let theta = Float(direction * .pi / 180)
        let d = simd_normalize(north * cos(theta) + east * sin(theta))
        var n = SIMD2(-d.y, d.x)
        if plot.position.latitude < 0 { n = -n }
        let step = 3.5 * s, pennantBase = 5 * s
        let needed = Float(barb.pennants) * (pennantBase + 1.5 * s) + Float(barb.full + (barb.half ? 1 : 0)) * step + 4 * s
        let length = max(Float(StationLayer.staffPoints) * s, needed)
        let start = c + d * r, tip = c + d * (r + length)
        body(start, tip)
        // Barbs lean towards the staff's end, about 70° from it.
        let feather = n * (9 * s * 0.94) + d * (9 * s * 0.34)
        var along: Float = 0
        for _ in 0..<barb.pennants {
            let b0 = tip - d * along, b1 = tip - d * (along + pennantBase), apex = b0 + feather
            // Filled: a fan of lines from the apex to the base on the staff (the first and last are its edges).
            for k in 0...4 { body(apex, b0 + (b1 - b0) * Float(k) / 4) }
            along += pennantBase + 1.5 * s
        }
        for _ in 0..<barb.full {
            let p = tip - d * along
            body(p, p + feather)
            along += step
        }
        if barb.half {
            // A half barb alone stands one step in from the end, so it does not read as a full one.
            if barb.pennants == 0, barb.full == 0 { along = step }
            let p = tip - d * along
            body(p, p + feather * 0.5)
        }
    }

    /// The pixel of `v` in `viewport` (nil on the far side of the globe).
    private static func stationPixel(_ v: SIMD3<Double>, frame: LocalFrame, camera: Camera, centre: SIMD2<Double>) -> SIMD2<Float>? {
        let local = frame.local(v)
        guard local.z > 0.3 else { return nil }
        let h = (local.x * local.x + local.y * local.y).squareRoot()
        let rho = atan2(h, local.z) * Sphere.radius
        let xy = h > 0 ? SIMD2(local.x, local.y) * (rho / h) : .zero
        return SIMD2(Float(centre.x + xy.x / camera.metresPerPixel), Float(centre.y - xy.y / camera.metresPerPixel))
    }

    /// The places of a station plot's numbers: beside the station above and below its centre, and centred under
    /// or over it.
    enum StationSlot: Hashable { case upperLeft, lowerLeft, upperRight, lowerRight, below, above }

    /// The box (pixels) a `run` takes in `slot` of the station at `c`, one `s` of padding round the glyphs.
    static func stationSlotRect(_ slot: StationSlot, run: TextRun, centre c: SIMD2<Float>, scale s: Float) -> SIMD4<Float> {
        let width = run.width + 2 * s, height = run.ascent + run.descent + 2 * s
        let gap = 5 * s
        let x: Float, top: Float
        switch slot {
        case .upperLeft, .lowerLeft: x = c.x - gap - width
        case .upperRight, .lowerRight: x = c.x + gap
        case .below, .above: x = c.x - width / 2
        }
        switch slot {
        // Rows 1.5 s off the centre: a level staff passes between them.
        case .upperLeft, .upperRight: top = c.y - 1.5 * s - height
        case .lowerLeft, .lowerRight: top = c.y + 1.5 * s
        case .below: top = c.y + 1.5 * s + height
        case .above: top = c.y - 1.5 * s - 2 * height
        }
        let origin = SIMD2(x.rounded(), top.rounded())
        return SIMD4(origin.x, origin.y, origin.x + width, origin.y + height)
    }

    /// Whether the segment `a`–`b` crosses or lies in `box` (Liang–Barsky).
    static func segment(_ a: SIMD2<Float>, _ b: SIMD2<Float>, hits box: SIMD4<Float>) -> Bool {
        let d = b - a
        var t0: Float = 0, t1: Float = 1
        for (p, q) in [(-d.x, a.x - box.x), (d.x, box.z - a.x), (-d.y, a.y - box.y), (d.y, box.w - a.y)] {
            if p == 0 {
                if q < 0 { return false }
            } else {
                let t = q / p
                if p < 0 { t0 = max(t0, t) } else { t1 = min(t1, t) }
                if t0 > t1 { return false }
            }
        }
        return true
    }

    /// The station plots of `viewport` drawn in `clip`, in the layer's order (most important first): each whole
    /// plot inside the map and below the title strip, clear of the colour bar, the legends, `credit` (an exported
    /// image's credit lines), the annotation labels and readout panels of `labels` and the annotation markers, and
    /// of the plots placed before it. The layer is thinned already (`StationLayer.thin`); what is left out here is
    /// what the view's chrome covers.
    func stationPlotLayout(_ viewport: Viewport, clip: CGRect, avoiding credit: SIMD4<Float>?,
                           labels: [AnnotationLabelPlacement]) -> [StationPlacement] {
        guard let layer = viewport.stations, !layer.plots.isEmpty else { return [] }
        let s = Float(uiScale)
        let camera = viewport.camera, centrePixel = viewport.centrePixel
        let frame = LocalFrame(origin: camera.centre)
        let bounds = SIMD4(Float(clip.minX) + 2 * s, Float(clip.minY) + Float(titleStripPoints) * s + 2 * s,
                           Float(clip.maxX) - 2 * s, Float(clip.maxY) - 2 * s)
        var reserved: [SIMD4<Float>] = labels.map(\.box)
        for box in [credit, colorBarPanel(viewport, clip: clip), lightningLegendBox(viewport, clip: clip, uiScale: uiScale),
                    stationLegendBox(viewport, clip: clip, uiScale: uiScale)] {
            if let box { reserved.append(box) }
        }
        for a in viewport.annotations where a.markers.count <= 2 {
            for m in a.markers {
                let q = camera.pixel(for: m, centrePixel: centrePixel)
                let h = Float(a.markerSize) * s + 2 * s
                reserved.append(SIMD4(Float(q.x) - h, Float(q.y) - h, Float(q.x) + h, Float(q.y) + h))
            }
        }
        // The radar site markers: a station's numbers move off them like off its barb.
        var sites: [SIMD4<Float>] = []
        if viewport.overlays.siteMarker {
            var points = (viewport.layers.map(\.volume.volume) + viewport.volumeLayers.map(\.volume.volume)
                + (viewport.composite?.members.map(\.volume.volume) ?? [])).map { GeoPoint(latitude: $0.site.latitude, longitude: $0.site.longitude) }
            if points.isEmpty { points = viewport.productGrids.map(\.grid.site) }
            let h = (4 * s).rounded() + 1
            for point in points {
                let q = camera.pixel(for: point, centrePixel: centrePixel)
                sites.append(SIMD4(Float(q.x.rounded()) - h, Float(q.y.rounded()) - h, Float(q.x.rounded()) + h, Float(q.y.rounded()) + h))
            }
        }
        var placements: [StationPlacement] = []
        for (index, plot) in layer.plots.enumerated() {
            guard let p = Self.stationPixel(plot.unitVector, frame: frame, camera: camera, centre: centrePixel),
                  p.x > bounds.x, p.x < bounds.z, p.y > bounds.y, p.y < bounds.w else { continue }
            let c = SIMD2(p.x.rounded(), p.y.rounded())
            // North here: towards a point 1 km north (the meridians converge away from the view's centre).
            let up = GeoPoint(latitude: min(89.99, plot.position.latitude + 0.009), longitude: plot.position.longitude)
            var north = SIMD2<Float>(0, -1)
            if let q = Self.stationPixel(Sphere.unitVector(up), frame: frame, camera: camera, centre: centrePixel),
               simd_length(q - p) > 1e-3 {
                north = simd_normalize(q - p)
            }
            var box = SIMD4(c.x - 3 * s, c.y - 3 * s, c.x + 3 * s, c.y + 3 * s)
            func extend(_ q: SIMD2<Float>) {
                box = SIMD4(min(box.x, q.x), min(box.y, q.y), max(box.z, q.x), max(box.w, q.y))
            }
            var segments: [(SIMD2<Float>, SIMD2<Float>)] = []
            Self.forEachBarbSegment(plot, centre: c, north: north, scale: s) { a, b in
                // The staff and its barbs, not the circles (the numbers keep clear of those anyway).
                if simd_distance(a, c) > 6 * s || simd_distance(b, c) > 6 * s { segments.append((a, b)) }
                extend(a)
                extend(b)
            }
            // The lines' width and casing reach past their end points.
            box += SIMD4(-1.5 * s, -1.5 * s, 1.5 * s, 1.5 * s)
            var texts: [(run: TextRun, origin: SIMD2<Float>, color: RGBA8)] = []
            var used: Set<StationSlot> = []
            func add(_ text: String, color: RGBA8, slots: [StationSlot]) {
                let run = textCache.run(text, atlas: labelAtlas)
                let rects = slots.map { Self.stationSlotRect($0, run: run, centre: c, scale: s) }
                let free = slots.indices.filter { !used.contains(slots[$0]) }
                let clear = free.first { k in
                    !segments.contains { Self.segment($0.0, $0.1, hits: rects[k] + SIMD4(-s, -s, s, s)) }
                        && !sites.contains { Self.overlaps($0, rects[k]) }
                }
                guard let k = clear ?? free.first else { return }
                used.insert(slots[k])
                let rect = rects[k]
                texts.append((run, SIMD2((rect.x + s).rounded(), (rect.y + s + run.ascent).rounded()), color))
                extend(SIMD2(rect.x, rect.y))
                extend(SIMD2(rect.z, rect.w))
            }
            // Station-model places first (temperature upper left, dew point lower left, gust upper right), each
            // moved to a free place that the barb and the radar marker leave clear (else the first free one); the
            // observation's age centred below or above.
            if let t = plot.temperature {
                add(StationLayer.degrees(t), color: Self.stationTemperatureColor, slots: [.upperLeft, .upperRight, .lowerLeft, .lowerRight, .above, .below])
            }
            if let td = plot.dewPoint {
                add(StationLayer.degrees(td), color: Self.stationDewPointColor, slots: [.lowerLeft, .lowerRight, .upperLeft, .upperRight, .below, .above])
            }
            if plot.showsGust, let g = plot.gust {   // no "G0" beside a calm
                add("G" + String(Int(g.rounded())), color: Self.stationGustColor, slots: [.upperRight, .lowerRight, .upperLeft, .lowerLeft, .above, .below])
            }
            if plot.offset != 0 { add(StationLayer.age(plot.offset), color: Self.stationTimeColor, slots: [.below, .above]) }
            if plot.showsPrecipitation, let r = plot.precipitation {
                add(StationLayer.intensity(r), color: Self.stationPrecipitationColor,
                    slots: [.lowerRight, .upperRight, .lowerLeft, .upperLeft, .below, .above])
            }
            guard box.x >= bounds.x, box.y >= bounds.y, box.z <= bounds.z, box.w <= bounds.w,
                  !reserved.contains(where: { Self.overlaps($0, box) }),
                  !placements.contains(where: { Self.overlaps($0.box, box) }) else { continue }
            placements.append(StationPlacement(plot: index, centre: c, north: north, texts: texts, box: box))
        }
        return placements
    }

    /// The plots of `layout`: barbs and circles white over a dark casing (one batch), the numbers with the label halo.
    func encodeStationPlots(_ viewport: Viewport, layout: [StationPlacement], pass: ViewportPass) {
        guard let layer = viewport.stations, !layout.isEmpty else { return }
        let s = Float(pass.uiScale)
        // Two vertices per segment; a plot has at most about 50 segments (two circles, four pennants).
        let capacity = 128 * layout.count
        guard let slot = pass.arena.allocate(SIMD4<Float>.self, count: capacity) else { return }
        var written = 0
        for placement in layout {
            Self.forEachBarbSegment(layer.plots[placement.plot], centre: placement.centre, north: placement.north, scale: s) { a, b in
                guard written + 2 <= capacity else { return }
                slot.pointer[written] = SIMD4(a.x, a.y, 1, 0)
                slot.pointer[written + 1] = SIMD4(b.x, b.y, 0, 0)
                written += 2
            }
        }
        if written > 1 {
            pass.encoder.setRenderPipelineState(screenLinePipeline)
            pass.encoder.setVertexBuffer(pass.arena.buffer, offset: slot.offset, index: 0)
            let white = RGBA8(hex: 0xffffff)
            let casing = lineStyle(color: white.withAlpha(0), width: 1.3, casing: 0.8, casingColor: RGBA8(0, 0, 0, 190))
            let core = lineStyle(color: white, width: 1.3)
            for var uniforms in [casing, core] {
                pass.encoder.setVertexBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
                pass.encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
                pass.encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: written - 1)
            }
        }
        let glyphCount = layout.reduce(0) { $0 + $1.texts.reduce(0) { $0 + $1.run.quads.count } }
        guard glyphCount > 0 else { return }
        var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: glyphCount)
        for placement in layout {
            for text in placement.texts {
                appendRun(text.run, origin: text.origin, color: text.color, halo: pass.theme.textHalo, to: &glyphs)
            }
        }
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }

    /// The legend panel of `viewport`'s station plots: lower right of the map, above the lightning legend when both
    /// are shown, left of the colour bar where they share rows, in the form that suits the map (`legendPanel(forms:)`:
    /// compact on small maps; the credit line wraps short of them; plots and place names keep clear).
    func stationLegendPanel(_ viewport: Viewport, clip: CGRect, uiScale: Double) -> LegendPanel? {
        guard let layer = viewport.stations, !layer.legend.isEmpty else { return nil }
        let bottom = lightningLegendBox(viewport, clip: clip, uiScale: uiScale).map { $0.y - 4 * Float(uiScale) }
        return legendPanel(viewport, clip: clip, uiScale: uiScale, forms: [layer.legend] + layer.compactLegends, bottom: bottom)
    }

    func stationLegendBox(_ viewport: Viewport, clip: CGRect, uiScale: Double) -> SIMD4<Float>? {
        stationLegendPanel(viewport, clip: clip, uiScale: uiScale)?.box
    }

    func encodeStationLegend(_ viewport: Viewport, pass: ViewportPass) {
        guard let panel = stationLegendPanel(viewport, clip: pass.clip, uiScale: pass.uiScale) else { return }
        let box = panel.box
        let runs = panel.lines.map { textCache.run($0.text, atlas: labelAtlas) }
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 1)
        rects.append(RectInstance(rect: box, color: pass.theme.titleBand.floats))
        var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: runs.reduce(1) { $0 + $1.quads.count })
        for (i, run) in runs.enumerated() {
            appendRun(run, origin: SIMD2((box.x + panel.pad).rounded(), (box.y + panel.pad + Float(i) * panel.lineHeight + run.ascent).rounded()),
                      color: panel.lines[i].source == 0 ? pass.theme.titleText : pass.theme.titleDetailText, halo: RGBA8(0, 0, 0, 0), to: &glyphs)
        }
        drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }
}
