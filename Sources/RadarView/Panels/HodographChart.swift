import CoreGraphics
import Foundation
import RadarCore

/// What a hodograph viewport shows (`ViewportContent.hodograph`): the radar's VAD profile of the shown volume and,
/// with an environment loaded, the model's wind profile beside it on the same speed scale; the storm motion in use and
/// each profile's Bunkers movers marked; shear and SRH under each. Plain values: equal contents draw the same chart
/// (the renderer keeps its image until the content changes).
struct HodographChartContent: Hashable {
    struct Level: Hashable {
        /// m above the profile's ground (the radar for the VAD, the model ground for the model).
        var height: Double
        var wind: WindVector
    }

    struct Trace: Hashable {
        var title: String
        var subtitle: String
        var levels: [Level]
        var right: WindVector?
        var left: WindVector?
        var readout: [String]
        /// The model's profile (drawn dashed).
        var model: Bool
    }

    var traces: [Trace] = []
    /// The storm motion in use (SRV, SRH) and its title.
    var motion: WindVector?
    var motionTitle: String?
    /// Why there is no VAD trace ("VAD: waiting for the analysis").
    var message: String?
    var footer: [String] = []

    /// Highest level drawn, m AGL.
    static let top = 12_000.0

    /// The readout of one profile: bulk shear 0–1/0–3/0–6 km, SRH 0–1/0–3 km relative to `motion` (named by
    /// `motionName`), the Bunkers movers. A layer the profile does not cover is "not reached"; a layer whose bottom is
    /// raised to the lowest wind says so ("0.4–1 km"); with the lowest wind above 0.5 km there is neither shear nor SRH
    /// (as `vad_profile`'s bulk shear).
    static func readout(_ column: [(heightAGL: Double, wind: WindVector)], motion: WindVector?, motionName: String,
                        bunkers: SoundingWind.StormMotion?, bunkersNote: String) -> [String] {
        func km(_ m: Double) -> String {
            let v = m / 1000
            return abs(v - v.rounded()) < 0.05 ? String(format: "%.0f", v) : String(format: "%.1f", v)
        }
        func layer(_ l: SoundingWind.Layer, nominalTop: Double) -> String {
            (l.bottom > 50 ? km(l.bottom) : "0") + "–" + km(nominalTop) + " km"
        }
        // As `vad_profile`: from the lowest wind, when it is near the surface (at most 0.5 km up).
        let base = column.first?.heightAGL ?? 0
        guard base <= MCPToolbox.bulkShearMaximumBase else {
            let why = String(format: "the lowest wind is %.1f km up, above %.1f km", base / 1000, MCPToolbox.bulkShearMaximumBase / 1000)
            return ["Bulk shear and SRH: none (\(why))", bunkers.map { "Bunkers R " + wind($0.right) + " · L " + wind($0.left) + " (" + bunkersNote + ")" }
                        ?? "Bunkers: " + bunkersNote]
        }
        var shear: [String] = []
        for top in [1000.0, 3000, 6000] {
            if let s = SoundingWind.bulkShear(column, to: top) {
                shear.append(layer(s.layer, nominalTop: top) + String(format: " %.1f", s.speed))
            } else {
                shear.append("0–\(km(top)) km not reached")
            }
        }
        var lines = ["Bulk shear " + shear.joined(separator: " · ") + " m/s"]
        if let motion {
            var srh: [String] = []
            for top in [1000.0, 3000] {
                if let h = SoundingWind.helicity(column, motion: motion, to: top) {
                    srh.append(layer(h.layer, nominalTop: top) + String(format: " %.0f", h.value))
                } else {
                    srh.append("0–\(km(top)) km not reached")
                }
            }
            lines.append("SRH " + srh.joined(separator: " · ") + " m²/s² relative to " + motionName)
        } else {
            lines.append("SRH: no storm motion to compute it against")
        }
        if let b = bunkers {
            lines.append("Bunkers R " + wind(b.right) + " · L " + wind(b.left) + " (" + bunkersNote + ")")
        } else {
            lines.append("Bunkers: " + bunkersNote)
        }
        return lines
    }

    /// "245°/14.2 m/s" (direction the wind blows from).
    static func wind(_ w: WindVector) -> String { String(format: "%03.0f°/%.1f m/s", w.directionFrom, w.speed) }
}

extension AnalysisCharts {
    /// The hodograph viewport's chart in `rect` (points, top-left origin): one hodograph per trace, side by side when
    /// the area is wider than tall, else stacked; the readout under each; the key and notes at the bottom.
    static func drawHodographs(_ ctx: CGContext, rect: CGRect, content: HodographChartContent) {
        fill(ctx, rect, background)
        let pad: CGFloat = 10
        let lineHeight: CGFloat = 13
        let area = rect.insetBy(dx: pad, dy: pad)
        // Footer: the message (when there is no VAD), the motion and the key, wrapped to the width.
        var footer: [(String, CGColor)] = []
        if let message = content.message { footer += wrap(message, width: area.width, size: 10).map { ($0, accent) } }
        if let title = content.motionTitle, content.motion != nil {
            footer += wrap("× storm motion in use: " + title, width: area.width, size: 10).map { ($0, accent) }
        }
        for line in content.footer { footer += wrap(line, width: area.width, size: 10).map { ($0, dim) } }
        let footerHeight = CGFloat(footer.count) * lineHeight
        let body = CGRect(x: area.minX, y: area.minY, width: area.width, height: max(0, area.height - footerHeight - 4))
        for (k, line) in footer.enumerated() {
            label(ctx, line.0, at: CGPoint(x: area.minX, y: body.maxY + 4 + lineHeight * (CGFloat(k) + 0.5)), size: 10, color: line.1)
        }
        let traces = content.traces
        guard !traces.isEmpty else { return }
        // A shared speed scale: rings every 10 m/s out to the fastest wind or marker drawn.
        var speeds = traces.flatMap { $0.levels.filter { $0.height <= HodographChartContent.top }.map(\.wind.speed) }
        speeds += traces.flatMap { [$0.right?.speed, $0.left?.speed].compactMap { $0 } }
        if let m = content.motion { speeds.append(m.speed) }
        let maxSpeed = max(20, ((speeds.max() ?? 20) * 1.08 / 10).rounded(.up) * 10)
        let sideBySide = traces.count > 1 && body.width >= body.height
        let cells: [CGRect] = traces.indices.map { k in
            let n = CGFloat(traces.count)
            if sideBySide {
                let w = (body.width - pad * (n - 1)) / n
                return CGRect(x: body.minX + CGFloat(k) * (w + pad), y: body.minY, width: w, height: body.height)
            }
            let h = (body.height - pad * (n - 1)) / n
            return CGRect(x: body.minX, y: body.minY + CGFloat(k) * (h + pad), width: body.width, height: h)
        }
        // Side by side, the hodographs line up: every cell leaves room for the longest heading and readout.
        let texts = zip(traces, cells).map { trace, cell in
            (subtitle: wrap(trace.subtitle, width: cell.width, size: 9.5),
             readout: trace.readout.flatMap { wrap($0, width: cell.width, size: 10, continuation: "   ") })
        }
        let headingLines = sideBySide ? texts.map(\.subtitle.count).max() ?? 0 : nil
        let readoutLines = sideBySide ? texts.map(\.readout.count).max() ?? 0 : nil
        for (k, (trace, cell)) in zip(traces, cells).enumerated() {
            drawHodographCell(ctx, cell: cell, trace: trace, subtitle: texts[k].subtitle, readout: texts[k].readout,
                              headingLines: headingLines ?? texts[k].subtitle.count, readoutLines: readoutLines ?? texts[k].readout.count,
                              maxSpeed: maxSpeed, motion: content.motion, lineHeight: lineHeight)
        }
    }

    private static func drawHodographCell(_ ctx: CGContext, cell: CGRect, trace: HodographChartContent.Trace, subtitle: [String],
                                          readout: [String], headingLines: Int, readoutLines: Int, maxSpeed: Double,
                                          motion: WindVector?, lineHeight: CGFloat) {
        label(ctx, trace.title, at: CGPoint(x: cell.minX, y: cell.minY + 7), size: 11, bold: true)
        for (k, line) in subtitle.enumerated() {
            label(ctx, line, at: CGPoint(x: cell.minX, y: cell.minY + 21 + 12 * CGFloat(k)), size: 9.5, color: dim)
        }
        let headTop = cell.minY + 16 + 12 * CGFloat(headingLines) + 4
        let readoutHeight = CGFloat(readoutLines) * lineHeight + 6
        let size = max(0, min(cell.width, cell.maxY - readoutHeight - headTop))
        let box = CGRect(x: cell.midX - size / 2, y: headTop, width: size, height: size)
        for (k, line) in readout.enumerated() {
            label(ctx, line, at: CGPoint(x: cell.minX, y: box.maxY + 6 + lineHeight * (CGFloat(k) + 0.5)), size: 10)
        }
        guard size >= 60 else { return }
        let c = CGPoint(x: box.midX, y: box.midY)
        let scale = (size / 2) / CGFloat(maxSpeed)
        func hp(_ w: WindVector) -> CGPoint { CGPoint(x: c.x + CGFloat(w.u) * scale, y: c.y - CGFloat(w.v) * scale) }
        func heightColor(_ h: Double) -> CGColor {
            let f = max(0, min(1, h / HodographChartContent.top))
            return CGColor(srgbRed: 0.35 + 0.65 * f, green: 0.85 - 0.45 * f, blue: 1.0 - 0.75 * f, alpha: 1)
        }
        let levels = trace.levels.filter { $0.height <= HodographChartContent.top }
        let (sx, sy) = ringLabelQuadrant(levels.map(\.wind), motion: motion)
        ctx.setStrokeColor(grid)
        ctx.setLineWidth(1)
        var ring = 10.0
        while ring <= maxSpeed {
            let r = CGFloat(ring) * scale
            ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            label(ctx, "\(Int(ring))", at: CGPoint(x: c.x + sx * (r * 0.707 + 2), y: c.y - sy * r * 0.707), size: 8, color: dim,
                  align: sx > 0 ? 0 : 1)
            ring += 10
        }
        stroke(ctx, [CGPoint(x: box.minX, y: c.y), CGPoint(x: box.maxX, y: c.y)], frame, width: 1)
        stroke(ctx, [CGPoint(x: c.x, y: box.minY), CGPoint(x: c.x, y: box.maxY)], frame, width: 1)
        label(ctx, "m/s", at: CGPoint(x: box.minX, y: box.minY + 4), size: 8, color: dim)
        if trace.model { ctx.setLineDash(phase: 0, lengths: [5, 3]) }
        for (a, b) in zip(levels, levels.dropFirst()) {
            stroke(ctx, [hp(a.wind), hp(b.wind)], heightColor((a.height + b.height) / 2), width: 2)
        }
        ctx.setLineDash(phase: 0, lengths: [])
        if !trace.model {
            for l in levels { dot(ctx, hp(l.wind), heightColor(l.height), radius: 1.6) }
        }
        // Markers over the trace with a dark halo; their labels where they cover the least of the trace, the other
        // markers and the labels already placed (the Bunkers L of KTLX 20:08 once sat on the 3 km dot, its label hidden).
        let tracePoints: [CGPoint] = zip(levels, levels.dropFirst()).flatMap { a, b -> [CGPoint] in
            let p = hp(a.wind), q = hp(b.wind)
            let n = max(1, Int((hypot(q.x - p.x, q.y - p.y) / 3).rounded(.up)))
            return (0...n).map { k in CGPoint(x: p.x + (q.x - p.x) * CGFloat(k) / CGFloat(n), y: p.y + (q.y - p.y) * CGFloat(k) / CGFloat(n)) }
        }
        var taken: [CGRect] = []
        let heights: [(text: String, at: CGPoint, color: CGColor)] = [1.0, 3, 6, 9].compactMap { km in
            SoundingWind.wind(at: km * 1000, in: levels.map { ($0.height, $0.wind) }).map { ("\(Int(km))", hp($0), heightColor(km * 1000)) }
        }
        let movers: [(text: String, at: CGPoint, color: CGColor)] = [
            (trace.right, "R", CGColor(srgbRed: 1, green: 0.55, blue: 0.3, alpha: 1)),
            (trace.left, "L", CGColor(srgbRed: 0.5, green: 0.75, blue: 1, alpha: 1)),
        ].compactMap { w, name, color in w.map { (name, hp($0), color) } }
        let cross = motion.map(hp)
        for h in heights { taken.append(CGRect(x: h.at.x - 3.2, y: h.at.y - 3.2, width: 6.4, height: 6.4)) }
        for m in movers { taken.append(CGRect(x: m.at.x - 5, y: m.at.y - 5, width: 10, height: 10)) }
        if let cross { taken.append(CGRect(x: cross.x - 6, y: cross.y - 6, width: 12, height: 12)) }
        for h in heights { dot(ctx, h.at, h.color, radius: 3.2) }
        for m in movers {
            dot(ctx, m.at, background, radius: 4.6, hollow: true, width: 3)
            dot(ctx, m.at, m.color, radius: 4.6, hollow: true, width: 1.6)
        }
        if let p = cross {
            for (color, width) in [(background, 4.0), (accent, 2.0)] {
                stroke(ctx, [CGPoint(x: p.x - 5, y: p.y - 5), CGPoint(x: p.x + 5, y: p.y + 5)], color, width: width)
                stroke(ctx, [CGPoint(x: p.x - 5, y: p.y + 5), CGPoint(x: p.x + 5, y: p.y - 5)], color, width: width)
            }
        }
        func place(_ text: String, at p: CGPoint, gap: CGFloat, size: CGFloat, color: CGColor, bold: Bool) {
            let w = textWidth(text, size: size, bold: bold), h = size * 1.15
            // Right, left, above, below, then the diagonals, at the gap and farther out (a marker on the point: the 3 km
            // dot under KTLX's Bunkers L); the least covered, the nearer and earlier among equals.
            var best: (rect: CGRect, cover: Int)?
            for (step, g) in [gap, gap + 5, gap + 10].enumerated() {
                let d = g * 0.75
                let origins = [CGPoint(x: p.x + g, y: p.y - h / 2), CGPoint(x: p.x - g - w, y: p.y - h / 2),
                               CGPoint(x: p.x - w / 2, y: p.y - g - h), CGPoint(x: p.x - w / 2, y: p.y + g),
                               CGPoint(x: p.x + d, y: p.y + d), CGPoint(x: p.x + d, y: p.y - d - h),
                               CGPoint(x: p.x - d - w, y: p.y + d), CGPoint(x: p.x - d - w, y: p.y - d - h)]
                for o in origins {
                    let r = CGRect(x: o.x, y: o.y, width: w, height: h)
                    let grown = r.insetBy(dx: -1, dy: -1)
                    // A marker or a label covered weighs most; a few trace points under a label are acceptable.
                    let cover = tracePoints.count { grown.contains($0) } + 40 * taken.count { $0.intersects(grown) }
                        + (box.contains(r) ? 0 : 200) + 3 * step
                    if cover < best?.cover ?? .max { best = (r, cover) }
                }
            }
            let rect = best?.rect ?? CGRect(x: p.x + gap, y: p.y - h / 2, width: w, height: h)
            taken.append(rect)
            label(ctx, text, at: CGPoint(x: rect.minX, y: rect.midY), size: size, color: color, bold: bold)
        }
        for m in movers { place(m.text, at: m.at, gap: 7, size: 9.5, color: m.color, bold: true) }
        for h in heights { place(h.text, at: h.at, gap: 5, size: 9, color: text, bold: false) }
    }
}
