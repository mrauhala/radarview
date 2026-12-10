import Metal
import simd

// Swift mirrors of Shaders/VolumeTypes.h. Every member is a 16-byte SIMD4 so the layouts match the Metal
// structs member for member; VolumeLayoutTests checks them against the compiled shaders' reflection.

struct VolumeSweepEntryGPU {
    var elevation: SIMD4<Float>
    var edges: SIMD4<Float>
    var range: SIMD4<Float>
    var grid: SIMD4<Float>
    var index: SIMD4<Int32>
}

struct VolumeBandGPU {
    var limits: SIMD4<Float>
    var entries0: SIMD4<UInt32>
    var entries1: SIMD4<UInt32>
    /// Eight `float4` of elevations (rad), unused slots 1e9.
    var elevations: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

/// Header of `VolumeTable`; the entry and band arrays follow at fixed offsets.
struct VolumeTableHeaderGPU {
    var earth: SIMD4<Float>
    var beam: SIMD4<Float>
    var counts: SIMD4<Int32>
    var reserved: SIMD4<Float>
}

enum VolumeTableLayout {
    static let maxSweeps = 32
    static let maxBands = 66
    static let entriesOffset = MemoryLayout<VolumeTableHeaderGPU>.stride
    static let bandsOffset = entriesOffset + maxSweeps * MemoryLayout<VolumeSweepEntryGPU>.stride
    static let rangeCells = 1024
    static let rangeCellsOffset = bandsOffset + maxBands * MemoryLayout<VolumeBandGPU>.stride
    static let byteCount = rangeCellsOffset + rangeCells
    /// `VolumeTextures`: `maxSweeps` plane buffer addresses, `maxSweeps` LUT IDs, then the low-confidence dimming:
    /// `maxSweeps` companion plane addresses and `maxSweeps` UInt32 thresholds (codes).
    static let lutsOffset = maxSweeps * MemoryLayout<UInt64>.stride
    static let dimPlanesOffset = lutsOffset + maxSweeps * MemoryLayout<MTLResourceID>.stride
    static let dimBelowOffset = dimPlanesOffset + maxSweeps * MemoryLayout<UInt64>.stride
    static let argumentByteCount = dimBelowOffset + maxSweeps * MemoryLayout<UInt32>.stride
}

struct VolumeStyleUniforms {
    var undetectColor: SIMD4<Float>
    var nodataColor: SIMD4<Float>
    var hatchColor: SIMD4<Float>
    var gapColor: SIMD4<Float>
    var outsideColor: SIMD4<Float>
    var pseudoColor: SIMD4<Float>
    var hatch: SIMD4<Float>
    var scale: ScaleUniforms
    var foldedColor: SIMD4<Float>
}

struct SectionSegmentGPU {
    var a: SIMD4<Float>
    var b: SIMD4<Float>
    var pole: SIMD4<Float>
}

struct SectionUniforms {
    var rect: SIMD4<Float>
    var target: SIMD4<Float>
    var axes: SIMD4<Float>
    var slab: SIMD4<Float>
    var grid: SIMD4<Float>
    var gridColor: SIMD4<Float>
    var beamLineColor: SIMD4<Float>
    var referenceAltitudes: SIMD4<Float>
    var referenceColor0: SIMD4<Float>
    var referenceColor1: SIMD4<Float>
    var referenceColor2: SIMD4<Float>
    var referenceColor3: SIMD4<Float>
    var radarMarker: SIMD4<Float>
    var radarColor: SIMD4<Float>
    var style: VolumeStyleUniforms
}

struct PlanUniforms {
    var rect: SIMD4<Float>
    var target: SIMD4<Float>
    var cameraInRadar: SIMD4<Float>
    var rotation0: SIMD4<Float>
    var rotation1: SIMD4<Float>
    var rotation2: SIMD4<Float>
    var projection: SIMD4<Float>
    var layer: SIMD4<Float>
    var options: SIMD4<Int32>
    var style: VolumeStyleUniforms
}

struct ProjectionUniforms {
    var centre: SIMD4<Float>
    var axisU: SIMD4<Float>
    var axisV: SIMD4<Float>
    var cells: SIMD4<Float>
    var heights: SIMD4<Float>
}

struct PanelUniforms {
    var rect: SIMD4<Float>
    var target: SIMD4<Float>
    var window: SIMD4<Float>
    var grid: SIMD4<Float>
    var gridColor: SIMD4<Float>
    var style: VolumeStyleUniforms
}

/// Expected Metal sizes (bytes) of the volume structs; tests compare them with `MemoryLayout` and with the
/// pipelines' reflection.
enum VolumeShaderLayout {
    static let expectedSizes: [(name: String, swift: Int, metal: Int)] = [
        ("VolumeSweepEntry", MemoryLayout<VolumeSweepEntryGPU>.stride, 80),
        ("VolumeBand", MemoryLayout<VolumeBandGPU>.stride, 48 + 8 * 16),
        ("VolumeTable", VolumeTableLayout.byteCount, 64 + 32 * 80 + 66 * 176 + 1024),
        ("VolumeStyleUniforms", MemoryLayout<VolumeStyleUniforms>.stride, 8 * 16 + 80),
        ("SectionSegment", MemoryLayout<SectionSegmentGPU>.stride, 48),
        ("SectionUniforms", MemoryLayout<SectionUniforms>.stride, 14 * 16 + 208),
        ("PlanUniforms", MemoryLayout<PlanUniforms>.stride, 9 * 16 + 208),
        ("ProjectionUniforms", MemoryLayout<ProjectionUniforms>.stride, 80),
        ("PanelUniforms", MemoryLayout<PanelUniforms>.stride, 5 * 16 + 208),
    ]
}
