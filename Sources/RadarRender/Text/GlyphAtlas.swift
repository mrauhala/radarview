import CoreGraphics
import CoreText
import Foundation
import Metal

/// Font style of an atlas.
public enum TextStyle: Sendable, Hashable {
    case label      // place names, ring labels, colour-bar ticks
    case title      // viewport title strip

    var pointSize: CGFloat { self == .title ? 12 : 11 }
}

/// Glyphs rasterised once with CoreText into an `R8Unorm` texture at the display's pixel scale.
/// Text is then drawn as instanced quads; nothing touches CoreText per frame.
public final class GlyphAtlas: @unchecked Sendable {
    struct Glyph {
        var advance: Float
        /// Quad relative to the pen position on the baseline, y down (pixels), padding included.
        var offset: SIMD2<Float>
        var size: SIMD2<Float>
        var uv: SIMD4<Float>
    }

    public let style: TextStyle
    public let scale: Double
    let texture: MTLTexture
    let ascent: Float
    let descent: Float
    let lineHeight: Float
    private let glyphs: [Character: Glyph]
    private let fallback: Glyph

    static let padding = 3

    /// Characters always present: ASCII, Latin-1, Latin Extended-A and B (site names such as Timișoara, Skolt Sámi
    /// ǥ ǩ ǯ ʒ), Greek, and the symbols the UI uses (≥ in echo-top titles, arrows and key hints in notes and tags,
    /// units such as s⁻¹ and log₁₀). A character the system font lacks is drawn from a fallback font.
    public static let baseCharacters: Set<Character> = {
        var set = Set<Character>()
        for v in 0x20...0x7e { set.insert(Character(UnicodeScalar(v)!)) }
        for v in 0xa0...0x24f { if let s = UnicodeScalar(v) { set.insert(Character(s)) } }
        for v in 0x391...0x3c9 { if let s = UnicodeScalar(v) { set.insert(Character(s)) } }
        for c in "ʒʹ°·−±µ²³‰…–—’‘“”×▸•⇧⌥⌘⌃≥≤≈≠∂←↑→↓↔⇄⁰⁴⁵⁶⁷⁸⁹⁻₀₁₂₃₄₅₆₇₈₉✓●○▶❚┄" { set.insert(c) }
        return set
    }()

    public init(device: MTLDevice, style: TextStyle, scale: Double, extraCharacters: Set<Character> = []) throws {
        self.style = style
        self.scale = scale
        let font = Self.makeFont(style: style, scale: scale)
        ascent = Float(CTFontGetAscent(font))
        descent = Float(CTFontGetDescent(font))
        lineHeight = Float(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))

        let characters = Array(Self.baseCharacters.union(extraCharacters)).sorted()
        struct Entry { var character: Character; var glyph: CGGlyph; var bounds: CGRect; var advance: CGFloat; var font: CTFont }
        var entries: [Entry] = []
        func lookup(_ utf16: [UInt16], in font: CTFont) -> CGGlyph? {
            var glyphIDs = [CGGlyph](repeating: 0, count: utf16.count)
            guard CTFontGetGlyphsForCharacters(font, utf16, &glyphIDs, utf16.count), glyphIDs[0] != 0 else { return nil }
            return glyphIDs[0]
        }
        for character in characters {
            let string = String(character)
            let utf16 = Array(string.utf16)
            guard utf16.count <= 2 else { continue }
            var source = font
            var found = lookup(utf16, in: font)
            // The base set's symbols the UI font lacks (✓, ┄, …): the system's cascade font for them.
            if found == nil, Self.baseCharacters.contains(character) {
                let fallback = CTFontCreateForString(font, string as CFString, CFRange(location: 0, length: utf16.count))
                if let g = lookup(utf16, in: fallback) { source = fallback; found = g }
            }
            guard var glyph = found else { continue }
            var bounds = CGRect.zero
            CTFontGetBoundingRectsForGlyphs(source, .horizontal, &glyph, &bounds, 1)
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(source, .horizontal, &glyph, &advance, 1)
            entries.append(Entry(character: character, glyph: glyph, bounds: bounds.integral, advance: advance.width, font: source))
        }

        // Shelf packing.
        let pad = Self.padding
        let width = 1024
        var x = 0, y = 0, shelf = 0
        var placements: [(Entry, Int, Int)] = []
        for e in entries {
            let w = Int(e.bounds.width) + 2 * pad, h = Int(e.bounds.height) + 2 * pad
            if x + w > width { x = 0; y += shelf; shelf = 0 }
            placements.append((e, x, y))
            x += w
            shelf = max(shelf, h)
        }
        let height = max(16, Int(pow(2, ceil(log2(Double(y + shelf))))))

        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw RenderError.resource("glyph bitmap")
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(false)

        var table: [Character: Glyph] = [:]
        for (e, px, py) in placements {
            let w = Int(e.bounds.width) + 2 * pad, h = Int(e.bounds.height) + 2 * pad
            // CoreGraphics origin is bottom-left; the cell's top row in memory is `py`.
            var glyph = e.glyph
            var position = CGPoint(x: CGFloat(px + pad) - e.bounds.minX,
                                   y: CGFloat(height - py - h + pad) - e.bounds.minY)
            CTFontDrawGlyphs(e.font, &glyph, &position, 1, context)
            table[e.character] = Glyph(
                advance: Float(e.advance),
                offset: SIMD2(Float(e.bounds.minX) - Float(pad), -Float(e.bounds.maxY) - Float(pad)),
                size: SIMD2(Float(w), Float(h)),
                uv: SIMD4(Float(px) / Float(width), Float(py) / Float(height),
                          Float(px + w) / Float(width), Float(py + h) / Float(height)))
        }
        glyphs = table
        fallback = table["?"] ?? Glyph(advance: Float(6 * scale), offset: .zero, size: .zero, uv: .zero)

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d), let data = context.data else {
            throw RenderError.resource("glyph atlas texture")
        }
        texture.label = "Glyphs \(style)"
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width)
        self.texture = texture
    }

    static func makeFont(style: TextStyle, scale: Double) -> CTFont {
        let size = style.pointSize * CGFloat(scale)
        let uiType: CTFontUIFontType = style == .title ? .emphasizedSystem : .system
        let base = CTFontCreateUIFontForLanguage(uiType, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        // Tabular (monospaced) digits so numbers do not jitter as they change.
        let features: [[CFString: Any]] = [[
            kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
            kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
        ]]
        let attributes: [CFString: Any] = [kCTFontFeatureSettingsAttribute: features]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }

    func glyph(for character: Character) -> Glyph {
        glyphs[character] ?? fallback
    }

    /// Whether `character` is drawn as itself (not as the "?" fallback).
    public func hasGlyph(_ character: Character) -> Bool { glyphs[character] != nil }

    /// Width in pixels of `text` on one line.
    public func width(of text: String) -> Float {
        var w: Float = 0
        for c in text { w += glyph(for: c).advance }
        return w
    }
}
