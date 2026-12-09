import AppKit

/// Bottom bar: messages and load progress on the left, data attribution and the map credit on the right. The map
/// credit (OpenStreetMap data is ODbL) never truncates; the message gives way first, then the data credit.
final class StatusBarView: NSView {
    static let height: CGFloat = 24

    private let message = NSTextField(labelWithString: "")
    private let attribution = NSTextField(labelWithString: "")
    private let mapCredit = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.075, blue: 0.09, alpha: 1).cgColor
        for label in [message, attribution, mapCredit] {
            label.font = .systemFont(ofSize: 11)
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        message.textColor = .secondaryLabelColor
        attribution.textColor = .tertiaryLabelColor
        attribution.alignment = .right
        attribution.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        mapCredit.textColor = .tertiaryLabelColor
        mapCredit.setContentCompressionResistancePriority(.required, for: .horizontal)
        mapCredit.setContentHuggingPriority(.required, for: .horizontal)
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progress)
        NSLayoutConstraint.activate([
            progress.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            progress.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(equalToConstant: 14),
            progress.heightAnchor.constraint(equalToConstant: 14),
            message.leadingAnchor.constraint(equalTo: progress.trailingAnchor, constant: 6),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
            attribution.leadingAnchor.constraint(greaterThanOrEqualTo: message.trailingAnchor, constant: 12),
            attribution.trailingAnchor.constraint(equalTo: mapCredit.leadingAnchor, constant: -14),
            attribution.centerYAnchor.constraint(equalTo: centerYAnchor),
            mapCredit.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            mapCredit.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(message text: String, isError: Bool, busy: Bool, attribution credit: String, mapCredit map: String) {
        if message.stringValue != text { message.stringValue = text }
        message.textColor = isError ? .systemRed : .secondaryLabelColor
        if attribution.stringValue != credit { attribution.stringValue = credit }
        if mapCredit.stringValue != map { mapCredit.stringValue = map }
        if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    // MARK: Live (M4)

    /// A view shown between the message and the data attribution (live mode's status item).
    func setAccessory(_ view: NSView) {
        guard view.superview !== self else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(greaterThanOrEqualTo: message.trailingAnchor, constant: 12),
            view.trailingAnchor.constraint(equalTo: attribution.leadingAnchor, constant: -12),
            view.centerYAnchor.constraint(equalTo: centerYAnchor),
            view.heightAnchor.constraint(equalTo: heightAnchor),
        ])
        view.setContentHuggingPriority(.required, for: .horizontal)
    }
}
