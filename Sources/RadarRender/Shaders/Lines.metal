// Anti-aliased lines of constant screen width between geographic vertices (basemap, range rings, spokes).
// Each instance is one segment between vertices i and i + 1, expanded to a quad in screen space.
#pragma METAL fp math_mode(safe)
#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

struct LineVertexOut {
    float4 position [[position]];
    float across;   // signed distance from the centre line (px)
};

/// Projects a geographic vertex into framebuffer pixels (azimuthal equidistant about the camera centre).
/// Works on the small difference from the camera centre so precision does not depend on the location.
static inline float2 projectGeo(GeoVertex v, constant GeoCameraUniforms& cam, float cosLimit, thread bool& visible) {
    const float3 d = (v.hi.xyz - cam.centreHi.xyz) + (v.lo.xyz - cam.centreLo.xyz);
    const float3 q = float3(dot(cam.east.xyz, d), dot(cam.north.xyz, d), dot(cam.up.xyz, d));
    const float z = 1.0f + q.z;
    visible = z > cosLimit;
    const float h = precise::sqrt(q.x * q.x + q.y * q.y);
    const float rho = precise::atan2(h, z) * cam.projection.w;
    const float2 xy = h > 0.0f ? q.xy * (rho / h) : float2(0.0f);
    return float2(cam.projection.x + xy.x / cam.projection.z, cam.projection.y - xy.y / cam.projection.z);
}

vertex LineVertexOut geoLineVertex(uint vid [[vertex_id]],
                                   uint iid [[instance_id]],
                                   const device GeoVertex* vertices [[buffer(0)]],
                                   constant FrameUniforms& frame [[buffer(1)]],
                                   constant LineStyle& style [[buffer(2)]],
                                   constant GeoCameraUniforms& cam [[buffer(3)]]) {
    LineVertexOut out;
    out.across = 0.0f;
    const GeoVertex a = vertices[iid];
    const GeoVertex b = vertices[iid + 1];
    bool visibleA = false;
    bool visibleB = false;
    const float2 pa = projectGeo(a, cam, style.widths.z, visibleA);
    const float2 pb = projectGeo(b, cam, style.widths.z, visibleB);
    if (a.hi.w == 0.0f || !visibleA || !visibleB) {
        out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);   // degenerate: strip end or behind the horizon
        return out;
    }
    float2 dir = pb - pa;
    const float len = length(dir);
    dir = len > 1.0e-4f ? dir / len : float2(1.0f, 0.0f);
    const float2 normal = float2(-dir.y, dir.x);
    const float extent = style.widths.x + style.widths.y + 1.0f;
    // Square caps close the joints, but never reach further than half the segment: a sub-pixel segment of a detailed
    // shore (or a tile cut) would otherwise draw as a tick across the line.
    const float cap = min(extent, 0.5f * len);
    const float side = (vid & 1u) ? 1.0f : -1.0f;
    const float2 base = vid < 2u ? pa - dir * cap : pb + dir * cap;
    const float2 px = base + normal * side * extent;
    out.position = float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
    out.across = side * extent;
    return out;
}

fragment float4 geoLineFragment(LineVertexOut in [[stage_in]], constant LineStyle& style [[buffer(0)]]) {
    const float d = fabs(in.across);
    const float core = clamp(style.widths.x + 0.5f - d, 0.0f, 1.0f);
    const float outer = clamp(style.widths.x + style.widths.y + 0.5f - d, 0.0f, 1.0f);
    const float coreAlpha = style.color.a * core;
    const float casingAlpha = style.casingColor.a * outer * (1.0f - core);
    // Premultiplied output.
    return float4(style.color.rgb * coreAlpha + style.casingColor.rgb * casingAlpha, coreAlpha + casingAlpha);
}
