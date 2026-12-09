import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

extension Renderer {
    // MARK: Geographic lines

    static func geoCamera(_ camera: Camera, centrePixel: SIMD2<Double>) -> GeoCameraUniforms {
        let frame = LocalFrame(origin: camera.centre)
        let (hi, lo) = splitDouble(Sphere.unitVector(camera.centre))
        return GeoCameraUniforms(
            centreHi: SIMD4(hi, 0), centreLo: SIMD4(lo, 0),
            east: SIMD4(SIMD3<Float>(frame.east), 0), north: SIMD4(SIMD3<Float>(frame.north), 0),
            up: SIMD4(SIMD3<Float>(frame.up), 0),
            projection: SIMD4(Float(centrePixel.x), Float(centrePixel.y), Float(camera.metresPerPixel), Float(Sphere.radius)))
    }

    func lineStyle(color: RGBA8, width: Double, casing: Double = 0, casingColor: RGBA8 = RGBA8(0, 0, 0, 0)) -> LineStyleUniforms {
        LineStyleUniforms(color: color.floats, casingColor: casingColor.floats,
                          widths: SIMD4(Float(max(0.5, width * uiScale / 2)), Float(casing * uiScale), Float(cos(70.0 * .pi / 180)), 0))
    }

    func encodeGeoLines(_ viewport: Viewport, index: Int, theme: Theme, encoder: MTLRenderCommandEncoder, arena: FrameArena) {
        var camera = Self.geoCamera(viewport.camera, centrePixel: viewport.centrePixel)
        encoder.setRenderPipelineState(context.linePipeline)
        // Buffer 1 stays the frame uniforms shared by every pass.
        encoder.setVertexBytes(&camera, length: MemoryLayout<GeoCameraUniforms>.stride, index: 3)

        if viewport.overlays.basemap, let basemap, let buffer = basemap.vertexBuffer {
            // With a detail level, the coarse layers of the kinds the level carries keep only their strips outside the
            // detail coverage and the tiles draw the rest. Natural Earth rivers do not register with the OSM shore at
            // L1/L2: without detail rivers they are hidden there; with them, only their outside part is drawn.
            let detail = detailTiles(viewport, index: index)
            let detailKinds = detail.map { basemapDetail?.source.kinds(level: $0.level) ?? [] } ?? []
            // Only the chunks whose cap meets the view's: its corners are half the diagonal from the centre (the
            // projection is azimuthal equidistant), plus a little for line widths.
            let rect = viewport.mapRect
            let halfDiagonal = 0.5 * Double(hypot(rect.width, rect.height)) * viewport.camera.metresPerPixel * 1.02 + 2_000
            let centre = Sphere.unitVector(viewport.camera.centre)
            let angle = halfDiagonal / Sphere.radius
            for kind in BasemapLineKind.drawOrder {
                guard let style = theme.basemap[kind] else { continue }
                let replaced = detail != nil && detailKinds.contains(kind)
                let hidden = kind == .river && !replaced && (detail?.level ?? 0) >= 1
                for batch in basemap.batches where batch.kind == kind && !hidden {
                    var uniforms = lineStyle(color: style.color, width: style.width, casing: style.casing, casingColor: style.casingColor)
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    for range in BasemapResources.visibleRanges(batch, centre: centre, angle: angle, includingCovered: !replaced) {
                        drawSegments(first: range.lowerBound, count: range.count - 1, style: &uniforms, encoder: encoder)
                    }
                }
                guard replaced, let detail else { continue }
                // Detail segments are a few pixels long: casings first, then the cores over them, so a segment's casing
                // never notches its neighbour's core.
                let tileStyle = Self.detailStyle(style, kind: kind, level: detail.level)
                var casings = lineStyle(color: tileStyle.color.withAlpha(0), width: tileStyle.width, casing: tileStyle.casing,
                                        casingColor: tileStyle.casingColor)
                var cores = lineStyle(color: tileStyle.color, width: tileStyle.width)
                for pass in tileStyle.casing > 0 ? [0, 1] : [1] {
                    for tile in detail.tiles {
                        for b in tile.batches where b.kind == kind {
                            encoder.setVertexBuffer(tile.buffer, offset: 0, index: 0)
                            if pass == 0 {
                                drawSegments(first: b.firstVertex, count: b.segmentCount, style: &casings, encoder: encoder)
                            } else {
                                drawSegments(first: b.firstVertex, count: b.segmentCount, style: &cores, encoder: encoder)
                            }
                        }
                    }
                }
            }
        }

        guard viewport.overlays.rangeRings || viewport.overlays.spokes,
              let rings = rangeRings(for: viewport) else { return }
        if viewport.overlays.spokes, let buffer = rings.spokeBuffer {
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            var style = lineStyle(color: theme.spokes, width: 0.75)
            drawSegments(first: 0, count: rings.spokeVertexCount - 1, style: &style, encoder: encoder)
        }
        if viewport.overlays.rangeRings, let buffer = rings.ringBuffer {
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            var style = lineStyle(color: theme.rings, width: 0.9)
            drawSegments(first: 0, count: rings.ringVertexCount - 1, style: &style, encoder: encoder)
        }
    }

    private func drawSegments(first: Int, count: Int, style: inout LineStyleUniforms, encoder: MTLRenderCommandEncoder) {
        guard count > 0 else { return }
        encoder.setVertexBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count, baseInstance: first)
    }

    /// Ring geometry for the viewport's first layer, from the cache.
    func rangeRings(for viewport: Viewport) -> RangeRingGeometry? {
        let extent = min(viewport.rect.width, viewport.rect.height) * viewport.camera.metresPerPixel
        let key: RangeRingGeometry.Key
        if viewport.composite != nil {
            return nil   // rings around one radar of several would mislead
        } else if let layer = viewport.layers.first, let sweep = layer.sweep {
            let site = layer.volume.volume.site
            // A terrain-following sweep has no one height per ring (its elevation varies with azimuth): range only.
            key = RangeRingGeometry.Key(latitude: site.latitude, longitude: site.longitude, antennaHeight: site.height,
                                        elevation: sweep.elevation, maxRange: sweep.maxRange,
                                        spacing: RangeRingGeometry.spacing(forViewExtent: extent),
                                        showsHeight: !sweep.isTerrainFollowing)
        } else if let layer = viewport.volumeLayers.first {
            // CAPPI / MAX: ground range from the radar, no beam height.
            let volume = layer.volume.volume
            key = RangeRingGeometry.Key(latitude: volume.site.latitude, longitude: volume.site.longitude,
                                        antennaHeight: volume.site.height, elevation: 0,
                                        maxRange: volume.sweeps.map(\.maxRange).max() ?? 250_000,
                                        spacing: RangeRingGeometry.spacing(forViewExtent: extent), showsHeight: false)
        } else {
            return nil
        }
        if let cached = ringCache[key] { return cached }
        if ringCache.count > 32 { ringCache.removeAll(keepingCapacity: true) }
        let geometry = RangeRingGeometry(key: key, atlas: labelAtlas, device: context.device)
        ringCache[key] = geometry
        return geometry
    }

    // MARK: Markers and labels in the map

    /// Which places a view names: every place of rank ≤ `guaranteedRank` that has room (collision avoidance), then
    /// less important ones down to `fillRank` while fewer than `budget` names are shown. Ranks follow Natural Earth's
    /// scale (lower is more important; RadarData's GeoNames towns are 8…13, the Finnish map names 4…17 by the map
    /// scale the National Land Survey names them at: 1:500 000 and finer are 14…17, named only below 120 m per point).
    ///
    /// The guaranteed rank comes from the map scale in metres per point (a printed map's scale: the same view names the
    /// same places at any pixel density); the fill lets a sparse region (Finland outside its cities, the Plains) show
    /// its smaller towns where a dense one (the Ruhr) is already full, instead of one rank cut-off for both.
    public struct PlaceLabelPolicy: Equatable, Sendable {
        public var guaranteedRank: Int
        public var fillRank: Int
        public var budget: Int

        /// Area of the view (points²) per name: about one label's box with its share of space around it.
        static let pointsPerLabel: [PlaceLabelDensity: Double] = [.normal: 180 * 70, .dense: 110 * 42]

        public static func make(metresPerPoint mpp: Double, viewPoints: CGSize, density: PlaceLabelDensity) -> PlaceLabelPolicy {
            // Dense: the ranks of a 2.5× narrower view.
            let scale = density == .dense ? mpp / 2.5 : mpp
            let guaranteed = switch scale {
            case 4000...: 1
            case 1800..<4000: 3
            case 800..<1800: 5
            case 300..<800: 7
            case 120..<300: 9
            // Storm scale: every town (ranks ≤ 13) as before; the Finnish 1:500 000…1:100 000 names fill, and are
            // named outright only closer in, as on the national maps of those scales.
            case 40..<120: 13
            case 15..<40: 15
            default: Int.max
            }
            let fill = guaranteed == .max ? Int.max : guaranteed + (density == .dense ? 4 : 2)
            let area = max(0, Double(viewPoints.width)) * max(0, Double(viewPoints.height))
            let budget = max(6, Int(area / (pointsPerLabel[density] ?? 12_600)))
            return PlaceLabelPolicy(guaranteedRank: guaranteed, fillRank: fill, budget: budget)
        }
    }

    /// The policy for `viewport` drawn in `clip` (pixels).
    func placeLabelPolicy(_ viewport: Viewport, clip: CGRect) -> PlaceLabelPolicy {
        PlaceLabelPolicy.make(metresPerPoint: viewport.camera.metresPerPixel * uiScale,
                              viewPoints: CGSize(width: clip.width / uiScale, height: clip.height / uiScale),
                              density: viewport.overlays.placeLabelDensity)
    }

    /// Place names keep clear of everything else drawn on the map: the title strip, the colour bar, the lightning
    /// legend, range-ring labels, annotation markers and labels, and `avoiding` (pixels): the credit lines of an
    /// exported image.
    func encodeMarkersAndLabels(_ viewport: Viewport, clip: CGRect, theme: Theme, encoder: MTLRenderCommandEncoder,
                                arena: FrameArena, avoiding credit: SIMD4<Float>? = nil) {
        let camera = viewport.camera
        let centre = viewport.centrePixel
        let frame = LocalFrame(origin: camera.centre)
        let s = Float(uiScale)
        var rects = InstanceWriter<RectInstance>(arena: arena, capacity: 1024)
        var glyphs = InstanceWriter<GlyphInstance>(arena: arena, capacity: 8192)
        let clipBox = SIMD4(Float(clip.minX), Float(clip.minY), Float(clip.maxX), Float(clip.maxY))

        func pixel(_ v: SIMD3<Double>) -> SIMD2<Float>? {
            let local = frame.local(v)
            guard local.z > 0.3 else { return nil }
            let h = (local.x * local.x + local.y * local.y).squareRoot()
            let rho = atan2(h, local.z) * Sphere.radius
            let xy = h > 0 ? SIMD2(local.x, local.y) * (rho / h) : .zero
            return SIMD2(Float(centre.x + xy.x / camera.metresPerPixel), Float(centre.y - xy.y / camera.metresPerPixel))
        }

        placeScratch.removeAll(keepingCapacity: true)
        let reserved = colorBarPanel(viewport, clip: clip)
        for box in [credit, lightningLegendBox(viewport, clip: clip, uiScale: uiScale)] {
            if let box { placeScratch.append(box) }
        }

        // Ring labels first (they carry the beam height); place names then avoid them.
        if viewport.overlays.rangeRings, let rings = rangeRings(for: viewport) {
            for label in rings.labels {
                guard let p = pixel(label.unitVector) else { continue }
                let origin = SIMD2((p.x + 4 * s).rounded(), (p.y - 4 * s).rounded())
                let box = SIMD4(origin.x - 2 * s, origin.y - label.run.ascent - 2 * s, origin.x + label.run.width + 2 * s,
                                origin.y + label.run.descent + 2 * s)
                guard box.x > clipBox.x, box.z < clipBox.z, box.y > clipBox.y + 24 * s, origin.y < clipBox.w,
                      reserved.map({ !Self.overlaps($0, box) }) ?? true else { continue }
                placeScratch.append(box)
                appendRun(label.run, origin: origin, color: theme.ringLabel, halo: theme.textHalo, to: &glyphs)
            }
        }

        // The map's own marks first (an observer point and its label, cell and caliper labels): place names give way.
        reserveAnnotationLabels(viewport, scale: s, clip: clip)

        // Place names: most important first, skip any that would overlap an accepted label or the colour bar.
        if viewport.overlays.placeLabels, let basemap {
            let policy = placeLabelPolicy(viewport, clip: clip)
            let halfDiagonal = 0.5 * Double(hypot(clip.width, clip.height)) * camera.metresPerPixel
            let candidates = basemap.candidatePlaces(centre: frame.up, angle: min(.pi / 2, halfDiagonal / Sphere.radius * 1.05),
                                                     maxRank: policy.fillRank)
            var shown = 0
            for index in candidates {
                if placeScratch.count >= 400 || glyphs.isFull { break }
                let place = basemap.places[index]
                // Candidates come in rank order: past the guaranteed rank only while the view has room.
                if place.rank > policy.guaranteedRank, shown >= policy.budget { break }
                guard let p = pixel(place.unitVector),
                      p.x > clipBox.x - 1, p.x < clipBox.z, p.y > clipBox.y + 24 * s - 1, p.y < clipBox.w + 1 else { continue }
                let run = basemap.run(index)
                // Water names are centred on their point, without a dot; place names start right of theirs.
                let origin = place.isWater ? SIMD2((p.x - run.width / 2).rounded(), (p.y + run.ascent * 0.35).rounded())
                    : SIMD2((p.x + 5 * s).rounded(), (p.y + run.ascent * 0.35).rounded())
                let box = SIMD4(place.isWater ? origin.x - 2 * s : p.x - 3 * s, origin.y - run.ascent - 2 * s,
                                origin.x + run.width + 2 * s, origin.y + run.descent + 2 * s)
                guard box.x >= clipBox.x, box.z <= clipBox.z, box.y >= clipBox.y + 24 * s, box.w <= clipBox.w,
                      reserved.map({ !Self.overlaps($0, box) }) ?? true,
                      !placeScratch.contains(where: { Self.overlaps($0, box) }) else { continue }
                placeScratch.append(box)
                shown += 1
                if place.isWater {
                    appendRun(run, origin: origin, color: theme.waterLabel, halo: theme.textHalo, to: &glyphs)
                    continue
                }
                let r = (1.75 * s).rounded()
                rects.append(RectInstance(rect: SIMD4(p.x - r - 1, p.y - r - 1, p.x + r + 1, p.y + r + 1),
                                          color: theme.textHalo.floats))
                rects.append(RectInstance(rect: SIMD4(p.x - r, p.y - r, p.x + r, p.y + r), color: theme.placeDot.floats))
                appendRun(run, origin: origin, color: theme.placeLabel, halo: theme.textHalo, to: &glyphs)
            }
        }

        // Radar site markers.
        if viewport.overlays.siteMarker {
            var volumes = viewport.layers.map(\.volume.volume) + viewport.volumeLayers.map(\.volume.volume)
            if let composite = viewport.composite { volumes += composite.members.map(\.volume.volume) }
            var labelled = Set<String>()
            for volume in volumes {
                let site = volume.site
                guard let p = pixel(Sphere.unitVector(GeoPoint(latitude: site.latitude, longitude: site.longitude))) else { continue }
                let c = SIMD2(p.x.rounded(), p.y.rounded())
                let outer = (4 * s).rounded(), inner = (2.5 * s).rounded()
                rects.append(RectInstance(rect: SIMD4(c.x - outer, c.y - outer, c.x + outer, c.y + outer),
                                          color: RGBA8(0, 0, 0, 220).floats))
                rects.append(RectInstance(rect: SIMD4(c.x - inner, c.y - inner, c.x + inner, c.y + inner),
                                          color: RGBA8(255, 255, 255).floats))
                // Composites: each radar's id beside its marker.
                if viewport.composite != nil, !site.id.isEmpty, labelled.insert(site.id).inserted {
                    let run = textCache.run(volume.shownSiteID, atlas: labelAtlas)
                    appendRun(run, origin: SIMD2(c.x + outer + 3 * s, c.y + run.ascent / 2 - 1), color: theme.ringLabel, halo: theme.textHalo,
                              to: &glyphs)
                }
            }
        }

        drawRects(rects, encoder: encoder, arena: arena)
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: encoder, arena: arena)
    }

    /// Adds to `placeScratch` the boxes where the viewport's annotation markers, labels and readout panels will be
    /// drawn, so place names keep clear of them. The labels go where `encodeAnnotationLabels` puts them (beside their
    /// point, kept inside the map and left of the colour bar; plain labels first, then each readout panel clear of the
    /// earlier ones): the same steps, repeated here because names are placed before the labels are drawn over them.
    /// Long marker lists (cell tracks) are left out: they are paths, not points to name.
    private func reserveAnnotationLabels(_ viewport: Viewport, scale s: Float, clip: CGRect) {
        let camera = viewport.camera, centre = viewport.centrePixel
        func pixel(_ p: GeoPoint) -> SIMD2<Float> {
            let q = camera.pixel(for: p, centrePixel: centre)
            return SIMD2(Float(q.x).rounded(), Float(q.y).rounded())
        }
        for a in viewport.annotations where a.markers.count <= 2 {
            for m in a.markers {
                let c = pixel(m), h = Float(a.markerSize) * s + 2 * s
                placeScratch.append(SIMD4(c.x - h, c.y - h, c.x + h, c.y + h))
            }
        }
        let labelled = viewport.annotations.filter { !$0.label.isEmpty && ($0.labelPoint != nil || !$0.labelCandidates.isEmpty) }
        let bounds = SIMD4(Float(viewport.rect.minX), Float(viewport.rect.minY), Float(viewport.rect.maxX), Float(viewport.rect.maxY))
        let colorBar = colorBarPanel(viewport, clip: clip)
        var panels: [SIMD4<Float>] = []
        for a in labelled.filter({ !$0.labelPanel }) + labelled.filter(\.labelPanel) {
            guard let at = Self.labelAnchor(a, viewport, scale: s) else { continue }
            let runs = a.label.map { textCache.run($0, atlas: labelAtlas) }
            let lineHeight = ((runs.first.map { $0.ascent + $0.descent } ?? 10) + 3 * s).rounded()
            let width = runs.map(\.width).max() ?? 0
            let height = Float(runs.count) * lineHeight
            let c = pixel(at)
            guard c.x >= bounds.x, c.x <= bounds.z, c.y >= bounds.y, c.y <= bounds.w else { continue }
            let gap = (a.labelPanel ? 14 : 8) * s
            let pad = (4 * s).rounded()
            let top = bounds.y + Float(titleStripPoints) * s + 4 * s
            func place(above: Bool, left: Bool, y wanted: Float? = nil) -> SIMD2<Float> {
                var y = wanted ?? (above ? c.y - gap - height : c.y + gap)
                y = min(max(y, top), bounds.w - height - 4 * s)
                var right = bounds.z - 8 * s
                if let bar = colorBar, y < bar.w, y + height > bar.y { right = min(right, bar.x - 8 * s) }
                var x = left ? c.x - 8 * s - width : c.x + 8 * s
                if !left, x + width > right { x = c.x - 8 * s - width }
                x = min(max(x, bounds.x + 4 * s), right - width)
                return SIMD2(x, y)
            }
            func box(_ p: SIMD2<Float>) -> SIMD4<Float> { SIMD4(p.x - pad, p.y - pad, p.x + width + pad, p.y + height + pad) }
            var origin = place(above: a.labelAbove, left: false)
            if a.labelPanel, panels.contains(where: { Self.overlaps($0, box(origin)) }) {
                let options = [place(above: !a.labelAbove, left: false), place(above: a.labelAbove, left: true),
                               place(above: !a.labelAbove, left: true)]
                if let free = options.first(where: { o in !panels.contains { Self.overlaps($0, box(o)) } }) {
                    origin = free
                } else {
                    let below = panels.filter { Self.overlaps($0, box(origin)) }.map(\.w).max() ?? origin.y
                    origin = place(above: false, left: false, y: below + 2 * pad)
                }
            }
            if a.labelPanel { panels.append(box(origin)) }
            placeScratch.append(box(origin))
        }
    }

    static func overlaps(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Bool {
        a.x < b.z && b.x < a.z && a.y < b.w && b.y < a.w
    }

    // MARK: Drawing helpers

    func appendRun(_ run: TextRun, origin: SIMD2<Float>, color: RGBA8, halo: RGBA8, to writer: inout InstanceWriter<GlyphInstance>) {
        let c = color.floats, h = halo.floats
        for quad in run.quads {
            writer.append(GlyphInstance(rect: quad.rect + SIMD4(origin.x, origin.y, origin.x, origin.y), uv: quad.uv,
                                        color: c, halo: h))
        }
    }

    func drawRects(_ rects: InstanceWriter<RectInstance>, encoder: MTLRenderCommandEncoder, arena: FrameArena) {
        guard rects.count > 0 else { return }
        encoder.setRenderPipelineState(context.rectPipeline)
        encoder.setVertexBuffer(arena.buffer, offset: rects.offset, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: rects.count)
    }

    func drawGlyphs(_ glyphs: InstanceWriter<GlyphInstance>, atlas: GlyphAtlas, encoder: MTLRenderCommandEncoder, arena: FrameArena) {
        guard glyphs.count > 0 else { return }
        encoder.setRenderPipelineState(context.glyphPipeline)
        encoder.setVertexBuffer(arena.buffer, offset: glyphs.offset, index: 0)
        encoder.setFragmentTexture(atlas.texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: glyphs.count)
    }
}
