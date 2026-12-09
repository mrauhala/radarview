// Value → colour, shared by the PPI and the colour bar. Mirrors ColorScale.color(for:) in Swift.
#pragma once
#include <metal_stdlib>
#include "ShaderTypes.h"

static inline float transformValue(float v, constant ScaleUniforms& s) {
    if (s.modes.y == 1) {
        return -metal::precise::log10(metal::max(1.0f - v, s.misc.x));
    }
    return v;
}

/// Colour at position t in [0, 1] along the LUT.
static inline metal::float4 lutColour(float t, constant ScaleUniforms& s, metal::texture2d<float> palette) {
    const float n = s.axis.w;
    const uint row = uint(s.axis.z);
    if (s.modes.x == 1) {
        const float idx = metal::clamp(metal::floor(t * n), 0.0f, n - 1.0f);
        return palette.read(metal::uint2(uint(idx), row));
    }
    // Linear interpolation between neighbouring entries by the texture unit (one fetch).
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
    const float x = metal::clamp(t, 0.0f, 1.0f) * (n - 1.0f);
    const float2 uv = float2((x + 0.5f) / float(palette.get_width()), (float(row) + 0.5f) / float(palette.get_height()));
    return palette.sample(linear, uv);
}

/// Physical value → straight-alpha colour, with extend colours or cyclic wrap.
static inline metal::float4 colourForValue(float v, constant ScaleUniforms& s, metal::texture2d<float> palette) {
    float t = (transformValue(v, s) - s.axis.x) * s.axis.y;
    if (s.modes.z != 0) {
        t = t - metal::floor(t);
    } else {
        if (t < 0.0f) { return s.below; }
        if (t > 1.0f) { return s.above; }
    }
    return lutColour(t, s, palette);
}
