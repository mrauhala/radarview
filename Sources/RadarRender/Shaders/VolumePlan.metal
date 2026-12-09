// Plan views that cut the volume, in the PPI's map camera: CAPPI (with pseudo-CAPPI fill), layer
// MAX / mean / min, echo top, VIL and the lowest sweep. The pixel → radar-frame mapping is the PPI's
// (PolarLookup.h), so a plan view registers pixel-exactly with a PPI drawn with the same camera.
// The per-column products themselves are in VolumePlanEval.h (shared with the composites).
#include <metal_stdlib>
#include "VolumePlanEval.h"
using namespace metal;

vertex VolumeQuadOut planVertex(uint vid [[vertex_id]], constant PlanUniforms& u [[buffer(0)]]) {
    VolumeQuadOut out;
    out.position = volumeQuadCorner(vid, u.rect, u.target);
    return out;
}

/// Framebuffer pixel → ground angle and direction in the radar frame. Steps 1–3 of locateGate, verbatim.
static inline bool planColumn(float2 px, constant PlanUniforms& u, constant VolumeTable& t,
                              thread float& gamma, thread float2& eastNorth) {
    float tt;
    const float3 p = cameraPixelToRadarFrame(px, u.projection, u.cameraInRadar, u.rotation0.xyz, u.rotation1.xyz,
                                             u.rotation2.xyz, tt);
    eastNorth = p.xy;
    if (tt < 0.0f) { return false; }
    gamma = atanSmall(tt);
    return gamma * t.earth.y <= t.beam.z;
}

static inline PlanProductParameters planParameters(constant PlanUniforms& u) {
    PlanProductParameters q;
    q.layer = u.layer;
    q.options = u.options;
    q.mode = int(u.target.w);
    return q;
}

static inline PlanResult evaluatePlan(float2 px, int product, constant PlanUniforms& u, constant VolumeTable& t,
                                      constant VolumeTextures& tex) {
    float gamma;
    float2 en;
    if (!planColumn(px, u, t, gamma, en)) { return planEmpty(); }
    return planProductAt(product, gamma, en, planParameters(u), t, tex);
}

static inline float4 planColour(PlanResult r, float2 px, constant PlanUniforms& u, texture2d<float> palette) {
    if (!r.covered || r.sample.state == kVolOutside) { discard_fragment(); }
    return volumeColour(r.sample, r.pseudo, px, u.style, palette);
}

fragment float4 cappiFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                              constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]],
                              texture2d<float> palette [[texture(0)]]) {
    return planColour(evaluatePlan(in.position.xy, kPlanCAPPI, u, t, tex), in.position.xy, u, palette);
}

fragment float4 layerFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                              constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]],
                              texture2d<float> palette [[texture(0)]]) {
    return planColour(evaluatePlan(in.position.xy, kPlanLayer, u, t, tex), in.position.xy, u, palette);
}

fragment float4 echoTopFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                                constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]],
                                texture2d<float> palette [[texture(0)]]) {
    return planColour(evaluatePlan(in.position.xy, kPlanEchoTop, u, t, tex), in.position.xy, u, palette);
}

fragment float4 vilFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                            constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]],
                            texture2d<float> palette [[texture(0)]]) {
    return planColour(evaluatePlan(in.position.xy, kPlanVIL, u, t, tex), in.position.xy, u, palette);
}

fragment float4 lowestFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                               constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]],
                               texture2d<float> palette [[texture(0)]]) {
    return planColour(evaluatePlan(in.position.xy, kPlanLowest, u, t, tex), in.position.xy, u, palette);
}

/// Test/debug output: (value, state, entry code, weight) per pixel; for echo tops w = uncertainty (km, −1
/// open); pseudo fill adds 8 to the state; uncovered pixels read as state 0 with value −1.
fragment float4 planDebugFragment(VolumeQuadOut in [[stage_in]], constant PlanUniforms& u [[buffer(0)]],
                                  constant VolumeTable& t [[buffer(1)]], constant VolumeTextures& tex [[buffer(2)]]) {
    const PlanResult r = evaluatePlan(in.position.xy, int(u.target.z), u, t, tex);
    if (!r.covered) { return float4(-1.0f, 0.0f, -1.0f, 0.0f); }
    float4 o = debugOutput(r.sample);
    if (r.pseudo) { o.y += 8.0f; }
    if (int(u.target.z) == kPlanEchoTop) { o.w = r.aux; }
    return o;
}
