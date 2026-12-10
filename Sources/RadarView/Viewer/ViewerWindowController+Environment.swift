import AppKit
import RadarRender

/// The environment's offer (the "ask" policy): a small bar under the map with the source and cost, a Fetch button
/// (⌥⇧E) and Not Now. Non-modal: the viewer keeps working, and the offer stays until answered.
final class EnvironmentPromptBar: NSVisualEffectView {
    let label = NSTextField(labelWithString: "")
    let fetchButton = NSButton(title: "Fetch (⌥⇧E)", target: nil, action: nil)
    let declineButton = NSButton(title: "Not Now", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for b in [fetchButton, declineButton] { b.bezelStyle = .rounded; b.controlSize = .small }
        fetchButton.keyEquivalent = ""
        let stack = NSStackView(views: [label, fetchButton, declineButton])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

extension ViewerWindowController {
    private static let promptTag = 0x454e56   // "ENV"

    /// The gap above and below the prompt in its strip, points.
    static let promptMargin: CGFloat = 5

    /// Shows, updates or hides the environment offer (called with every info update). While it is shown it sits in a
    /// strip of its own between the map and the timeline: the map's foot moves up by the strip's height, so the bar
    /// never covers data or the lower viewports' axes.
    func updateEnvironmentPrompt() {
        let existing = metalView.superview?.subviews.first { ($0 as? EnvironmentPromptBar)?.identifier?.rawValue == "environmentPrompt" }
            as? EnvironmentPromptBar
        guard let text = model.environmentPrompt else {
            if let existing, !existing.isHidden {
                existing.isHidden = true
                mapOnPrompt?.isActive = false
                mapOnTimeline?.isActive = true
            }
            return
        }
        let bar: EnvironmentPromptBar
        if let existing {
            bar = existing
        } else {
            guard let content = metalView.superview else { return }
            bar = EnvironmentPromptBar()
            bar.identifier = NSUserInterfaceItemIdentifier("environmentPrompt")
            bar.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.centerXAnchor.constraint(equalTo: metalView.centerXAnchor),
                bar.bottomAnchor.constraint(equalTo: timeline.topAnchor, constant: -Self.promptMargin),
                bar.widthAnchor.constraint(lessThanOrEqualTo: metalView.widthAnchor, constant: -40),
            ])
            mapOnPrompt = metalView.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -Self.promptMargin)
            bar.fetchButton.target = self
            bar.fetchButton.action = #selector(environmentPromptFetch(_:))
            bar.declineButton.target = self
            bar.declineButton.action = #selector(environmentPromptDecline(_:))
        }
        bar.label.stringValue = text
        bar.label.toolTip = text + "\n\nAnalysis ▸ Environment ▸ Fetch Policy sets when this is asked."
        if bar.isHidden || mapOnPrompt?.isActive != true {
            bar.isHidden = false
            mapOnTimeline?.isActive = false
            mapOnPrompt?.isActive = true
        }
    }

    @objc func environmentPromptFetch(_ sender: Any?) { model.fetchEnvironment() }
    @objc func environmentPromptDecline(_ sender: Any?) { model.declineEnvironment() }

    /// Menu state of the environment commands.
    func validateEnvironmentCommand(_ command: ViewerCommand, item: NSMenuItem, hasData: Bool) -> Bool {
        let state = model.environmentCommandState(command)
        switch command {
        case .fetchEnvironment:
            if let c = model.environmentCase, case .awaitingConsent = c.status, let plan = c.plan {
                item.title = "Fetch Environment: " + plan.costText
            } else {
                item.title = "Fetch Environment" + (model.environmentCase?.data.map { " (have " + $0.label + ")" } ?? "")
            }
            return state.enabled && hasData
        case .stormMotionModel, .dealiasFirstGuess, .environmentPolicy, .environmentSource, .environmentSoundings,
             .freezingLevelFromSounding, .environmentPanel, .toggleIsotherms:
            item.state = state.on ? .on : .off
            return state.enabled
        default:
            return true
        }
    }
}
