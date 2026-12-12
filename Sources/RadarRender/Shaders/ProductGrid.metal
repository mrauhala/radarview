// Product grids (POH, echo top, MESH… on a ground grid around a radar) over a plan view, with the per-point
// reliability dimmed or hatched. Pixel → the radar's azimuthal-equidistant plane (PolarLookup's steps 1–3, then
// the ground distance R · atan(t)) → the nearest grid point. Mirrors ProductGrid.index(at:).
#include <metal_stdlib>
#include "ShaderTypes.h"
#include "ColourMapping.h"
#include "PolarLookup.h"
using namespace metal;

struct ProductGridVertexOut {
    float4 position [[position]];
};

vertex ProductGridVertexOut productGridVertex(uint vid [[vertex_id]],
                                              constant FrameUniforms& frame [[buffer(1)]],
                                              const device float2* corners [[buffer(2)]]) {
    const float2 px = corners[vid];
    ProductGridVertexOut out;
    out.position = float4(px.x / frame.screen.x * 2.0f - 1.0f, 1.0f - px.y / frame.screen.y * 2.0f, 0.0f, 1.0f);
    return out;
}

fragment float4 productGridFragment(ProductGridVertexOut in [[stage_in]],
                                    constant ProductGridUniforms& u [[buffer(0)]],
                                    texture2d<float> values [[texture(0)]],
                                    texture2d<float> reliability [[texture(1)]],
                                    texture2d<float> palette [[texture(3)]]) {
    float t;
    const float3 p = cameraPixelToRadarFrame(in.position.xy, u.projection, u.cameraInRadar, u.rotation0.xyz,
                                             u.rotation1.xyz, u.rotation2.xyz, t);
    if (t < 0.0f) { discard_fragment(); }
    const float h = length(p.xy);
    const float distance = precise::atan(t) * u.grid.w;
    const float2 plane = h > 0.0f ? p.xy * (distance / h) : float2(0.0f);
    const int column = int(rint((plane.x - u.grid.x) * u.grid.z));
    const int row = int(rint((plane.y - u.grid.y) * u.grid.z));
    if (column < 0 || row < 0 || column >= u.size.x || row >= u.size.y) { discard_fragment(); }
    const uint2 at = uint2(column, row);
    const float v = values.read(at).r;
    if (isnan(v)) { discard_fragment(); }
    float4 colour = colourForValue(v, u.scale, palette);
    if (u.size.z != 0) {
        const float r = reliability.read(at).r;
        if (isfinite(r) && r < u.style.x) {
            if (u.size.w == 0) {
                colour.rgb = mix(colour.rgb, u.background.rgb, u.style.y);
            } else {
                // Stripes of the background over a lighter dimming.
                const float phase = fmod(in.position.x + in.position.y, u.style.z);
                colour.rgb = mix(colour.rgb, u.background.rgb, phase < u.style.w ? 0.85f : 0.3f);
            }
        }
    }
    // Premultiplied for the pipeline's blending: opaque colours replace the map, a translucent extend colour veils it.
    return float4(colour.rgb * colour.a, colour.a);
}
