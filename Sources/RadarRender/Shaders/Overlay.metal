// Screen-space overlays: solid rectangles, glyphs with a halo, the colour bar ramp.
#include <metal_stdlib>
#include "ShaderTypes.h"
#include "ColourMapping.h"
using namespace metal;

static inline float4 pixelToClip(float2 px, constant FrameUniforms& frame) {
    return float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
}

// MARK: Rectangles

struct RectVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex RectVertexOut rectVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                const device RectInstance* rects [[buffer(0)]],
                                constant FrameUniforms& frame [[buffer(1)]]) {
    const RectInstance r = rects[iid];
    const float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    RectVertexOut out;
    out.position = pixelToClip(mix(r.rect.xy, r.rect.zw, corner), frame);
    out.color = float4(r.color.rgb * r.color.a, r.color.a);
    return out;
}

fragment float4 rectFragment(RectVertexOut in [[stage_in]]) {
    return in.color;
}

// MARK: Text

struct GlyphVertexOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    float4 halo;
};

vertex GlyphVertexOut glyphVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                  const device GlyphInstance* glyphs [[buffer(0)]],
                                  constant FrameUniforms& frame [[buffer(1)]]) {
    const GlyphInstance g = glyphs[iid];
    const float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    GlyphVertexOut out;
    out.position = pixelToClip(mix(g.rect.xy, g.rect.zw, corner), frame);
    out.uv = mix(g.uv.xy, g.uv.zw, corner);
    out.color = g.color;
    out.halo = g.halo;
    return out;
}

fragment float4 glyphFragment(GlyphVertexOut in [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    const float a = atlas.sample(s, in.uv).r;
    float halo = 0.0f;
    if (in.halo.a > 0.0f) {
        const float2 texel = 1.0f / float2(atlas.get_width(), atlas.get_height());
        const float r = 1.6f;
        const float k = 0.7071f * r;
        const float2 offsets[8] = { float2(r, 0), float2(-r, 0), float2(0, r), float2(0, -r),
                                    float2(k, k), float2(-k, k), float2(k, -k), float2(-k, -k) };
        for (int i = 0; i < 8; ++i) {
            halo = max(halo, atlas.sample(s, in.uv + offsets[i] * texel).r);
        }
        halo = max(halo, a);
    }
    const float textAlpha = in.color.a * a;
    const float haloAlpha = in.halo.a * clamp(halo * 1.5f, 0.0f, 1.0f) * (1.0f - textAlpha);
    return float4(in.color.rgb * textAlpha + in.halo.rgb * haloAlpha, textAlpha + haloAlpha);
}

// MARK: Colour bar

struct BarVertexOut {
    float4 position [[position]];
};

vertex BarVertexOut colorBarVertex(uint vid [[vertex_id]],
                                   constant ColorBarUniforms& bar [[buffer(0)]],
                                   constant FrameUniforms& frame [[buffer(1)]]) {
    const float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    BarVertexOut out;
    out.position = pixelToClip(mix(bar.rect.xy, bar.rect.zw, corner), frame);
    return out;
}

fragment float4 colorBarFragment(BarVertexOut in [[stage_in]],
                                 constant ColorBarUniforms& bar [[buffer(0)]],
                                 texture2d<float> palette [[texture(0)]]) {
    const float t = (bar.rect.w - in.position.y) / (bar.rect.w - bar.rect.y);
    const float4 c = lutColour(clamp(t, 0.0f, 1.0f), bar.scale, palette);
    return float4(c.rgb * c.a, c.a);
}
