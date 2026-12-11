import CoreGraphics
import Foundation
import RadarModel

/// A legend panel in the lower right of a map (lightning, station plots): its box and its lines after wrapping, each
/// with the index of the line it came from.
struct LegendPanel {
    var box: SIMD4<Float>
    var lines: [(source: Int, text: String)]
    var pad: Float
    var lineHeight: Float
    /// Room before the text (the lightning age swatches).
    var leading: Float
}

extension Renderer {
    /// The narrowest a legend's text may wrap to (points): an 800 px two-viewport image at scale 2 leaves 115.
    static let legendMinimumWidth: Float = 90
    /// Maps narrower than this (points: a 2 × 2 layout in a window under about 1150 pt wide) show only a legend's
    /// compact forms.
    static let legendCompactWidth: Float = 560
    /// The most of its map (by area) one legend panel may cover: the lightning and station legends together cover
    /// at most twice it.
    static let legendMaximumFraction: Float = 0.06

    /// The legend of `forms` (the full one first, then ever more compact ones: shorter text, the units line dropped,
    /// then the count) that suits the map: on a map narrower than `legendCompactWidth` the full form is skipped; of
    /// the rest, the first that needs no wrapping and covers at most `legendMaximumFraction` of the map. When every
    /// such form wraps, the most compact one that stays within the fraction, wrapped; nil when none does (the
    /// status bar and the view state still give the full legend).
    func legendPanel(_ viewport: Viewport, clip: CGRect, uiScale: Double, forms: [[String]], leading: Float = 0,
                     bottom: Float? = nil) -> LegendPanel? {
        let map = viewport.mapRect.intersection(clip)
        guard !map.isNull, !forms.isEmpty else { return nil }
        let limit = Float(map.width * map.height) * Self.legendMaximumFraction
        let start = forms.count > 1 && Float(map.width) < Self.legendCompactWidth * Float(uiScale) ? 1 : 0
        var wrapped: LegendPanel?
        for lines in forms[start...] {
            guard let panel = legendPanel(viewport, clip: clip, uiScale: uiScale, lines: lines, leading: leading, bottom: bottom),
                  (panel.box.z - panel.box.x) * (panel.box.w - panel.box.y) <= limit else { continue }
            if panel.lines.count == lines.count { return panel }
            wrapped = panel
        }
        return wrapped
    }

    /// Lays out `lines` in a panel whose bottom edge is `bottom` (nil: 8 pt above the map's bottom), 10 pt inside the
    /// map's right edge, or left of the colour bar where they share rows (the bar runs down the right edge and on a
    /// short map reaches the corner: the legend was drawn under it). Lines wider than the room left wrap
    /// (`wrapLabel`). Nil when less than `legendMinimumWidth` is left or the panel would reach the title strip.
    func legendPanel(_ viewport: Viewport, clip: CGRect, uiScale: Double, lines: [String], leading: Float = 0,
                     bottom: Float? = nil) -> LegendPanel? {
        guard !lines.isEmpty else { return nil }
        let s = Float(uiScale)
        let map = viewport.mapRect.intersection(clip)
        guard !map.isNull else { return nil }
        let pad = (5 * s).rounded()
        let measure = { (text: String) in self.textCache.run(text, atlas: self.labelAtlas).width }
        let first = textCache.run(lines[0], atlas: labelAtlas)
        let lineHeight = (first.ascent + first.descent + 2 * s).rounded()
        let yMax = bottom ?? (Float(map.maxY) - 8 * s)
        let left = Float(map.minX) + 4 * s
        var right = Float(map.maxX) - 10 * s
        var shown = lines.enumerated().map { (source: $0.offset, text: $0.element) }
        func size() -> (width: Float, height: Float) {
            ((shown.map { measure($0.text) }.max() ?? 0) + leading + 2 * pad, Float(shown.count) * lineHeight - 2 * s + 2 * pad)
        }
        // A count stays with what it counts ("129 × ground", "12 ×,", "±15 min"): joined by no-break spaces while wrapping.
        let glue = { (text: String) in
            text.replacingOccurrences(of: #"(\d) ([×+]) "#, with: "$1\u{a0}$2\u{a0}", options: .regularExpression)
                .replacingOccurrences(of: #"(\d) ([×+])"#, with: "$1\u{a0}$2", options: .regularExpression)
                .replacingOccurrences(of: #"(\d) min"#, with: "$1\u{a0}min", options: .regularExpression)
        }
        let unglue = { (text: String) in text.replacingOccurrences(of: "\u{a0}", with: " ") }
        func wrap(to width: Float) {
            shown = lines.enumerated().flatMap { k, line in
                Self.wrapLabel([glue(line)], width: width, measure: { measure(unglue($0)) }).map { (source: k, text: unglue($0)) }
            }
        }
        if let bar = colorBarPanel(viewport, clip: clip), yMax - size().height < bar.w + 4 * s {
            right = min(right, bar.x - 8 * s)
        }
        let room = right - left - leading - 2 * pad
        guard room >= Self.legendMinimumWidth * s else { return nil }
        if size().width > right - left { wrap(to: room) }
        // Wrapping made it taller: it may now share rows with the bar.
        if let bar = colorBarPanel(viewport, clip: clip), right > bar.x - 8 * s, yMax - size().height < bar.w + 4 * s {
            right = bar.x - 8 * s
            guard right - left - leading - 2 * pad >= Self.legendMinimumWidth * s else { return nil }
            if size().width > right - left { wrap(to: right - left - leading - 2 * pad) }
        }
        let (width, height) = size()
        let box = SIMD4((right - width).rounded(), (yMax - height).rounded(), right.rounded(), yMax.rounded())
        guard box.x >= left, box.y > Float(map.minY) + Float(titleStripPoints) * s else { return nil }
        return LegendPanel(box: box, lines: shown, pad: pad, lineHeight: lineHeight, leading: leading)
    }
}
