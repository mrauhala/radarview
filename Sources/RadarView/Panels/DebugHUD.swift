import AppKit

/// Hidden diagnostics overlay (⌘⇧D): GPU time, frames, load timings. Updated by a timer only while visible.
final class DebugHUD: NSVisualEffectView {
    private let text = NSTextField(labelWithString: "")
    private var timer: Timer?
    /// Supplies the text on each refresh.
    var source: (() -> String)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 6
        isHidden = true
        text.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        text.textColor = .labelColor
        text.maximumNumberOfLines = 0
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func toggle() {
        isHidden.toggle()
        timer?.invalidate()
        timer = nil
        guard !isHidden else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        text.stringValue = source?() ?? ""
    }
}
