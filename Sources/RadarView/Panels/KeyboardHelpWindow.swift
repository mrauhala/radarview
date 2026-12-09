import AppKit
import RadarRender

/// Help ▸ Keyboard & Gestures: every binding, generated from `KeyBindings` and `GestureBindings` (the
/// same tables that drive the key handling, the menus and the scroll mapping).
final class KeyboardHelpWindow: NSWindowController {
    private static var shared: KeyboardHelpWindow?

    static func show() {
        if shared == nil { shared = KeyboardHelpWindow() }
        shared?.showWindow(nil)
        shared?.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Keyboard & Gestures"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        let scroll = NSTextView.scrollableTextView()
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 16, height: 14)
            text.textStorage?.setAttributedString(Self.helpText())
        }
        panel.contentView = scroll
        super.init(window: panel)
        panel.center()
        panel.setFrameAutosaveName("KeyboardHelp")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The help text: one section per binding section, then the pointer gestures.
    static func helpText() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 150)]
        paragraph.headIndent = 150
        paragraph.paragraphSpacing = 2
        let key: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]
        let heading: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.labelColor,
        ]
        let note: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor,
        ]
        func add(_ s: String, _ a: [NSAttributedString.Key: Any]) { out.append(NSAttributedString(string: s, attributes: a)) }

        add("Keys act on the focused viewport (the one the pointer last entered or clicked; Tab cycles). "
            + "Plain keys work whenever the viewer window is active.\n", note)
        for section in BindingSection.allCases {
            // Menu-only commands (no key) are in the menus, not here.
            let bindings = KeyBindings.all.filter { $0.section == section && !$0.chords.isEmpty }
            guard !bindings.isEmpty else { continue }
            add("\n\(section.rawValue)\n", heading)
            for b in bindings {
                var chords = b.chords.map(\.description).joined(separator: " or ")
                switch b.trigger {
                case .press: break
                case .hold: chords = "hold " + chords
                case .doubleTap: chords = chords + " ×2"
                }
                add(chords + "\t", key)
                add(b.title + "\n", body)
            }
        }
        let wide = NSMutableParagraphStyle()
        wide.tabStops = [NSTextTab(textAlignment: .left, location: 270)]
        wide.headIndent = 270
        wide.paragraphSpacing = 2
        var gestureKey = key, gestureBody = body
        gestureKey[.paragraphStyle] = wide
        gestureBody[.paragraphStyle] = wide
        add("\nPointer and gestures\n", heading)
        for g in GestureBindings.all {
            var what = g.gesture
            if !g.modifiers.isEmpty { what = g.modifiers.symbols + " " + what }
            if g.device != .any { what += ", \(g.device.rawValue.lowercased())" }
            add(what + "\t", gestureKey)
            add(g.title + "\n", gestureBody)
        }
        return out
    }
}
