import Foundation
import Metal
import Testing
@testable import RadarRender

/// The glyph atlases' CoreText work: once per process for each style and scale, one request at a time, atlases
/// shared between renderers, and an error instead of an endless wait when the font registry does not answer.
struct GlyphFontsTests {
    final class Collected: @unchecked Sendable {
        let lock = NSLock()
        var atlases: [GlyphAtlas] = []
        var failures: [String] = []
    }

    /// 50 renderers made at once (their label and title atlases) ask CoreText exactly what one renderer asks, and
    /// all of them get the same two atlases.
    @Test func renderersMadeAtOnceShareTheirAtlases() throws {
        guard let context = PPIRenderTests.context else { return }
        let device = context.device
        let alone = GlyphFonts(limit: .seconds(600))
        let label = try alone.atlas(device: device, style: .label, scale: 2, extraCharacters: [])
        _ = try alone.atlas(device: device, style: .title, scale: 2, extraCharacters: [])
        let oneRenderer = alone.fontCallCount
        #expect(oneRenderer >= 4, "the UI font and its copy with tabular digits, per style")

        let fonts = GlyphFonts(limit: .seconds(600))
        let collected = Collected()
        DispatchQueue.concurrentPerform(iterations: 50) { _ in
            do {
                let atlases = [try fonts.atlas(device: device, style: .label, scale: 2, extraCharacters: []),
                               try fonts.atlas(device: device, style: .title, scale: 2, extraCharacters: [])]
                collected.lock.withLock { collected.atlases += atlases }  // kept, like 50 open renderers
            } catch {
                collected.lock.withLock { collected.failures.append("\(error)") }
            }
        }
        #expect(collected.failures.isEmpty, "\(collected.failures)")
        #expect(Set(collected.atlases.map(ObjectIdentifier.init)).count == 2)
        #expect(fonts.fontCallCount == oneRenderer, "made once, however many renderers ask at the same time")

        // The same glyphs as an atlas made alone.
        let shared = try #require(collected.atlases.first { $0.style == .label })
        for c in GlyphAtlas.baseCharacters {
            #expect(shared.hasGlyph(c) == label.hasGlyph(c))
            #expect(shared.glyph(for: c).uv == label.glyph(for: c).uv && shared.glyph(for: c).advance == label.glyph(for: c).advance)
        }

        // Base characters given as extra ones are the same atlas; new ones, or another scale, are another.
        let again = try fonts.atlas(device: device, style: .label, scale: 2, extraCharacters: ["a", "ä"])
        #expect(again === shared)
        let calls = fonts.fontCallCount
        let named = try fonts.atlas(device: device, style: .label, scale: 2, extraCharacters: ["ŋ", "ǩ", "ḿ"])
        #expect(named !== shared && named.hasGlyph("ḿ"))
        #expect(fonts.fontCallCount == calls, "a character outside the base set is looked up in the UI font only")
        let finer = try fonts.atlas(device: device, style: .label, scale: 1, extraCharacters: [])
        #expect(finer !== shared && finer.scale == 1)
        #expect(fonts.fontCallCount > calls, "another scale is another font")
    }

    /// When CoreText does not come back (fontd not answering), making an atlas fails with an error naming the stuck
    /// request after `limit`, later callers fail at once while it runs, and it works again once the request ends.
    @Test func aFontRegistryThatDoesNotAnswerIsAnErrorNotAHang() throws {
        guard let context = PPIRenderTests.context else { return }
        let fonts = GlyphFonts(limit: .milliseconds(200))
        let release = DispatchSemaphore(value: 0)
        fonts.occupy("a lookup fontd does not answer", until: release)
        for _ in 0..<2 {
            do {
                _ = try fonts.atlas(device: context.device, style: .label, scale: 2, extraCharacters: [])
                Issue.record("made an atlas while the queue was stuck")
            } catch {
                #expect("\(error)".contains("a lookup fontd does not answer"), "\(error)")
                #expect("\(error)".contains("fontd"))
            }
        }
        release.signal()
        fonts.limit = .seconds(600)
        let atlas = try fonts.atlas(device: context.device, style: .label, scale: 2, extraCharacters: [])
        #expect(atlas.hasGlyph("✓"))
    }
}
