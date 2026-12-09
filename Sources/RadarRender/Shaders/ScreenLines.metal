// Anti-aliased polylines of constant width between framebuffer-pixel vertices (localizer traces on
// vertical sections, section axes). Same expansion and fragment as the geographic lines (Lines.metal).
#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

struct ScreenLineOut {
    float4 position [[position]];
    float across;   // signed distance from the centre line (px), read by geoLineFragment
};

/// Instance i is the segment from vertex i to vertex i + 1. Vertex: xy = pixel; z = 1 when a segment starts here.
vertex ScreenLineOut screenLineVertex(uint vid [[vertex_id]],
                                      uint iid [[instance_id]],
                                      const device float4* vertices [[buffer(0)]],
                                      constant FrameUniforms& frame [[buffer(1)]],
                                      constant LineStyle& style [[buffer(2)]]) {
    ScreenLineOut out;
    out.across = 0.0f;
    const float4 a = vertices[iid];
    const float4 b = vertices[iid + 1];
    if (a.z == 0.0f) {
        out.position = float4(-2.0f, -2.0f, 0.0f, 1.0f);
        return out;
    }
    float2 dir = b.xy - a.xy;
    const float len = length(dir);
    dir = len > 1.0e-4f ? dir / len : float2(1.0f, 0.0f);
    const float2 normal = float2(-dir.y, dir.x);
    const float extent = style.widths.x + style.widths.y + 1.0f;
    const float side = (vid & 1u) ? 1.0f : -1.0f;
    const float2 base = vid < 2u ? a.xy - dir * extent : b.xy + dir * extent;
    const float2 px = base + normal * side * extent;
    out.position = float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
    out.across = side * extent;
    return out;
}

// MARK: Textured quads (reduced-resolution volume views while the view is being dragged)

struct TextureQuadOut {
    float4 position [[position]];
    float2 uv;
};

/// A rectangle (framebuffer pixels: x0, y0, x1, y1) showing all of a texture.
vertex TextureQuadOut textureQuadVertex(uint vid [[vertex_id]],
                                        constant float4& rect [[buffer(0)]],
                                        constant FrameUniforms& frame [[buffer(1)]]) {
    const float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    const float2 px = mix(rect.xy, rect.zw, corner);
    TextureQuadOut out;
    out.position = float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
    out.uv = corner;
    return out;
}

/// Premultiplied colour, linearly filtered.
fragment float4 textureQuadFragment(TextureQuadOut in [[stage_in]], texture2d<float> image [[texture(0)]]) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    return image.sample(linearClamp, in.uv);
}
