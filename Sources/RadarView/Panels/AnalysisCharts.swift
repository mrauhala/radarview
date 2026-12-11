import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RadarCore
import RadarModel
import RadarRender

/// Charts of the analysis panels drawn with Core Graphics into any context (the window's panels and
/// `--render-png`'s panel images), top-left origin, y down, in points.
enum AnalysisCharts {
    static let background = CGColor(srgbRed: 0x1b / 255, green: 0x1e / 255, blue: 0x24 / 255, alpha: 1)
    static let frame = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18)
    static let grid = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    static let text = CGColor(srgbRed: 0.92, green: 0.93, blue: 0.95, alpha: 1)
    static let dim = CGColor(srgbRed: 0.62, green: 0.65, blue: 0.70, alpha: 1)
    static let accent = CGColor(srgbRed: 1, green: 0.85, blue: 0.29, alpha: 1)
    static let series: [CGColor] = [
        CGColor(srgbRed: 1.0, green: 0.42, blue: 0.29, alpha: 1), CGColor(srgbRed: 0.37, green: 0.82, blue: 1.0, alpha: 1),
        CGColor(srgbRed: 0.72, green: 0.95, blue: 0.54, alpha: 1), CGColor(srgbRed: 0.95, green: 0.54, blue: 0.85, alpha: 1),
    ]

    // MARK: Text

    private static func line(_ string: String, size: CGFloat, color: CGColor = text, bold: Bool) -> CTLine {
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
    }

    static func label(_ ctx: CGContext, _ string: String, at p: CGPoint, size: CGFloat = 10, color: CGColor = text,
                      align: CGFloat = 0, bold: Bool = false) {
        let line = line(string, size: size, color: color, bold: bold)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: p.x - CGFloat(width) * align, y: p.y + size * 0.35)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// The width of `string` as `label` draws it, points.
    static func textWidth(_ string: String, size: CGFloat = 10, bold: Bool = false) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(line(string, size: size, bold: bold), nil, nil, nil))
    }

    /// `string` in lines no wider than `width` (as `label` draws it at `size`): broken at " · " between items, an item
    /// wider than a line between its words (only a single word wider than `width` runs past it). `continuation`
    /// starts every line after the first.
    static func wrap(_ string: String, width: CGFloat, size: CGFloat, bold: Bool = false, continuation: String = "") -> [String] {
        func fits(_ s: String) -> Bool { textWidth(s, size: size, bold: bold) <= width }
        guard !fits(string) else { return [string] }
        var lines: [String] = []
        var current = ""
        func push(_ word: String, joiner: String) {
            let candidate = current.isEmpty ? (lines.isEmpty ? word : continuation + word) : current + joiner + word
            if current.isEmpty || fits(candidate) {
                current = candidate
            } else {
                lines.append(current)
                current = continuation + word
            }
        }
        let items = string.components(separatedBy: " · ")
        for (n, item) in items.enumerated() {
            let piece = item + (n < items.count - 1 ? " ·" : "")
            let candidate = current.isEmpty ? (lines.isEmpty ? piece : continuation + piece) : current + " " + piece
            if fits(candidate) {
                current = candidate
                continue
            }
            // The item does not fit beside what is already on the line: its words, the first on a new line when the
            // item fits a line of its own.
            if !current.isEmpty, fits(continuation + piece) {
                lines.append(current)
                current = continuation + piece
                continue
            }
            for word in piece.split(separator: " ").map(String.init) { push(word, joiner: " ") }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    /// `lines` wrapped to `width` at the text panel's size (10.5 pt), continuation lines indented.
    static func wrappedPanelLines(_ lines: [PanelLine], width: CGFloat) -> [PanelLine] {
        lines.flatMap { l in
            wrap(l.text, width: width, size: 10.5, bold: l.style.isBold, continuation: "        ").map { PanelLine($0, style: l.style) }
        }
    }

    /// Text lines from the top left on the panel background (the dealiasing panel as an image), already wrapped to
    /// the width (`wrappedPanelLines`): the title and headings bold, details dim.
    static func drawPanelLines(_ ctx: CGContext, rect: CGRect, lines: [PanelLine]) {
        fill(ctx, rect, background)
        for (i, line) in lines.enumerated() {
            label(ctx, line.text, at: CGPoint(x: rect.minX + 10, y: rect.minY + 17 + 15 * CGFloat(i)), size: 10.5,
                  color: line.style == .detail ? dim : text, bold: line.style.isBold)
        }
    }

    static func fill(_ ctx: CGContext, _ rect: CGRect, _ color: CGColor) {
        ctx.setFillColor(color)
        ctx.fill(rect)
    }

    static func stroke(_ ctx: CGContext, _ points: [CGPoint], _ color: CGColor, width: CGFloat = 1.2) {
        guard points.count >= 2 else { return }
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineJoin(.round)
        ctx.addLines(between: points)
        ctx.strokePath()
    }

    static func dot(_ ctx: CGContext, _ p: CGPoint, _ color: CGColor, radius: CGFloat = 2.2, hollow: Bool = false, width: CGFloat = 1) {
        let r = CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius)
        if hollow {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.strokeEllipse(in: r)
        } else {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: r)
        }
    }

    static func niceStep(_ span: Double, target: Int) -> Double {
        let raw = max(span, 1e-9) / Double(max(1, target))
        let p = pow(10, floor(log10(raw)))
        for m in [1.0, 2, 2.5, 5, 10] where m * p >= raw { return m * p }
        return 10 * p
    }

    static let hhmm: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HH:mm"
        return f
    }()

    // MARK: Cell table (offscreen image; the window uses an NSTableView)

    /// `levels`: the lines under the title (`ViewerModel.cellPanelLevels`, wrapped by `cellTableLevels`).
    static func drawCellTable(_ ctx: CGContext, rect: CGRect, rows: [CellRow], selected: Int?, levels: [String] = []) {
        fill(ctx, rect, background)
        label(ctx, "Cells by VIL, " + CellSegmentation.rankingTieBreaks + " (\(rows.count))", at: CGPoint(x: rect.minX + 8, y: rect.minY + 10), size: 11, bold: true)
        for (k, line) in levels.enumerated() {
            label(ctx, line, at: CGPoint(x: rect.minX + 8, y: rect.minY + 25 + cellTableLevelHeight * CGFloat(k)), size: 9.5, color: dim)
        }
        let rect = CGRect(x: rect.minX, y: rect.minY + cellTableLevelHeight * CGFloat(levels.count), width: rect.width,
                          height: rect.height - cellTableLevelHeight * CGFloat(levels.count))
        var x = rect.minX + 6
        var positions: [CGFloat] = []
        for c in CellPanel.columns {
            positions.append(x + c.width - 4)
            x += c.width
        }
        let headerY = rect.minY + 28
        for (k, c) in CellPanel.columns.enumerated() {
            label(ctx, c.title.trimmingCharacters(in: .whitespaces), at: CGPoint(x: c.id == "motion" ? positions[k] - c.width + 14 : positions[k], y: headerY), size: 9, color: dim,
                  align: c.id == "motion" ? 0 : 1)
        }
        for (n, r) in rows.prefix(Int((rect.height - 44) / 16)).enumerated() {
            let y = headerY + 16 * CGFloat(n + 1)
            if r.trackID == selected {
                fill(ctx, CGRect(x: rect.minX, y: y - 8, width: rect.width, height: 16), CGColor(srgbRed: 1, green: 0.85, blue: 0.29, alpha: 0.22))
            }
            for (k, c) in CellPanel.columns.enumerated() {
                label(ctx, CellPanel.text(c.id, r), at: CGPoint(x: c.id == "motion" ? positions[k] - c.width + 14 : positions[k], y: y), size: 9.5,
                      align: c.id == "motion" ? 0 : 1)
            }
        }
    }

    /// The height of a line of the cell table's levels.
    static let cellTableLevelHeight: CGFloat = 13

    /// `levels` in lines for the cell table of `width` points.
    static func cellTableLevels(_ levels: String, width: CGFloat) -> [String] {
        wrap(levels, width: width - 16, size: 9.5, continuation: "  ")
    }

    // MARK: Cell trend

    /// Time series of the selected cell: max Z; height of max Z and echo tops; VIL and VIL density. The current time
    /// is marked; under the axis, how many sweeps each volume contributed; the footer says like with like or not.
    static func drawTrend(_ ctx: CGContext, rect: CGRect, trend: CellTrend?) {
        fill(ctx, rect, background)
        guard let trend, let first = trend.points.first?.time, let last = trend.points.last?.time else {
            label(ctx, "Select a cell in the table to see its trend", at: CGPoint(x: rect.midX, y: rect.midY), color: dim, align: 0.5)
            return
        }
        let t0 = first.addingTimeInterval(-150), t1 = max(last, trend.currentTime ?? last).addingTimeInterval(150)
        let span = max(60, t1.timeIntervalSince(t0))
        let left = rect.minX + 40, right = rect.maxX - 10
        func x(_ t: Date) -> CGFloat { left + CGFloat(t.timeIntervalSince(t0) / span) * (right - left) }
        label(ctx, "Cell \(trend.trackID) · ≥ \(Int(trend.threshold)) dBZ · \(trend.points.count) volumes", at: CGPoint(x: rect.minX + 8, y: rect.minY + 10),
              size: 11, bold: true)

        struct Series { var name: String; var values: [Double?]; var color: CGColor; var open: [Bool] = [] }
        let pts = trend.points
        let charts: [(title: String, units: String, series: [Series])] = [
            ("Max reflectivity", "dBZ", [Series(name: "max Z", values: pts.map { $0.maxReflectivity }, color: series[0])]),
            ("Heights", "km", [
                Series(name: "max Z", values: pts.map { $0.maxLocation.height / 1000 }, color: series[0]),
                Series(name: "ET18", values: pts.map { $0.echoTops[18].flatMap { $0.isFinite ? $0 / 1000 : nil } }, color: series[1],
                       open: pts.map { $0.echoTopsOpen[18] ?? false }),
                Series(name: "ET45", values: pts.map { $0.echoTops[45].flatMap { $0.isFinite ? $0 / 1000 : nil } }, color: series[2],
                       open: pts.map { $0.echoTopsOpen[45] ?? false }),
            ]),
            ("VIL", "kg/m² · VILD g/m³", [
                Series(name: "VIL", values: pts.map { $0.vil }, color: series[3]),
                Series(name: "VILD", values: pts.map { $0.vilDensity }, color: series[1]),
            ]),
        ]
        // The footer: which sweeps the trends use, wrapped to the panel's width.
        let sweeps = trend.likeWithLike && !trend.commonElevations.isEmpty
            ? "Like with like: \(trend.commonElevations.count) common sweeps " + trend.commonElevations.map { Presentation.elevation($0) }.joined(separator: " ")
            : "Not like with like: each volume's own sweeps (numbers: sweeps used)"
        let footerLines = wrap(sweeps + " · hollow = open top", width: rect.width - 16, size: 9)
        let top = rect.minY + 22, footer: CGFloat = 40 + 12 * CGFloat(footerLines.count - 1)
        let h = (rect.maxY - footer - top) / CGFloat(charts.count)
        for (k, chart) in charts.enumerated() {
            let box = CGRect(x: left, y: top + CGFloat(k) * h + 14, width: right - left, height: h - 22)
            let all = chart.series.flatMap { $0.values.compactMap { $0 } }
            guard let lo0 = all.min(), let hi0 = all.max() else { continue }
            let pad = max(0.5, (hi0 - lo0) * 0.12)
            var lo = lo0 - pad, hi = hi0 + pad
            if chart.units.hasPrefix("km") || chart.units.hasPrefix("kg") { lo = max(0, lo) }
            if hi - lo < 1 { hi = lo + 1 }
            func y(_ v: Double) -> CGFloat { box.maxY - CGFloat((v - lo) / (hi - lo)) * box.height }
            ctx.setStrokeColor(frame)
            ctx.setLineWidth(1)
            ctx.stroke(box)
            let step = niceStep(hi - lo, target: 3)
            var v = (lo / step).rounded(.up) * step
            while v <= hi {
                stroke(ctx, [CGPoint(x: box.minX, y: y(v)), CGPoint(x: box.maxX, y: y(v))], grid, width: 1)
                label(ctx, String(format: step < 1 ? "%.1f" : "%.0f", v), at: CGPoint(x: box.minX - 4, y: y(v)), size: 9, color: dim, align: 1)
                v += step
            }
            var legend = box.minX
            label(ctx, "\(chart.title) (\(chart.units))", at: CGPoint(x: legend, y: box.minY - 7), size: 9.5, color: dim)
            legend += 150
            for s in chart.series where chart.series.count > 1 {
                stroke(ctx, [CGPoint(x: legend, y: box.minY - 7), CGPoint(x: legend + 12, y: box.minY - 7)], s.color, width: 2)
                label(ctx, s.name, at: CGPoint(x: legend + 15, y: box.minY - 7), size: 9, color: dim)
                legend += 52
            }
            if let now = trend.currentTime {
                stroke(ctx, [CGPoint(x: x(now), y: box.minY), CGPoint(x: x(now), y: box.maxY)], accent, width: 1)
            }
            for s in chart.series {
                var run: [CGPoint] = []
                for (i, value) in s.values.enumerated() {
                    guard let value else {
                        stroke(ctx, run, s.color, width: 1.6)
                        run = []
                        continue
                    }
                    run.append(CGPoint(x: x(pts[i].time), y: y(value)))
                }
                stroke(ctx, run, s.color, width: 1.6)
                for (i, value) in s.values.enumerated() {
                    guard let value else { continue }
                    // Hollow: an open top (the highest sweep still had echo) or a non-like-with-like volume.
                    dot(ctx, CGPoint(x: x(pts[i].time), y: y(value)), s.color, radius: 2.4, hollow: s.open[safe: i] ?? false)
                }
            }
        }
        // Time axis and the number of sweeps each volume contributed.
        let axisY = rect.maxY - footer + 4
        let tick = niceStep(span / 60, target: 5) * 60
        var t = (t0.timeIntervalSinceReferenceDate / tick).rounded(.up) * tick
        while t <= t1.timeIntervalSinceReferenceDate {
            let d = Date(timeIntervalSinceReferenceDate: t)
            label(ctx, hhmm.string(from: d), at: CGPoint(x: x(d), y: axisY), size: 9, color: dim, align: 0.5)
            t += tick
        }
        for p in pts {
            label(ctx, "\(p.scanElevations.count)", at: CGPoint(x: x(p.time), y: axisY + 12), size: 8, color: dim, align: 0.5)
        }
        for (k, line) in footerLines.enumerated() {
            label(ctx, line, at: CGPoint(x: rect.minX + 8, y: rect.maxY - 8 - 12 * CGFloat(footerLines.count - 1 - k)), size: 9,
                  color: trend.likeWithLike ? dim : accent)
        }
    }

    // MARK: Wind profile (VAD)

    /// Hodograph of the current volume's VAD profile (0–12 km, coloured by height) with the storm motion, and
    /// time–height wind barbs over the loaded volumes.
    static func drawVAD(_ ctx: CGContext, rect: CGRect, series: [(time: Date, profile: VADProfiler.Profile)], current: Date?,
                        siteHeight: Double, motion: WindVector?, motionTitle: String) {
        fill(ctx, rect, background)
        let profile = series.first { $0.time == current }?.profile ?? series.last?.profile
        guard let profile, !profile.levels.isEmpty else {
            label(ctx, series.isEmpty ? "VAD: waiting for the dealiased volumes" : "VAD: too few velocity gates in this volume",
                  at: CGPoint(x: rect.midX, y: rect.midY), color: dim, align: 0.5)
            return
        }
        label(ctx, "VAD wind profile · \(Presentation.utcTime(profile.time)) · \(profile.levels.count) levels", at: CGPoint(x: rect.minX + 8, y: rect.minY + 10),
              size: 11, bold: true)
        func heightColor(_ h: Double) -> CGColor {
            let f = max(0, min(1, h / 12_000))
            return CGColor(srgbRed: 0.35 + 0.65 * f, green: 0.85 - 0.45 * f, blue: 1.0 - 0.75 * f, alpha: 1)
        }
        // Hodograph, with its captions wrapped under it (they stop short of the time–height plot's height labels);
        // as large as the panel allows with them.
        let layout = vadLayout(rect, motionTitle: motionTitle)
        let size = layout.hodograph.width
        let box = layout.hodograph
        let maxSpeed = max(20, (profile.levels.map(\.wind.speed).max() ?? 20) * 1.1)
        let scale = (size / 2) / CGFloat(maxSpeed)
        let c = CGPoint(x: box.midX, y: box.midY)
        func hp(_ w: WindVector) -> CGPoint { CGPoint(x: c.x + CGFloat(w.u) * scale, y: c.y - CGFloat(w.v) * scale) }
        ctx.setStrokeColor(grid)
        ctx.setLineWidth(1)
        let levels = profile.levels.filter { $0.height - siteHeight <= 12_000 }
        // Ring labels on the diagonal the trace and the storm motion leave clear.
        let (sx, sy) = ringLabelQuadrant(levels.map(\.wind), motion: motion)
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
        for (a, b) in zip(levels, levels.dropFirst()) {
            stroke(ctx, [hp(a.wind), hp(b.wind)], heightColor(a.height - siteHeight), width: 2)
        }
        for km in [1.0, 3, 6, 9] {
            if let l = levels.min(by: { abs($0.height - siteHeight - km * 1000) < abs($1.height - siteHeight - km * 1000) }),
               abs(l.height - siteHeight - km * 1000) < 400 {
                dot(ctx, hp(l.wind), heightColor(l.height - siteHeight), radius: 3)
                label(ctx, "\(Int(km))", at: CGPoint(x: hp(l.wind).x + 5, y: hp(l.wind).y), size: 9)
            }
        }
        if let motion {
            let p = hp(motion)
            stroke(ctx, [CGPoint(x: p.x - 5, y: p.y - 5), CGPoint(x: p.x + 5, y: p.y + 5)], accent, width: 2)
            stroke(ctx, [CGPoint(x: p.x - 5, y: p.y + 5), CGPoint(x: p.x + 5, y: p.y - 5)], accent, width: 2)
        }
        for (k, line) in layout.captions.enumerated() {
            label(ctx, line.text, at: CGPoint(x: box.minX, y: box.maxY + 12 + vadCaptionLine * CGFloat(k)), size: 9,
                  color: line.motion ? accent : dim)
        }

        // Time–height barbs.
        let th = layout.timeHeight
        guard th.width > 40 else { return }
        ctx.setStrokeColor(frame)
        ctx.stroke(th)
        let shown = Self.vadWindow(series.map(\.time), current: current, columns: Self.vadColumns(th)).map { series[$0] }
        // Height axis fitted to the highest level shown; the barbs sit 14 pt inside the frame at both ends.
        let highest = shown.flatMap { $0.profile.levels.map { $0.height - siteHeight } }.max() ?? 3000
        let (top, step) = heightAxis(highest + 300)
        let inner = th.insetBy(dx: 0, dy: 14)
        func y(_ h: Double) -> CGFloat { inner.maxY - CGFloat(h / top) * inner.height }
        for km in stride(from: 0.0, through: top / 1000, by: step) {
            stroke(ctx, [CGPoint(x: th.minX, y: y(km * 1000)), CGPoint(x: th.maxX, y: y(km * 1000))], grid, width: 1)
            label(ctx, "\(Int(km))", at: CGPoint(x: th.minX - 4, y: y(km * 1000)), size: 9, color: dim, align: 1)
        }
        label(ctx, "km AGL", at: CGPoint(x: th.minX - 4, y: th.minY - 8), size: 8.5, color: dim, align: 1)
        let dx = th.width / CGFloat(max(1, shown.count))
        ctx.saveGState()
        ctx.clip(to: th)
        for (k, entry) in shown.enumerated() {
            let x = th.minX + dx * (CGFloat(k) + 0.5)
            if entry.time == current {
                fill(ctx, CGRect(x: x - dx / 2, y: th.minY, width: dx, height: th.height), CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12))
                stroke(ctx, [CGPoint(x: x - dx / 2, y: th.minY), CGPoint(x: x - dx / 2, y: th.maxY)], accent, width: 1)
                stroke(ctx, [CGPoint(x: x + dx / 2, y: th.minY), CGPoint(x: x + dx / 2, y: th.maxY)], accent, width: 1)
            }
            // Where this volume's scan stops (its highest sweep at the VAD's outer range): a column ending there is
            // the scan strategy, not the wind.
            if let scanTop = entry.profile.scanTop, scanTop - siteHeight < top {
                let sy = y(scanTop - siteHeight)
                ctx.setLineDash(phase: 0, lengths: [3, 2])
                stroke(ctx, [CGPoint(x: x - dx * 0.4, y: sy), CGPoint(x: x + dx * 0.4, y: sy)], dim, width: 1)
                ctx.setLineDash(phase: 0, lengths: [])
            }
            var lastY = CGFloat.infinity
            for l in entry.profile.levels where l.height - siteHeight >= 0 && l.height - siteHeight <= top {
                let py = y(l.height - siteHeight)
                guard lastY - py >= 14 else { continue }
                lastY = py
                barb(ctx, at: CGPoint(x: x, y: py), wind: l.wind, color: heightColor(l.height - siteHeight))
            }
        }
        ctx.restoreGState()
        // Time labels: the shown volume's (accent), and every few columns clear of it.
        let marked = shown.firstIndex { $0.time == current }
        let every = max(1, shown.count / 5)
        let labelGap = Int((34 / dx).rounded(.up))
        for (k, entry) in shown.enumerated() where k == marked || (k % every == 0 && marked.map { abs($0 - k) >= labelGap } ?? true) {
            label(ctx, hhmm.string(from: entry.time), at: CGPoint(x: th.minX + dx * (CGFloat(k) + 0.5), y: th.maxY + 10), size: 8.5,
                  color: k == marked ? accent : dim, align: 0.5, bold: k == marked)
        }
        for (k, line) in layout.timeHeightCaption.enumerated() {
            label(ctx, line, at: CGPoint(x: th.minX, y: th.maxY + 24 + vadCaptionLine * CGFloat(k)), size: 9, color: dim)
        }
        // The key to the dashes, above the plot's right end (the line below is full).
        if shown.contains(where: { ($0.profile.scanTop ?? .infinity) - siteHeight < top }) {
            label(ctx, "┄ top of the scan", at: CGPoint(x: th.maxX, y: th.minY - 8), size: 8.5, color: dim, align: 1)
        }
    }

    /// How many volumes the time–height plot `th` has room for.
    static func vadColumns(_ th: CGRect) -> Int { max(1, Int(th.width / 18)) }

    /// The indices of `times` (sorted) the time–height plot shows: `columns` of them around `current` (centred, kept
    /// inside the series), the latest when `current` is not among them.
    static func vadWindow(_ times: [Date], current: Date?, columns: Int) -> [Int] {
        guard times.count > columns else { return Array(times.indices) }
        guard let c = times.firstIndex(where: { $0 == current }) else { return Array((times.count - columns)..<times.count) }
        let start = min(max(0, c - columns / 2), times.count - columns)
        return Array(start..<(start + columns))
    }

    /// The line spacing of the VAD panel's captions.
    static let vadCaptionLine: CGFloat = 13

    /// Where the VAD panel's parts go in `rect`: the hodograph (square) with its captions wrapped to its column (they
    /// stop 20 points short of the time–height plot, whose height labels are there), and the time–height plot with its
    /// caption wrapped to its width under the time labels. The plot starts below the panel's title, so its "km AGL"
    /// never meets the title's end in a narrow panel.
    static func vadLayout(_ rect: CGRect, motionTitle: String)
        -> (hodograph: CGRect, captions: [(text: String, motion: Bool)], timeHeight: CGRect, timeHeightCaption: [String]) {
        var size = max(40, min(rect.width * 0.45, rect.height - 60))
        var captions: [(text: String, motion: Bool)] = []
        for _ in 0..<3 {
            let width = size + 26
            captions = wrap("hodograph m/s · dots: 1 3 6 9 km AGL · × storm motion", width: width, size: 9).map { ($0, false) }
                + (motionTitle.isEmpty ? [] : wrap(motionTitle, width: width, size: 9, continuation: "  ").map { ($0, true) })
            let room = rect.height - 26 - 6 - (12 + vadCaptionLine * CGFloat(max(0, captions.count - 1)) + 4)
            guard size > room, room >= 40 else { break }
            size = room
        }
        let hodograph = CGRect(x: rect.minX + 10, y: rect.minY + 26, width: size, height: size)
        let x = hodograph.maxX + 46, width = rect.maxX - hodograph.maxX - 56
        let caption = wrap("time–height (barbs: knots, pennant 50, barb 10)", width: max(40, width + 6), size: 9)
        let top = rect.minY + 36
        let bottom = rect.maxY - (24 + vadCaptionLine * CGFloat(caption.count - 1) + 20)
        return (hodograph, captions, CGRect(x: x, y: top, width: width, height: max(0, bottom - top)), caption)
    }

    /// The hodograph quadrant for the ring labels, as signs of (u, v): the one with the fewest trace points, never the
    /// storm motion's; north-east when free (ties: NE, NW, SE, SW).
    static func ringLabelQuadrant(_ winds: [WindVector], motion: WindVector?) -> (CGFloat, CGFloat) {
        let quadrants: [(CGFloat, CGFloat)] = [(1, 1), (-1, 1), (1, -1), (-1, -1)]
        func inside(_ w: WindVector, _ q: (CGFloat, CGFloat)) -> Bool { CGFloat(w.u) * q.0 >= 0 && CGFloat(w.v) * q.1 >= 0 }
        let scored = quadrants.map { q in
            (q, winds.filter { inside($0, q) }.count + (motion.map { inside($0, q) ? 1000 : 0 } ?? 0))
        }
        return scored.min { $0.1 < $1.1 }?.0 ?? (1, 1)
    }

    /// A wind barb: the staff points to where the wind comes from; pennant 50 kt, barb 10 kt, half barb 5 kt.
    static func barb(_ ctx: CGContext, at p: CGPoint, wind: WindVector, color: CGColor, length: CGFloat = 13) {
        let knots = wind.speed * 1.943_84
        let from = wind.directionFrom * .pi / 180
        let dir = CGVector(dx: sin(from), dy: -cos(from))   // screen: y down
        let tip = CGPoint(x: p.x + dir.dx * length, y: p.y + dir.dy * length)
        if knots < 2.5 {
            dot(ctx, p, color, radius: 2.5, hollow: true)
            return
        }
        stroke(ctx, [p, tip], color, width: 1.2)
        // Feathers on the clockwise side (northern hemisphere convention).
        let normal = CGVector(dx: -dir.dy, dy: dir.dx)
        var remaining = Int((knots / 5).rounded()) * 5
        var at: CGFloat = 0
        let gap: CGFloat = 3
        while remaining >= 50 {
            let a = CGPoint(x: tip.x - dir.dx * at, y: tip.y - dir.dy * at)
            let b = CGPoint(x: a.x - dir.dx * 4, y: a.y - dir.dy * 4)
            let c = CGPoint(x: a.x + normal.dx * 7, y: a.y + normal.dy * 7)
            ctx.setFillColor(color)
            ctx.addLines(between: [a, c, b])
            ctx.fillPath()
            at += 5
            remaining -= 50
        }
        while remaining >= 10 {
            let a = CGPoint(x: tip.x - dir.dx * at, y: tip.y - dir.dy * at)
            stroke(ctx, [a, CGPoint(x: a.x + normal.dx * 7 + dir.dx * 2, y: a.y + normal.dy * 7 + dir.dy * 2)], color, width: 1.2)
            at += gap
            remaining -= 10
        }
        if remaining >= 5 {
            if at == 0 { at = gap }
            let a = CGPoint(x: tip.x - dir.dx * at, y: tip.y - dir.dy * at)
            stroke(ctx, [a, CGPoint(x: a.x + normal.dx * 3.5 + dir.dx, y: a.y + normal.dy * 3.5 + dir.dy)], color, width: 1.2)
        }
    }

    /// A height axis (km) that fits `top` metres: 3–12 km, ticks 1 km apart up to 6 km, else 2 km.
    static func heightAxis(_ top: Double) -> (top: Double, step: Double) {
        let km = min(12, max(3, (top / 1000).rounded(.up)))
        let step = km <= 6 ? 1.0 : 2.0
        return ((km / step).rounded(.up) * step * 1000, step)
    }

    // MARK: QVP

    /// Quasi-vertical profiles of the current volume (DBZH, ZDR, RHOHV, KDP against height).
    static func drawQVP(_ ctx: CGContext, rect: CGRect, profile: QuasiVerticalProfile.Profile?, siteHeight: Double, note: String?) {
        fill(ctx, rect, background)
        guard let profile else {
            label(ctx, note ?? "QVP: no sweep at ≥ 10° elevation", at: CGPoint(x: rect.midX, y: rect.midY), color: dim, align: 0.5)
            return
        }
        label(ctx, "QVP · \(Presentation.utcTime(profile.time)) · \(Presentation.elevation(profile.elevation)) sweep, azimuthal means",
              at: CGPoint(x: rect.minX + 8, y: rect.minY + 10), size: 11, bold: true)
        let panels: [(Quantity, ClosedRange<Double>, String)] = [
            (.dbzh, -20...60, "DBZH dBZ"), (.zdr, -1...4, "ZDR dB"), (.rhohv, 0.8...1.0, "RHOHV"), (.kdp, -0.5...3, "KDP °/km"),
        ]
        let present = panels.filter { profile.values[$0.0] != nil }
        guard !present.isEmpty else { return }
        // Height axis fitted to the highest bin with a value (bins with too few rays are NaN).
        var highest = 0.0
        for (q, _, _) in present {
            for (i, v) in (profile.values[q] ?? []).enumerated() where v.isFinite && i < profile.heights.count {
                highest = max(highest, profile.heights[i] - siteHeight)
            }
        }
        let (top, step) = heightAxis(highest + 300)
        let area = CGRect(x: rect.minX + 36, y: rect.minY + 30, width: rect.width - 46, height: rect.height - 56)
        let w = area.width / CGFloat(present.count)
        func y(_ h: Double) -> CGFloat { area.maxY - CGFloat(h / top) * area.height }
        for km in stride(from: 0.0, through: top / 1000, by: step) {
            label(ctx, "\(Int(km))", at: CGPoint(x: area.minX - 4, y: y(km * 1000)), size: 9, color: dim, align: 1)
        }
        label(ctx, "km AGL", at: CGPoint(x: rect.minX + 4, y: area.minY - 9), size: 8.5, color: dim)
        for (k, (q, range, title)) in present.enumerated() {
            let box = CGRect(x: area.minX + CGFloat(k) * w + 4, y: area.minY, width: w - 8, height: area.height)
            ctx.setStrokeColor(frame)
            ctx.stroke(box)
            for km in stride(from: step, to: top / 1000, by: step) {
                stroke(ctx, [CGPoint(x: box.minX, y: y(km * 1000)), CGPoint(x: box.maxX, y: y(km * 1000))], grid, width: 1)
            }
            label(ctx, title, at: CGPoint(x: box.midX, y: box.maxY + 10), size: 9, color: dim, align: 0.5)
            func end(_ v: Double) -> String { v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v) }
            label(ctx, end(range.lowerBound), at: CGPoint(x: box.minX + 2, y: box.maxY - 7), size: 7.5, color: dim)
            label(ctx, end(range.upperBound), at: CGPoint(x: box.maxX - 2, y: box.maxY - 7), size: 7.5, color: dim, align: 1)
            guard let values = profile.values[q] else { continue }
            func x(_ v: Double) -> CGFloat { box.minX + CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound)
                                                                 / (range.upperBound - range.lowerBound)) * box.width }
            var run: [CGPoint] = []
            for (i, v) in values.enumerated() where i < profile.heights.count {
                let h = profile.heights[i] - siteHeight
                guard v.isFinite, h >= 0, h <= top else {
                    stroke(ctx, run, series[k % series.count], width: 1.6)
                    run = []
                    continue
                }
                run.append(CGPoint(x: x(Double(v)), y: y(h)))
            }
            stroke(ctx, run, series[k % series.count], width: 1.6)
        }
    }

    // MARK: Offscreen

    /// Draws `body` into a bitmap of `size` points at `scale` and writes it as PNG.
    static func writeImage(size: CGSize, scale: CGFloat = 2, to url: URL, _ body: (CGContext, CGRect) -> Void) throws {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        body(ctx, CGRect(origin: .zero, size: size))
        guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        try writePNG(image, to: url)
    }
}
