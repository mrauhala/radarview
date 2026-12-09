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
    private let header = NSTextField(labelWithString: "Cells")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let trendView = ChartView()
    private var rows: [CellRow] = []
    private var selectedTrack: Int?
    private var updating = false

    static let columns: [(id: String, title: String, width: CGFloat)] = [
        ("id", "Cell", 34), ("score", "Rank", 36), ("z", "Max Z", 42), ("zh", "Z ht km", 46), ("et", "ET45 km", 50),
        ("vil", "VIL", 34), ("vild", "VILD", 36), ("poh", "POH", 34), ("vrot", "Vrot", 38), ("motion", "  Motion", 84),
    ]

    /// What the height columns are measured to.
    static let headerToolTips: [String: String] = [
        "zh": "Height of the maximum reflectivity: beam centre",
        "et": "45 dBZ echo top: beam top (upper edge of the half-power beam); + = open (the highest sweep still had it)",
        "vild": "VIL density: VIL ÷ 18 dBZ " + ColumnProducts.hailEchoTopReference,
        "poh": "Probability of hail (Waldvogel; Holleman 2001) from the 45 dBZ " + ColumnProducts.hailEchoTopReference
            + " above the freezing level",
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = AnalysisCharts.background
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .labelColor
        for (id, title, width) in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 28
            column.headerToolTip = Self.headerToolTips[id]
            table.addTableColumn(column)
        }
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

    func update(rows newRows: [CellRow], selected: Int?, trend: CellTrend?, title: String) {
        header.stringValue = title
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
                f.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                f.alignment = id == "motion" ? .left : .right
                return f
            }()
        cell.stringValue = Self.text(id, r)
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
        case "poh": return f(r.probabilityOfHail.map { $0 * 100 }, "%.0f%%")
        case "vrot": return f(r.rotationalVelocity, "%.1f")
        case "motion": return r.motion.map { String(format: "%03.0f° %.0f m/s", $0.directionFrom, $0.speed) } ?? "—"
        default: return ""
        }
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

    func update(_ lines: [String]) {
        let value = lines.joined(separator: "\n")
        if text.string != value { text.string = value }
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
            dealias.update(model.dealiasDetails(key) + ["", "Freezing level for POH: " + model.freezingLevelTitle(key),
                                                        "POH and VILD from the " + ColumnProducts.hailEchoTopReferenceShort
                                                        + "; ET45 is the beam top"])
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
            title += " · 0 °C " + model.freezingLevelTitle()
            cells.update(rows: rows, selected: s.selectedTrack, trend: model.selectedTrend(), title: title)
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
