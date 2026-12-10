import Foundation

/// A line of a text panel (the dealiasing details) and how it is shown: the panel's title, a section heading, a sweep's
/// row, a detail under a row, or plain text. Styled by what the line is, not by its leading spaces: the rows of
/// sweeps 0–9 (" 0 0.3° …") start with a space, and dimming such lines made the rows of sweeps 10 and up look
/// highlighted.
struct PanelLine: Equatable {
    enum Style: Equatable {
        case title, heading, row, detail, plain

        /// Drawn in the bold face (and measured so when wrapped).
        var isBold: Bool { self == .title || self == .heading }
    }

    var text: String
    var style: Style

    init(_ text: String, style: Style = .plain) {
        self.text = text
        self.style = style
    }

    /// `ViewerModel.dealiasDetails`' lines with their styles: the first is the title; a line starting with a sweep
    /// index ("%2d …") is that sweep's row; an indented line is a detail of the row above; any other line a heading
    /// ("LLSD shear · …").
    static func dealias(_ lines: [String]) -> [PanelLine] {
        lines.enumerated().map { n, text in
            if n == 0 { return PanelLine(text, style: .title) }
            if sweepIndex(text) != nil { return PanelLine(text, style: .row) }
            if text.hasPrefix("  ") { return PanelLine(text, style: .detail) }
            return PanelLine(text, style: text.isEmpty ? .plain : .heading)
        }
    }

    /// The sweep index a row starts with (" 0 0.3° …", "12 25.0° …"), else nil.
    static func sweepIndex(_ text: String) -> Int? {
        let characters = Array(text.prefix(3))
        guard characters.count == 3, characters[2] == " ", characters[1].isNumber else { return nil }
        return Int(String(characters[0...1]).trimmingCharacters(in: .whitespaces))
    }
}
