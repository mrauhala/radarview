// Multi-radar composites drawn natively: every pixel (or voxel) samples each radar's own volume through its
// sweep table and combines the samples (CompositeSampling.h). No intermediate Cartesian grid in 2D.
//
// Plan views: buffer 0 = CompositePlanUniforms (vertex + fragment), fragment buffer 1 = CompositeRadarPointers[].
// Sections: buffer 0 = CompositeSectionUniforms, fragment 1 = pointers, 3 = SectionSegment[] (session frame).
// Bricks: buffer 0 = BrickUniforms, 1 = CompositeBrickUniforms, 2 = pointers (session AEQD around the centre).
#include <metal_stdlib>
#include "CompositeSampling.h"
#include "Volume3DTypes.h"
using namespace metal;

// MARK: Plan views

vertex VolumeQuadOut compositePlanVertex(uint vid [[vertex_id]], constant CompositePlanUniforms& u [[buffer(0)]]) {
    VolumeQuadOut out;
    out.position = volumeQuadCorner(vid, u.plan.rect, u.plan.target);
    return out;
}

static inline CompositeResult evaluateCompositePlan(float2 px, constant CompositePlanUniforms& u,
                                                    constant CompositeRadarPointers* radars) {
    const float3 d = cameraPixelOffset(px, u.plan.projection);
    CompositeAccumulator acc = makeCompositeAccumulator();
    const int n = metal::min(u.params.counts.x, kCompositeMaxRadars);
    const int product = u.params.pair.z;
    for (int i = 0; i < n; ++i) {
        constant CompositeRadarFrame& f = u.radars[i];
        float tt;
        const float3 p = offsetToRadarFrame(d, f, tt);
        if (tt < 0.0f) { continue; }
        const float gamma = atanSmall(tt);
        // The radar's reach (the table's own test; the table is not touched for radars out of range).
        if (gamma * kEarthRadius > f.info.y) { continue; }
        constant VolumeTable& t = *radars[i].table;
        constant VolumeTextures& tex = *radars[i].textures;
        PlanProductParameters q;
        q.layer = float4(f.extra.x, f.extra.y, u.params.layer.z, u.params.layer.w);
        q.options = u.params.options;
        q.mode = u.params.pair.w;
        compositeAdd(acc, compositePlanContribution(gamma, p.xy, product, q, t, tex), i, f, u.params);
    }
    return compositeFinish(acc, u.params);
}

fragment float4 compositePlanFragment(VolumeQuadOut in [[stage_in]], constant CompositePlanUniforms& u [[buffer(0)]],
                                      constant CompositeRadarPointers* radars [[buffer(1)]],
                                      texture2d<float> palette [[texture(0)]]) {
    const CompositeResult r = evaluateCompositePlan(in.position.xy, u, radars);
    if (!r.covered || r.sample.state == kVolOutside) { discard_fragment(); }
    return volumeColour(r.sample, r.pseudo, in.position.xy, u.plan.style, palette);
}

/// Test/debug output: (value, state (+8 pseudo), source radar, radars measuring); uncovered (−1, 0, −1, 0).
fragment float4 compositePlanDebugFragment(VolumeQuadOut in [[stage_in]], constant CompositePlanUniforms& u [[buffer(0)]],
                                           constant CompositeRadarPointers* radars [[buffer(1)]]) {
    const CompositeResult r = evaluateCompositePlan(in.position.xy, u, radars);
    if (!r.covered) { return float4(-1.0f, 0.0f, -1.0f, 0.0f); }
    return float4(r.sample.value, float(r.sample.state) + (r.pseudo ? 8.0f : 0.0f), float(r.source), float(r.measured));
}

// MARK: Sections

vertex VolumeQuadOut compositeSectionVertex(uint vid [[vertex_id]], constant CompositeSectionUniforms& u [[buffer(0)]]) {
    VolumeQuadOut out;
    out.position = volumeQuadCorner(vid, u.section.rect, u.section.target);
    return out;
}

static inline float sinAnyC(float x) { return metal::fabs(x) < 0.5f ? sinSmall(x) : metal::precise::sin(x); }
static inline float cosM1AnyC(float x) { return metal::fabs(x) < 0.5f ? cosMinusOneSmall(x) : metal::precise::cos(x) - 1.0f; }

/// The point under a section pixel, combined. `altitude` (m MSL) and `distance` (m along the path) out.
static inline CompositeResult evaluateCompositeSection(float2 px, constant CompositeSectionUniforms& u,
                                                       constant CompositeRadarPointers* radars,
                                                       constant SectionSegment* segments,
                                                       thread float& altitude, thread float& distance) {
    constant SectionUniforms& s = u.section;
    const float d = s.axes.x + (px.x - s.rect.x) * s.axes.y;
    altitude = s.axes.z - (px.y - s.rect.y) * s.axes.w;
    distance = d;
    const int count = int(s.target.z);
    int k = 0;
    for (int i = 1; i < count; ++i) {
        if (segments[i].b.w <= d) { k = i; }
    }
    constant SectionSegment& g = segments[k];
    const float angle = (d - g.b.w) / kEarthRadius;
    const float3 p = g.a.xyz * (1.0f + cosM1AnyC(angle)) + g.b.xyz * sinAnyC(angle);   // session frame

    CompositeAccumulator acc = makeCompositeAccumulator();
    const int n = metal::min(u.params.counts.x, kCompositeMaxRadars);
    for (int i = 0; i < n; ++i) {
        constant CompositeRadarFrame& f = u.radars[i];
        const float3 q = f.rotation0.xyz * p.x + f.rotation1.xyz * p.y + f.rotation2.xyz * p.z;
        const float gamma = groundAngleOf(q);
        if (gamma * kEarthRadius > f.info.y) { continue; }
        constant VolumeTable& t = *radars[i].table;
        constant VolumeTextures& tex = *radars[i].textures;
        compositeAdd(acc, compositePointContribution(gamma, q.xy, altitude - t.earth.w, u.params.pair.w, t, tex), i, f, u.params);
    }
    return compositeFinish(acc, u.params);
}

static inline float compositeLineCoverage(float distance, float halfWidth) {
    return metal::saturate(halfWidth + 0.5f - distance);
}

fragment float4 compositeSectionFragment(VolumeQuadOut in [[stage_in]], constant CompositeSectionUniforms& u [[buffer(0)]],
                                         constant CompositeRadarPointers* radars [[buffer(1)]],
                                         constant SectionSegment* segments [[buffer(3)]],
                                         texture2d<float> palette [[texture(0)]]) {
    const float2 px = in.position.xy;
    float altitude, distance;
    const CompositeResult r = evaluateCompositeSection(px, u, radars, segments, altitude, distance);
    constant SectionUniforms& s = u.section;
    VolumeSample sample = r.sample;
    if (!r.covered) { sample.state = kVolOutside; }
    float3 c = volumeColour(sample, r.pseudo, px, s.style, palette).rgb;

    if (s.gridColor.a > 0.0f) {
        const float fd = distance / s.grid.x;
        const float dd = metal::fabs(fd - metal::rint(fd)) * s.grid.x / s.axes.y;
        const float fa = altitude / s.grid.y;
        const float da = metal::fabs(fa - metal::rint(fa)) * s.grid.y / s.axes.w;
        const float a = metal::max(compositeLineCoverage(dd, s.grid.z), compositeLineCoverage(da, s.grid.z)) * s.gridColor.a;
        c = metal::mix(c, s.gridColor.rgb, a);
    }
    const float4 refDist = metal::fabs(altitude - s.referenceAltitudes) / s.axes.w;
    if (metal::any(refDist < 1.5f)) {
        for (int i = 0; i < 4; ++i) {
            c = metal::mix(c, s.referenceColors[i].rgb, compositeLineCoverage(refDist[i], 1.0f) * s.referenceColors[i].a);
        }
    }
    // Every radar near the path: a small upward triangle with its apex at the antenna, and a dotted mast.
    const int n = metal::min(u.params.counts.x, kCompositeMaxRadars);
    for (int i = 0; i < n; ++i) {
        const float4 m = u.radars[i].extra;
        if (m.z <= 0.0f) { continue; }
        const float dy = px.y - m.y;
        const float dx = metal::fabs(px.x - m.x);
        float a = 0.0f;
        if (dy >= 0.0f && dy <= m.w && dx <= dy * 0.6f + 0.5f) { a = 1.0f; }
        if (dy < 0.0f && dx < 0.75f && metal::fmod(px.y, 6.0f) < 3.0f) { a = metal::max(a, 0.6f); }
        c = metal::mix(c, s.radarColor.rgb, a * m.z * s.radarColor.a);
    }
    return float4(c, 1.0f);
}

/// Test/debug output, as compositePlanDebugFragment.
fragment float4 compositeSectionDebugFragment(VolumeQuadOut in [[stage_in]], constant CompositeSectionUniforms& u [[buffer(0)]],
                                              constant CompositeRadarPointers* radars [[buffer(1)]],
                                              constant SectionSegment* segments [[buffer(3)]]) {
    float altitude, distance;
    const CompositeResult r = evaluateCompositeSection(in.position.xy, u, radars, segments, altitude, distance);
    if (!r.covered) { return float4(-1.0f, 0.0f, -1.0f, 0.0f); }
    return float4(r.sample.value, float(r.sample.state) + (r.pseudo ? 8.0f : 0.0f), float(r.source), float(r.measured));
}

// MARK: Bricks

static inline ushort compositeBrickCode(VolumeSample s, constant BrickUniforms& u) {
    switch (s.state) {
    case kVolValue: {
        const float c = clamp(rint((s.value - u.coding.x) * u.coding.y), 0.0f, kBrickValueCodes);
        return ushort(kBrickFirstValue + uint(c));
    }
    case kVolUndetect: return ushort(kBrickUndetect);
    case kVolNodata:
    case kVolNoRay: return ushort(kBrickNodata);
    case kVolGap: return ushort(kBrickGap);
    case kVolAbove: return ushort(kBrickAbove);
    case kVolBelow: return ushort(kBrickBelow);
    default: return ushort(kBrickOutside);
    }
}

/// The combined sample at (east, north) m in the session AEQD and `altitude` m MSL.
static inline CompositeResult compositeBrickSample(float east, float north, float altitude, constant CompositeBrickUniforms& c,
                                                   constant CompositeRadarPointers* radars) {
    const float3 d = aeqdOffset(float2(east, north), 1.0f / kEarthRadius);
    CompositeAccumulator acc = makeCompositeAccumulator();
    const int n = metal::min(c.params.counts.x, kCompositeMaxRadars);
    for (int i = 0; i < n; ++i) {
        constant CompositeRadarFrame& f = c.radars[i];
        float tt;
        const float3 p = offsetToRadarFrame(d, f, tt);
        if (tt < 0.0f) { continue; }
        const float gamma = atanSmall(tt);
        if (gamma * kEarthRadius > f.info.y) { continue; }
        constant VolumeTable& t = *radars[i].table;
        constant VolumeTextures& tex = *radars[i].textures;
        compositeAdd(acc, compositePointContribution(gamma, p.xy, altitude - t.earth.w, c.params.pair.w, t, tex), i, f, c.params);
    }
    return compositeFinish(acc, c.params);
}

kernel void compositeBrickBuildKernel(uint3 tid [[thread_position_in_grid]],
                                      constant BrickUniforms& u [[buffer(0)]],
                                      constant CompositeBrickUniforms& c [[buffer(1)]],
                                      constant CompositeRadarPointers* radars [[buffer(2)]],
                                      texture3d<float, access::write> brick [[texture(0)]],
                                      texture3d<float, access::write> lowConfidence [[texture(1)]]) {
    if (int(tid.x) >= u.dims.x || int(tid.y) >= u.dims.y || int(tid.z) >= u.dims.z) { return; }
    const float3 p = u.origin.xyz + (float3(tid) + 0.5f) * u.spacing.xyz;
    const CompositeResult r = compositeBrickSample(p.x, p.y, p.z, c, radars);
    const ushort code = r.covered ? compositeBrickCode(r.sample, u) : ushort(kBrickOutside);
    brick.write(float4(float(code) / 65535.0f, 0, 0, 0), tid);
    if (u.coding.w > 0.0f) {
        const bool low = r.covered && r.sample.state == kVolValue && r.sample.dim > 0.0f;
        lowConfidence.write(float4(low ? 1.0f : 0.0f, 0, 0, 0), tid);
    }
}

/// Debug: codes and sources at arbitrary points (east, north, altitude), for comparison with the CPU reference.
kernel void compositeBrickProbeKernel(uint tid [[thread_position_in_grid]],
                                      constant BrickUniforms& u [[buffer(0)]],
                                      constant CompositeBrickUniforms& c [[buffer(1)]],
                                      constant CompositeRadarPointers* radars [[buffer(2)]],
                                      const device float4* points [[buffer(3)]],
                                      device uint* codes [[buffer(4)]],
                                      constant uint& count [[buffer(5)]]) {
    if (tid >= count) { return; }
    const float4 p = points[tid];
    const CompositeResult r = compositeBrickSample(p.x, p.y, p.z, c, radars);
    const uint code = r.covered ? compositeBrickCode(r.sample, u) : kBrickOutside;
    codes[tid] = code | (uint(r.source + 1) << 16);
}
