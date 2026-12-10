// Vertical section: per-pixel native sampling of the volume along a polyline ground path.
// x = distance along the path, y = altitude above mean sea level. Optional thick slab: up to 16 samples
// across the path (plus the centre line) combined with max / mean / min. Grid, beam-centre lines, reference
// altitudes and the radar marker are drawn procedurally in the same pass.
// Buffers: vertex 0 = SectionUniforms; fragment 0 = SectionUniforms, 1 = VolumeTable, 2 = VolumeTextures,
// 3 = segments.
#include <metal_stdlib>
#include "VolumeSampling.h"
using namespace metal;

vertex VolumeQuadOut sectionVertex(uint vid [[vertex_id]], constant SectionUniforms& u [[buffer(0)]]) {
    VolumeQuadOut out;
    out.position = volumeQuadCorner(vid, u.rect, u.target);
    return out;
}

static inline float sinAny(float x) { return metal::fabs(x) < 0.5f ? sinSmall(x) : metal::precise::sin(x); }
static inline float cosM1Any(float x) { return metal::fabs(x) < 0.5f ? cosMinusOneSmall(x) : metal::precise::cos(x) - 1.0f; }

static inline VolumeSample outsideSample() {
    VolumeSample s;
    s.value = 0.0f; s.state = kVolOutside; s.entry = -1; s.entry2 = -1; s.weight = 0.0f; s.floored = 0; s.dim = 0.0f;
    return s;
}

struct SectionEval {
    VolumeSample sample;   // combined over the slab (or the centre line alone)
    VolumePoint centre;    // centre-line point (for beam-centre lines)
    int4 bracket;          // the centre point's bracketing entries (beam-centre lines); x, y = −1 when none
    float altitude;        // m MSL
    float distance;        // m along the path
};

/// Thick slab: the centre line plus n offsets at the centres of n equal cells across [−w, w]. While the view
/// moves it is resolved per 2×2 pixel block (one point on a 2× display): the four fragments of a quad share the
/// block centre's samples, each computing every fourth, and combine them with quad shuffles. At rest (flag 2)
/// every pixel evaluates its own, without the blocks' stair steps. Ties go to the lowest sample index (centre
/// line first, then offsets left to right), as in the CPU reference. Low-confidence dimming follows the value
/// shown: max / min, the winning sample's; mean, any sample's (every value is in the mean).
static inline VolumeSample evaluateSlab(float2 px, constant SectionUniforms& u, constant VolumeTable& t,
                                        constant VolumeTextures& tex, constant SectionSegment* segments) {
    const int flags = int(u.slab.w);
    const bool perPixel = (flags & 2) != 0;
    const float2 block = perPixel ? px : metal::floor(px * 0.5f) * 2.0f + 1.0f;
    const int lane = (int(block.x - 1.0f) == int(metal::floor(px.x)) ? 0 : 1)
                   + (int(block.y - 1.0f) == int(metal::floor(px.y)) ? 0 : 2);
    const float d = u.axes.x + (block.x - u.rect.x) * u.axes.y;
    const float h = u.axes.z - (block.y - u.rect.y) * u.axes.w - t.earth.w;
    const int count = int(u.target.z);
    int k = 0;
    for (int i = 1; i < count; ++i) {
        if (segments[i].b.w <= d) { k = i; }
    }
    constant SectionSegment& s = segments[k];
    const float angle = (d - s.b.w) / t.earth.y;
    const float3 p = s.a.xyz * (1.0f + cosM1Any(angle)) + s.b.xyz * sinAny(angle);
    const float3 left = s.pole.xyz;
    const float gamma = groundAngleOf(p);
    const int mode = int(u.target.w);
    const int op = int(u.slab.z);

    // Adaptive: one sample per data cell crossed — the across direction crosses rays (ray width × s) and gates
    // (range step) at rates set by its angle to the radial; never more than the maximum.
    int n = int(u.slab.y);
    if ((flags & 1) != 0) {
        const float3 radial = p * p.z - float3(0.0f, 0.0f, 1.0f);
        const float radialLength = metal::length(radial);
        const float cosA = radialLength > 1.0e-9f ? metal::fabs(metal::dot(left, radial)) / radialLength : 0.0f;
        const float sinA = metal::sqrt(metal::max(0.0f, 1.0f - cosA * cosA));
        const float alongRays = gamma * t.earth.y * t.reserved.x / metal::max(sinA, 1.0e-3f);
        const float alongGates = t.reserved.z / metal::max(cosA, 1.0e-3f);
        const float spacing = metal::max(metal::min(alongRays, alongGates), 50.0f);
        n = metal::clamp(int(metal::ceil(2.0f * u.slab.x / spacing)), 1, int(u.slab.y));
    }
    const int skip = (n & 1) == 1 ? (n >> 1) : -1;          // that cell centre is the centre line
    const int samples = 1 + n - (skip >= 0 ? 1 : 0);

    VolumeAccumulator acc = makeAccumulator();
    int best = 1 << 20;                                     // sample index of acc.value
    int bestFloored = 0;                                    // acc.value leaned on the undetect floor
    int anyFloored = 0;
    float bestDim = 0.0f;                                   // acc.value's low-confidence dimming
    float anyDim = 0.0f;                                    // any value's (the mean's)
    const int first = perPixel ? 0 : lane, stride = perPixel ? 1 : 4;
    for (int i = first; i < samples; i += stride) {
        float3 q = p;
        if (i > 0) {
            const int j = (skip >= 0 && i - 1 >= skip) ? i : i - 1;
            const float offset = u.slab.x * ((2.0f * float(j) + 1.0f) / float(n) - 1.0f);
            const float c = offset / t.earth.y;
            q = p * (1.0f + cosMinusOneSmall(c)) + left * sinSmall(c);
        }
        const float g = i == 0 ? gamma : groundAngleOf(q);
        if (g * t.earth.y > t.beam.z) {
            accumulate(acc, 0.0f, kVolOutside, -1, op);
            continue;
        }
        const VolumeSample sj = sampleVolume(volumePoint(g, q.x, q.y, h, t), mode, t, tex);
        if (sj.state == kVolValue && (acc.count == 0 || (op == kOpMin ? sj.value < acc.value : sj.value > acc.value))) {
            best = i;
            bestFloored = sj.floored;
            bestDim = sj.dim;
        }
        if (sj.state == kVolValue) {
            anyFloored |= sj.floored;
            anyDim = metal::max(anyDim, sj.dim);
        }
        accumulate(acc, sj.value, sj.state, sj.entry, op, sj.dim);
    }
    // Combine the quad's four partial results (uniform branch: the flag is the same for the whole draw).
    for (ushort mask = 1; mask <= 2 && !perPixel; mask <<= 1) {
        const float value = metal::quad_shuffle_xor(acc.value, mask);
        const float sum = metal::quad_shuffle_xor(acc.sum, mask);
        const int otherCount = metal::quad_shuffle_xor(acc.count, mask);
        const int state = metal::quad_shuffle_xor(acc.state, mask);
        const int entry = metal::quad_shuffle_xor(acc.entry, mask);
        const int index = metal::quad_shuffle_xor(best, mask);
        const int otherFloored = metal::quad_shuffle_xor(bestFloored, mask);
        const float otherDim = metal::quad_shuffle_xor(bestDim, mask);
        anyFloored |= metal::quad_shuffle_xor(anyFloored, mask);
        anyDim = metal::max(anyDim, metal::quad_shuffle_xor(anyDim, mask));
        if (otherCount > 0) {
            const bool better = acc.count == 0 || (op == kOpMin ? value < acc.value : value > acc.value)
                                || (value == acc.value && index < best);
            if (better) {
                acc.value = value;
                acc.entry = entry;
                best = index;
                bestFloored = otherFloored;
                bestDim = otherDim;
            }
        }
        acc.sum += sum;
        acc.count += otherCount;
        if (statePriority(state) > statePriority(acc.state)) { acc.state = state; }
    }
    VolumeSample result = finish(acc, op);
    result.floored = op == kOpMean ? anyFloored : bestFloored;
    result.dim = result.state == kVolValue ? (op == kOpMean ? anyDim : bestDim) : 0.0f;
    return result;
}

static inline SectionEval evaluateSection(float2 px, constant SectionUniforms& u, constant VolumeTable& t,
                                          constant VolumeTextures& tex, constant SectionSegment* segments) {
    SectionEval out;
    const float d = u.axes.x + (px.x - u.rect.x) * u.axes.y;
    const float altitude = u.axes.z - (px.y - u.rect.y) * u.axes.w;
    const float h = altitude - t.earth.w;
    out.altitude = altitude;
    out.distance = d;

    // Segment containing d (first / last beyond the ends).
    const int count = int(u.target.z);
    int k = 0;
    for (int i = 1; i < count; ++i) {
        if (segments[i].b.w <= d) { k = i; }
    }
    constant SectionSegment& s = segments[k];
    const float angle = (d - s.b.w) / t.earth.y;
    const float3 p = s.a.xyz * (1.0f + cosM1Any(angle)) + s.b.xyz * sinAny(angle);

    const int mode = int(u.target.w);
    const float gamma = groundAngleOf(p);
    out.centre = volumePoint(gamma, p.x, p.y, h, t);
    const bool reach = gamma * t.earth.y <= t.beam.z;
    const int op = int(u.slab.z);
    const bool slab = op != kOpNone && u.slab.x > 0.0f;
    // The bracket serves the centre sample and the beam-centre lines (a slab needs it only for the lines).
    out.bracket = reach && (!slab || u.beamLineColor.a > 0.0f) ? bracket(out.centre, t) : int4(-1, -1, 0, 0);
    if (!slab) {
        out.sample = reach ? sampleBracketed(out.centre, out.bracket, mode, t, tex) : outsideSample();
        return out;
    }
    out.sample = evaluateSlab(px, u, t, tex, segments);
    return out;
}

/// Coverage (0…1) of a line of half width `halfWidth` px at pixel distance `distance`.
static inline float lineCoverage(float distance, float halfWidth) {
    return metal::saturate(halfWidth + 0.5f - distance);
}

fragment float4 sectionFragment(VolumeQuadOut in [[stage_in]],
                                constant SectionUniforms& u [[buffer(0)]],
                                constant VolumeTable& t [[buffer(1)]],
                                constant VolumeTextures& tex [[buffer(2)]],
                                constant SectionSegment* segments [[buffer(3)]],
                                texture2d<float> palette [[texture(0)]]) {
    const float2 px = in.position.xy;
    const SectionEval e = evaluateSection(px, u, t, tex, segments);
    const float dTheta = metal::max(metal::fwidth(e.centre.theta), 1.0e-9f);
    float3 c = volumeColour(e.sample, false, px, u.style, palette).rgb;

    // Grid: path distance and altitude multiples.
    if (u.gridColor.a > 0.0f) {
        const float fd = e.distance / u.grid.x;
        const float dd = metal::fabs(fd - metal::rint(fd)) * u.grid.x / u.axes.y;
        const float fa = e.altitude / u.grid.y;
        const float da = metal::fabs(fa - metal::rint(fa)) * u.grid.y / u.axes.w;
        const float a = metal::max(lineCoverage(dd, u.grid.z), lineCoverage(da, u.grid.z)) * u.gridColor.a;
        c = metal::mix(c, u.gridColor.rgb, a);
    }

    // Beam-centre lines of the two sweeps bracketing this point (the bracket the sample already found).
    if (u.beamLineColor.a > 0.0f) {
        for (int i = 0; i < 2; ++i) {
            const int k = i == 0 ? e.bracket.x : e.bracket.y;
            if (k < 0) { continue; }
            const float dist = metal::fabs(e.centre.theta - t.entries[k].elevation.x) / dTheta;
            c = metal::mix(c, u.beamLineColor.rgb, lineCoverage(dist, u.grid.w) * u.beamLineColor.a);
        }
    }

    // Reference altitudes (e.g. 0 °C).
    const float4 refDist = metal::fabs(e.altitude - u.referenceAltitudes) / u.axes.w;
    if (metal::any(refDist < 1.5f)) {
        for (int i = 0; i < 4; ++i) {
            c = metal::mix(c, u.referenceColors[i].rgb, lineCoverage(refDist[i], 1.0f) * u.referenceColors[i].a);
        }
    }

    // Radar marker: a small upward triangle with its apex at the antenna, and a dotted vertical line.
    if (u.radarMarker.z > 0.0f) {
        const float2 m = u.radarMarker.xy;
        const float dy = px.y - m.y;
        const float dx = metal::fabs(px.x - m.x);
        float a = 0.0f;
        if (dy >= 0.0f && dy <= u.radarMarker.w && dx <= dy * 0.6f + 0.5f) { a = 1.0f; }
        if (dy < 0.0f && dx < 0.75f && metal::fmod(px.y, 6.0f) < 3.0f) { a = metal::max(a, 0.6f); }
        c = metal::mix(c, u.radarColor.rgb, a * u.radarMarker.z * u.radarColor.a);
    }
    return float4(c, 1.0f);
}

/// Test/debug output: the raw combined sample per pixel (see debugOutput).
fragment float4 sectionDebugFragment(VolumeQuadOut in [[stage_in]],
                                     constant SectionUniforms& u [[buffer(0)]],
                                     constant VolumeTable& t [[buffer(1)]],
                                     constant VolumeTextures& tex [[buffer(2)]],
                                     constant SectionSegment* segments [[buffer(3)]]) {
    return debugOutput(evaluateSection(in.position.xy, u, t, tex, segments).sample);
}
