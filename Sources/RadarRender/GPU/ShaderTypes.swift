import simd

// Swift mirrors of Shaders/ShaderTypes.h. Every member is a 16-byte SIMD4 so the layouts match the
// Metal structs member for member; ShaderLayoutTests checks sizes and offsets.

struct FrameUniforms {
    var screen: SIMD4<Float>
}

struct ScaleUniforms {
    var axis: SIMD4<Float>
    var modes: SIMD4<Int32>
    var below: SIMD4<Float>
    var above: SIMD4<Float>
    var misc: SIMD4<Float>
}

struct PPIUniforms {
    var cameraInRadar: SIMD4<Float>
    var rotation0: SIMD4<Float>
    var rotation1: SIMD4<Float>
    var rotation2: SIMD4<Float>
    var projection: SIMD4<Float>
    var beam: SIMD4<Float>
    var grid: SIMD4<Float>
    var encoding: SIMD4<Float>
    var flags: SIMD4<Int32>
    var undetectColor: SIMD4<Float>
    var nodataColor: SIMD4<Float>
    var hatchColor: SIMD4<Float>
    var hatch: SIMD4<Float>
    var scale: ScaleUniforms
    var foldedColor: SIMD4<Float>
}

struct ProductGridUniforms {
    var cameraInRadar: SIMD4<Float>
    var rotation0: SIMD4<Float>
    var rotation1: SIMD4<Float>
    var rotation2: SIMD4<Float>
    var projection: SIMD4<Float>
    var grid: SIMD4<Float>
    var size: SIMD4<Int32>
    var style: SIMD4<Float>
    var background: SIMD4<Float>
    var scale: ScaleUniforms
}

struct GeoCameraUniforms {
    var centreHi: SIMD4<Float>
    var centreLo: SIMD4<Float>
    var east: SIMD4<Float>
    var north: SIMD4<Float>
    var up: SIMD4<Float>
    var projection: SIMD4<Float>
}

struct LineStyleUniforms {
    var color: SIMD4<Float>
    var casingColor: SIMD4<Float>
    var widths: SIMD4<Float>
}

struct GeoVertex {
    var hi: SIMD4<Float>
    var lo: SIMD4<Float>

    /// `startsSegment` is false for the last vertex of a strip.
    init(unitVector v: SIMD3<Double>, startsSegment: Bool) {
        let (hi, lo) = splitDouble(v)
        self.hi = SIMD4(hi, startsSegment ? 1 : 0)
        self.lo = SIMD4(lo, 0)
    }
}

struct RectInstance {
    var rect: SIMD4<Float>
    var color: SIMD4<Float>
}

struct GlyphInstance {
    var rect: SIMD4<Float>
    var uv: SIMD4<Float>
    var color: SIMD4<Float>
    var halo: SIMD4<Float>
}

struct ColorBarUniforms {
    var rect: SIMD4<Float>
    var scale: ScaleUniforms
}

/// Expected Metal sizes (bytes) of each shared struct; tests compare against `MemoryLayout`.
enum ShaderLayout {
    static let expectedSizes: [(name: String, swift: Int, metal: Int)] = [
        ("FrameUniforms", MemoryLayout<FrameUniforms>.stride, 16),
        ("ScaleUniforms", MemoryLayout<ScaleUniforms>.stride, 80),
        ("PPIUniforms", MemoryLayout<PPIUniforms>.stride, 14 * 16 + 80),
        ("GeoCameraUniforms", MemoryLayout<GeoCameraUniforms>.stride, 96),
        ("ProductGridUniforms", MemoryLayout<ProductGridUniforms>.stride, 9 * 16 + 80),
        ("LineStyle", MemoryLayout<LineStyleUniforms>.stride, 48),
        ("GeoVertex", MemoryLayout<GeoVertex>.stride, 32),
        ("RectInstance", MemoryLayout<RectInstance>.stride, 32),
        ("GlyphInstance", MemoryLayout<GlyphInstance>.stride, 64),
        ("ColorBarUniforms", MemoryLayout<ColorBarUniforms>.stride, 96),
    ]
}

extension ScaleUniforms {
    init(scale: ColorScale, paletteRow: Int) {
        let t0 = scale.transform.apply(scale.range.lowerBound)
        let t1 = scale.transform.apply(scale.range.upperBound)
        let span = t1 - t0
        axis = SIMD4(Float(t0), Float(span != 0 ? 1 / span : 0), Float(paletteRow), Float(scale.lut.count))
        modes = SIMD4(scale.interpolation.rawValue, scale.transform.rawValue, scale.isCyclic ? 1 : 0, 0)
        below = scale.below.floats
        above = scale.above.floats
        misc = SIMD4(Float(1 - ValueTransform.oneMinusLogCeiling), 0, 0, 0)
    }
}

extension RGBA8 {
    var simd: SIMD4<Float> { floats }
}
