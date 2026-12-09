import Testing
@testable import RadarRender

@Suite struct ShaderLayoutTests {
    @Test func structSizesMatchMetal() {
        for entry in ShaderLayout.expectedSizes {
            #expect(entry.swift == entry.metal, "\(entry.name): Swift \(entry.swift) bytes, Metal \(entry.metal)")
        }
    }

    @Test func memberOffsetsAreSixteenByteSlots() {
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.cameraInRadar) == 0)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.projection) == 64)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.encoding) == 112)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.flags) == 128)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.hatch) == 192)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.scale) == 208)
        #expect(MemoryLayout<PPIUniforms>.offset(of: \.foldedColor) == 288)
        #expect(MemoryLayout<ScaleUniforms>.offset(of: \.modes) == 16)
        #expect(MemoryLayout<ScaleUniforms>.offset(of: \.misc) == 64)
        #expect(MemoryLayout<ColorBarUniforms>.offset(of: \.scale) == 16)
        #expect(MemoryLayout<GlyphInstance>.offset(of: \.halo) == 48)
        #expect(MemoryLayout<GeoVertex>.offset(of: \.lo) == 16)
    }
}
