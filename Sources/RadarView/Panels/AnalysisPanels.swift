import AppKit
import RadarCore
import RadarModel
import RadarRender

/// A view drawn by one of `AnalysisCharts`' functions (top-left origin).
final class ChartView: NSView {
    var draw: ((CGContext, CGRect) -> Void)? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        if let draw { draw(ctx, bounds) } else { AnalysisCharts.fill(ctx, bounds, AnalysisCharts.background) }
    }
}

/// The cell table (highest VIL first, `CellSegmentation.ranksBefore`) and the selected cell's trends. A click on a row selects the cell's track:
/// the views centre on it and the 3D region frames it.
final class CellPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((Int?) -> Void)?
    private let header = NSTextField(wrappingLabelWithString: "Cells")
    let table = NSTableView()
    private let scroll = NSScrollView()
    private let trendView = ChartView()
    private var rows: [CellRow] = []
    private var selectedTrack: Int?
    private var updating = false

    static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("id", "Cell", 26), ("score", "Rank", 28), ("z", "Max Z", 36), ("zh", "Z ht", 34), ("et", "ET45", 38),
        ("vil", "VIL", 26), ("vild", "VILD", 30), ("poh", "POH", 38), ("hhi", "HHI", 30), ("mesh", "MESH", 34),
        ("vrot", "Vrot", 30), ("motion", "  Motion", 80),
    ]

    /// What the height columns are measured to.
    static let headerToolTips: [String: String] = [
        "zh": "Height of the maximum reflectivity, km MSL: beam centre",
        "et": "45 dBZ echo top, km MSL: beam top (upper edge of the half-power beam); + = open (the highest sweep still had it)",
        "vild": "VIL density: VIL ÷ 18 dBZ " + ColumnProducts.hailEchoTopReference,
        "poh": "Probability of hail (Waldvogel; Holleman 2001) from the 45 dBZ " + ColumnProducts.hailEchoTopReference
            + " above the freezing level; ? = poorly constrained: the tilt spacing and beam width there allow a POH range wider "
            + "than 50 points",
        "hhi": "FMI's hail index HHI, 0–15 (Tuovinen et al. 2020: POH in per cent, not clipped, ÷ 10; 10 ≈ H45 − H0 of "
            + "5.5 km). FMI asked for hail reports at HHI 8–10 for 15 min; ? = the beams allow a range wider than 7.5. "
            + "Hover a value for FMI's THI (HHI +2 below 0 °C 1.2 km, +1 below 1.7 km, −1 above 3.5 km; FMI's THI guide) "
            + "and, where the 45 dBZ top is open, FMI's extrapolation at 5 dBZ/km (Saltikoff et al. 2010)",
        "mesh": "Maximum expected hail size, mm (Witt et al. 1998, US S-band calibration) from the 0 and −20 °C heights of the "
            + "environment; + = lower bound (hail flux in the highest beam), ? = the beams allow more than a factor of two",
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = AnalysisCharts.background
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .labelColor
        // The title, then the freezing level and the −20 °C height on lines of their own, wrapped rather than clipped
        // at the panel's edge.
        header.maximumNumberOfLines = 6
        header.lineBreakMode = .byWordWrapping
        header.cell?.truncatesLastVisibleLine = true
        header.preferredMaxLayoutWidth = AnalysisPanelStack.width - 16
        // The columns as laid out in the image (`AnalysisCharts.drawCellTable`): their widths add up to the panel's, so
        // no gap between columns (a plain table's default is 17 pt, which pushed MESH, Vrot and Motion out of sight)
        // and headers in a small font, right-aligned over the numbers.
        let right = NSMutableParagraphStyle()
        right.alignment = .right
        right.lineBreakMode = .byClipping
        for (id, title, width) in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            let name = title.trimmingCharacters(in: .whitespaces)
            column.title = name
            column.headerCell.attributedStringValue = NSAttributedString(string: name, attributes: [
                .font: Self.headerFont, .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: id == "motion" ? NSParagraphStyle.default : right,
            ])
            column.width = width
            column.minWidth = min(width, 24)
            column.headerToolTip = Self.headerToolTips[id]
            table.addTableColumn(column)
        }
        table.intercellSpacing = NSSize(width: 0, height: table.intercellSpacing.height)
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 17
        table.usesAlternatingRowBackgroundColors = true
        table.style = .plain
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        for v in [header, scroll, trendView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.38),
            trendView.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 4),
            trendView.leadingAnchor.constraint(equalTo: leadingAnchor),
            trendView.trailingAnchor.constraint(equalTo: trailingAnchor),
            trendView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The sizes of the image's table (`AnalysisCharts.drawCellTable`): every column fits 430 pt even with scroll bars always shown.
    static let headerFont = NSFont.systemFont(ofSize: 9)
    static let cellFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)

    /// `title`: what the table lists (bold); `levels`: the freezing level POH and HHI use and the −20 °C height MESH
    /// uses, on the lines under it.
    func update(rows newRows: [CellRow], selected: Int?, trend: CellTrend?, title: String, levels: String) {
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                                                         .foregroundColor: NSColor.labelColor])
        text.append(NSAttributedString(string: "\n" + levels, attributes: [.font: NSFont.systemFont(ofSize: 10.5),
                                                                           .foregroundColor: NSColor.secondaryLabelColor]))
        if header.attributedStringValue != text { header.attributedStringValue = text }
        header.toolTip = title + "\n" + levels
        if newRows != rows {
            rows = newRows
            table.reloadData()
        }
        selectedTrack = selected
        updating = true
        if let selected, let r = rows.firstIndex(where: { $0.trackID == selected }) {
            table.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        updating = false
        trendView.draw = { ctx, rect in AnalysisCharts.drawTrend(ctx, rect: rect, trend: trend) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, let r = rows[safe: row] else { return nil }
        let cell = (tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("c" + id), owner: nil) as? NSTextField)
            ?? {
                let f = NSTextField(labelWithString: "")
                f.identifier = NSUserInterfaceItemIdentifier("c" + id)
                f.font = Self.cellFont
                f.alignment = id == "motion" ? .left : .right
                return f
            }()
        cell.stringValue = Self.text(id, r)
        cell.toolTip = Self.toolTip(id, r)
        return cell
    }

    static func text(_ id: String, _ r: CellRow) -> String {
        func f(_ v: Double?, _ format: String) -> String { v.map { String(format: format, $0) } ?? "—" }
        switch id {
        case "id": return "\(r.trackID)"
        case "score": return "\(r.rank)"
        case "z": return String(format: "%.0f", r.maxReflectivity)
        case "zh": return String(format: "%.1f", r.maxHeight / 1000)
        case "et": return r.echoTop45.map { String(format: "%.1f%@", $0 / 1000, r.echoTop45Open ? "+" : "") } ?? "—"
        case "vil": return String(format: "%.0f", r.vil)
        case "vild": return String(format: "%.1f", r.vilDensity)
        case "poh": return f(r.probabilityOfHail.map { $0 * 100 }, "%.0f%%") + ((r.pohReliability ?? 1) < 0.5 ? "?" : "")
        case "hhi":
            guard let h = r.hhi else { return "—" }
            return String(format: "%.1f", h) + ((r.hhiRange.map { $0.upperBound - $0.lowerBound } ?? 0) > 7.5 ? "?" : "")
        case "mesh":
            guard let m = r.mesh else { return "—" }
            let open = r.meshRange.map { $0.upperBound.isInfinite } ?? false
            let loose = !open && (r.meshRange.map { $0.upperBound > 0 && $0.lowerBound / $0.upperBound < 0.5 } ?? false)
            return String(format: "%.0f", m) + (open ? "+" : loose ? "?" : "")
        case "vrot": return f(r.rotationalVelocity, "%.1f")
        case "motion": return r.motion.map { String(format: "%03.0f° %.0f m/s", $0.directionFrom, $0.speed) } ?? "—"
        default: return ""
        }
    }

    /// Per-value detail: THI and FMI's open-top estimate on the HHI and POH values.
    static func toolTip(_ id: String, _ r: CellRow) -> String? {
        var lines: [String] = []
        switch id {
        case "z":
            guard !r.maxLeftOut.isEmpty else { return nil }
            lines = r.maxLeftOut.map { $0.prefix(1).uppercased() + $0.dropFirst() } + ["(ships, masts, clutter: not weather)"]
        case "hhi":
            guard let h = r.hhi else { return nil }
            lines.append(String(format: "HHI %.1f", h) + (r.hhiRange.map { String(format: " (beams allow %.1f–%.1f)", $0.lowerBound, $0.upperBound) } ?? ""))
            if let t = r.thi, let h0 = r.hhiFreezingLevel {
                let offset = FMIHailIndex.thiOffset(freezingLevel: h0)
                lines.append(String(format: "THI %.1f (0 °C %.2f km MSL: ", t, h0 / 1000)
                             + (offset == 0 ? "no offset)" : String(format: "HHI %+.0f)", offset))
                             + (r.thiRange.map { String(format: ", beams allow %.1f–%.1f", $0.lowerBound, $0.upperBound) } ?? ""))
            }
            if let o = r.openTop45 {
                lines.append(String(format: "45 dBZ top open in %d column(s): FMI's extrapolation at 5 dBZ/km gives HHI %.1f, THI %.1f "
                                    + "(top %.1f km; Saltikoff et al. 2010; an estimate)", o.columns, o.hhi, o.thi, o.echoTop45 / 1000))
            }
        case "poh":
            guard let o = r.openTop45 else { return nil }
            lines.append(String(format: "45 dBZ top open in %d column(s): POH %.0f %% with FMI's extrapolation at 5 dBZ/km "
                                + "(top %.1f km; Saltikoff et al. 2010; an estimate); the value shown is measured", o.columns,
                                o.poh * 100, o.echoTop45 / 1000))
        default: return nil
        }
        return lines.joined(separator: "\n")
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating else { return }
        let r = table.selectedRow
        onSelect?(r >= 0 ? rows[safe: r]?.trackID : nil)
    }
}

/// Monospaced text (the dealiasing details): what the title-strip pills summarise.
final class TextPanel: NSView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private var shown: [PanelLine] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = AnalysisCharts.background
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `lines` (wrapped by the text view): the title and headings bold, details dim.
    func update(_ lines: [PanelLine]) {
        guard lines != shown else { return }
        shown = lines
        let regular = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        // A wrapped line's continuation is indented, so the rows stay apart.
        let paragraph = NSMutableParagraphStyle()
        paragraph.headIndent = 24
        let value = NSMutableAttributedString()
        for (n, line) in lines.enumerated() {
            let color: NSColor = line.style == .detail ? .secondaryLabelColor : .labelColor
            let font = line.style.isBold ? bold : regular
            value.append(NSAttributedString(string: line.text + (n < lines.count - 1 ? "\n" : ""),
                                            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
        }
        text.textStorage?.setAttributedString(value)
    }
}

/// The side panels: cells (table and trends), wind profile (VAD), QVP, dealiasing details. Shown per
/// `AnalysisSettings`.
final class AnalysisPanelStack: NSStackView {
    let cells = CellPanel()
    let vad = ChartView()
    let qvp = ChartView()
    let dealias = TextPanel()
    /// The environment panel (⇧E; SwiftUI).
    let environment = EnvironmentPanelHost()
    static let width: CGFloat = 430
    private var qvpCache: (key: String, profile: QuasiVerticalProfile.Profile?, note: String?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        distribution = .fillEqually
        spacing = 1
        for v in [cells, vad, qvp, dealias, environment] as [NSView] {
            v.isHidden = true
            addArrangedSubview(v)
            // Each panel as wide as the stack: a vertical stack centres its views at their own widths, so a panel
            // whose header wraps short of the edge was narrower, off centre, and the cell table's Motion column went
            // under its scroll bar. Below required: the stack is 0 wide while every panel is hidden.
            let width = v.widthAnchor.constraint(equalTo: widthAnchor)
            width.priority = NSLayoutConstraint.Priority(999)
            width.isActive = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var anyShown: Bool { !cells.isHidden || !vad.isHidden || !qvp.isHidden || !dealias.isHidden || !environment.isHidden }

    /// Refreshes the shown panels from the model (cheap: tables and charts of computed results; the QVP of a new
    /// volume is computed once).
    func update(from model: ViewerModel) {
        let s = model.analysis.settings
        environment.isHidden = !model.environment.preferences.panel
        if !environment.isHidden { environment.update(from: model) }
        cells.isHidden = !s.cellPanel
        vad.isHidden = !s.vadPanel
        qvp.isHidden = !s.qvpPanel
        dealias.isHidden = !s.dealiasPanel
        if s.dealiasPanel {
            let key = model.viewports[safe: model.focused]?.volumeKey ?? model.current?.key
            dealias.update(model.dealiasPanelLines(key))
        }
        if s.cellPanel {
            let rows = model.cellRows()
            let c = model.analysis.cells
            var title = "Cells ≥ \(Int(s.cellThreshold)) dBZ"
            if let c {
                title += " · \(rows.count) now, by VIL · \(c.tracking.tracks.count) tracks over \(c.frames.count) volumes"
                title += s.likeWithLike ? " · like with like" : ""
            } else {
                title += " · segmenting…"
            }
            if s.followCell { title += " · following" }
            cells.update(rows: rows, selected: s.selectedTrack, trend: model.selectedTrend(), title: title,
                         levels: model.cellPanelLevels())
        }
        if s.vadPanel {
            let series = model.vadSeries()
            let a = model.analysis.analysis(model.current?.key)
            vad.draw = { ctx, rect in
                AnalysisCharts.drawVAD(ctx, rect: rect, series: series.profiles, current: series.current, siteHeight: series.siteHeight,
                                       motion: a?.motion, motionTitle: a.map { "storm motion " + $0.motionTitle } ?? "")
            }
        }
        if s.qvpPanel, let current = model.current {
            if qvpCache?.key != current.key {
                do {
                    qvpCache = (current.key, try QuasiVerticalProfile.compute(volume: current.volume), nil)
                } catch {
                    qvpCache = (current.key, nil, "QVP: \(error)")
                }
            }
            let cache = qvpCache
            let height = current.volume.site.height
            qvp.draw = { ctx, rect in AnalysisCharts.drawQVP(ctx, rect: rect, profile: cache?.profile, siteHeight: height, note: cache?.note) }
        }
    }
}
