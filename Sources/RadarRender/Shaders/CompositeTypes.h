// Multi-radar composites: several radars' volumes sampled natively at the same point and combined.
// Swift mirrors in Composite/CompositeShaderTypes.swift; layouts checked by the layout tests.
#pragma once
#include <metal_stdlib>
#include "VolumeTypes.h"

#define kCompositeMaxRadars 16

/// One radar of a composite: its sweep table and plane/LUT argument buffer (written with `gpuAddress`).
/// Static for a set of samplers.
struct CompositeRadarPointers {
    constant VolumeTable* table;
    constant VolumeTextures* textures;
};

/// Where a radar sits relative to the drawing's frame (plan views: the map camera's ENU frame; sections and
/// bricks: the composite's session frame). Per draw, computed in double on the CPU.
struct CompositeRadarFrame {
    metal::float4 origin;      // xyz = the frame's centre as a unit vector in the radar's ENU frame; w = its z − 1, exact
    metal::float4 rotation0;   // frame ENU → radar ENU rotation, columns (xyz; w unused)
    metal::float4 rotation1;
    metal::float4 rotation2;
    metal::float4 info;        // x = weight (> 0), y = ground reach (m), z = session radar index, w = antenna altitude (m MSL)
    metal::float4 extra;       // plans: x, y = params.layer.x, .y above this radar's antenna (from double);
                               // sections: x, y = antenna pixel, z = marker opacity (0: none), w = triangle height (px)
};

/// How the radars combine, and what is shown.
struct CompositeParameters {
    metal::int4 counts;        // x = radars, y = method (0 max, 1 nearest, 2 lowest beam, 3 weighted mean),
                               // z = diagnostic (0 value, 1 source radar, 2 lowest beam altitude (km), 3 radars measuring, 4 A − B),
                               // w = flags (1: mean in linear Z — reflectivity of point products)
    metal::int4 pair;          // x, y = radars (member indices) of the difference A − B, −1 none; z = product; w = sampling mode
    metal::float4 weighting;   // x = range scale L (m), y = height scale H (m): w = weight / (1 + (s/L)²) · exp(−(Δh/H)²);
                               // z = value of undetect in a linear-Z mean and in differences (dBZ); w = 0
    metal::float4 layer;       // as PlanUniforms.layer, heights in m above mean sea level (each radar subtracts its antenna)
    metal::int4 options;       // as PlanUniforms.options
};

struct CompositePlanUniforms {
    PlanUniforms plan;         // rect, target, projection, style (camera/rotation fields unused)
    CompositeParameters params;
    CompositeRadarFrame radars[kCompositeMaxRadars];
};

struct CompositeSectionUniforms {
    SectionUniforms section;   // segments are in the session frame (slab and beam lines unused)
    CompositeParameters params;
    CompositeRadarFrame radars[kCompositeMaxRadars];
};

/// Brick builds: the session frame is the brick's AEQD centre.
struct CompositeBrickUniforms {
    CompositeParameters params;
    CompositeRadarFrame radars[kCompositeMaxRadars];
};
