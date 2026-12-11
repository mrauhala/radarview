import AppKit
import RadarRender

/// Translucent panel reading the shared 4D cursor: with several viewports a compact line per viewport
/// (its quantity and value there), then every quantity at the gate of one PPI and its geometry.
final class ProbePanel: NSVisualEffectView {
    private let text = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 6
        text.translatesAutoresizingMaskIntoConstraints = false
        text.maximumNumberOfLines = 0
        text.isSelectable = true
        addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ report: ProbeReport?) {
        guard let report, report.sample != nil || !report.lines.isEmpty || !report.column.isEmpty || !report.station.isEmpty else {
            isHidden = true
            return
        }
        isHidden = false
        text.attributedStringValue = Self.format(report)
    }

    private static let body = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private static let bold = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    private static let small = NSFont.systemFont(ofSize: 10)
    private static let mono = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    private static let monoBold = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)

    static func format(_ report: ProbeReport) -> NSAttributedString {
        let out = NSMutableAttributedString()
        func line(_ string: String, font: NSFont = body, color: NSColor = .labelColor) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
        }
        var header = report.pinned ? "Pinned cursor · Esc releases" : "Cursor"
        if let h = report.cursor.height { header += String(format: " · %.2f km ASL", h / 1000) }
        if let t = report.cursor.time { header += " · " + Presentation.utcTime(t) }
        line(header, font: small, color: .secondaryLabelColor)
        if !report.lines.isEmpty {
            let width = max(5, report.lines.map(\.quantity.count).max() ?? 5)
            for l in report.lines {
                let name = l.quantity.padding(toLength: width, withPad: " ", startingAt: 0)
                let value = l.value.padding(toLength: max(10, l.value.count), withPad: " ", startingAt: 0)
                line("\(l.letter)  \(name)  \(value)  \(l.context)", font: l.isSource ? monoBold : mono,
                     color: l.hasValue ? .labelColor : .secondaryLabelColor)
            }
            for d in report.differences { line(d, font: mono) }
            line(" ", font: small)
        }
        if !report.station.isEmpty {
            // The surface station under the cursor: name, observation time, values, credit.
            line("Surface station" + (report.stationLetter.map { " in \($0)" } ?? ""), font: small, color: .secondaryLabelColor)
            for (i, text) in report.station.enumerated() {
                let last = i == report.station.count - 1
                line(text, font: i == 0 ? bold : (last ? small : body), color: last || i == 1 ? .secondaryLabelColor : .labelColor)
            }
            line(" ", font: small)
        }
        if !report.column.isEmpty {
            // A hail map's column: POH with its range, reliability, H45 and H0; MESH with its range.
            if let letter = report.columnLetter { line("Hail column in \(letter)", font: small, color: .secondaryLabelColor) }
            for (i, text) in report.column.enumerated() {
                line(text, font: i == 0 ? small : (i == 1 ? monoBold : mono), color: i == 0 ? .secondaryLabelColor : .labelColor)
            }
            if report.sample == nil {
                line(coordinates(report.cursor.point), color: .secondaryLabelColor)
                return out
            }
            line(" ", font: small)
        }
        guard let s = report.sample else {
            line(coordinates(report.cursor.point), color: .secondaryLabelColor)
            return out
        }
        if let letter = report.sampleLetter { line("All quantities in \(letter)", font: small, color: .secondaryLabelColor) }
        switch s.state {
        case .outside:
            line("Outside the sweep's coverage", color: .secondaryLabelColor)
        case .noRay:
            line("No ray at this azimuth (gap)", color: .secondaryLabelColor)
        default:
            let width = s.values.map { $0.quantity.name.count }.max() ?? 5
            for (i, v) in s.values.enumerated() {
                let name = v.quantity.name.padding(toLength: max(width, 5), withPad: " ", startingAt: 0)
                let shown = Presentation.gateText(v)
                line("\(name)  \(shown)", font: i == 0 ? bold : body, color: v.state == .value ? .labelColor : .secondaryLabelColor)
            }
        }
        var geometry = String(format: "Az %.2f°", s.azimuth)
        if let ray = s.ray, let rayAz = s.rayAzimuth { geometry += String(format: " · ray %d at %.2f°", ray, rayAz) }
        line(geometry, color: .secondaryLabelColor)
        var range = String(format: "Ground %.2f km", s.groundRange / 1000)
        if let slant = s.slantRange { range = String(format: "Slant %.2f km · ", slant / 1000) + range.lowercased() }
        if let bin = s.bin { range += " · bin \(bin)" }
        line(range, color: .secondaryLabelColor)
        if let centre = s.beamCentreHeight {
            var beam = String(format: "Beam %.2f km ASL", centre / 1000)
            if let bottom = s.beamBottomHeight, let top = s.beamTopHeight {
                beam += String(format: " (%.2f–%.2f)", bottom / 1000, top / 1000)
            }
            if s.terrainFollowing, let elevation = s.beamElevation {
                beam += String(format: " · %.2f° here (terrain-following)", elevation)
            }
            line(beam, color: .secondaryLabelColor)
        }
        line(coordinates(s.point), color: .secondaryLabelColor)
        return out
    }

    static func coordinates(_ p: GeoPoint) -> String {
        let ns = p.latitude >= 0 ? "N" : "S"
        let ew = p.longitude >= 0 ? "E" : "W"
        return String(format: "%.4f° %@  %.4f° %@", abs(p.latitude), ns, abs(p.longitude), ew)
    }
}
