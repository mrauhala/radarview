import Foundation
import RadarRender

/// The window's own options (`--keys`, `--snapshot-after`, `--exit-after-snapshot`) and the check that tells which
/// options a mode ignores.
extension CommandLineOptions {
    /// Options the window (no `--render-png`) acts on; everything else on the command line sets up `--render-png`.
    static let windowOptions: Set<String> = [
        "--latest", "--open-event", "--snapshot", "--snapshot-after", "--exit-after-snapshot", "--keys", "--layout",
        "--help", "-h", "--version", "--open-saved", "--list-saved",
    ]
    /// Options only the window acts on (`--render-png` ignores them).
    static let windowOnlyOptions: Set<String> = ["--latest", "--snapshot", "--snapshot-after", "--exit-after-snapshot", "--keys",
                                                 "--open-saved"]

    /// Commands that open a modal dialog (an alert with a text field, or the Open panel): a launch script would stop at
    /// them, so `--keys` refuses them.
    static func opensDialog(_ command: ViewerCommand) -> Bool {
        switch command {
        case .open, .openEvent, .stormMotionEntry, .freezingLevelEntry, .floorCeiling, .observerAtCursor, .lightningWindow,
             .saveEvent: true
        default: false
        }
    }

    /// One `--keys` chord as the manual writes it (`⌥⇧C`, `⌘4`, `V`, `2`, `→`, `Space`, `Esc`, `Tab`) or with ASCII
    /// modifier names (`opt+shift+c`, `alt+shift+c`, `cmd+4`, `ctrl+cmd+f`, `shift+right`). Letters are keys, not
    /// characters: `C` and `c` are the same key, ⇧ is written when it is pressed.
    static func keyChord(_ token: String) -> KeyChord? {
        var rest = Substring(token)
        var modifiers: KeyModifiers = []
        let symbols: [Character: KeyModifiers] = ["⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command]
        while rest.count > 1, let c = rest.first, let m = symbols[c] {
            modifiers.insert(m)
            rest = rest.dropFirst()
        }
        if rest.count > 1, rest.contains("+") {
            var parts = rest.split(separator: "+", omittingEmptySubsequences: false).map { $0.lowercased() }
            let key: String
            if rest.hasSuffix("++") {
                parts.removeLast(2)
                key = "+"
            } else {
                key = parts.removeLast()
            }
            let words: [String: KeyModifiers] = ["ctrl": .control, "control": .control, "opt": .option, "option": .option,
                                                 "alt": .option, "shift": .shift, "cmd": .command, "command": .command]
            for word in parts {
                guard let m = words[word] else { return nil }
                modifiers.insert(m)
            }
            rest = Substring(key)
        }
        let name = rest.lowercased()
        let named: [String: KeyChord.Key] = ["space": .space, "esc": .escape, "escape": .escape, "tab": .tab,
                                             "left": .left, "←": .left, "right": .right, "→": .right,
                                             "up": .up, "↑": .up, "down": .down, "↓": .down]
        if let key = named[name] { return KeyChord(key, modifiers) }
        guard name.count == 1, let c = name.first else { return nil }
        return KeyChord(.character(c), modifiers)
    }

    /// `--keys "⇧C ⌥⇧C V 2"`: the commands of the chords, in order, or the error for the first chord that is not
    /// a key binding (or opens a dialog).
    static func keyCommands(_ text: String) -> Result<[(chord: KeyChord, command: ViewerCommand)], KeysError> {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return .failure(KeysError(message: "--keys expects chords, e.g. \"⇧C ⌥⇧C V 2\"")) }
        var result: [(KeyChord, ViewerCommand)] = []
        for token in tokens {
            guard let chord = keyChord(token) else {
                return .failure(KeysError(message: "--keys: \(token) is not a key (write ⌥⇧C, ⌘4, V, →, Space or opt+shift+c)"))
            }
            guard let command = KeyBindings.command(for: chord) else {
                return .failure(KeysError(message: "--keys: \(chord) is not a key binding (held keys such as the ⌥ loupe and ⌥W "
                                          + "window/level cannot be scripted; Help ▸ Keyboard & Gestures lists the keys)"))
            }
            guard !opensDialog(command) else {
                return .failure(KeysError(message: "--keys: \(chord) opens a dialog and would stop the launch; use the "
                                          + "--render-png option for it instead"))
            }
            result.append((chord, command))
        }
        return .success(result)
    }

    struct KeysError: Error, Equatable {
        var message: String
    }

    /// What the chosen mode leaves out: `--render-png` options given to the window, or window options given to
    /// `--render-png` (printed as a warning; the run goes on).
    var modeWarnings: [String] {
        if renderPNG == nil {
            let ignored = given.filter { !Self.windowOptions.contains($0) }.uniqued()
            guard !ignored.isEmpty else { return [] }
            return ["the window ignores \(ignored.joined(separator: ", ")): \(ignored.count == 1 ? "it applies" : "they apply") "
                    + "to --render-png only (in the window, --keys presses keys after the files load)"]
        }
        let ignored = given.filter { Self.windowOnlyOptions.contains($0) }.uniqued()
        guard !ignored.isEmpty else { return [] }
        return ["--render-png ignores \(ignored.joined(separator: ", ")): \(ignored.count == 1 ? "it applies" : "they apply") to the window only"]
    }
}

private extension Array where Element == String {
    func uniqued() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
