import Metal
import simd

// Swift mirrors of Shaders/CompositeTypes.h (every member 16 bytes, as in VolumeShaderTypes.swift).

struct CompositeRadarPointersGPU {
    var table: UInt64
    var textures: UInt64
}

struct CompositeRadarFrameGPU {
    var origin: SIMD4<Float>
    var rotation0: SIMD4<Float>
    var rotation1: SIMD4<Float>
    var rotation2: SIMD4<Float>
    var info: SIMD4<Float>
    var extra: SIMD4<Float>

    static let zero = CompositeRadarFrameGPU(origin: .zero, rotation0: .zero, rotation1: .zero, rotation2: .zero, info: .zero,
                                             extra: .zero)
}

typealias CompositeRadarFramesGPU = (
    CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU,
    CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU,
    CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU,
    CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU, CompositeRadarFrameGPU)

enum CompositeFrames {
    static let empty: CompositeRadarFramesGPU = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero,
                                                 .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)

    static func set(_ frames: inout CompositeRadarFramesGPU, _ index: Int, _ frame: CompositeRadarFrameGPU) {
        precondition(index >= 0 && index < CompositeLayer.maxMembers)
        withUnsafeMutableBytes(of: &frames) { raw in
            raw.bindMemory(to: CompositeRadarFrameGPU.self)[index] = frame
        }
    }

    static func get(_ frames: CompositeRadarFramesGPU, _ index: Int) -> CompositeRadarFrameGPU {
        withUnsafeBytes(of: frames) { $0.bindMemory(to: CompositeRadarFrameGPU.self)[index] }
    }
}

struct CompositeParametersGPU {
    var counts: SIMD4<Int32>
    var pair: SIMD4<Int32>
    var weighting: SIMD4<Float>
    var layer: SIMD4<Float>
    var options: SIMD4<Int32>
}

struct CompositePlanUniforms {
    var plan: PlanUniforms
    var params: CompositeParametersGPU
    var radars: CompositeRadarFramesGPU
}

struct CompositeSectionUniforms {
    var section: SectionUniforms
    var params: CompositeParametersGPU
    var radars: CompositeRadarFramesGPU
}

struct CompositeBrickUniforms {
    var params: CompositeParametersGPU
    var radars: CompositeRadarFramesGPU
}

enum CompositeShaderLayout {
    static let expectedSizes: [(name: String, swift: Int, metal: Int)] = [
        ("CompositeRadarPointers", MemoryLayout<CompositeRadarPointersGPU>.stride, 16),
        ("CompositeRadarFrame", MemoryLayout<CompositeRadarFrameGPU>.stride, 96),
        ("CompositeParameters", MemoryLayout<CompositeParametersGPU>.stride, 80),
        ("CompositePlanUniforms", MemoryLayout<CompositePlanUniforms>.stride, (9 * 16 + 208) + 80 + 16 * 96),
        ("CompositeSectionUniforms", MemoryLayout<CompositeSectionUniforms>.stride, (14 * 16 + 208) + 80 + 16 * 96),
        ("CompositeBrickUniforms", MemoryLayout<CompositeBrickUniforms>.stride, 80 + 16 * 96),
    ]
}
