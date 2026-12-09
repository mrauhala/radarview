import AppKit

/// Shown while nothing is loaded: what to do next. No network access until a button is pressed.
final class EmptyStateView: NSView {
    let loadLatestButton = NSButton(title: "Load Latest", target: nil, action: nil)
    let openButton = NSButton(title: "Open File…", target: nil, action: nil)
    let browseButton = NSButton(title: "Browse Sources…", target: nil, action: nil)
    private let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "No radar volume loaded")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        title.textColor = .labelColor
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        let hint = NSTextField(labelWithString: "or drop ODIM HDF5 (.h5) or NEXRAD Level II files here")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        loadLatestButton.keyEquivalent = "\r"
        loadLatestButton.bezelStyle = .push
        let buttons = NSStackView(views: [loadLatestButton, browseButton, openButton])
        buttons.spacing = 10
        let stack = NSStackView(views: [title, detail, buttons, hint])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(18, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Pass mouse events through, except on the controls.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    func setSourceDescription(_ text: String) {
        detail.stringValue = text
    }
}
