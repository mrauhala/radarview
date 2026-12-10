import Metal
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
        #expect(MemoryLayout<ProductGridUniforms>.offset(of: \.size) == 96)
        #expect(MemoryLayout<ProductGridUniforms>.offset(of: \.scale) == 144)
    }

    /// The product-grid shader's reflection agrees with the Swift mirror.
    @Test func productGridUniformsMatchTheShader() throws {
        let context = try #require(PPIRenderTests.context)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = context.library.makeFunction(name: "productGridVertex")
        d.fragmentFunction = context.library.makeFunction(name: "productGridFragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        let (_, reflection) = try context.device.makeRenderPipelineState(descriptor: d, options: [.bindingInfo, .bufferTypeInfo])
        let bindings = try #require(reflection).fragmentBindings
        let binding = try #require(bindings.first { $0.type == .buffer && $0.index == 0 } as? MTLBufferBinding)
        #expect(binding.bufferDataSize == MemoryLayout<ProductGridUniforms>.stride)
        let s = try #require(binding.bufferStructType)
        let offsets = Dictionary(uniqueKeysWithValues: s.members.map { ($0.name, $0.offset) })
        #expect(offsets["grid"] == MemoryLayout<ProductGridUniforms>.offset(of: \.grid))
        #expect(offsets["size"] == MemoryLayout<ProductGridUniforms>.offset(of: \.size))
        #expect(offsets["style"] == MemoryLayout<ProductGridUniforms>.offset(of: \.style))
        #expect(offsets["background"] == MemoryLayout<ProductGridUniforms>.offset(of: \.background))
        #expect(offsets["scale"] == MemoryLayout<ProductGridUniforms>.offset(of: \.scale))
    }
}
