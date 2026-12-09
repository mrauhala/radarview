import Foundation

/// A laid-out single line of text: glyph quads relative to the pen origin on the baseline (pixels, y down).
/// Built once per distinct string; drawing only offsets the quads.
struct TextRun: Sendable {
    struct Quad: Sendable {
        var rect: SIMD4<Float>   // x0, y0, x1, y1 relative to the origin
        var uv: SIMD4<Float>
    }

    var quads: [Quad]
    var width: Float
    var ascent: Float
    var descent: Float

    static let empty = TextRun(quads: [], width: 0, ascent: 0, descent: 0)
}

extension GlyphAtlas {
    func layout(_ text: String) -> TextRun {
        var quads: [TextRun.Quad] = []
        quads.reserveCapacity(text.count)
        var pen: Float = 0
        for character in text {
            let g = glyph(for: character)
            if g.size.x > 0, character != " " {
                let x0 = pen + g.offset.x, y0 = g.offset.y
                quads.append(TextRun.Quad(rect: SIMD4(x0, y0, x0 + g.size.x, y0 + g.size.y), uv: g.uv))
            }
            pen += g.advance
        }
        return TextRun(quads: quads, width: pen.rounded(), ascent: ascent, descent: descent)
    }
}

/// Small string → run cache so titles and tick labels are laid out once.
struct TextRunCache {
    private var runs: [String: TextRun] = [:]
    private let limit = 2048

    mutating func run(_ text: String, atlas: GlyphAtlas) -> TextRun {
        if let run = runs[text] { return run }
        if runs.count >= limit { runs.removeAll(keepingCapacity: true) }
        let run = atlas.layout(text)
        runs[text] = run
        return run
    }

    mutating func removeAll() { runs.removeAll() }
}
