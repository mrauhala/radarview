// Uniform and instance layouts shared by the shaders. Mirrored in Swift by ShaderTypes.swift; every
// member is a 16-byte vector so the two layouts agree without padding rules (checked by
// ShaderLayoutTests). Change both files together.
#pragma once
#include <metal_stdlib>

/// Frame-wide values.
struct FrameUniforms {
    metal::float4 screen;        // x, y = drawable size (px); z = UI scale (px per point); w = 0
};

/// Colour axis of a scale. t = (transform(v) − t0) · invSpan; LUT row `row` of the palette atlas.
struct ScaleUniforms {
    metal::float4 axis;          // x = t0, y = 1 / (t1 − t0), z = palette row, w = LUT entry count
    metal::int4   modes;         // x = interpolation (0 continuous, 1 stepped), y = transform, z = cyclic, w = 0
    metal::float4 below;         // straight-alpha sRGB colours
    metal::float4 above;
    metal::float4 misc;          // x = smallest 1 − v accepted by the −log10(1 − v) transform
};

/// One radar sweep layer drawn into one viewport.
struct PPIUniforms {
    metal::float4 cameraInRadar; // xyz = camera-centre unit vector in the radar's ENU frame; w = z − 1 (precise)
    metal::float4 rotation0;     // columns of the rotation camera ENU → radar ENU
    metal::float4 rotation1;
    metal::float4 rotation2;
    metal::float4 projection;    // x, y = camera-centre pixel (framebuffer); z = metres per pixel; w = 1 / earth radius (1/m)
    metal::float4 beam;          // x = effective earth radius Re (m); y = sin(elevation); z = cos(elevation); w = earth radius / Re
    metal::float4 grid;          // x = bins; y = rays; z = range start (m); w = 1 / range step (1/m)
    metal::float4 encoding;      // x = gain; y = offset; z = earth radius (m); w = 0
    metal::int4   flags;         // x = smoothing; y = range-folded code (0 = the moment has no such state); z = dim below this code of the dim plane (0 = off); w = 0
    metal::float4 undetectColor;
    metal::float4 nodataColor;
    metal::float4 hatchColor;
    metal::float4 hatch;         // x = period (px); y = line width (px); z = dim strength (0…1, mix towards the background)
    ScaleUniforms scale;
    metal::float4 foldedColor;   // range-folded gates (NEXRAD's purple)
};

/// A product grid (ProductGridLayer) drawn into one plan viewport. The camera part is PPIUniforms' (site = radar).
struct ProductGridUniforms {
    metal::float4 cameraInRadar; // as PPIUniforms, for the grid's site
    metal::float4 rotation0;
    metal::float4 rotation1;
    metal::float4 rotation2;
    metal::float4 projection;
    metal::float4 grid;          // x, y = plane coordinates of point (0, 0) (m); z = 1 / spacing (1/m); w = earth radius (m)
    metal::int4   size;          // x = nx; y = ny; z = 1: reliability given; w = low-reliability style (0 dim, 1 hatch)
    metal::float4 style;         // x = reliable at or above; y = dim strength; z = hatch period (px); w = hatch line width (px)
    metal::float4 background;
    ScaleUniforms scale;
};

/// Camera for geographic vertices: camera-relative, with the centre split into hi + lo floats.
struct GeoCameraUniforms {
    metal::float4 centreHi;      // xyz = camera-centre unit vector (earth-centred), high part
    metal::float4 centreLo;      // xyz = low part
    metal::float4 east;          // camera ENU axes, earth-centred
    metal::float4 north;
    metal::float4 up;
    metal::float4 projection;    // x, y = camera-centre pixel; z = metres per pixel; w = earth radius (m)
};

/// Style of one batch of anti-aliased lines.
struct LineStyle {
    metal::float4 color;         // straight-alpha sRGB
    metal::float4 casingColor;   // drawn outside the line core
    metal::float4 widths;        // x = half core width (px); y = casing width (px); z = cos of the largest
                                 // angular distance from the camera centre still drawn; w = 0
};

/// A geographic polyline vertex: unit vector split into hi + lo floats.
struct GeoVertex {
    metal::float4 hi;            // xyz; w = 1 when a segment starts at this vertex, 0 at the end of a strip
    metal::float4 lo;            // xyz
};

/// A solid rectangle in framebuffer pixels.
struct RectInstance {
    metal::float4 rect;          // x0, y0, x1, y1
    metal::float4 color;         // straight-alpha sRGB
};

/// One glyph quad.
struct GlyphInstance {
    metal::float4 rect;          // x0, y0, x1, y1 framebuffer pixels
    metal::float4 uv;            // u0, v0, u1, v1 normalised atlas coordinates
    metal::float4 color;         // text colour
    metal::float4 halo;          // halo colour (alpha 0 = none)
};

/// The colour bar ramp.
struct ColorBarUniforms {
    metal::float4 rect;          // x0, y0, x1, y1 pixels; the ramp runs bottom (t = 0) to top (t = 1)
    ScaleUniforms scale;
};
