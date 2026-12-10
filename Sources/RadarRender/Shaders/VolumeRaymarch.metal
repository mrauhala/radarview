// Ray marching of the 3D view's brick: direct volume rendering (emission–absorption with opacity
// correction), maximum / minimum intensity projection, and up to four isosurfaces (first hit, bisection,
// central-difference shading, optionally coloured by a second quantity or by height). Front to back with
// early termination; macro cells whose values the transfer function does not show are skipped on the same
// sample lattice, so skipping changes nothing in the image. Rays are clipped exactly to the crop box, the
// floor/ceiling and the clip plane; a cut face shows the data at full opacity, like a section.
#include <metal_stdlib>
#include "ColourMapping.h"
#include "Volume3DTypes.h"
using namespace metal;

constexpr sampler kBrickNearest(filter::nearest, address::clamp_to_edge);
constexpr sampler kBrickLinear(filter::linear, address::clamp_to_edge);

struct MarchVertexOut {
    float4 position [[position]];
};

/// One triangle covering the target.
vertex MarchVertexOut marchVertex(uint vid [[vertex_id]]) {
    MarchVertexOut out;
    const float2 p = float2(float((vid << 1u) & 2u), float(vid & 2u)) * 2.0f - 1.0f;
    out.position = float4(p, 0.0f, 1.0f);
    return out;
}

struct MarchOut {
    float4 colour [[color(0)]];   // premultiplied
    float depth [[color(1)]];     // distance to where the ray became half opaque, / far (1 = nothing)
};

static inline float3 safeInverse(float3 d) {
    return copysign(1.0f / max(abs(d), float3(1.0e-12f)), d);
}

/// Interleaved gradient noise (Jimenez 2014), shifted per frame.
static inline float gradientNoise(float2 p, float frame) {
    p += frame * 5.588238f;
    return fract(52.9829189f * fract(0.06711056f * p.x + 0.00583715f * p.y));
}

static inline uint codeAt(texture3d<float> b, float3 uvw) {
    return uint(rint(b.sample(kBrickNearest, uvw).r * 65535.0f));
}

/// The value at `uvw` when the nearest voxel holds one (trilinear for interpolable quantities).
static inline bool valueAt(texture3d<float> b, float3 uvw, bool trilinear, float4 coding, thread float& v) {
    const uint c = codeAt(b, uvw);
    if (c < kBrickFirstValue) { return false; }
    const float code = trilinear ? b.sample(kBrickLinear, uvw).r * 65535.0f : float(c);
    v = coding.x + max(code - float(kBrickFirstValue), 0.0f) * coding.y;
    return true;
}

/// The continuous field the isosurfaces are levels of: states count as the bottom of the value range.
static inline float isoField(texture3d<float> b, float3 uvw, bool trilinear, float4 coding) {
    const float code = trilinear ? b.sample(kBrickLinear, uvw).r * 65535.0f : float(codeAt(b, uvw));
    return coding.x + max(code - float(kBrickFirstValue), 0.0f) * coding.y;
}

/// The value of a code (state codes count as the bottom of the range).
static inline float codeValue(uint code, float4 coding) {
    return coding.x + (float(code) - float(kBrickFirstValue)) * coding.y;
}

/// Outside the echo the mask brick (reflectivity) allows: below its threshold or without a value.
static inline bool masked(float3 uvw, constant MarchUniforms& u, texture3d<float> mask) {
    if (u.mask.w == 0.0f) { return false; }
    float z;
    return !valueAt(mask, uvw, true, float4(u.mask.y, u.mask.z, 0.0f, 0.0f), z) || z < u.mask.x;
}

/// The isosurfaces' field, at the bottom of the range outside the mask.
static inline float maskedField(texture3d<float> b, float3 uvw, bool trilinear, constant MarchUniforms& u, texture3d<float> mask) {
    return masked(uvw, u, mask) ? u.coding.x : isoField(b, uvw, trilinear, u.coding);
}

static inline float axisPosition(float v, constant ScaleUniforms& s) {
    return (transformValue(v, s) - s.axis.x) * s.axis.y;
}

static inline float opacityAt(float t, constant float* opacity) {
    const float x = clamp(t, 0.0f, 1.0f) * float(kOpacityEntries - 1);
    const int i = min(int(x), kOpacityEntries - 2);
    return mix(opacity[i], opacity[i + 1], x - float(i));
}

/// Low-confidence dimming at `uvw` (0 none, else `strength`): the low-confidence brick holds 1 where a voxel's value
/// came from a gate below the confidence threshold. With trilinear filtering a colour mixes up to eight voxels, and
/// it is dimmed when any of them is low (the minimum confidence of what went into it), so filtering never turns a
/// low-confidence voxel into a clean-looking one.
static inline float dimAt(texture3d<float> d, float3 uvw, float strength, bool trilinear) {
    if (strength <= 0.0f) { return 0.0f; }
    const float f = trilinear ? d.sample(kBrickLinear, uvw).r : d.sample(kBrickNearest, uvw).r;
    return f > 1.0e-4f ? strength : 0.0f;
}

static inline float3 dimmed(float3 c, float amount, constant MarchUniforms& u) {
    return amount > 0.0f ? mix(c, u.dimColour.rgb, amount) : c;
}

static inline float3 fusionColour(float3 p, float3 uvw, constant MarchUniforms& u, constant ScaleUniforms& fs,
                                  texture2d<float> palette, texture3d<float> fusion) {
    if (u.flags.y == 2) {
        return colourForValue(p.z / u.boxMin.w * 0.001f, fs, palette).rgb;
    }
    float v;
    // No second value here (states, or outside its sweeps): a dark neutral, apart from every palette colour.
    if (!valueAt(fusion, uvw, u.flags.w != 0, u.fusionCoding, v)) { return float3(0.30f, 0.31f, 0.34f); }
    const float4 c = colourForValue(v, fs, palette);
    return c.a > 0.0f ? c.rgb : float3(0.30f, 0.31f, 0.34f);
}

fragment MarchOut marchFragment(MarchVertexOut in [[stage_in]],
                                constant MarchUniforms& u [[buffer(0)]],
                                constant ScaleUniforms& scale [[buffer(1)]],
                                constant ScaleUniforms& fusionScale [[buffer(2)]],
                                constant float* opacity [[buffer(3)]],
                                texture3d<float> brick [[texture(0)]],
                                texture3d<uint> visible [[texture(1)]],
                                texture2d<float> palette [[texture(2)]],
                                texture3d<float> fusion [[texture(3)]],
                                texture3d<uint> macro [[texture(4)]],
                                texture3d<float> mask [[texture(5)]],
                                texture3d<float> lowConfidence [[texture(6)]],
                                texture3d<float> fusionLowConfidence [[texture(7)]]) {
    MarchOut out;
    out.colour = float4(0.0f);
    out.depth = 1.0f;

    // The ray through this pixel (offset by the accumulation's sub-pixel jitter).
    const float2 px = in.position.xy + u.target.zw;
    const float2 ndc = float2(px.x / u.target.x * 2.0f - 1.0f, 1.0f - px.y / u.target.y * 2.0f);
    const float3 d = normalize(u.forward.xyz + u.right.xyz * (ndc.x * u.eye.w * u.right.w) + u.up.xyz * (ndc.y * u.eye.w));
    const float3 o = u.eye.xyz;

    // Crop box (with floor and ceiling).
    const float3 inv = safeInverse(d);
    const float3 ta = (u.clipMin.xyz - o) * inv, tb = (u.clipMax.xyz - o) * inv;
    const float3 tNear = min(ta, tb), tFar = max(ta, tb);
    float tA = max(max(tNear.x, tNear.y), max(tNear.z, 0.0f));
    float tB = min(min(tFar.x, tFar.y), tFar.z);
    int cut = 0;
    if (tA > 0.0f && tA == tNear.z) { cut = d.z < 0.0f ? (u.options.w & 4) : (u.options.w & 2); }
    // Clip plane.
    if (u.flags.x != 0) {
        const float dn = dot(u.plane.xyz, d), on = dot(u.plane.xyz, o) + u.plane.w;
        if (abs(dn) < 1.0e-9f) {
            if (on < 0.0f) { return out; }
        } else {
            const float tp = -on / dn;
            if (dn > 0.0f) {
                if (tp > tA) { tA = tp; cut = u.options.w & 1; }
            } else {
                tB = min(tB, tp);
            }
        }
    }
    if (!(tA < tB)) {
        if (u.debug.x == 2) { out.colour = float4(-1.0f, -1.0f, 0.0f, 0.0f); }
        return out;
    }
    if (u.debug.x == 2) {
        out.colour = float4(tA, tB, float(cut), 1.0f);
        return out;
    }

    const float3 boxMin = u.boxMin.xyz;
    const float3 size = u.boxMax.xyz - boxMin;
    const float3 invSize = 1.0f / size;
    const float3 voxPerWorld = u.dims.xyz * invSize;
    const float3 dv = d * voxPerWorld;                 // voxels per unit of t
    const float3 vox0 = (o - boxMin) * voxPerWorld;    // voxel coordinates at t = 0
    const float3 invDv = safeInverse(dv);
    const float dt = u.coding.z / length(dv);
    const float trueLength = length(float3(d.xy, d.z / u.boxMin.w)) * dt;
    const float exponent = trueLength / u.boxMax.w;
    const float jitter = u.coding.w > 0.0f ? gradientNoise(in.position.xy, u.up.w) : 0.5f;
    const float tStart = tA + jitter * dt;
    const int mode = u.options.x;
    const bool trilinear = u.options.y != 0;
    const bool skipping = u.options.z != 0;
    const float cell = u.dims.w;
    const int3 lastCell = int3(u.macroDims.xyz) - 1;
    const int maxSteps = int(u.macroDims.w);
    const float far = u.forward.w;

    float4 acc = float4(0.0f);
    float depthT = -1.0f;

    // Cut face: the data on the cut, opaque where there is echo.
    if (cut != 0 && mode != 1 && mode != 2) {
        const float3 uvw = (o + d * (tA + 1.0e-3f * dt) - boxMin) * invSize;
        const uint c = codeAt(brick, uvw);
        float4 face = float4(0.0f);
        float v;
        if (valueAt(brick, uvw, trilinear, u.coding, v) && !masked(uvw, u, mask)) {
            face = colourForValue(v, scale, palette);
            face.rgb = dimmed(face.rgb, dimAt(lowConfidence, uvw, u.dim.x, trilinear), u);
        } else if (c == kBrickNodata || c == kBrickGap) {
            face = float4(0.45f, 0.45f, 0.45f, 0.35f);
        }
        acc = float4(face.rgb * face.a, face.a);
        if (acc.a >= 0.5f) { depthT = tA; }
    }

    int taken = 0;
    float best = mode == 2 ? 1.0e30f : -1.0e30f;
    float bestT = -1.0f;
    float3 bestUvw = float3(0.0f);
    float prev = 0.0f;
    bool hasPrev = false;
    int k = 0;
    for (int step = 0; step < maxSteps && acc.a < 0.995f; step++) {
        const float t = tStart + float(k) * dt;
        if (t >= tB) { break; }
        const float3 p = o + d * t;
        const float3 uvw = (p - boxMin) * invSize;
        if (skipping) {
            const float3 vox = vox0 + dv * t;
            const int3 c = clamp(int3(floor(vox / cell)), int3(0), lastCell);
            bool skip = visible.read(uint3(c)).r == 0u;
            // MIP / min-IP: a cell whose extreme cannot beat the current one (with a margin for the filtering's
            // precision) changes nothing.
            if (!skip && (mode == 1 || mode == 2) && bestT >= 0.0f) {
                const uint2 mm = macro.read(uint3(c)).rg;
                const float margin = 64.0f * u.coding.y;
                skip = mode == 1 ? (codeValue(mm.y, u.coding) + margin < best) : (codeValue(mm.x, u.coding) - margin > best);
            }
            if (skip) {
                const float3 lo = float3(c) * cell;
                const float3 bound = select(lo, lo + cell, dv > 0.0f);
                const float3 tx = (bound - vox0) * invDv;
                const float tExit = min(min(tx.x, tx.y), tx.z);
                k = max(k + 1, int(ceil((tExit - tStart) / dt)));
                hasPrev = false;
                continue;
            }
        }
        taken++;
        if (mode == 0) {
            float v;
            if (valueAt(brick, uvw, trilinear, u.coding, v) && !masked(uvw, u, mask)) {
                const float tv = axisPosition(v, scale);
                float a = opacityAt(tv, opacity);
                if (a > 0.0f) {
                    a = 1.0f - pow(1.0f - min(a, 0.999f), exponent);
                    const float3 c = dimmed(lutColour(clamp(tv, 0.0f, 1.0f), scale, palette).rgb,
                                            dimAt(lowConfidence, uvw, u.dim.x, trilinear), u);
                    acc.rgb += (1.0f - acc.a) * a * c;
                    acc.a += (1.0f - acc.a) * a;
                    if (depthT < 0.0f && acc.a >= 0.5f) { depthT = t; }
                }
            }
        } else if (mode == 1 || mode == 2) {
            float v;
            if (valueAt(brick, uvw, trilinear, u.coding, v) && (mode == 1 ? v > best : v < best) && !masked(uvw, u, mask)) {
                best = v;
                bestT = t;
                bestUvw = uvw;
            }
        } else {
            const float f = maskedField(brick, uvw, trilinear, u, mask);
            if (!hasPrev && k > 0) {
                prev = maskedField(brick, (o + d * (t - dt) - boxMin) * invSize, trilinear, u, mask);
                hasPrev = true;
            }
            if (hasPrev) {
                const bool rising = f > prev;
                for (int n = 0; n < u.flags.z; n++) {
                    const int i = rising ? n : u.flags.z - 1 - n;
                    const float level = u.iso[i];
                    if ((prev < level) == (f < level)) { continue; }
                    // Bisection between the two samples.
                    float a = t - dt, b = t, fa = prev;
                    for (int j = 0; j < 6; j++) {
                        const float m = 0.5f * (a + b);
                        const float fm = maskedField(brick, (o + d * m - boxMin) * invSize, trilinear, u, mask);
                        if ((fa < level) == (fm < level)) { a = m; fa = fm; } else { b = m; }
                    }
                    const float th = 0.5f * (a + b);
                    const float3 ph = o + d * th;
                    const float3 uh = (ph - boxMin) * invSize;
                    // Central differences, one voxel apart, in world units.
                    const float3 h = 1.0f / u.dims.xyz;
                    const float3 g = float3(
                        maskedField(brick, uh + float3(h.x, 0, 0), trilinear, u, mask) - maskedField(brick, uh - float3(h.x, 0, 0), trilinear, u, mask),
                        maskedField(brick, uh + float3(0, h.y, 0), trilinear, u, mask) - maskedField(brick, uh - float3(0, h.y, 0), trilinear, u, mask),
                        maskedField(brick, uh + float3(0, 0, h.z), trilinear, u, mask) - maskedField(brick, uh - float3(0, 0, h.z), trilinear, u, mask))
                        * voxPerWorld;
                    const float gl = length(g);
                    float3 nrm = gl > 1.0e-12f ? -g / gl : -d;
                    if (dot(nrm, d) > 0.0f) { nrm = -nrm; }
                    const float ambient = u.light.w;
                    const float diffuse = max(dot(nrm, u.light.xyz), 0.0f);
                    const float head = max(dot(nrm, -d), 0.0f);
                    const float spec = pow(max(dot(reflect(d, nrm), u.light.xyz), 0.0f), 24.0f) * 0.25f;
                    const float shade = ambient + (1.0f - ambient) * (0.55f * diffuse + 0.45f * head);
                    float3 base = u.flags.y != 0 ? fusionColour(ph, uh, u, fusionScale, palette, fusion)
                                                 : colourForValue(level, scale, palette).rgb;
                    // Coloured by a second quantity: its confidence; else the surface's own quantity's.
                    base = dimmed(base, u.flags.y == 1 ? dimAt(fusionLowConfidence, uh, u.dim.y, u.flags.w != 0)
                                                       : dimAt(lowConfidence, uh, u.dim.x, trilinear), u);
                    const float alpha = u.isoAlpha[i];
                    const float3 c = min(base * shade + spec, float3(1.0f));
                    acc.rgb += (1.0f - acc.a) * alpha * c;
                    acc.a += (1.0f - acc.a) * alpha;
                    if (depthT < 0.0f && acc.a >= 0.5f) { depthT = th; }
                }
            }
            prev = f;
            hasPrev = true;
        }
        k++;
    }

    if ((mode == 1 || mode == 2) && bestT >= 0.0f) {
        const float tv = axisPosition(best, scale);
        const float a = saturate(opacityAt(tv, opacity) * 8.0f);
        const float3 c = dimmed(lutColour(clamp(tv, 0.0f, 1.0f), scale, palette).rgb,
                                dimAt(lowConfidence, bestUvw, u.dim.x, trilinear), u);
        acc = float4(c * a, a);
        if (a >= 0.5f) { depthT = bestT; }
    }
    out.colour = acc;
    out.depth = depthT < 0.0f ? 1.0f : saturate(depthT / far);
    if (u.debug.x == 1) {
        out.colour = float4((mode == 1 || mode == 2) ? (bestT >= 0.0f ? best : -1.0e30f) : acc.a,
                            (mode == 1 || mode == 2) ? bestT : depthT, float(taken), 1.0f);
    }
    return out;
}
