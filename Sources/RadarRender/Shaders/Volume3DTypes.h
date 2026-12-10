// Uniforms of the 3D volume view: brick resampling, macro-cell grid, ray marching, scene geometry.
// Every member is 16 bytes; Volume3DShaderTypes.swift mirrors these and ShaderLayoutTests checks the sizes.
#pragma once
#include <metal_stdlib>

/// Brick codes: R16Unorm × 65535. Codes below kBrickFirstValue are states, the rest values:
/// value = lo + (code − kBrickFirstValue) · step.
#define kBrickOutside 0u      // beyond the data's reach
#define kBrickNodata 1u       // nodata / no ray
#define kBrickGap 2u          // between sweeps (beam sampling) or across a state change
#define kBrickUndetect 3u     // measured, no echo
#define kBrickAbove 4u        // above the highest beam (cone of silence)
#define kBrickBelow 5u        // below the lowest beam
#define kBrickFirstValue 8u
#define kBrickValueCodes 65527.0f
#define kOpacityEntries 256

/// Brick resampling: voxel (i, j, k) has its centre at origin + (i + ½, j + ½, k + ½) · spacing, where x and y
/// are azimuthal-equidistant ground coordinates around the radar (east, north) and z the altitude above MSL.
struct BrickUniforms {
    metal::float4 origin;     // x, y = east, north of the brick's lower corner (m); z = bottom altitude (m MSL); w = 0
    metal::float4 spacing;    // voxel size (m); w = 0
    metal::int4   dims;       // voxels; w = sampling mode
    metal::float4 coding;     // x = lo (value of the first value code), y = codes per unit value, z = hi, w = 1 to write the low-confidence brick
};

/// Macro cells of `dims.w`³ voxels (with a one-voxel apron) and their visibility under a transfer function.
struct MacroUniforms {
    metal::int4   dims;       // brick voxels; w = cell size (voxels)
    metal::int4   cells;      // macro cells; w = mode (0 opacity, 1 any value, 2 isosurface levels)
    metal::float4 coding;     // x = lo, y = value per code; z, w = 0
    metal::float4 iso;        // isosurface levels (count in cells.w mode 2: isoCount)
    metal::int4   counts;     // x = isosurface level count; y, z, w = 0
};

/// One ray-marched frame of the 3D view. World space: x east, y north (m, from the radar), z = altitude ·
/// exaggeration. Rays start at `eye`.
struct MarchUniforms {
    metal::float4 eye;        // xyz; w = tan(½ vertical field of view)
    metal::float4 right;      // xyz unit; w = width / height
    metal::float4 up;         // xyz unit; w = frame number (jitter sequence)
    metal::float4 forward;    // xyz unit; w = far distance (the depth output is distance / far)
    metal::float4 boxMin;     // brick corner (world); w = exaggeration
    metal::float4 boxMax;     // w = reference length of the opacities (true metres)
    metal::float4 clipMin;    // crop box (world, inside the brick); w = 0
    metal::float4 clipMax;
    metal::float4 plane;      // clip plane: world normal (unit) and offset; kept where dot(n, p) + w ≥ 0
    metal::int4   options;    // x = mode (0 DVR, 1 MIP, 2 min-IP, 3 isosurfaces), y = trilinear, z = skipping, w = cut faces (1 plane, 2 floor, 4 ceiling)
    metal::int4   flags;      // x = clip plane on, y = fusion (0 none, 1 quantity, 2 height), z = isosurface count, w = fusion trilinear
    metal::float4 coding;     // x = lo, y = value per code, z = step (voxels), w = jitter on (0/1)
    metal::float4 fusionCoding; // x = lo, y = value per code; z, w = 0
    metal::float4 iso;        // isosurface levels (ascending)
    metal::float4 isoAlpha;   // their opacities
    metal::float4 target;     // x, y = target size (px); z, w = sub-pixel offset of the ray (px)
    metal::float4 dims;       // brick voxels; w = macro cell size (voxels)
    metal::float4 macroDims;  // macro cells; w = maximum steps
    metal::float4 light;      // world direction towards the key light; w = ambient
    metal::float4 mask;       // reflectivity mask: x = threshold (dBZ), y = lo, z = step of its brick; w = 1 when on
    metal::int4   debug;      // x = 0 image; 1 raw (MIP: extreme value; DVR/isosurfaces: opacity), depth, steps; 2 ray interval (tA, tB, cut)
    metal::float4 dim;        // low-confidence dimming (textures 6, 7): x = strength on the brick's colours (0 off), y = on the fusion colours; z, w = 0
    metal::float4 dimColour;  // what dimmed colours are mixed towards (the background)
};

/// Scene geometry of the 3D view (ground, basemap, outlines, planes) drawn into the frame.
struct Scene3DUniforms {
    metal::float4x4 matrix;   // world → drawable clip space (the viewport's projection placed in the drawable)
    metal::float4 eye;        // world; w = exaggeration
    metal::float4 viewport;   // x, y = origin (px); z, w = size (px)
    metal::float4 depth;      // x = far distance, y = alpha of hidden parts, z = relative tolerance, w = 1 when a depth image is bound
    metal::float4 siteEast;   // radar frame (earth-centred unit vectors); w = earth radius (m)
    metal::float4 siteNorth;  // w = 0
    metal::float4 siteUp;     // w = 0
    metal::float4 footprint;  // x0, y0, x1, y1 (m): ground lines outside are not drawn (x0 > x1: no limit)
    metal::float4 colour;     // fills: straight-alpha colour
    metal::float4 shadow;     // ground shadow: x0, y0 (m) of the brick, x = 1 / width, y = 1 / height … see Scene3D.metal
};
