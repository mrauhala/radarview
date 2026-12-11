import Foundation
import Testing
@testable import RadarRender

/// The title strip's text: every character the UI and the site and place names use has a glyph (no "?"), and a
/// narrow viewport never loses its letter.
struct TitleStripTests {
    /// Characters drawn in titles, tags, notes and labels: units and symbols, Finnish and Swedish letters, Latin
    /// diacritics (Czech, Slovak, Romanian site names), Northern, Inari and Skolt Sámi.
    static let required = "≥≤≈°±×·–−→←↑↓⇧⌥⌘⌃µ²³⁻¹₁₀ρφΔσθλ…äöåÄÖÅéèüßžšŽŠčČňřěůýçøæðþșțȘȚáđŋŧÁĐŊŦâõǥǧǩǯʒ✓●▶"

    @Test(.requiresMetal)
    func everyUICharacterHasAGlyph() throws {
        let context = try #require(PPIRenderTests.context)
        for style in [TextStyle.title, .label] {
            let atlas = try GlyphAtlas(device: context.device, style: style, scale: 2)
            let missing = Self.required.filter { !atlas.hasGlyph($0) }
            #expect(missing.isEmpty, "\(style): no glyph for \(String(missing))")
        }
        #expect(Self.required.allSatisfy { GlyphAtlas.baseCharacters.contains($0) })
    }

    @Test(.requiresMetal)
    func narrowTitleKeepsTheViewportLetter() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let title = "B  VRADDH · fikuo · 0.5° · 250 m · 120 km"
        #expect(Renderer.titleKeep(title) == 1)
        #expect(Renderer.titleKeep("DBZH 0.5°") == 4)
        // Room for a little more than the letter: "B…" or "B".
        let tight = renderer.shortened(title, toWidth: 12, keeping: Renderer.titleKeep(title))
        let full = renderer.shortened(title, toWidth: 10_000, keeping: 1)
        #expect(tight.width > 0 && tight.width < full.width)
        // No room at all: still the letter (past the width), never an empty title.
        let none = renderer.shortened(title, toWidth: 0, keeping: Renderer.titleKeep(title))
        let letter = renderer.shortened("B", toWidth: 10_000)
        #expect(none.width == letter.width && none.width > 0)
        // Without a protected prefix the old behaviour: empty when nothing fits.
        #expect(renderer.shortened(title, toWidth: 0).width == 0)
    }
}
