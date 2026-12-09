// Plan position indicator: per-pixel inverse polar lookup of native gates.
// The plane is the CPU plane itself (a no-copy shared buffer, ray-major, row stride = bins), so the probe
// and the GPU read the same memory.
#include <metal_stdlib>
#include "ShaderTypes.h"
#include "ColourMapping.h"
#include "PolarLookup.h"
using namespace metal;

struct PPIVertexOut {
    float4 position [[position]];
};

/// Triangles (framebuffer pixels) covering the sweep: a circumscribed polygon, or the viewport.
vertex PPIVertexOut ppiVertex(uint vid [[vertex_id]],
                              constant PPIUniforms& u [[buffer(0)]],
                              constant FrameUniforms& frame [[buffer(1)]],
                              const device float2* coverage [[buffer(2)]]) {
    const float2 px = coverage[vid];
    const float2 ndc = float2(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f);
    PPIVertexOut out;
    out.position = float4(ndc, 0.0f, 1.0f);
    return out;
}

static inline float4 nodataColour(float2 px, constant PPIUniforms& u) {
    const float phase = fmod(px.x + px.y, u.hatch.x);
    return phase < u.hatch.y ? u.hatchColor : u.nodataColor;
}

static inline bool isRangeFolded(ushort code, constant PPIUniforms& u) {
    return u.flags.y != 0 && int(code) == u.flags.y;
}

static inline bool physicalValue(ushort code, constant PPIUniforms& u, thread float& value) {
    if (code == 0 || code == 65535 || isRangeFolded(code, u)) { return false; }
    value = float(code) * u.encoding.x + u.encoding.y;
    return true;
}

/// Bilinear in (ray, bin) on physical values; sentinels are masked and the weights renormalised.
/// Rays across an azimuth gap are not blended.
static inline ushort planeCode(const device ushort* plane, constant PPIUniforms& u, int ray, int bin) {
    return plane[uint(ray) * uint(u.grid.x) + uint(bin)];
}

static inline float smoothedValue(PolarLocation loc, float nearest, constant PPIUniforms& u,
                                  const device ushort* plane, texture1d<float> rayTable) {
    const float4 info = rayTable.read(uint(loc.ray));
    float da = azimuthDegrees(loc.eastNorth) - info.x;
    da -= 360.0f * rint(da / 360.0f);
    const float otherIndex = da >= 0.0f ? info.y : info.z;
    int other = loc.ray;
    float ta = 0.0f;
    if (otherIndex >= 0.0f) {
        other = int(otherIndex);
        float span = rayTable.read(uint(other)).x - info.x;
        span = fabs(span - 360.0f * rint(span / 360.0f));
        ta = span > 0.0f ? clamp(fabs(da) / span, 0.0f, 1.0f) : 0.0f;
    }
    const int bins = int(u.grid.x);
    const float fb = loc.binPosition - 0.5f;
    const float fb0 = floor(fb);
    float tb = fb - fb0;
    int b0 = int(fb0);
    int b1 = b0 + 1;
    if (b0 < 0) { b0 = 0; tb = 0.0f; }
    if (b1 > bins - 1) { b1 = bins - 1; }

    const int rays[4] = { loc.ray, loc.ray, other, other };
    const int binsAt[4] = { b0, b1, b0, b1 };
    const float weights[4] = { (1.0f - ta) * (1.0f - tb), (1.0f - ta) * tb, ta * (1.0f - tb), ta * tb };
    float sum = 0.0f;
    float weightSum = 0.0f;
    for (int i = 0; i < 4; ++i) {
        if (weights[i] <= 0.0f) { continue; }
        float v;
        if (physicalValue(planeCode(plane, u, rays[i], binsAt[i]), u, v)) {
            sum += weights[i] * v;
            weightSum += weights[i];
        }
    }
    return weightSum > 0.0f ? sum / weightSum : nearest;
}

fragment float4 ppiFragment(PPIVertexOut in [[stage_in]],
                            constant PPIUniforms& u [[buffer(0)]],
                            const device ushort* plane [[buffer(1)]],
                            const device ushort* dimPlane [[buffer(2)]],
                            texture1d<float> azimuthLUT [[texture(1)]],
                            texture1d<float> rayTable [[texture(2)]],
                            texture2d<float> palette [[texture(3)]]) {
    const PolarLocation loc = locateGate(in.position.xy, u, azimuthLUT);
    if (loc.state == kGateOutside) { discard_fragment(); }
    if (loc.state == kGateNoRay) { return nodataColour(in.position.xy, u); }
    const ushort code = planeCode(plane, u, loc.ray, loc.bin);
    if (code == 65535) { return nodataColour(in.position.xy, u); }
    if (code == 0) { return u.undetectColor; }
    if (isRangeFolded(code, u)) { return u.foldedColor; }
    float value = float(code) * u.encoding.x + u.encoding.y;
    if (u.flags.x != 0) {
        value = smoothedValue(loc, value, u, plane, rayTable);
    }
    float4 colour = colourForValue(value, u.scale, palette);
    if (u.flags.z != 0) {
        // Low confidence (e.g. VCONF < 50 % under VRADDH): towards the background.
        const ushort d = planeCode(dimPlane, u, loc.ray, loc.bin);
        if (d != 0 && d != 65535 && int(d) < u.flags.z) {
            colour = float4(mix(colour.rgb, u.nodataColor.rgb, u.hatch.z), colour.a);
        }
    }
    return colour;
}

/// Test/debug output: (state, ray, bin, code) per pixel, for exact comparison with the CPU reference.
fragment uint4 ppiDebugFragment(PPIVertexOut in [[stage_in]],
                                constant PPIUniforms& u [[buffer(0)]],
                                const device ushort* plane [[buffer(1)]],
                                texture1d<float> azimuthLUT [[texture(1)]]) {
    const PolarLocation loc = locateGate(in.position.xy, u, azimuthLUT);
    if (loc.state == kGateOutside) { return uint4(kGateOutside, 0xffffffffu, 0xffffffffu, 0u); }
    if (loc.state == kGateNoRay) { return uint4(kGateNoRay, 0xffffffffu, uint(loc.bin), 0u); }
    const ushort code = planeCode(plane, u, loc.ray, loc.bin);
    const uint state = code == 0 ? kGateUndetect
        : (code == 65535 ? kGateNodata : (isRangeFolded(code, u) ? kGateRangeFolded : kGateValue));
    return uint4(state, uint(loc.ray), uint(loc.bin), uint(code));
}
