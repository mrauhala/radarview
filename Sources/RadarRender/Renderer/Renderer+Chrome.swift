import CoreGraphics
import Foundation
import Metal
import RadarModel

/// Laid-out colour bar labels for one scale (cached; rebuilt only when the scale or its range changes).
struct ColorBarLayout {
    struct Key: Hashable {
        var lutKey: String
        var lower: Double
        var upper: Double
        var units: String
        var isCategorical: Bool
    }

    struct Tick {
        var position: Float   // 0 at the bottom of the ramp, 1 at the top
        var run: TextRun
    }

    struct Entry {
        var color: RGBA8
        var run: TextRun
    }

    var ticks: [Tick]
    var entries: [Entry]
    var units: TextRun
    var labelWidth: Float

    init(scale: ColorScale, atlas: GlyphAtlas) {
        ticks = scale.ticks.compactMap { value in
            let t = scale.position(of: value)
            guard t >= -1e-6, t <= 1 + 1e-6 else { return nil }
            return Tick(position: Float(min(1, max(0, t))), run: atlas.layout(ColorBarLayout.format(value)))
        }
        entries = scale.categories.map { Entry(color: $0.color, run: atlas.layout($0.label)) }
        units = atlas.layout(scale.units)
        labelWidth = max(ticks.map(\.run.width).max() ?? 0, entries.map(\.run.width).max() ?? 0, units.width)
    }

    /// Shortest exact representation up to three decimals (one from 5 up: a range end such as ±7.56675 m/s reads
    /// 7.6), with a proper minus sign.
    static func format(_ v: Double) -> String {
        var text: String
        if abs(v - v.rounded()) < 1e-9 {
            text = String(Int(v.rounded()))
        } else {
            text = String(format: abs(v) >= 5 ? "%.1f" : "%.3f", v)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        if text.hasPrefix("-") { text = "−" + text.dropFirst() }
        return text
    }
}

extension Renderer {
    /// Title strip with the data-age badge, and the colour bar (or categorical legend).
    func encodeChrome(_ viewport: Viewport, clip: CGRect, theme: Theme, encoder: MTLRenderCommandEncoder, arena: FrameArena) {
        let s = Float(uiScale)
        let box = SIMD4(Float(clip.minX), Float(clip.minY), Float(clip.maxX), Float(clip.maxY))
        var rects = InstanceWriter<RectInstance>(arena: arena, capacity: 256)
        var labels = InstanceWriter<GlyphInstance>(arena: arena, capacity: 2048)
        var titles = InstanceWriter<GlyphInstance>(arena: arena, capacity: 512)
        let noHalo = RGBA8(0, 0, 0, 0)

        // Title strip: title left; data-age badge right, the detail text before it.
        let stripHeight = (Float(titleStripPoints) * s).rounded()
        if viewport.overlays.titleStrip, !viewport.title.isEmpty || !viewport.titleDetail.isEmpty || viewport.badge != nil
            || !viewport.tags.isEmpty {
            rects.append(RectInstance(rect: SIMD4(box.x, box.y, box.z, box.y + stripHeight), color: theme.titleBand.floats))
            let titleX = (box.x + 8 * s).rounded()
            var title = titleCache.run(viewport.title, atlas: titleAtlas)
            let baseline = (box.y + stripHeight / 2 + title.ascent * 0.36).rounded()
            // The age badge, then the tags (derived, warnings), right to left; the detail left of them.
            let badges = [viewport.badge].compactMap { $0 } + viewport.tags
            let padX = (6 * s).rounded(), inset = (4 * s).rounded()
            let badgeRuns = badges.map { textCache.run($0.text, atlas: labelAtlas) }
            let badgeWidths = badgeRuns.map { $0.width + 2 * padX + 6 * s }
            let options = ([viewport.titleDetail] + viewport.titleDetailAlternatives).filter { !$0.isEmpty }
            let detailRuns = options.map { textCache.run($0, atlas: labelAtlas) }
            let end = box.z - 6 * s
            func fits(_ detail: TextRun?, badges count: Int, titleWidth: Float) -> Bool {
                let right = end - badgeWidths.prefix(count).reduce(0, +)
                guard let detail else { return titleX + titleWidth + 8 * s <= right }
                return titleX + titleWidth + 12 * s + detail.width <= right
            }
            // Every tag and the longest detail that fits; when not even the shortest (the data time) fits, tags go
            // from the left, then the title is shortened, rather than the time.
            var shownBadges = badges.count
            var detail: TextRun? = detailRuns.first { fits($0, badges: shownBadges, titleWidth: title.width) }
            // The title's first word (the viewport letter of a multi-view layout) is never cut: the time yields to it.
            let keep = Self.titleKeep(viewport.title)
            if detail == nil, let essential = detailRuns.last, !viewport.titleDetailAlternatives.isEmpty {
                while shownBadges > 0, !fits(essential, badges: shownBadges, titleWidth: title.width) { shownBadges -= 1 }
                detail = essential
                if !fits(essential, badges: shownBadges, titleWidth: title.width) {
                    let room = end - essential.width - 12 * s - titleX
                    title = shortened(viewport.title, toWidth: room, keeping: keep)
                    if title.width > room { detail = nil }
                }
            }
            appendRun(title, origin: SIMD2(titleX, baseline), color: theme.titleText, halo: noHalo, to: &titles)
            var right = end
            for (badge, run) in zip(badges, badgeRuns).prefix(shownBadges) {
                let x1 = right.rounded(), x0 = (x1 - run.width - 2 * padX).rounded()
                guard x0 > titleX + title.width + 8 * s else { break }
                rects.append(RectInstance(rect: SIMD4(x0, box.y + inset, x1, box.y + stripHeight - inset), color: badge.color.floats))
                appendRun(run, origin: SIMD2(x0 + padX, baseline), color: theme.badgeText, halo: noHalo, to: &labels)
                right = x0 - 6 * s
            }
            if let detail {
                let x = (right - detail.width).rounded()
                if x > titleX + title.width + 4 * s {
                    appendRun(detail, origin: SIMD2(x, baseline), color: theme.titleDetailText, halo: noHalo, to: &labels)
                }
            }
        }

        // Colour bar.
        var barUniforms: ColorBarUniforms?
        if viewport.overlays.colorBar, let scale = viewport.primaryScale {
            // In the map part of the viewport (a MAX view's side panels stay clear).
            let area = Self.colorBarArea(viewport, clip: clip)
            barUniforms = encodeColorBar(scale, box: area, top: box.y + stripHeight, theme: theme, note: viewport.legendNote,
                                         rects: &rects, labels: &labels)
        }

        drawRects(rects, encoder: encoder, arena: arena)
        if var bar = barUniforms {
            encoder.setRenderPipelineState(context.colorBarPipeline)
            encoder.setVertexBytes(&bar, length: MemoryLayout<ColorBarUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&bar, length: MemoryLayout<ColorBarUniforms>.stride, index: 0)
            encoder.setFragmentTexture(context.palettes.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        drawGlyphs(titles, atlas: titleAtlas, encoder: encoder, arena: arena)
        drawGlyphs(labels, atlas: labelAtlas, encoder: encoder, arena: arena)
    }

    /// The characters of `title` the strip never cuts: its first word ("A" of "A  DBZH 0.5°").
    static func titleKeep(_ title: String) -> Int {
        let trimmed = title.drop { $0 == " " }
        let leading = title.count - trimmed.count
        return leading + (trimmed.firstIndex(of: " ").map { trimmed.distance(from: trimmed.startIndex, to: $0) } ?? trimmed.count)
    }

    /// `text` cut to fit `width` with an ellipsis (title font), never shorter than its first `keep` characters:
    /// those alone (with "…" when it fits) when nothing more fits, even past `width`. Empty when `keep` is 0 and not
    /// even "…" fits.
    func shortened(_ text: String, toWidth width: Float, keeping keep: Int = 0) -> TextRun {
        let full = titleCache.run(text, atlas: titleAtlas)
        guard full.width > width else { return full }
        let characters = Array(text)
        let minimum = min(max(keep, 0), characters.count)
        func cut(_ n: Int) -> String { String(characters[..<n]).trimmingCharacters(in: .whitespaces) + "…" }
        var lo = minimum, hi = characters.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if titleCache.run(cut(mid), atlas: titleAtlas).width <= width { lo = mid } else { hi = mid - 1 }
        }
        if lo > minimum { return titleCache.run(cut(lo), atlas: titleAtlas) }
        if minimum == 0 {
            let ellipsis = titleCache.run("…", atlas: titleAtlas)
            return ellipsis.width <= width ? ellipsis : titleCache.run("", atlas: titleAtlas)
        }
        let withEllipsis = titleCache.run(cut(minimum), atlas: titleAtlas)
        if withEllipsis.width <= width { return withEllipsis }
        return titleCache.run(String(characters[..<minimum]).trimmingCharacters(in: .whitespaces), atlas: titleAtlas)
    }

    /// The cached text layout of `scale`'s colour bar.
    func colorBarLayout(_ scale: ColorScale) -> ColorBarLayout {
        let key = ColorBarLayout.Key(lutKey: scale.lutKey, lower: scale.range.lowerBound, upper: scale.range.upperBound,
                                     units: scale.units, isCategorical: scale.isCategorical)
        if let cached = colorBarCache[key] { return cached }
        let layout = ColorBarLayout(scale: scale, atlas: labelAtlas)
        if colorBarCache.count > 64 { colorBarCache.removeAll(keepingCapacity: true) }
        colorBarCache[key] = layout
        return layout
    }

    /// Positions of the colour bar (or categorical legend) at the right edge of `box`, below `top`.
    struct ColorBarGeometry {
        var panel: SIMD4<Float>
        /// The ramp; zero size for a categorical legend.
        var bar: SIMD4<Float>
        var pad: Float
        var swatch: Float
        var swatchGap: Float
        var tickLength: Float
        var row: Float
    }

    func colorBarGeometry(_ scale: ColorScale, layout: ColorBarLayout, box: SIMD4<Float>, top: Float) -> ColorBarGeometry? {
        let s = Float(uiScale)
        let margin = (10 * s).rounded()
        let pad = (6 * s).rounded()
        if scale.isCategorical {
            let row = (16 * s).rounded(), swatch = (10 * s).rounded()
            let width = swatch + 6 * s + layout.labelWidth + 2 * pad
            let height = Float(layout.entries.count) * row + 2 * pad
            let x1 = box.z - margin, x0 = (x1 - width).rounded()
            let y0 = top + margin, y1 = y0 + height
            guard x0 > box.x, y1 < box.w else { return nil }
            return ColorBarGeometry(panel: SIMD4(x0, y0, x1, y1), bar: .zero, pad: pad, swatch: swatch, swatchGap: 0,
                                    tickLength: 0, row: row)
        }
        let lineHeight = (layout.units.ascent + layout.units.descent).rounded()
        let barWidth = (12 * s).rounded()
        let tickLength = (4 * s).rounded()
        let swatch = scale.isCyclic ? Float(0) : (8 * s).rounded()
        let swatchGap = scale.isCyclic ? Float(0) : (3 * s).rounded()
        let available = box.w - top - 2 * margin - 2 * pad - lineHeight - 2 * (swatch + swatchGap)
        let barHeight = min((300 * s).rounded(), available).rounded()
        guard barHeight > 40 * s else { return nil }
        let panelWidth = (2 * pad + layout.labelWidth + 4 * s + tickLength + barWidth).rounded()
        let x1 = box.z - margin, x0 = x1 - panelWidth
        guard x0 > box.x + 40 * s else { return nil }
        let y0 = top + margin
        let barX1 = x1 - pad, barX0 = barX1 - barWidth
        let barY0 = (y0 + pad + lineHeight + swatch + swatchGap).rounded(), barY1 = barY0 + barHeight
        let y1 = barY1 + swatchGap + swatch + pad
        return ColorBarGeometry(panel: SIMD4(x0, y0, x1, y1), bar: SIMD4(barX0, barY0, barX1, barY1), pad: pad,
                                swatch: swatch, swatchGap: swatchGap, tickLength: tickLength, row: 0)
    }

    /// Which of the labels at `positions` (pixels along one axis, any order) to draw so that no two are closer than
    /// `minimumGap`: the highest value's first (the top of a colour bar, the top of a height axis: positions are
    /// screen y, so the smallest), then down the axis, each kept when it is clear of the last one kept. Indices into
    /// `positions`, ascending.
    static func spacedLabels(_ positions: [Float], minimumGap: Float) -> [Int] {
        var kept: [Int] = []
        var last: Float?
        for k in positions.indices.sorted(by: { positions[$0] < positions[$1] }) {
            if let last, positions[k] - last < minimumGap { continue }
            kept.append(k)
            last = positions[k]
        }
        return kept.sorted()
    }

    static func colorBarArea(_ viewport: Viewport, clip: CGRect) -> SIMD4<Float> {
        let area = viewport.mapRect.intersection(clip)
        let r = area.isNull ? clip : area
        return SIMD4(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY))
    }

    /// Screen area the viewport's colour bar occupies (map labels avoid it).
    func colorBarPanel(_ viewport: Viewport, clip: CGRect) -> SIMD4<Float>? {
        guard viewport.overlays.colorBar, let scale = viewport.primaryScale else { return nil }
        let box = Self.colorBarArea(viewport, clip: clip)
        let top = Float(clip.minY) + (Float(titleStripPoints) * Float(uiScale)).rounded()   // as in encodeChrome
        guard let g = colorBarGeometry(scale, layout: colorBarLayout(scale), box: box, top: top) else { return nil }
        // With the legend note's panel under it (as encodeColorBar draws it), so the credit and labels avoid both.
        guard let note = viewport.legendNote, !note.isEmpty else { return g.panel }
        let run = textCache.run(note, atlas: labelAtlas)
        let noteTop = (g.panel.w + 4 * Float(uiScale)).rounded()
        return SIMD4(min(g.panel.x, max(box.x, g.panel.z - run.width - 2 * g.pad)), g.panel.y, g.panel.z, noteTop + (run.ascent * 1.9).rounded())
    }

    /// Lays out the colour bar on the right edge of `box`; returns the ramp uniforms (nil for a categorical legend).
    private func encodeColorBar(_ scale: ColorScale, box: SIMD4<Float>, top: Float, theme: Theme, note: String? = nil,
                                rects: inout InstanceWriter<RectInstance>,
                                labels: inout InstanceWriter<GlyphInstance>) -> ColorBarUniforms? {
        let s = Float(uiScale)
        let layout = colorBarLayout(scale)
        guard let g = colorBarGeometry(scale, layout: layout, box: box, top: top) else { return nil }
        let panelColor = theme.titleBand.floats
        let textColor = theme.titleText
        let noHalo = RGBA8(0, 0, 0, 0)
        let (x0, y0, x1, y1) = (g.panel.x, g.panel.y, g.panel.z, g.panel.w)
        let pad = g.pad, swatch = g.swatch
        // The legend note (a product grid's reliability), in its own panel under the bar's, right-aligned.
        if let note, !note.isEmpty {
            let run = textCache.run(note, atlas: labelAtlas)
            let top = (y1 + 4 * s).rounded(), height = (run.ascent * 1.9).rounded()
            let left = max(box.x, x1 - run.width - 2 * pad)
            rects.append(RectInstance(rect: SIMD4(left, top, x1, top + height), color: panelColor))
            appendRun(run, origin: SIMD2((x1 - pad - run.width).rounded(), (top + height / 2 + run.ascent * 0.36).rounded()),
                      color: textColor, halo: noHalo, to: &labels)
        }

        if scale.isCategorical {
            let row = g.row
            rects.append(RectInstance(rect: SIMD4(x0, y0, x1, y1), color: panelColor))
            for (i, entry) in layout.entries.enumerated() {
                let ry = y0 + pad + Float(i) * row
                let sy = (ry + (row - swatch) / 2).rounded()
                rects.append(RectInstance(rect: SIMD4(x0 + pad, sy, x0 + pad + swatch, sy + swatch), color: entry.color.floats))
                let baseline = (ry + row / 2 + entry.run.ascent * 0.36).rounded()
                appendRun(entry.run, origin: SIMD2(x0 + pad + swatch + 6 * s, baseline), color: textColor, halo: noHalo, to: &labels)
            }
            return nil
        }

        let (barX0, barY0, barX1, barY1) = (g.bar.x, g.bar.y, g.bar.z, g.bar.w)
        let barHeight = barY1 - barY0
        let swatchGap = g.swatchGap, tickLength = g.tickLength
        rects.append(RectInstance(rect: SIMD4(x0, y0, x1, y1), color: panelColor))
        // Units, right-aligned above the bar.
        appendRun(layout.units, origin: SIMD2((barX1 - layout.units.width).rounded(), (y0 + pad + layout.units.ascent).rounded()),
                  color: textColor, halo: noHalo, to: &labels)
        // Frame and extend swatches.
        let frameColor = RGBA8(255, 255, 255, 110).floats
        rects.append(RectInstance(rect: SIMD4(barX0 - 1, barY0 - 1, barX1 + 1, barY1 + 1), color: frameColor))
        if !scale.isCyclic {
            rects.append(RectInstance(rect: SIMD4(barX0, barY0 - swatchGap - swatch, barX1, barY0 - swatchGap), color: scale.above.floats))
            rects.append(RectInstance(rect: SIMD4(barX0, barY1 + swatchGap, barX1, barY1 + swatchGap + swatch), color: scale.below.floats))
        }
        // Ticks and labels; in a short bar, labels that would touch the one above are left out (their ticks stay).
        let tickColor = RGBA8(255, 255, 255, 200).floats
        let thickness = max(1, s.rounded(.down))
        let ys = layout.ticks.map { (barY1 - $0.position * barHeight).rounded() }
        let labelHeight = layout.ticks.map { $0.run.ascent + $0.run.descent }.max() ?? 0
        let labelled = Set(Self.spacedLabels(ys, minimumGap: labelHeight + 2 * s))
        for (k, tick) in layout.ticks.enumerated() {
            let y = ys[k]
            rects.append(RectInstance(rect: SIMD4(barX0 - tickLength, y - thickness / 2, barX0, y + thickness / 2), color: tickColor))
            guard labelled.contains(k) else { continue }
            let origin = SIMD2((barX0 - tickLength - 3 * s - tick.run.width).rounded(), (y + tick.run.ascent * 0.36).rounded())
            appendRun(tick.run, origin: origin, color: textColor, halo: noHalo, to: &labels)
        }
        let row = context.palettes.row(for: scale)
        return ColorBarUniforms(rect: SIMD4(barX0, barY0, barX1, barY1), scale: ScaleUniforms(scale: scale, paletteRow: row))
    }
}
