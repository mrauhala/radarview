// Scene geometry of the 3D view: anti-aliased lines of constant pixel width between world points (box
// outline, ticks, rings, localizers, cursor) or basemap vertices (projected to the radar's azimuthal-
// equidistant ground plane), translucent fills, and the ground shadow. Parts behind the volume's half-opacity
// depth are drawn faint.
#include <metal_stdlib>
#include "ColourMapping.h"
#include "Volume3DTypes.h"
using namespace metal;

struct Scene3DLineOut {
    float4 position [[position]];
    float across;      // signed distance from the centre line (px)
    float distance;    // from the eye (world units)
    float2 ground;     // east, north (m)
};

static inline float2 clipToPixel(float4 c, constant FrameUniforms& frame) {
    const float2 ndc = c.xy / c.w;
    return float2((ndc.x + 1.0f) * 0.5f * frame.screen.x, (1.0f - ndc.y) * 0.5f * frame.screen.y);
}

/// Segment a → b (true metres: east, north, altitude), expanded to a quad of constant pixel width and clipped
/// against the near plane.
static inline Scene3DLineOut expandSegment(float3 a, float3 b, uint vid, constant FrameUniforms& frame,
                                           constant LineStyle& style, constant Scene3DUniforms& u) {
    Scene3DLineOut out;
    out.across = 0.0f;
    out.distance = 0.0f;
    out.ground = float2(0.0f);
    float3 wa = float3(a.xy, a.z * u.eye.w), wb = float3(b.xy, b.z * u.eye.w);
    float4 ca = u.matrix * float4(wa, 1.0f), cb = u.matrix * float4(wb, 1.0f);
    const float nearW = max(1.0f, u.depth.x * 1.0e-6f);
    if (ca.w < nearW && cb.w < nearW) {
        out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);
        return out;
    }
    if (ca.w < nearW) {
        const float s = (nearW - ca.w) / (cb.w - ca.w);
        ca = mix(ca, cb, s); wa = mix(wa, wb, s); a = mix(a, b, s);
    } else if (cb.w < nearW) {
        const float s = (nearW - cb.w) / (ca.w - cb.w);
        cb = mix(cb, ca, s); wb = mix(wb, wa, s); b = mix(b, a, s);
    }
    const float2 pa = clipToPixel(ca, frame), pb = clipToPixel(cb, frame);
    float2 dir = pb - pa;
    const float len = length(dir);
    dir = len > 1.0e-4f ? dir / len : float2(1.0f, 0.0f);
    const float2 normal = float2(-dir.y, dir.x);
    const float extent = style.widths.x + style.widths.y + 1.0f;
    const float side = (vid & 1u) ? 1.0f : -1.0f;
    const bool first = vid < 2u;
    const float2 base = first ? pa - dir * extent : pb + dir * extent;
    const float2 px = base + normal * side * extent;
    out.position = float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
    out.across = side * extent;
    out.distance = length((first ? wa : wb) - u.eye.xyz);
    out.ground = first ? a.xy : b.xy;
    return out;
}

/// Instance i is the segment from vertex i to i + 1. Vertex: xyz = east, north, altitude (m); w = 1 when a
/// segment starts here.
vertex Scene3DLineOut scene3DLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                        const device float4* vertices [[buffer(0)]],
                                        constant FrameUniforms& frame [[buffer(1)]],
                                        constant LineStyle& style [[buffer(2)]],
                                        constant Scene3DUniforms& u [[buffer(3)]]) {
    const float4 a = vertices[iid], b = vertices[iid + 1];
    if (a.w == 0.0f) {
        Scene3DLineOut out;
        out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);
        out.across = 0.0f; out.distance = 0.0f; out.ground = float2(0.0f);
        return out;
    }
    return expandSegment(a.xyz, b.xyz, vid, frame, style, u);
}

/// Earth-centred unit vector → (east, north) on the radar's azimuthal-equidistant plane (m).
static inline float2 groundPoint(float3 v, constant Scene3DUniforms& u) {
    const float e = dot(v, u.siteEast.xyz), n = dot(v, u.siteNorth.xyz), up = dot(v, u.siteUp.xyz);
    const float rho = sqrt(e * e + n * n);
    if (rho < 1.0e-12f) { return float2(0.0f); }
    const float c = atan2(rho, up);
    return float2(e, n) * (u.siteEast.w * c / rho);
}

/// Basemap polylines (GeoVertex, as the 2D map draws them) on the ground at altitude 0.
vertex Scene3DLineOut scene3DGeoLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                           const device GeoVertex* vertices [[buffer(0)]],
                                           constant FrameUniforms& frame [[buffer(1)]],
                                           constant LineStyle& style [[buffer(2)]],
                                           constant Scene3DUniforms& u [[buffer(3)]]) {
    const GeoVertex va = vertices[iid], vb = vertices[iid + 1];
    const float3 a = va.hi.xyz + va.lo.xyz, b = vb.hi.xyz + vb.lo.xyz;
    // Only the hemisphere around the radar (and segments that start here).
    if (va.hi.w == 0.0f || dot(a, u.siteUp.xyz) < 0.5f || dot(b, u.siteUp.xyz) < 0.5f) {
        Scene3DLineOut out;
        out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);
        out.across = 0.0f; out.distance = 0.0f; out.ground = float2(0.0f);
        return out;
    }
    const float2 ga = groundPoint(a, u), gb = groundPoint(b, u);
    if (u.footprint.x < u.footprint.z) {
        const float2 lo = min(ga, gb), hi = max(ga, gb);
        if (hi.x < u.footprint.x || lo.x > u.footprint.z || hi.y < u.footprint.y || lo.y > u.footprint.w) {
            Scene3DLineOut out;
            out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);
            out.across = 0.0f; out.distance = 0.0f; out.ground = float2(0.0f);
            return out;
        }
    }
    return expandSegment(float3(ga, 0.0f), float3(gb, 0.0f), vid, frame, style, u);
}

/// 1, or the hidden-part alpha when the fragment lies behind the volume's half-opacity depth.
static inline float visibility(float2 px, float distance, constant Scene3DUniforms& u, texture2d<float> depth) {
    if (u.depth.w == 0.0f) { return 1.0f; }
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    const float2 uv = (px - u.viewport.xy) / u.viewport.zw;
    const float d = depth.sample(nearest, uv).r;
    return (d < 1.0f && distance > d * u.depth.x * (1.0f + u.depth.z)) ? u.depth.y : 1.0f;
}

static inline bool outsideFootprint(float2 g, constant Scene3DUniforms& u) {
    return u.footprint.x < u.footprint.z && (g.x < u.footprint.x || g.x > u.footprint.z || g.y < u.footprint.y || g.y > u.footprint.w);
}

fragment float4 scene3DLineFragment(Scene3DLineOut in [[stage_in]],
                                    constant LineStyle& style [[buffer(0)]],
                                    constant Scene3DUniforms& u [[buffer(1)]],
                                    texture2d<float> depth [[texture(0)]]) {
    if (outsideFootprint(in.ground, u)) { discard_fragment(); }
    const float d = fabs(in.across);
    const float core = clamp(style.widths.x + 0.5f - d, 0.0f, 1.0f);
    const float outer = clamp(style.widths.x + style.widths.y + 0.5f - d, 0.0f, 1.0f);
    const float coreAlpha = style.color.a * core;
    const float casingAlpha = style.casingColor.a * outer * (1.0f - core);
    const float4 c = float4(style.color.rgb * coreAlpha + style.casingColor.rgb * casingAlpha, coreAlpha + casingAlpha);
    return c * visibility(in.position.xy, in.distance, u, depth);
}

struct Scene3DFillOut {
    float4 position [[position]];
    float distance;
    float2 ground;
};

/// Triangles between world points (xyz = east, north, altitude in m; w unused).
vertex Scene3DFillOut scene3DFillVertex(uint vid [[vertex_id]],
                                        const device float4* vertices [[buffer(0)]],
                                        constant Scene3DUniforms& u [[buffer(3)]]) {
    const float3 p = vertices[vid].xyz;
    const float3 w = float3(p.xy, p.z * u.eye.w);
    Scene3DFillOut out;
    out.position = u.matrix * float4(w, 1.0f);
    out.distance = length(w - u.eye.xyz);
    out.ground = p.xy;
    return out;
}

fragment float4 scene3DFillFragment(Scene3DFillOut in [[stage_in]],
                                    constant Scene3DUniforms& u [[buffer(1)]],
                                    texture2d<float> depth [[texture(0)]]) {
    const float4 c = u.colour;
    return float4(c.rgb * c.a, c.a) * visibility(in.position.xy, in.distance, u, depth);
}

/// The ground shadow: the brick's column maxima through the transfer function.
fragment float4 scene3DShadowFragment(Scene3DFillOut in [[stage_in]],
                                      constant Scene3DUniforms& u [[buffer(1)]],
                                      constant ScaleUniforms& scale [[buffer(2)]],
                                      constant float* opacity [[buffer(4)]],
                                      texture2d<float> shadow [[texture(1)]],
                                      texture2d<float> palette [[texture(2)]]) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    const float2 uv = (in.ground - u.shadow.xy) * u.shadow.zw;
    if (any(uv < 0.0f) || any(uv > 1.0f)) { discard_fragment(); }
    const float code = shadow.sample(linear, uv).r * 65535.0f;
    if (code < float(kBrickFirstValue)) { discard_fragment(); }
    const float v = u.colour.x + (code - float(kBrickFirstValue)) * u.colour.y;
    const float t = (transformValue(v, scale) - scale.axis.x) * scale.axis.y;
    const float x = clamp(t, 0.0f, 1.0f) * float(kOpacityEntries - 1);
    const int i = min(int(x), kOpacityEntries - 2);
    const float o = mix(opacity[i], opacity[i + 1], x - float(i));
    const float a = saturate(o * 6.0f) * u.colour.z;
    if (a <= 0.0f) { discard_fragment(); }
    const float3 c = lutColour(clamp(t, 0.0f, 1.0f), scale, palette).rgb * 0.85f;
    return float4(c * a, a);
}
