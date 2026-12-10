// MAX side panels: the volume projected along one horizontal axis of a box (max / mean / min), as a
// function of the other horizontal axis and height. Computed once per (sampler, box, options) into a
// table texture; the panels are drawn from it every frame.
#include <metal_stdlib>
#include "VolumeSampling.h"
using namespace metal;

#define kProjectionGroup 256

/// One table cell per thread: (value, state) of the projection at (u, height). Row 0 is the bottom altitude.
/// Threadgroups are one column of cells (same u): the ground points along v are computed once per group, in
/// chunks the size of the group, and shared through threadgroup memory.
kernel void volumeProjectionKernel(uint2 gid [[thread_position_in_grid]],
                                   uint2 tid [[thread_position_in_threadgroup]],
                                   uint2 groupSize [[threads_per_threadgroup]],
                                   constant ProjectionUniforms& u [[buffer(0)]],
                                   constant VolumeTable& t [[buffer(1)]],
                                   constant VolumeTextures& tex [[buffer(2)]],
                                   texture2d<float, access::write> table [[texture(0)]]) {
    threadgroup float4 points[kProjectionGroup];
    const int cellsU = int(u.cells.x);
    const int cellsH = int(u.cells.y);
    const float along = u.axisU.w * ((2.0f * float(gid.x) + 1.0f) / float(cellsU) - 1.0f);
    const float h = u.heights.x + (u.heights.y - u.heights.x) * (float(gid.y) + 0.5f) / float(cellsH);
    const int steps = int(u.cells.z);
    const int op = int(u.cells.w);
    const int mode = int(u.centre.w);
    const float invEarth = 1.0f / t.earth.y;
    const int group = int(groupSize.y);
    VolumeAccumulator acc = makeAccumulator();
    for (int base = 0; base < steps; base += group) {
        const int j = base + int(tid.y);
        if (j < steps) {
            // Azimuthal-equidistant offset (along, across) from the box centre.
            const float across = u.axisV.w * ((2.0f * float(j) + 1.0f) / float(steps) - 1.0f);
            const float3 tangent = u.axisU.xyz * along + u.axisV.xyz * across;
            const float rho = metal::length(tangent);
            const float c = rho * invEarth;
            const float3 q = rho > 0.0f ? u.centre.xyz * (1.0f + cosMinusOneSmall(c)) + tangent * (sinSmall(c) / rho)
                                        : u.centre.xyz;
            const float g = groundAngleOf(q);
            const float phi = g * t.earth.z;
            points[tid.y] = g * t.earth.y > t.beam.z ? float4(2.0f, 0.0f, 0.0f, 0.0f)
                                                     : float4(sinSmall(phi), cosMinusOneSmall(phi), pseudoAngle(q.x, q.y), 0.0f);
        }
        threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const int count = metal::min(group, steps - base);
        for (int i = 0; i < count; ++i) {
            const float4 q = points[i];
            if (q.x > 1.5f) { continue; }     // beyond the radar's reach
            const VolumeSample s = sampleVolume(volumePointAt(q.x, q.y, q.z, h, t), mode, t, tex);
            accumulate(acc, s.value, s.state, s.entry, op, s.dim);
        }
        threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
    const VolumeSample result = finish(acc, op);
    // Low confidence (the extreme's gate; the mean: any gate) marked by 32 added to the state.
    table.write(float4(result.value, float(result.state) + (result.dim > 0.0f ? 32.0f : 0.0f), 0.0f, 0.0f), gid);
}

vertex VolumeQuadOut panelVertex(uint vid [[vertex_id]], constant PanelUniforms& u [[buffer(0)]]) {
    VolumeQuadOut out;
    out.position = volumeQuadCorner(vid, u.rect, u.target);
    return out;
}

/// The panel: x → u and y → height (or transposed: x → height, y → u with u increasing upwards).
fragment float4 panelFragment(VolumeQuadOut in [[stage_in]],
                              constant PanelUniforms& u [[buffer(0)]],
                              texture2d<float> palette [[texture(0)]],
                              texture2d<float> table [[texture(1)]]) {
    const float2 px = in.position.xy;
    const float fx = (px.x - u.rect.x) / (u.rect.z - u.rect.x);
    const float fy = (px.y - u.rect.y) / (u.rect.w - u.rect.y);
    const bool transposed = u.target.z != 0.0f;
    const float a = transposed ? 1.0f - fy : fx;     // position along the panel's horizontal axis, 0…1 of the window
    const float b = transposed ? fx : 1.0f - fy;     // height, 0…1 of the window
    const float fu = metal::mix(u.window.x, u.window.y, a);
    const float fh = metal::mix(u.window.z, u.window.w, b);
    VolumeSample s;
    s.entry = -1;
    s.entry2 = -1;
    s.weight = 0.0f;
    s.floored = 0;
    s.dim = 0.0f;
    if (fu < 0.0f || fu >= 1.0f || fh < 0.0f || fh >= 1.0f) {
        s.value = 0.0f;
        s.state = kVolOutside;
    } else {
        const float2 cell = table.read(uint2(uint(fu * float(table.get_width())), uint(fh * float(table.get_height())))).xy;
        s.value = cell.x;
        s.state = int(cell.y);
        if (s.state >= 32) {
            s.state -= 32;
            s.dim = u.target.w;     // the sampler's dimming strength
        }
    }
    float3 c = volumeColour(s, false, px, u.style, palette).rgb;
    if (u.gridColor.a > 0.0f) {
        // Height grid lines every `grid.y` of the table (in fraction units), and u lines every `grid.x`.
        const float pxPerH = transposed ? (u.rect.z - u.rect.x) / (u.window.w - u.window.z)
                                        : (u.rect.w - u.rect.y) / (u.window.w - u.window.z);
        const float pxPerU = transposed ? (u.rect.w - u.rect.y) / (u.window.y - u.window.x)
                                        : (u.rect.z - u.rect.x) / (u.window.y - u.window.x);
        float cover = 0.0f;
        if (u.grid.y > 0.0f) {
            const float k = fh / u.grid.y;
            cover = metal::max(cover, metal::saturate(u.grid.z + 0.5f - metal::fabs(k - metal::rint(k)) * u.grid.y * pxPerH));
        }
        if (u.grid.x > 0.0f) {
            const float k = (fu - 0.5f) / u.grid.x;
            cover = metal::max(cover, metal::saturate(u.grid.z + 0.5f - metal::fabs(k - metal::rint(k)) * u.grid.x * pxPerU));
        }
        c = metal::mix(c, u.gridColor.rgb, cover * u.gridColor.a);
    }
    return float4(c, 1.0f);
}
