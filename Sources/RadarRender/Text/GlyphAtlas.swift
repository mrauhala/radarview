import CoreGraphics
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
///
/// The CoreText work is done by `GlyphFonts`, once per process for each style and scale and one request at a time,
/// and renderers share an atlas (`shared`): it is read-only once made.
public final class GlyphAtlas: @unchecked Sendable {
    struct Glyph {
        var advance: Float
        /// Quad relative to the pen position on the baseline, y down (pixels), padding included.
        var offset: SIMD2<Float>
        var size: SIMD2<Float>
        var uv: SIMD4<Float>
    }

    /// An atlas's glyphs and its `R8` bitmap (`width` bytes a row), before it is put in a texture.
    struct Raster: Sendable {
        var style: TextStyle
        var scale: Double
        var ascent: Float
        var descent: Float
        var lineHeight: Float
        var glyphs: [Character: Glyph]
        var fallback: Glyph
        var width: Int
        var height: Int
        var pixels: [UInt8]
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

    /// The atlas for these arguments that a renderer on `device` already uses, else a new one. Renderers made at
    /// once (windows, tests, offscreen renders) share it rather than each asking CoreText again.
    public static func shared(device: MTLDevice, style: TextStyle, scale: Double,
                              extraCharacters: Set<Character> = []) throws -> GlyphAtlas {
        try GlyphFonts.shared.atlas(device: device, style: style, scale: scale, extraCharacters: extraCharacters)
    }

    /// A new atlas, not shared.
    public convenience init(device: MTLDevice, style: TextStyle, scale: Double, extraCharacters: Set<Character> = []) throws {
        try self.init(device: device, raster: GlyphFonts.shared.raster(style: style, scale: scale, extraCharacters: extraCharacters))
    }

    init(device: MTLDevice, raster: Raster) throws {
        style = raster.style
        scale = raster.scale
        ascent = raster.ascent
        descent = raster.descent
        lineHeight = raster.lineHeight
        glyphs = raster.glyphs
        fallback = raster.fallback
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: raster.width, height: raster.height,
                                                         mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d) else {
            throw RenderError.resource("glyph atlas texture")
        }
        texture.label = "Glyphs \(raster.style)"
        raster.pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, raster.width, raster.height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: raster.width)
        }
        self.texture = texture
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
