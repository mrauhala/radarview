// Combining several radars at one point. Each radar is sampled natively (its own sweep table and planes,
// exactly as a single-radar view would sample it) and the contributions are combined by the composite method.
// Mirrors CompositeReference (CPU, double).
//
// Methods (a radar "measures" a point when its sample there is a value or undetect; radars that do not —
// below / above the beams, gaps, nodata — never win over one that does):
//   max         the largest value (undetect only when no radar has a value)
//   nearest     the measuring radar with the smallest ground distance
//   lowest beam the measuring radar whose lowest sweep is lowest above this column (m MSL)
//   mean        weighted mean, w = weight / (1 + (s/L)²) · exp(−(Δh/H)²) with s the ground distance and Δh the
//               distance of the contributing beam centre from the product's reference height; reflectivity
//               point products average linear Z (undetect counts at the floor value), others physical values
//               (undetect not averaged). Velocity is never averaged (the CPU resolves it to nearest).
// Ties go to the lower member index.
#pragma once
#include <metal_stdlib>
#include "VolumePlanEval.h"
#include "CompositeTypes.h"

enum CompositeMethodCode : int {
    kCompMax = 0,
    kCompNearest = 1,
    kCompLowestBeam = 2,
    kCompMean = 3,
};

enum CompositeDiagnosticCode : int {
    kDiagValue = 0,
    kDiagSource = 1,       // session index of the radar that decided (mean: the heaviest)
    kDiagBeamHeight = 2,   // lowest beam-centre altitude over the column among the radars reaching it (km MSL)
    kDiagCount = 3,        // radars measuring the point
    kDiagDifference = 4,   // A − B where both measure (undetect at the floor value)
};

constant float kEarthRadius = 6371000.0f;

/// Unit-sphere offset of an azimuthal-equidistant point (x, y in m from the centre) from the centre: the
/// first step of cameraPixelToRadarFrame, verbatim.
static inline float3 aeqdOffset(float2 xy, float inverseRadius) {
    const float2 a = xy * inverseRadius;
    const float c2 = metal::dot(a, a);
    float sinOverC;
    float cosMinusOne;
    if (c2 < 0.25f) {
        sinOverC = 1.0f + c2 * (-1.0f / 6.0f + c2 * (1.0f / 120.0f + c2 * (-1.0f / 5040.0f)));
        cosMinusOne = c2 * (-0.5f + c2 * (1.0f / 24.0f + c2 * (-1.0f / 720.0f + c2 * (1.0f / 40320.0f))));
    } else {
        const float c = metal::precise::sqrt(c2);
        sinOverC = metal::precise::sin(c) / c;
        cosMinusOne = metal::precise::cos(c) - 1.0f;
    }
    return float3(a * sinOverC, cosMinusOne);
}

static inline float3 cameraPixelOffset(float2 px, float4 projection) {
    return aeqdOffset(float2(px.x - projection.x, projection.y - px.y) * projection.z, projection.w);
}

/// The offset rotated into a radar's frame (the second step of cameraPixelToRadarFrame, verbatim); t = tan of
/// the ground angle, or −1 beyond ~760 km.
static inline float3 offsetToRadarFrame(float3 d, constant CompositeRadarFrame& f, thread float& t) {
    const float3 q = f.rotation0.xyz * d.x + f.rotation1.xyz * d.y + f.rotation2.xyz * d.z;
    const float3 p = float3(f.origin.x + q.x, f.origin.y + q.y, 1.0f + (f.origin.w + q.z));
    t = -1.0f;
    if (p.z > 0.0f) {
        const float tt = metal::sqrt(p.x * p.x + p.y * p.y) / p.z;
        if (tt <= 0.12f) { t = tt; }
    }
    return p;
}

/// Beam-centre altitude (m MSL) of the radar's lowest sweep reaching this column; 1e9 when none does.
static inline float lowestBeamAltitude(constant VolumeTable& t, float sinPhi, float cosPhiM1) {
    int k = 0;
    while (k < t.counts.x) {
        const int size = t.entries[k].index.w;
        float r;
        const int chosen = coveringEntry(t, k, size, sinPhi, cosPhiM1, r);
        k += size;
        if (chosen < 0) { continue; }
        constant VolumeSweepEntry& e = t.entries[chosen];
        return rayHeight(e.elevation.y, e.elevation.z, sinPhi, cosPhiM1, t.earth.x) + t.earth.w;
    }
    return 1.0e9f;
}

/// The entry whose beam centre is nearest a sample (interpolated samples lean on the heavier side).
static inline int nearestEntryOf(VolumeSample s) {
    return (s.entry2 >= 0 && s.weight > 0.5f) ? s.entry2 : s.entry;
}

/// One radar's contribution at a point.
struct CompositeContribution {
    PlanResult r;
    float distance;     // ground distance from the radar (m)
    float lowestBeam;   // m MSL; 1e9 none
    float dh;           // contributing beam centre from the reference height (m); columns 0
};

/// A plan product's contribution: `q` with heights above this radar's antenna.
static inline CompositeContribution compositePlanContribution(float gamma, float2 en, int product, PlanProductParameters q,
                                                              constant VolumeTable& t, constant VolumeTextures& tex) {
    CompositeContribution c;
    c.r = planProductAt(product, gamma, en, q, t, tex);
    c.distance = gamma * t.earth.y;
    const float phi = gamma * t.earth.z;
    const float sinPhi = sinSmall(phi);
    const float cosPhiM1 = cosMinusOneSmall(phi);
    c.lowestBeam = lowestBeamAltitude(t, sinPhi, cosPhiM1);
    c.dh = 0.0f;
    if (product == kPlanCAPPI || product == kPlanLowest) {
        const int k = nearestEntryOf(c.r.sample);
        if (k >= 0) {
            constant VolumeSweepEntry& e = t.entries[k];
            const float centre = rayHeight(e.elevation.y, e.elevation.z, sinPhi, cosPhiM1, t.earth.x);
            c.dh = product == kPlanCAPPI ? metal::fabs(centre - q.layer.x) : metal::max(centre, 0.0f);
        }
    }
    return c;
}

/// A point sample's contribution (sections, bricks): `h` metres above this radar's antenna.
static inline CompositeContribution compositePointContribution(float gamma, float2 en, float h, int mode,
                                                               constant VolumeTable& t, constant VolumeTextures& tex) {
    CompositeContribution c;
    const VolumePoint p = volumePoint(gamma, en.x, en.y, h, t);
    c.r = planEmpty();
    c.r.covered = true;
    c.r.sample = sampleVolume(p, mode, t, tex);
    c.distance = gamma * t.earth.y;
    c.lowestBeam = lowestBeamAltitude(t, p.sinPhi, p.cosPhiM1);
    c.dh = 0.0f;
    const int k = nearestEntryOf(c.r.sample);
    if (k >= 0) {
        constant VolumeSweepEntry& e = t.entries[k];
        c.dh = metal::fabs(rayHeight(e.elevation.y, e.elevation.z, p.sinPhi, p.cosPhiM1, t.earth.x) - h);
    }
    return c;
}

struct CompositeAccumulator {
    PlanResult best;
    int bestRadar;      // session index; −1 none
    int bestClass;      // 2 value, 1 undetect, 0 none
    float bestKey;
    float sumW;
    float sumWV;
    int valueCount;
    int undetectWeighted;
    int measured;
    int covered;
    int fallback;
    float lowestBeam;
    float a;
    float b;
    int aState;
    int bState;
    float anyDim;       // mean: the largest low-confidence dimming of the values averaged
};

static inline CompositeAccumulator makeCompositeAccumulator() {
    CompositeAccumulator a;
    a.best = planEmpty();
    a.bestRadar = -1;
    a.bestClass = 0;
    a.bestKey = 0.0f;
    a.sumW = 0.0f;
    a.sumWV = 0.0f;
    a.valueCount = 0;
    a.undetectWeighted = 0;
    a.measured = 0;
    a.covered = 0;
    a.fallback = kVolOutside;
    a.lowestBeam = 1.0e9f;
    a.a = 0.0f;
    a.b = 0.0f;
    a.aState = kVolOutside;
    a.bState = kVolOutside;
    a.anyDim = 0.0f;
    return a;
}

/// 10^(dBZ / 10).
static inline float linearZ(float dbz) { return metal::exp2(dbz * 0.33219280948873623f); }

static inline void compositeAdd(thread CompositeAccumulator& a, CompositeContribution c, int member,
                                constant CompositeRadarFrame& f, constant CompositeParameters& q) {
    if (!c.r.covered) { return; }
    a.covered += 1;
    const int s = c.r.sample.state;
    const float v = c.r.sample.value;
    a.lowestBeam = metal::min(a.lowestBeam, c.lowestBeam);
    if (member == q.pair.x) { a.a = v; a.aState = s; }
    if (member == q.pair.y) { a.b = v; a.bState = s; }
    const int cls = s == kVolValue ? 2 : (s == kVolUndetect ? 1 : 0);
    if (cls == 0) {
        if (statePriority(s) > statePriority(a.fallback)) { a.fallback = s; }
        return;
    }
    a.measured += 1;
    float key;
    bool better;
    switch (q.counts.y) {
    case kCompMax:
        key = cls == 2 ? v : -1.0e30f;
        better = cls > a.bestClass || (cls == a.bestClass && key > a.bestKey);
        break;
    case kCompNearest:
        key = -c.distance;
        better = a.bestClass == 0 || key > a.bestKey;
        break;
    case kCompLowestBeam:
        key = -c.lowestBeam;
        better = a.bestClass == 0 || key > a.bestKey;
        break;
    default: {
        const float x = c.distance / q.weighting.x;
        const float y = c.dh / q.weighting.y;
        // Bounded below (never 0): a point only one far radar sees still gets its value.
        const float w = f.info.x / (1.0f + x * x) * metal::exp(-metal::min(y * y, 40.0f));
        if ((q.counts.w & 1) != 0) {
            a.sumW += w;
            a.sumWV += w * (cls == 2 ? linearZ(v) : linearZ(q.weighting.z));
            // Undetect, or a value interpolated against an undetect side: a mean below the scale fades out as undetect.
            if (cls == 1 || c.r.sample.floored != 0) { a.undetectWeighted = 1; }
        } else if (cls == 2) {
            if (c.r.sample.floored != 0) { a.undetectWeighted = 1; }
            a.sumW += w;
            a.sumWV += w * v;
        }
        if (cls == 2) {
            a.valueCount += 1;
            a.anyDim = metal::max(a.anyDim, c.r.sample.dim);
        }
        key = w;
        better = a.bestClass == 0 || key > a.bestKey;
        break;
    }
    }
    if (better) {
        a.best = c.r;
        a.bestRadar = int(f.info.z);
        a.bestClass = cls;
        a.bestKey = key;
    }
}

struct CompositeResult {
    VolumeSample sample;
    bool covered;       // some radar reaches the point
    bool pseudo;
    float aux;
    int source;         // session index; −1 none
    int measured;
};

static inline CompositeResult compositeFinish(CompositeAccumulator a, constant CompositeParameters& q) {
    CompositeResult o;
    o.sample = planEmpty().sample;
    o.covered = a.covered > 0;
    o.pseudo = false;
    o.aux = 0.0f;
    o.source = a.measured > 0 ? a.bestRadar : -1;
    o.measured = a.measured;
    if (!o.covered) { return o; }
    switch (q.counts.z) {
    case kDiagCount:
        o.sample.state = kVolValue;
        o.sample.value = float(a.measured);
        return o;
    case kDiagBeamHeight:
        if (a.lowestBeam < 1.0e8f) {
            o.sample.state = kVolValue;
            o.sample.value = a.lowestBeam * 0.001f;
        } else {
            o.sample.state = a.fallback;
        }
        return o;
    case kDiagDifference: {
        const bool aMeasured = a.aState == kVolValue || a.aState == kVolUndetect;
        const bool bMeasured = a.bState == kVolValue || a.bState == kVolUndetect;
        if (!aMeasured || !bMeasured) {
            o.sample.state = kVolOutside;
        } else if (a.aState == kVolUndetect && a.bState == kVolUndetect) {
            o.sample.state = kVolUndetect;
        } else {
            const float va = a.aState == kVolValue ? a.a : q.weighting.z;
            const float vb = a.bState == kVolValue ? a.b : q.weighting.z;
            o.sample.state = kVolValue;
            o.sample.value = va - vb;
            o.sample.floored = (a.aState == kVolUndetect || a.bState == kVolUndetect) ? 1 : 0;
        }
        return o;
    }
    default:
        break;
    }
    if (a.measured == 0) {
        o.sample.state = a.fallback;
        return o;
    }
    if (q.counts.z == kDiagSource) {
        o.sample.state = kVolValue;
        o.sample.value = float(a.bestRadar);
        return o;
    }
    o.pseudo = a.best.pseudo;
    o.aux = a.best.aux;
    if (q.counts.y != kCompMean) {
        o.sample = a.best.sample;
        return o;
    }
    o.sample.entry = a.best.sample.entry;
    if (a.valueCount == 0) {
        o.sample.state = kVolUndetect;
    } else if ((q.counts.w & 1) != 0) {
        o.sample.state = kVolValue;
        o.sample.value = metal::log2(a.sumWV / a.sumW) * 3.0102999566398120f;   // 10 log10
        o.sample.floored = a.undetectWeighted;
        o.sample.dim = a.anyDim;
    } else {
        o.sample.state = kVolValue;
        o.sample.value = a.sumWV / a.sumW;
        o.sample.floored = a.undetectWeighted;
        o.sample.dim = a.anyDim;
    }
    return o;
}
