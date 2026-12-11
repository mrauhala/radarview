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
        /// The readout in short (`readout(…, compact: true)`), for a small viewport.
        var compact: [String] = []
        /// The model's profile (drawn dashed).
        var model: Bool
    }

    var traces: [Trace] = []
    /// The storm motion in use (SRV, SRH) and its title.
    var motion: WindVector?
    var motionTitle: String?
    /// Why there is no VAD trace ("VAD: waiting for the analysis").
    var message: String?
    /// Notes under the diagrams, before the key ("Model hodograph: fetch the environment (⌥⇧E).").
    var footer: [String] = []

    /// Highest level drawn, m AGL.
    static let top = 12_000.0
    /// The key under the diagrams, and in short for a small viewport.
    static let key = "Colour by height above ground (0 km cyan, 12 km red); dots at 1, 3, 6, 9 km; model dashed · "
        + "R, L: Bunkers right and left movers · rings every 10 m/s"
    static let compactKey = "0 km cyan to 12 km red · dots 1, 3, 6, 9 km · model dashed · R, L Bunkers · rings 10 m/s"

    /// The readout of one profile: bulk shear 0–1/0–3/0–6 km, SRH 0–1/0–3 km relative to `motion` (named by
    /// `motionName`), the Bunkers movers. A layer the profile does not cover is "not reached"; a layer whose bottom is
    /// raised to the lowest wind says so ("0.4–1 km"); with the lowest wind above 0.5 km there is neither shear nor SRH
    /// (as `vad_profile`'s bulk shear). `compact`: the same numbers in short for a small viewport ("Shear 0–1/3/6 km
    /// 10.0/14.1/– m/s", "–" a layer not reached; SRH relative to `shortName`; Bunkers without the note).
    static func readout(_ column: [(heightAGL: Double, wind: WindVector)], motion: WindVector?, motionName: String,
                        bunkers: SoundingWind.StormMotion?, bunkersNote: String, compact: Bool = false,
                        shortName: String? = nil) -> [String] {
        func km(_ m: Double) -> String {
            let v = m / 1000
            return abs(v - v.rounded()) < 0.05 ? String(format: "%.0f", v) : String(format: "%.1f", v)
        }
        func layer(_ l: SoundingWind.Layer, nominalTop: Double) -> String {
            (l.bottom > 50 ? km(l.bottom) : "0") + "–" + km(nominalTop) + " km"
        }
        let movers = bunkers.map { b in
            compact ? "Bunkers R " + short(b.right) + " · L " + short(b.left) + " m/s"
                : "Bunkers R " + wind(b.right) + " · L " + wind(b.left) + " (" + bunkersNote + ")"
        } ?? "Bunkers: " + bunkersNote
        // As `vad_profile`: from the lowest wind, when it is near the surface (at most 0.5 km up).
        let base = column.first?.heightAGL ?? 0
        guard base <= MCPToolbox.bulkShearMaximumBase else {
            if compact { return [String(format: "No shear or SRH: lowest wind %.1f km up", base / 1000), movers] }
            let why = String(format: "the lowest wind is %.1f km up, above %.1f km", base / 1000, MCPToolbox.bulkShearMaximumBase / 1000)
            return ["Bulk shear and SRH: none (\(why))", movers]
        }
        if compact {
            // One bottom for every layer: the lowest wind (when above 50 m), as the full readout's "0.4–1 km".
            let bottom = base > 50 ? km(base) : "0"
            let shear = [1000.0, 3000, 6000].map { top in
                SoundingWind.bulkShear(column, to: top).map { String(format: "%.1f", $0.speed) } ?? "–"
            }
            var lines = ["Shear \(bottom)–1/3/6 km " + shear.joined(separator: "/") + " m/s"]
            if let motion {
                let srh = [1000.0, 3000].map { top in
                    SoundingWind.helicity(column, motion: motion, to: top).map { String(format: "%.0f", $0.value) } ?? "–"
                }
                lines.append("SRH \(bottom)–1/3 km " + srh.joined(separator: "/") + " m²/s² (" + (shortName ?? motionName) + ")")
            } else {
                lines.append("SRH: no storm motion")
            }
            return lines + [movers]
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
        return lines + [movers]
    }

    /// "245°/14.2 m/s" (direction the wind blows from).
    static func wind(_ w: WindVector) -> String { String(format: "%03.0f°/%.1f m/s", w.directionFrom, w.speed) }
    /// "245°/14.2".
    static func short(_ w: WindVector) -> String { String(format: "%03.0f°/%.1f", w.directionFrom, w.speed) }
}

/// Where the hodograph viewport's parts go (`AnalysisCharts.hodographLayout`): one square diagram per trace, all of one
/// size (they share the speed scale), and the lines of text kept around them, none over a diagram or another line.
struct HodographLayout {
    /// How much text the viewport keeps, as the map legends' full / compact / rule only: the richest tier whose
    /// diagrams are still `minimumDiagram` points on a side (the 1×2 layout of a 1200×600 image once had none).
    enum Tier: Int, CaseIterable {
        /// Titles, headings and readouts as written, the storm motion and the key.
        case full
        /// Titles, headings in at most two lines, the short readouts (`readout(…, compact: true)`) and key.
        case compact
        /// Titles in one line (their first part when longer), and the storm motion in one line.
        case titles
        /// The diagrams alone, whatever their size.
        case bare

        var minimumDiagram: CGFloat {
            switch self {
            case .full: 120
            case .compact: 100
            case .titles: 80
            case .bare: 0
            }
        }
    }

    enum Role { case title, heading, readout, accent, note }

    struct Line {
        var text: String
        /// The line's left end, vertically centred (as `AnalysisCharts.label`).
        var at: CGPoint
        var size: CGFloat
        var bold: Bool
        var role: Role
        /// The room the line takes: its drawn width, its line pitch high.
        var rect: CGRect
    }

    var tier: Tier
    /// The diagrams one above the other (else side by side), the text beside each (else above and below it).
    var stacked: Bool
    var beside: Bool
    var boxes: [CGRect]
    var lines: [Line]
}

extension AnalysisCharts {
    /// The hodograph viewport's chart in `rect` (points, top-left origin): its diagrams and text where
    /// `hodographLayout` puts them.
    static func drawHodographs(_ ctx: CGContext, rect: CGRect, content: HodographChartContent) {
        fill(ctx, rect, background)
        let layout = hodographLayout(rect, content: content)
        for line in layout.lines {
            let color: CGColor = switch line.role {
            case .title, .readout: text
            case .heading, .note: dim
            case .accent: accent
            }
            label(ctx, line.text, at: line.at, size: line.size, color: color, bold: line.bold)
        }
        let traces = content.traces
        guard !traces.isEmpty else { return }
        // A shared speed scale: rings every 10 m/s out to the fastest wind or marker drawn.
        var speeds = traces.flatMap { $0.levels.filter { $0.height <= HodographChartContent.top }.map(\.wind.speed) }
        speeds += traces.flatMap { [$0.right?.speed, $0.left?.speed].compactMap { $0 } }
        if let m = content.motion { speeds.append(m.speed) }
        let maxSpeed = max(20, ((speeds.max() ?? 20) * 1.08 / 10).rounded(.up) * 10)
        for (trace, box) in zip(traces, layout.boxes) where box.width >= 1 {
            drawHodograph(ctx, box: box, trace: trace, maxSpeed: maxSpeed, motion: content.motion)
        }
    }

    /// Where the hodograph viewport's parts go in `rect`. Per tier, from `full` down: the storm motion, notes and key
    /// at the bottom across the width; one cell per trace, side by side or stacked, each with its title, heading and
    /// readout above and below its diagram or in a column beside it; of these four arrangements the one with the
    /// largest diagrams. The first tier whose diagrams reach its `minimumDiagram` is used, else `bare`. No line runs
    /// past its cell (cut with "…"); with no trace, the notes alone from the top.
    static func hodographLayout(_ rect: CGRect, content: HodographChartContent) -> HodographLayout {
        let pad: CGFloat = 10
        let area = rect.insetBy(dx: pad, dy: pad)
        let n = content.traces.count
        for tier in HodographLayout.Tier.allCases {
            let footer = hodographFooter(content, tier: n == 0 ? .full : tier, width: area.width)
            let footerHeight = footer.isEmpty ? 0 : 13 * CGFloat(footer.count) + 4
            let body = CGRect(x: area.minX, y: area.minY, width: area.width, height: max(0, area.height - footerHeight))
            let footerTop = n == 0 ? area.minY : body.maxY + 4
            let footerLines = footer.enumerated().map { k, f in
                hodographLine(f.text, x: area.minX, y: footerTop + 13 * (CGFloat(k) + 0.5), size: 10, role: f.role, pitch: 13)
            }
            guard n > 0 else {
                return HodographLayout(tier: .full, stacked: false, beside: false, boxes: [],
                                       lines: footerLines.filter { $0.rect.maxY <= rect.maxY })
            }
            var best: (size: CGFloat, boxes: [CGRect], lines: [HodographLayout.Line], stacked: Bool, beside: Bool)?
            for stacked in n > 1 ? [false, true] : [false] {
                let cells: [CGRect] = (0..<n).map { k in
                    let count = CGFloat(n), i = CGFloat(k)
                    if stacked {
                        let h = (body.height - pad * (count - 1)) / count
                        return CGRect(x: body.minX, y: body.minY + i * (h + pad), width: body.width, height: h)
                    }
                    let w = (body.width - pad * (count - 1)) / count
                    return CGRect(x: body.minX + i * (w + pad), y: body.minY, width: w, height: body.height)
                }
                for beside in tier == .bare ? [false] : [false, true] {
                    guard let c = hodographCells(content.traces, cells: cells, tier: tier, beside: beside),
                          c.size > (best?.size ?? -.infinity) + 0.5 else { continue }
                    best = (c.size, c.boxes, c.lines, stacked, beside)
                }
            }
            if let best, best.size >= tier.minimumDiagram || tier == .bare {
                return HodographLayout(tier: tier, stacked: best.stacked, beside: best.beside, boxes: best.boxes,
                                       lines: best.lines + footerLines)
            }
        }
        return HodographLayout(tier: .bare, stacked: false, beside: false, boxes: [], lines: [])
    }

    /// The lines under the diagrams for `tier`, cut to `width`: why there is no VAD, the storm motion, the notes and
    /// the key (`titles`: the first two in a line each; `bare`: none).
    private static func hodographFooter(_ content: HodographChartContent, tier: HodographLayout.Tier,
                                        width: CGFloat) -> [(text: String, role: HodographLayout.Role)] {
        var lines: [(text: String, role: HodographLayout.Role)] = []
        func add(_ string: String, _ role: HodographLayout.Role, wrapped: Bool) {
            for line in wrapped ? wrap(string, width: width, size: 10) : [string] {
                let cut = fit(line, width: width, size: 10)
                if !cut.isEmpty { lines.append((cut, role)) }
            }
        }
        switch tier {
        case .full, .compact:
            if let message = content.message { add(message, .accent, wrapped: true) }
            if let title = content.motionTitle, content.motion != nil { add("× storm motion in use: " + title, .accent, wrapped: true) }
            for note in content.footer { add(note, .note, wrapped: true) }
            add(tier == .full ? HodographChartContent.key : HodographChartContent.compactKey, .note, wrapped: true)
        case .titles:
            if let message = content.message { add(message, .accent, wrapped: false) }
            if let title = content.motionTitle, let motion = content.motion {
                add("× storm motion " + HodographChartContent.wind(motion) + " · " + title, .accent, wrapped: false)
            }
        case .bare:
            break
        }
        return lines
    }

    /// The traces' diagrams and text in `cells` (all of one size) for `tier`: above and below the diagram, or
    /// (`beside`) in a column right of it, as narrow as lets the text fit the cell's height (from 150 points or the
    /// widest title, in steps of 30). Nil when the text does not fit beside a diagram of the tier's minimum.
    private static func hodographCells(_ traces: [HodographChartContent.Trace], cells: [CGRect], tier: HodographLayout.Tier,
                                       beside: Bool) -> (size: CGFloat, boxes: [CGRect], lines: [HodographLayout.Line])? {
        guard let cell = cells.first, cell.width > 0, cell.height > 0 else { return nil }
        typealias Text = (title: [String], heading: [String], readout: [String])
        func texts(_ width: CGFloat) -> [Text] { traces.map { hodographText($0, tier: tier, width: width) } }
        // Title lines 14 points apart, heading lines 12 (from 1 point down), readout lines 13 (from 6 points below).
        func height(_ t: Text) -> CGFloat {
            14 * CGFloat(t.title.count) + 12 * CGFloat(t.heading.count) + (t.readout.isEmpty ? 0 : 6 + 13 * CGFloat(t.readout.count))
        }
        var lines: [HodographLayout.Line] = []
        func add(_ t: Text, x: CGFloat, top: CGFloat, titleLines: Int, readoutTop: CGFloat?) {
            for (k, s) in t.title.enumerated() {
                lines.append(hodographLine(s, x: x, y: top + 14 * (CGFloat(k) + 0.5), size: 11, bold: true, role: .title, pitch: 14))
            }
            let headingTop = top + 14 * CGFloat(titleLines)
            for (k, s) in t.heading.enumerated() {
                lines.append(hodographLine(s, x: x, y: headingTop + 1 + 12 * (CGFloat(k) + 0.5), size: 9.5, role: .heading, pitch: 12))
            }
            let first = readoutTop ?? headingTop + 12 * CGFloat(t.heading.count) + 6
            for (k, s) in t.readout.enumerated() {
                lines.append(hodographLine(s, x: x, y: first + 13 * (CGFloat(k) + 0.5), size: 10, role: .readout, pitch: 13))
            }
        }
        if !beside {
            // Side by side, the diagrams line up: every cell leaves room for the longest heading and readout.
            let all = texts(cell.width)
            let titleLines = all.map(\.title.count).max() ?? 0
            let headingLines = CGFloat(all.map(\.heading.count).max() ?? 0)
            let readoutLines = CGFloat(all.map(\.readout.count).max() ?? 0)
            let head = titleLines > 0 ? 14 * CGFloat(titleLines) + 12 * headingLines + 6 : 0
            let foot = readoutLines > 0 ? 6 + 13 * readoutLines : 0
            let size = min(cell.width, cell.height - head - foot)
            guard size > 0 else { return nil }
            let boxes = cells.map { CGRect(x: $0.midX - size / 2, y: $0.minY + head, width: size, height: size) }
            for (k, c) in cells.enumerated() {
                add(all[k], x: c.minX, top: c.minY, titleLines: titleLines, readoutTop: boxes[k].maxY + 6)
            }
            return (size, boxes, lines)
        }
        // A column no narrower than 150 points and the titles, so that they stay whole and the readout reads.
        let minimum = max(tier.minimumDiagram, 24)
        let titles = traces.map { textWidth($0.title, size: 11, bold: true).rounded(.up) + 1 }.max() ?? 0
        var width = max(150, titles, cell.width - cell.height - 10)
        while cell.width - width - 10 >= minimum {
            if texts(width).allSatisfy({ height($0) <= cell.height }) {
                let size = min(cell.height, cell.width - width - 10).rounded(.down)
                let all = texts(cell.width - size - 10)
                let boxes = cells.map { CGRect(x: $0.minX, y: $0.minY, width: size, height: size) }
                for (k, c) in cells.enumerated() {
                    add(all[k], x: boxes[k].maxX + 10, top: c.minY, titleLines: all[k].title.count, readoutTop: nil)
                }
                return (size, boxes, lines)
            }
            width += 30
        }
        return nil
    }

    /// One trace's title, heading and readout for `tier`, wrapped to `width` (a word wider than it cut).
    private static func hodographText(_ trace: HodographChartContent.Trace, tier: HodographLayout.Tier,
                                      width: CGFloat) -> (title: [String], heading: [String], readout: [String]) {
        func lines(_ strings: [String], size: CGFloat, bold: Bool = false, continuation: String = "") -> [String] {
            strings.flatMap { wrap($0, width: width, size: size, bold: bold, continuation: continuation) }
                .map { fit($0, width: width, size: size, bold: bold) }.filter { !$0.isEmpty }
        }
        let title = lines([trace.title], size: 11, bold: true)
        switch tier {
        case .full:
            return (title, lines([trace.subtitle], size: 9.5), lines(trace.readout, size: 10, continuation: "   "))
        case .compact:
            var heading = lines([trace.subtitle], size: 9.5)
            if heading.count > 2 { heading = [heading[0], fit(heading[1], width: width, size: 9.5, more: true)] }
            return (title, heading, lines(trace.compact, size: 10, continuation: "   "))
        case .titles:
            // One line: the title's first part when it is longer ("Radar VAD"; the time is the viewport's).
            let first = title.first.map { $0.hasSuffix(" ·") ? String($0.dropLast(2)) : $0 }
            return (first.map { [$0] } ?? [], [], [])
        case .bare:
            return ([], [], [])
        }
    }

    private static func hodographLine(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, bold: Bool = false,
                                      role: HodographLayout.Role, pitch: CGFloat) -> HodographLayout.Line {
        HodographLayout.Line(text: text, at: CGPoint(x: x, y: y), size: size, bold: bold, role: role,
                             rect: CGRect(x: x, y: y - pitch / 2, width: textWidth(text, size: size, bold: bold), height: pitch))
    }

    /// `string` cut with "…" to fit `width` (`more`: it continues elsewhere, so it ends in "…" anyway); empty when not
    /// even "…" fits.
    static func fit(_ string: String, width: CGFloat, size: CGFloat, bold: Bool = false, more: Bool = false) -> String {
        if !more, textWidth(string, size: size, bold: bold) <= width { return string }
        let characters = Array(string)
        func cut(_ count: Int) -> String {
            var kept = String(characters[..<count]).trimmingCharacters(in: .whitespaces)
            if kept.hasSuffix("·") { kept = String(kept.dropLast()).trimmingCharacters(in: .whitespaces) }
            return kept + "…"
        }
        var low = 0, high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if textWidth(cut(mid), size: size, bold: bold) <= width { low = mid } else { high = mid - 1 }
        }
        let result = cut(low)
        return textWidth(result, size: size, bold: bold) <= width ? result : ""
    }

    /// One trace's hodograph in the square `box` on the shared speed scale; its labels from 60 points up.
    private static func drawHodograph(_ ctx: CGContext, box: CGRect, trace: HodographChartContent.Trace, maxSpeed: Double,
                                      motion: WindVector?) {
        let size = box.width
        let labelled = size >= 60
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
            if labelled {
                label(ctx, "\(Int(ring))", at: CGPoint(x: c.x + sx * (r * 0.707 + 2), y: c.y - sy * r * 0.707), size: 8, color: dim,
                      align: sx > 0 ? 0 : 1)
            }
            ring += 10
        }
        stroke(ctx, [CGPoint(x: box.minX, y: c.y), CGPoint(x: box.maxX, y: c.y)], frame, width: 1)
        stroke(ctx, [CGPoint(x: c.x, y: box.minY), CGPoint(x: c.x, y: box.maxY)], frame, width: 1)
        if labelled { label(ctx, "m/s", at: CGPoint(x: box.minX, y: box.minY + 4), size: 8, color: dim) }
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
        guard labelled else { return }
        for m in movers { place(m.text, at: m.at, gap: 7, size: 9.5, color: m.color, bold: true) }
        for h in heights { place(h.text, at: h.at, gap: 5, size: 9, color: text, bold: false) }
    }
}
