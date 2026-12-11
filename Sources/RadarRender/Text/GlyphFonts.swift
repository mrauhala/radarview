import CoreGraphics
import CoreText
import Foundation
import Metal

/// The glyph atlases' CoreText work for the whole process, one request at a time on one queue.
///
/// CoreText asks the system font registry (fontd, a synchronous XPC service) for the UI font and for the fonts it
/// falls back to for the characters the UI font lacks. It keeps the answers for the process, but requests made at
/// the same time before it has them each go to fontd: 50 renderers created at once sent hundreds of requests where
/// one renderer sends 27, and under heavy load a dozen test threads waited 27 minutes for fontd's reply. Here each
/// style and scale's fonts and glyph lookups are made once and kept, atlases are rasterised on the same queue, and
/// an atlas is shared by every renderer on the same device that asks for the same one (`atlas`).
///
/// A caller waits at most `limit` for the queue. Past that it gets an error naming the request still running, and
/// so does every later caller while it runs, instead of waiting for fontd for ever.
final class GlyphFonts: @unchecked Sendable {
    static let shared = GlyphFonts(limit: .seconds(60))

    private let queue = DispatchQueue(label: "RadarRender.GlyphFonts")
    /// The UI fonts and glyph lookups per style and scale (only on `queue`).
    private var faces: [FaceKey: Face] = [:]

    private let lock = NSLock()
    /// Under `lock`.
    private var waitLimit: Duration
    /// Under `lock`: the request running on `queue`, and since when.
    private var running: (what: String, since: ContinuousClock.Instant)?
    /// Under `lock`: CoreText font creations and fallback lookups made (each may be a request to fontd).
    private var fontCalls = 0

    /// Held while an atlas is looked up or made, so renderers asking for the same one at once get the same one.
    private let atlasLock = NSLock()
    /// Under `atlasLock`: the atlases in use, by device, style, scale and extra characters.
    private var atlases: [AtlasKey: WeakAtlas] = [:]

    init(limit: Duration) {
        waitLimit = limit
    }

    /// How long a caller waits for the queue before giving up.
    var limit: Duration {
        get { lock.withLock { waitLimit } }
        set { lock.withLock { waitLimit = newValue } }
    }

    /// CoreText font creations and fallback lookups made so far.
    var fontCallCount: Int { lock.withLock { fontCalls } }

    /// The atlas for these arguments that a renderer on `device` already uses, else a new one (kept while used).
    func atlas(device: MTLDevice, style: TextStyle, scale: Double, extraCharacters: Set<Character>) throws -> GlyphAtlas {
        let extra = extraCharacters.subtracting(GlyphAtlas.baseCharacters)
        let key = AtlasKey(device: ObjectIdentifier(device), style: style, scale: scale, extra: extra)
        atlasLock.lock()
        defer { atlasLock.unlock() }
        if let atlas = atlases[key]?.atlas { return atlas }
        // The atlas holds its texture and the texture its device, so a live entry's device identifier is not reused.
        let atlas = try GlyphAtlas(device: device, raster: raster(style: style, scale: scale, extraCharacters: extra))
        atlases = atlases.filter { $0.value.atlas != nil }
        atlases[key] = WeakAtlas(atlas: atlas)
        return atlas
    }

    /// The glyphs and bitmap of an atlas with the base characters and `extraCharacters`.
    func raster(style: TextStyle, scale: Double, extraCharacters: Set<Character>) throws -> GlyphAtlas.Raster {
        try run("the \(style) glyphs at scale \(scale)") { fonts in
            try fonts.makeRaster(style: style, scale: scale, extraCharacters: extraCharacters)
        }
    }

    /// Tests: keeps the queue busy as `what` until `release` is signalled (a font registry that does not answer).
    /// Returns once it is running.
    func occupy(_ what: String, until release: DispatchSemaphore) {
        let started = DispatchSemaphore(value: 0)
        queue.async {
            self.lock.withLock { self.running = (what, .now) }
            started.signal()
            release.wait()
            self.lock.withLock { self.running = nil }
        }
        started.wait()
    }

    // MARK: - The queue

    private final class Outcome<T>: @unchecked Sendable {
        var result: Result<T, any Error>?  // written on `queue` before the semaphore is signalled
    }

    /// Runs `body` on `queue` and waits for it, at most `limit`.
    private func run<T: Sendable>(_ what: String, _ body: @escaping @Sendable (GlyphFonts) throws -> T) throws -> T {
        let limit = limit
        if let stuck = stuckRequest(limit: limit) { throw Self.stuckError(stuck, limit: limit) }
        let outcome = Outcome<T>()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            self.lock.withLock { self.running = (what, .now) }
            let result = Result { try body(self) }
            self.lock.withLock { self.running = nil }
            outcome.result = result
            done.signal()
        }
        let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) * 1e-18
        guard done.wait(timeout: .now() + seconds) == .success, let result = outcome.result else {
            throw Self.stuckError(lock.withLock { running?.what } ?? what, limit: limit)
        }
        return try result.get()
    }

    /// The request that has been running on `queue` for `limit` or longer.
    private func stuckRequest(limit: Duration) -> String? {
        lock.withLock { running.flatMap { ContinuousClock.now - $0.since >= limit ? $0.what : nil } }
    }

    private static func stuckError(_ what: String, limit: Duration) -> RenderError {
        .resource("text: CoreText has been making \(what) for over \(limit) (waiting for the system font registry, fontd)")
    }

    private func countFontCalls(_ n: Int) { lock.withLock { fontCalls += n } }

    // MARK: - Fonts and glyphs (on `queue`)

    private struct FaceKey: Hashable {
        var style: TextStyle
        var scale: Double
    }

    private struct AtlasKey: Hashable {
        var device: ObjectIdentifier
        var style: TextStyle
        var scale: Double
        var extra: Set<Character>
    }

    private struct WeakAtlas {
        weak var atlas: GlyphAtlas?
    }

    /// A glyph found for a character: in the UI font, or (base characters) in CoreText's fallback font for it.
    private struct Entry {
        var character: Character
        var glyph: CGGlyph
        var bounds: CGRect
        var advance: CGFloat
        var font: CTFont
    }

    /// One style and scale's UI font and the glyphs looked up in it so far.
    private final class Face {
        let font: CTFont
        /// nil: neither the font nor a fallback font has the character.
        var entries: [Character: Entry?] = [:]

        init(font: CTFont) {
            self.font = font
        }
    }

    private func face(style: TextStyle, scale: Double) -> Face {
        let key = FaceKey(style: style, scale: scale)
        if let face = faces[key] { return face }
        let face = Face(font: Self.makeFont(style: style, scale: scale))
        countFontCalls(2)
        faces[key] = face
        return face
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

    private func entry(for character: Character, in face: Face) -> Entry? {
        if let known = face.entries[character] { return known }
        let entry = lookUp(character, in: face.font)
        face.entries[character] = .some(entry)
        return entry
    }

    private func lookUp(_ character: Character, in font: CTFont) -> Entry? {
        func lookup(_ utf16: [UInt16], in font: CTFont) -> CGGlyph? {
            var glyphIDs = [CGGlyph](repeating: 0, count: utf16.count)
            guard CTFontGetGlyphsForCharacters(font, utf16, &glyphIDs, utf16.count), glyphIDs[0] != 0 else { return nil }
            return glyphIDs[0]
        }
        let string = String(character)
        let utf16 = Array(string.utf16)
        guard utf16.count <= 2 else { return nil }
        var source = font
        var found = lookup(utf16, in: font)
        // The base set's symbols the UI font lacks (✓, ┄, …): the system's cascade font for them.
        if found == nil, GlyphAtlas.baseCharacters.contains(character) {
            let fallback = CTFontCreateForString(font, string as CFString, CFRange(location: 0, length: utf16.count))
            countFontCalls(1)
            if let g = lookup(utf16, in: fallback) { source = fallback; found = g }
        }
        guard var glyph = found else { return nil }
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(source, .horizontal, &glyph, &bounds, 1)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(source, .horizontal, &glyph, &advance, 1)
        return Entry(character: character, glyph: glyph, bounds: bounds.integral, advance: advance.width, font: source)
    }

    private func makeRaster(style: TextStyle, scale: Double, extraCharacters: Set<Character>) throws -> GlyphAtlas.Raster {
        let face = face(style: style, scale: scale)
        let font = face.font
        let characters = Array(GlyphAtlas.baseCharacters.union(extraCharacters)).sorted()
        let entries = characters.compactMap { entry(for: $0, in: face) }

        // Shelf packing.
        let pad = GlyphAtlas.padding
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
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              context.bytesPerRow == width else {
            throw RenderError.resource("glyph bitmap")
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(false)

        var table: [Character: GlyphAtlas.Glyph] = [:]
        for (e, px, py) in placements {
            let w = Int(e.bounds.width) + 2 * pad, h = Int(e.bounds.height) + 2 * pad
            // CoreGraphics origin is bottom-left; the cell's top row in memory is `py`.
            var glyph = e.glyph
            var position = CGPoint(x: CGFloat(px + pad) - e.bounds.minX,
                                   y: CGFloat(height - py - h + pad) - e.bounds.minY)
            CTFontDrawGlyphs(e.font, &glyph, &position, 1, context)
            table[e.character] = GlyphAtlas.Glyph(
                advance: Float(e.advance),
                offset: SIMD2(Float(e.bounds.minX) - Float(pad), -Float(e.bounds.maxY) - Float(pad)),
                size: SIMD2(Float(w), Float(h)),
                uv: SIMD4(Float(px) / Float(width), Float(py) / Float(height),
                          Float(px + w) / Float(width), Float(py + h) / Float(height)))
        }
        guard let data = context.data else { throw RenderError.resource("glyph bitmap") }
        let pixels = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height))
        return GlyphAtlas.Raster(
            style: style, scale: scale,
            ascent: Float(CTFontGetAscent(font)), descent: Float(CTFontGetDescent(font)),
            lineHeight: Float(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)),
            glyphs: table, fallback: table["?"] ?? GlyphAtlas.Glyph(advance: Float(6 * scale), offset: .zero, size: .zero, uv: .zero),
            width: width, height: height, pixels: pixels)
    }
}
