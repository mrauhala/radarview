import AppKit

/// The live-mode item of the status bar: "● LIVE fivih · following · 40 s · MeteoGate MQTT ✓ · FMI S3 next
/// 12:36:00Z". Green while live, amber while a feed is interrupted or nothing has arrived yet; hidden when
/// live mode is off. A click opens the live panel.
final class LiveStatusView: NSView {
    enum State {
        case off, starting, live, interrupted
    }

    private let label = NSTextField(labelWithString: "")
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 560),
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(text: String?, state: State, tooltip: String) {
        guard let text, state != .off else {
            // Hidden views still take part in layout: no text, no width.
            if !label.stringValue.isEmpty { label.stringValue = "" }
            if !isHidden { isHidden = true }
            return
        }
        let color: NSColor = switch state {
        case .live: .systemGreen
        case .interrupted, .starting: .systemOrange
        case .off: .secondaryLabelColor
        }
        let string = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        string.append(NSAttributedString(string: text, attributes: [.foregroundColor: NSColor.secondaryLabelColor,
                                                                    .font: NSFont.systemFont(ofSize: 11)]))
        if label.attributedStringValue != string { label.attributedStringValue = string }
        if toolTip != tooltip { toolTip = tooltip }
        if isHidden { isHidden = false }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
