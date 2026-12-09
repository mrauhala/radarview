// Framebuffer pixel → radar gate. Mirrors PolarSampler (CPU reference, double precision).
//
// 1. Pixel → metres in the camera's azimuthal-equidistant plane.
// 2. → point on the unit sphere, kept as a small offset d from the camera centre (camera ENU frame).
// 3. Rotate d into the radar's ENU frame and add the camera centre's position there (computed in double
//    on the CPU), so everything stays radar-relative and small: no large-magnitude cancellation in fp32.
// 4. → ground angle from the radar, → slant range (4/3 earth), → bin; direction → ray through the
//    per-sweep azimuth LUT, indexed by a pseudo-angle (no atan2).
//
// Every angle involved is small (< 0.5 rad from the camera centre, < 0.12 rad from the radar), so sin, cos
// and atan are evaluated with short Taylor series: exact to fp32 rounding and far cheaper than the
// precise library functions. Larger angles take the precise path (rare: very zoomed-out views).
//
// Compiled with SwiftPM's fast-math defaults. Measured worst-case gate-edge error against the double
// reference: ~5 cm at 150–230 km from the radar, i.e. two to three ulp of the fp32 radar-relative unit
// vector (ulp ≈ 2.4 cm there). `#pragma METAL fp math_mode(safe)` bought < 1 cm at 3× the cost.
#pragma once
#include <metal_stdlib>
#include "ShaderTypes.h"

enum GateStateCode : int {
    kGateOutside = 0,
    kGateValue = 1,
    kGateUndetect = 2,
    kGateNodata = 3,
    kGateNoRay = 4,
    kGateRangeFolded = 5,   // the moment's range-folded code (NEXRAD); never from the lookup itself
};

struct PolarLocation {
    int state;          // kGateOutside, kGateValue (ray and bin valid) or kGateNoRay
    int ray;
    int bin;
    float binPosition;  // continuous bin coordinate, (r − rangeStart) / rangeStep
    float2 eastNorth;   // direction from the radar (unnormalised), for the true azimuth when smoothing
};

/// Pseudo-angle in [0, 4), monotonic in azimuth (clockwise from north). Mirrors AzimuthLUT.pseudoAngle.
static inline float pseudoAngle(float x, float y) {
    const float ax = metal::fabs(x);
    const float ay = metal::fabs(y);
    if (ax + ay == 0.0f) { return 0.0f; }
    if (x >= 0.0f) { return y >= 0.0f ? x / (x + y) : 1.0f + ay / (x + ay); }
    return y < 0.0f ? 2.0f + ax / (ax + ay) : 3.0f + y / (ax + y);
}

/// Azimuth in degrees from an (east, north) direction.
static inline float azimuthDegrees(float2 en) {
    float a = metal::precise::atan2(en.x, en.y) * (180.0f / M_PI_F);
    return a < 0.0f ? a + 360.0f : a;
}

/// Steps shared by the PPI and the volume plan views. Framebuffer pixel → offset from the camera centre on
/// the unit sphere (azimuthal equidistant, `projection` = centre pixel, metres per pixel, 1 / R) → the same
/// point in the radar's ENU frame (rotation columns r0…r2; `cameraInRadar.xyz` = camera centre, `.w` = its
/// z − 1, kept exact). `t` receives tan(ground angle) = horizontal / z, or −1 when the point is behind the
/// radar's horizon plane or beyond ~760 km (no radar reaches).
static inline float3 cameraPixelToRadarFrame(float2 px, float4 projection, float4 cameraInRadar,
                                             float3 r0, float3 r1, float3 r2, thread float& t) {
    const float2 xy = float2(px.x - projection.x, projection.y - px.y) * projection.z;
    const float2 a = xy * projection.w;               // radians
    const float c2 = metal::dot(a, a);                // c²
    float sinOverC;                                   // sin(c) / c
    float cosMinusOne;                                // cos(c) − 1
    if (c2 < 0.25f) {
        sinOverC = 1.0f + c2 * (-1.0f / 6.0f + c2 * (1.0f / 120.0f + c2 * (-1.0f / 5040.0f)));
        cosMinusOne = c2 * (-0.5f + c2 * (1.0f / 24.0f + c2 * (-1.0f / 720.0f + c2 * (1.0f / 40320.0f))));
    } else {
        const float c = metal::precise::sqrt(c2);
        sinOverC = metal::precise::sin(c) / c;
        cosMinusOne = metal::precise::cos(c) - 1.0f;
    }
    const float3 d = float3(a * sinOverC, cosMinusOne);
    const float3 q = r0 * d.x + r1 * d.y + r2 * d.z;
    const float3 p = float3(cameraInRadar.x + q.x, cameraInRadar.y + q.y, 1.0f + (cameraInRadar.w + q.z));
    t = -1.0f;
    if (p.z > 0.0f) {
        const float tt = metal::sqrt(p.x * p.x + p.y * p.y) / p.z;
        if (tt <= 0.12f) { t = tt; }
    }
    return p;
}

static inline PolarLocation locateGate(float2 px, constant PPIUniforms& u, metal::texture1d<float> azimuthLUT) {
    PolarLocation out;
    out.state = kGateOutside;
    out.ray = -1;
    out.bin = -1;
    out.binPosition = -1.0f;
    out.eastNorth = float2(0.0f);

    // Steps 1–3: pixel → unit-sphere point in the radar frame → tangent of the ground angle.
    float t;
    const float3 p = cameraPixelToRadarFrame(px, u.projection, u.cameraInRadar, u.rotation0.xyz, u.rotation1.xyz,
                                             u.rotation2.xyz, t);
    out.eastNorth = p.xy;
    if (t < 0.0f) { return out; }                     // behind the horizon or beyond ~760 km

    // Ground angle γ = atan(h / z) (small), then φ = γ · R / Re on the effective earth.
    const float t2 = t * t;
    const float gamma = t * (1.0f + t2 * (-1.0f / 3.0f + t2 * (1.0f / 5.0f + t2 * (-1.0f / 7.0f + t2 * (1.0f / 9.0f)))));
    const float phi = gamma * u.beam.w;
    const float p2 = phi * phi;
    const float sinPhi = phi * (1.0f + p2 * (-1.0f / 6.0f + p2 * (1.0f / 120.0f + p2 * (-1.0f / 5040.0f))));
    const float cosPhi = 1.0f + p2 * (-0.5f + p2 * (1.0f / 24.0f + p2 * (-1.0f / 720.0f)));

    // Slant range under the effective-earth model: r = Re sin φ / cos(φ + θ).
    const float denominator = cosPhi * u.beam.z - sinPhi * u.beam.y;
    if (denominator <= 1.0e-6f) { return out; }
    const float r = u.beam.x * sinPhi / denominator;
    const float binPosition = (r - u.grid.z) * u.grid.w;
    out.binPosition = binPosition;
    if (!(binPosition >= 0.0f) || binPosition >= u.grid.x) { return out; }
    out.bin = int(binPosition);

    const float pseudo = pseudoAngle(p.x, p.y);
    const int cell = metal::clamp(int(pseudo * 900.0f), 0, 3599);
    const float4 entry = azimuthLUT.read(uint(cell));
    const float ray = pseudo < entry.z ? entry.x : entry.y;
    if (ray < 0.0f || ray >= u.grid.y) {
        out.state = kGateNoRay;
        return out;
    }
    out.ray = int(ray);
    out.state = kGateValue;
    return out;
}
