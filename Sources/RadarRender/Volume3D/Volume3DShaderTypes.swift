import Metal
import simd

// Swift mirrors of Shaders/Volume3DTypes.h (16-byte members; Volume3DTests checks sizes and the compiled
// shaders' reflection).

enum BrickCode {
    static let outside: UInt16 = 0
    static let nodata: UInt16 = 1
    static let gap: UInt16 = 2
    static let undetect: UInt16 = 3
    static let above: UInt16 = 4
    static let below: UInt16 = 5
    static let firstValue: UInt16 = 8
    static let valueCodes = 65527.0
    /// Opacity table entries over the colour scale's axis.
    static let opacityEntries = 256
}

struct BrickUniforms {
    var origin: SIMD4<Float>
    var spacing: SIMD4<Float>
    var dims: SIMD4<Int32>
    var coding: SIMD4<Float>
}

struct MacroUniforms {
    var dims: SIMD4<Int32>
    var cells: SIMD4<Int32>
    var coding: SIMD4<Float>
    var iso: SIMD4<Float>
    var counts: SIMD4<Int32>
}

struct MarchUniforms {
    var eye: SIMD4<Float>
    var right: SIMD4<Float>
    var up: SIMD4<Float>
    var forward: SIMD4<Float>
    var boxMin: SIMD4<Float>
    var boxMax: SIMD4<Float>
    var clipMin: SIMD4<Float>
    var clipMax: SIMD4<Float>
    var plane: SIMD4<Float>
    var options: SIMD4<Int32>
    var flags: SIMD4<Int32>
    var coding: SIMD4<Float>
    var fusionCoding: SIMD4<Float>
    var iso: SIMD4<Float>
    var isoAlpha: SIMD4<Float>
    var target: SIMD4<Float>
    var dims: SIMD4<Float>
    var macroDims: SIMD4<Float>
    var light: SIMD4<Float>
    var mask: SIMD4<Float>
    var debug: SIMD4<Int32>
    /// Low-confidence dimming: x = strength on the brick's colours (0 off), y = on the fusion colours.
    var dim: SIMD4<Float> = .zero
    /// What dimmed colours are mixed towards (the background).
    var dimColour: SIMD4<Float> = .zero
}

struct Scene3DUniforms {
    var matrix: simd_float4x4
    var eye: SIMD4<Float>
    var viewport: SIMD4<Float>
    var depth: SIMD4<Float>
    var siteEast: SIMD4<Float>
    var siteNorth: SIMD4<Float>
    var siteUp: SIMD4<Float>
    var footprint: SIMD4<Float>
    /// Fills: straight-alpha colour. Shadow: x = value of the first value code, y = value per code, z = alpha.
    var colour: SIMD4<Float>
    /// Shadow: x, y = lower corner of the brick (m); z, w = 1 / its width and height.
    var shadow: SIMD4<Float>
}

enum Volume3DShaderLayout {
    static let expectedSizes: [(name: String, swift: Int, metal: Int)] = [
        ("BrickUniforms", MemoryLayout<BrickUniforms>.stride, 4 * 16),
        ("MacroUniforms", MemoryLayout<MacroUniforms>.stride, 5 * 16),
        ("MarchUniforms", MemoryLayout<MarchUniforms>.stride, 23 * 16),
        ("Scene3DUniforms", MemoryLayout<Scene3DUniforms>.stride, 64 + 9 * 16),
    ]
}
