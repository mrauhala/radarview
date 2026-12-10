// The 3D view's brick: the volume resampled with the exact sampler (sampleVolume) at the centres of a
// Cartesian grid in azimuthal-equidistant ground coordinates around the radar and true altitude, plus a
// macro-cell min/max grid for empty-space skipping, its visibility under a transfer function, and the
// column maxima drawn as the ground shadow.
#include <metal_stdlib>
#include "VolumeSampling.h"
#include "Volume3DTypes.h"
using namespace metal;

static inline ushort brickCode(VolumeSample s, constant BrickUniforms& u) {
    switch (s.state) {
    case kVolValue: {
        const float c = clamp(rint((s.value - u.coding.x) * u.coding.y), 0.0f, kBrickValueCodes);
        return ushort(kBrickFirstValue + uint(c));
    }
    case kVolUndetect: return ushort(kBrickUndetect);
    case kVolNodata:
    case kVolRangeFolded:   // left out of 3D views, like nodata
    case kVolNoRay: return ushort(kBrickNodata);
    case kVolGap: return ushort(kBrickGap);
    case kVolAbove: return ushort(kBrickAbove);
    case kVolBelow: return ushort(kBrickBelow);
    default: return ushort(kBrickOutside);
    }
}

/// Exact sample at a voxel centre (east, north in m from the radar; altitude in m MSL), as a brick code; `dim` is
/// the sample's low-confidence dimming (0 none).
static inline ushort brickSample(float east, float north, float altitude, constant BrickUniforms& u,
                                 constant VolumeTable& t, constant VolumeTextures& tex, thread float& dim) {
    dim = 0.0f;
    const float s = sqrt(east * east + north * north);
    if (s > t.beam.z) { return ushort(kBrickOutside); }
    const float gamma = s / t.earth.y;
    const VolumeSample v = sampleVolume(volumePoint(gamma, east, north, altitude - t.earth.w, t), u.dims.w, t, tex);
    dim = v.state == kVolValue ? v.dim : 0.0f;
    return brickCode(v, u);
}

/// The brick; with `coding.w` also the low-confidence brick (1 where the voxel's value came from a gate below the
/// confidence threshold).
kernel void brickBuildKernel(uint3 tid [[thread_position_in_grid]],
                             constant BrickUniforms& u [[buffer(0)]],
                             constant VolumeTable& t [[buffer(1)]],
                             constant VolumeTextures& tex [[buffer(2)]],
                             texture3d<float, access::write> brick [[texture(0)]],
                             texture3d<float, access::write> lowConfidence [[texture(1)]]) {
    if (int(tid.x) >= u.dims.x || int(tid.y) >= u.dims.y || int(tid.z) >= u.dims.z) { return; }
    const float3 p = u.origin.xyz + (float3(tid) + 0.5f) * u.spacing.xyz;
    float dim;
    const ushort code = brickSample(p.x, p.y, p.z, u, t, tex, dim);
    brick.write(float4(float(code) / 65535.0f, 0, 0, 0), tid);
    if (u.coding.w > 0.0f) { lowConfidence.write(float4(dim > 0.0f ? 1.0f : 0.0f, 0, 0, 0), tid); }
}

/// Debug: the codes at arbitrary points (east, north, altitude), for comparison with the CPU reference.
kernel void brickProbeKernel(uint tid [[thread_position_in_grid]],
                             constant BrickUniforms& u [[buffer(0)]],
                             constant VolumeTable& t [[buffer(1)]],
                             constant VolumeTextures& tex [[buffer(2)]],
                             const device float4* points [[buffer(3)]],
                             device uint* codes [[buffer(4)]],
                             constant uint& count [[buffer(5)]]) {
    if (tid >= count) { return; }
    const float4 p = points[tid];
    float dim;
    const ushort code = brickSample(p.x, p.y, p.z, u, t, tex, dim);
    codes[tid] = uint(code) | (dim > 0.0f ? 0x10000u : 0u);
}

static inline uint brickCodeAt(texture3d<float, access::read> brick, int3 v) {
    return uint(rint(brick.read(uint3(v)).r * 65535.0f));
}

/// Per macro cell: (lowest effective code, highest code) over the cell and a one-voxel apron, where state
/// codes count as the first value code (trilinear filtering mixes them in as the value range's floor).
/// (65535, 0) when the cell holds no value.
kernel void brickMacroKernel(uint3 tid [[thread_position_in_grid]],
                             constant MacroUniforms& u [[buffer(0)]],
                             texture3d<float, access::read> brick [[texture(0)]],
                             texture3d<uint, access::write> macro [[texture(1)]]) {
    if (int(tid.x) >= u.cells.x || int(tid.y) >= u.cells.y || int(tid.z) >= u.cells.z) { return; }
    const int n = u.dims.w;
    const int3 lo = max(int3(tid) * n - 1, int3(0));
    const int3 hi = min(int3(tid) * n + n, u.dims.xyz - 1);
    uint low = 65535u, high = 0u;
    bool anyValue = false;
    for (int z = lo.z; z <= hi.z; z++) {
        for (int y = lo.y; y <= hi.y; y++) {
            for (int x = lo.x; x <= hi.x; x++) {
                const uint c = brickCodeAt(brick, int3(x, y, z));
                if (c >= kBrickFirstValue) {
                    anyValue = true;
                    low = min(low, c);
                    high = max(high, c);
                } else {
                    low = min(low, kBrickFirstValue);
                }
            }
        }
    }
    macro.write(anyValue ? uint4(low, high, 0, 0) : uint4(65535u, 0u, 0, 0), tid);
}

/// Normalised colour-axis position of a value (the opacity table spans the colour scale's axis).
static inline float axisPosition(float v, constant ScaleUniforms& s) {
    return (transformValue(v, s) - s.axis.x) * s.axis.y;
}

/// Visibility of each macro cell: 1 when some value in its code range is drawn (opacity > 0, any value, or
/// an isosurface level inside the range).
kernel void brickVisibilityKernel(uint3 tid [[thread_position_in_grid]],
                                  constant MacroUniforms& u [[buffer(0)]],
                                  constant ScaleUniforms& scale [[buffer(1)]],
                                  constant float* opacity [[buffer(2)]],
                                  texture3d<uint, access::read> macro [[texture(0)]],
                                  texture3d<uint, access::write> visible [[texture(1)]]) {
    if (int(tid.x) >= u.cells.x || int(tid.y) >= u.cells.y || int(tid.z) >= u.cells.z) { return; }
    const uint2 range = macro.read(tid).xy;
    uint shown = 0;
    if (range.y >= kBrickFirstValue) {
        const float vLow = u.coding.x + float(range.x - kBrickFirstValue) * u.coding.y;
        const float vHigh = u.coding.x + float(range.y - kBrickFirstValue) * u.coding.y;
        switch (u.cells.w) {
        case 0: {
            // Every table entry the range touches (the axis is monotonic in the value).
            float t0 = axisPosition(vLow, scale), t1 = axisPosition(vHigh, scale);
            if (t0 > t1) { const float s = t0; t0 = t1; t1 = s; }
            const int i0 = int(floor(clamp(t0, 0.0f, 1.0f) * float(kOpacityEntries - 1)));
            const int i1 = int(ceil(clamp(t1, 0.0f, 1.0f) * float(kOpacityEntries - 1)));
            for (int i = i0; i <= i1 && shown == 0; i++) { if (opacity[i] > 0.0f) { shown = 1; } }
            break;
        }
        case 1: shown = 1; break;
        default:
            // Under a mask the field may drop to the bottom of the range anywhere in the cell.
            const float low = u.counts.y != 0 ? u.coding.x : vLow;
            for (int k = 0; k < u.counts.x; k++) {
                if (u.iso[k] >= low && u.iso[k] <= vHigh) { shown = 1; }
            }
            break;
        }
    }
    visible.write(uint4(shown, 0, 0, 0), tid);
}

/// Column maxima (codes) for the ground shadow.
kernel void brickShadowKernel(uint2 tid [[thread_position_in_grid]],
                              constant MacroUniforms& u [[buffer(0)]],
                              texture3d<float, access::read> brick [[texture(0)]],
                              texture2d<float, access::write> shadow [[texture(1)]]) {
    if (int(tid.x) >= u.dims.x || int(tid.y) >= u.dims.y) { return; }
    uint high = 0u;
    for (int z = 0; z < u.dims.z; z++) {
        const uint c = brickCodeAt(brick, int3(int(tid.x), int(tid.y), z));
        if (c >= kBrickFirstValue) { high = max(high, c); }
    }
    shadow.write(float4(float(high) / 65535.0f, 0, 0, 0), tid);
}
