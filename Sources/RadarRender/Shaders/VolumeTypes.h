// Layouts shared by the volume-sampling shaders (sections, CAPPI, MAX, column products, side panels).
// Mirrored in Swift by Volume/VolumeShaderTypes.swift; every member is a 16-byte vector (or an array of
// them) so both sides agree without padding rules. VolumeLayoutTests checks sizes and offsets.
#pragma once
#include <metal_stdlib>
#include "ShaderTypes.h"

#define kVolumeMaxSweeps 32
#define kVolumeMaxBands 66
#define kVolumeRangeCells 1024
#define kSectionMaxSegments 32

/// One sweep of the sampling table. Entries are sorted by elevation; sweeps whose elevations agree within
/// the grouping tolerance form an elevation group, finest gates first.
struct VolumeSweepEntry {
    metal::float4 elevation;     // x = elevation (rad), y = sin, z = cos, w = elevation group index
    metal::float4 edges;         // x = sin(e − b), y = cos(e − b), z = sin(e + b), w = cos(e + b); b = half beam width
    metal::float4 range;         // x = range start (m), y = 1 / range step (1/m), z = max range (m), w = range step (m)
    metal::float4 grid;          // x = bins, y = rays, z = gain, w = offset
    metal::int4   index;         // x = file-order sweep index, y = this entry, z = first entry of the group, w = group size
};

/// Slant-range band [from, to): the sweeps that cover every range inside it, one per elevation group
/// (the finest-gated one), ascending in elevation. Their elevations are repeated here so the θ search is
/// a handful of independent vector compares instead of a chain of dependent loads.
struct VolumeBand {
    metal::float4 limits;        // x = from (m), y = to (m), z = entry count, w = 0
    metal::uint4  entries[2];    // up to 32 entry indices, one byte each (little-endian within each word)
    metal::float4 elevations[8]; // the entries' elevations (rad), ascending; unused slots 1e9
};

/// Everything about the volume the shaders need, one constant buffer per (volume, quantity, selection).
struct VolumeTable {
    metal::float4 earth;         // x = effective earth radius R' (m), y = earth radius a (m), z = a / R', w = antenna height (m MSL)
    metal::float4 beam;          // x = half beam width (rad), y = undetect floor (physical), z = largest ground reach (m), w = range-folded code (0 = none)
    metal::int4   counts;        // x = entries, y = bands, z = flags (1 interpolable, 2 undetect is floor), w = groups
    metal::float4 reserved;      // x = narrowest ray width (rad); y = range cells per metre (kVolumeRangeCells / cell span); z = smallest range step (m); w = low-confidence dimming strength (0 = off; VolumeTextures.dimPlanes)
    VolumeSweepEntry entries[kVolumeMaxSweeps];
    VolumeBand bands[kVolumeMaxBands];
    /// Slant range → band: cell i (i / reserved.y ≤ r < (i + 1) / reserved.y) holds a band starting at or
    /// before the cell (one byte per cell); the band search continues upward from there.
    metal::uint4 rangeCells[kVolumeRangeCells / 16];
};

/// Argument buffer: the existing per-(sweep, quantity) plane buffers (the CPU planes themselves, zero-copy;
/// codes row-major, row stride = the entry's bin count) and per-sweep azimuth LUTs, in table-entry order.
/// Written with `gpuAddress` / `gpuResourceID` (Metal 3, tier-2 argument buffers).
struct VolumeTextures {
    const device ushort* planes[kVolumeMaxSweeps];
    metal::array<metal::texture1d<float>, kVolumeMaxSweeps> luts;
    /// Low-confidence dimming (read only when the table's reserved.w > 0): per entry the companion quantity's plane
    /// (VCONF: same gates, same layout) and the code below which a gate with a value is dimmed (0 = none on that entry).
    const device ushort* dimPlanes[kVolumeMaxSweeps];
    uint dimBelow[kVolumeMaxSweeps];
};

/// Colours of the non-data states and the colour axis.
struct VolumeStyleUniforms {
    metal::float4 undetectColor;
    metal::float4 nodataColor;   // background under the nodata hatch
    metal::float4 hatchColor;    // nodata hatch lines
    metal::float4 gapColor;      // between beams (beam mode)
    metal::float4 outsideColor;  // below the lowest beam / above the highest (inside the radar's reach)
    metal::float4 pseudoColor;   // hatch drawn over pseudo-CAPPI fill and open-ended echo tops
    metal::float4 hatch;         // x = nodata hatch period (px), y = width (px), z = pseudo hatch period (px), w = width (px)
    ScaleUniforms scale;
    metal::float4 foldedColor;   // range-folded gates (NEXRAD's purple)
};

/// One great-circle segment of a section path, in the radar's ENU frame on the unit sphere.
struct SectionSegment {
    metal::float4 a;             // xyz = start unit vector, w = segment angle (rad)
    metal::float4 b;             // xyz = unit tangent at the start (direction of travel), w = path distance at the start (m)
    metal::float4 pole;          // xyz = unit normal of the great circle (to the left of travel), w = length (m)
};

/// A vertical section drawn into one rectangle.
struct SectionUniforms {
    metal::float4 rect;          // x0, y0, x1, y1 framebuffer pixels
    metal::float4 target;        // x, y = render-target size (px); z = segment count; w = sampling mode
    metal::float4 axes;          // x = path distance at x0 (m); y = metres per px along the path; z = altitude at y0 (m MSL); w = metres per px vertically
    metal::float4 slab;          // x = half-width (m); y = samples across (1…16); z = operator (0 off, 1 max, 2 mean, 3 min); w = flags: 1 adaptive, 2 per pixel
    metal::float4 grid;          // x = distance step (m); y = altitude step (m); z = grid half width (px); w = beam-line half width (px)
    metal::float4 gridColor;     // alpha 0 = no grid
    metal::float4 beamLineColor; // alpha 0 = no beam-centre lines
    metal::float4 referenceAltitudes; // up to four horizontal reference lines (m MSL); < −1e8 = unused
    metal::float4 referenceColors[4];
    metal::float4 radarMarker;   // x, y = marker apex pixel; z = opacity (0 = none); w = size (px)
    metal::float4 radarColor;
    VolumeStyleUniforms style;
};

/// A plan view (CAPPI, layer MAX/min/mean, echo top, VIL) in the PPI's camera.
struct PlanUniforms {
    metal::float4 rect;          // x0, y0, x1, y1 framebuffer pixels
    metal::float4 target;        // x, y = render-target size (px); z = product; w = sampling mode
    metal::float4 cameraInRadar; // as PPIUniforms
    metal::float4 rotation0;
    metal::float4 rotation1;
    metal::float4 rotation2;
    metal::float4 projection;    // x, y = camera-centre pixel; z = metres per pixel; w = 1 / earth radius
    metal::float4 layer;         // x = altitude or layer bottom (m above antenna); y = layer top (m above antenna); z = threshold; w = reflectivity cap (dBZ)
    metal::int4   options;       // x = operator (1 max, 2 mean, 3 min); y = pseudo-CAPPI fill (0/1); z = echo-top output (0 height, 1 uncertainty); w = 0
    VolumeStyleUniforms style;
};

/// Side-panel projection (compute): max/min/mean along one horizontal axis of a box, per (u, height) cell.
struct ProjectionUniforms {
    metal::float4 centre;        // xyz = box centre unit vector (radar ENU); w = sampling mode
    metal::float4 axisU;         // xyz = panel horizontal axis at the centre (unit, radar ENU); w = half extent along u (m)
    metal::float4 axisV;         // xyz = projection axis at the centre; w = half extent along v (m)
    metal::float4 cells;         // x = cells along u; y = cells in height; z = steps along v; w = operator
    metal::float4 heights;       // x = bottom altitude (m above antenna); y = top altitude (m above antenna); z, w = 0
};

/// Draws a precomputed side panel into a rectangle.
struct PanelUniforms {
    metal::float4 rect;          // x0, y0, x1, y1 framebuffer pixels
    metal::float4 target;        // x, y = render-target size (px); z = transposed (0/1); w = low-confidence dimming strength
    metal::float4 window;        // x = u at x0, y = u at x1 (table fractions 0…1); z = height fraction at y0, w = at y1
    metal::float4 grid;          // x = u step (fraction), y = height step (fraction), z = grid half width (px), w = 0
    metal::float4 gridColor;
    VolumeStyleUniforms style;
};
