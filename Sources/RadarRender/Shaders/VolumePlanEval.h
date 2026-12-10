// Plan products of one radar at one ground column: CAPPI (with pseudo-CAPPI fill), layer MAX / mean / min,
// echo top, VIL and the lowest sweep. Shared by the single-radar plan views (VolumePlan.metal) and the
// multi-radar composites (Composite.metal), which evaluate each radar's column and combine them.
#pragma once
#include <metal_stdlib>
#include "VolumeSampling.h"

enum PlanProductCode : int {
    kPlanCAPPI = 0,
    kPlanLayer = 1,
    kPlanEchoTop = 2,
    kPlanVIL = 3,
    kPlanLowest = 4,
};

struct PlanResult {
    VolumeSample sample;
    bool covered;      // inside the radar's reach (else the pixel is not drawn)
    bool pseudo;       // pseudo-CAPPI fill, or an open-ended echo top
    float aux;         // echo top: uncertainty (km), −1 when open
};

/// Echo tops above this altitude (m MSL) are not weather (an SMHI 40° point target gave 57 km); such a gate
/// is skipped and the column searched further down. Mirrors `VolumeSamplerReference.echoTopCeiling`.
constant float kEchoTopCeiling = 20000.0f;

/// Minimum extent of an echo-top gate: one of its two neighbours along the ray must also reach the threshold,
/// so single-gate point targets (aircraft, ships, interference spikes) never set a top. Mirrors
/// `VolumeSamplerReference.echoTopSupported`.
static inline bool echoTopSupported(constant VolumeTable& t, constant VolumeTextures& tex, int k, float r, float p,
                                    float threshold) {
    const float step = t.entries[k].range.w;
    const VolumeGate a = readGate(t, tex, k, r - step, p);
    if (a.state == kVolValue && a.value >= threshold) { return true; }
    const VolumeGate b = readGate(t, tex, k, r + step, p);
    return b.state == kVolValue && b.value >= threshold;
}

static inline PlanResult planEmpty() {
    PlanResult r;
    r.sample.value = 0.0f;
    r.sample.state = kVolOutside;
    r.sample.entry = -1;
    r.sample.entry2 = -1;
    r.sample.weight = 0.0f;
    r.sample.floored = 0;
    r.sample.dim = 0.0f;
    r.covered = false;
    r.pseudo = false;
    r.aux = 0.0f;
    return r;
}

/// The parameters of a plan product for one radar: `layer` and `options` as `PlanUniforms` (heights in metres
/// above that radar's antenna), `mode` the sampling mode.
struct PlanProductParameters {
    float4 layer;
    int4 options;
    int mode;
};

// Every evaluator below takes the column's ground angle γ (inside the radar's reach) and direction (east,
// north in the radar frame), and returns a covered result.

static inline PlanResult planCAPPIAt(float gamma, float2 en, PlanProductParameters q, constant VolumeTable& t,
                                     constant VolumeTextures& tex) {
    PlanResult out = planEmpty();
    out.covered = true;
    const VolumePoint p = volumePoint(gamma, en.x, en.y, q.layer.x, t);
    out.sample = sampleVolume(p, q.mode, t, tex);
    const int st = out.sample.state;
    if (q.options.y == 0 || !(st == kVolBelow || st == kVolAbove || st == kVolOutside)) { return out; }

    // Pseudo-CAPPI: the gate directly above (lowest sweep) or below (highest sweep) this ground point.
    const int groups = t.counts.w;
    const bool fromTop = st == kVolAbove;
    int k = fromTop ? t.counts.x - 1 : 0;
    for (int g = 0; g < groups; ++g) {
        const int first = fromTop ? t.entries[k].index.z : k;
        const int size = t.entries[k].index.w;
        float r;
        const int chosen = coveringEntry(t, first, size, p.sinPhi, p.cosPhiM1, r);
        if (chosen >= 0) {
            out.sample = sampleFromGate(readGate(t, tex, chosen, r, p.pseudo), chosen);
            out.pseudo = true;
            return out;
        }
        k = fromTop ? first - 1 : first + size;
    }
    return out;
}

static inline PlanResult planLayerAt(float gamma, float2 en, PlanProductParameters q, constant VolumeTable& t,
                                     constant VolumeTextures& tex) {
    PlanResult out = planEmpty();
    out.covered = true;
    const float phi = gamma * t.earth.z;
    const float sinPhi = sinSmall(phi);
    const float cosPhiM1 = cosMinusOneSmall(phi);
    const float p = pseudoAngle(en.x, en.y);
    const float R = t.earth.x;
    const int op = q.options.x;
    VolumeAccumulator acc = makeAccumulator();
    int k = 0;
    while (k < t.counts.x) {
        const int size = t.entries[k].index.w;
        float r;
        const int chosen = coveringEntry(t, k, size, sinPhi, cosPhiM1, r);
        k += size;
        if (chosen < 0) { continue; }
        constant VolumeSweepEntry& e = t.entries[chosen];
        const float bottom = rayHeight(e.edges.x, e.edges.y, sinPhi, cosPhiM1, R);
        const float top = rayHeight(e.edges.z, e.edges.w, sinPhi, cosPhiM1, R);
        if (bottom > q.layer.y) {
            accumulate(acc, 0.0f, kVolBelow, chosen, op);
        } else if (top < q.layer.x) {
            accumulate(acc, 0.0f, kVolAbove, chosen, op);
        } else {
            const VolumeGate g = readGate(t, tex, chosen, r, p);
            accumulate(acc, g.value, g.state, chosen, op, g.dim);
        }
    }
    out.sample = finish(acc, op);
    return out;
}

static inline PlanResult planEchoTopAt(float gamma, float2 en, PlanProductParameters q, constant VolumeTable& t,
                                       constant VolumeTextures& tex) {
    PlanResult out = planEmpty();
    out.covered = true;
    const float phi = gamma * t.earth.z;
    const float sinPhi = sinSmall(phi);
    const float cosPhiM1 = cosMinusOneSmall(phi);
    const float p = pseudoAngle(en.x, en.y);
    const float R = t.earth.x;
    bool any = false;
    bool measured = false;
    bool haveAbove = false;
    float aboveCentre = 0.0f;
    int k = t.counts.x - 1;
    while (k >= 0) {
        const int first = t.entries[k].index.z;
        const int size = t.entries[k].index.w;
        k = first - 1;
        float r;
        const int chosen = coveringEntry(t, first, size, sinPhi, cosPhiM1, r);
        if (chosen < 0) { continue; }
        any = true;
        constant VolumeSweepEntry& e = t.entries[chosen];
        const VolumeGate g = readGate(t, tex, chosen, r, p);
        const float centre = rayHeight(e.elevation.y, e.elevation.z, sinPhi, cosPhiM1, R);
        const float top = rayHeight(e.edges.z, e.edges.w, sinPhi, cosPhiM1, R);
        if (g.state == kVolValue && g.value >= q.layer.z && echoTopSupported(t, tex, chosen, r, p, q.layer.z)
            && top + t.earth.w <= kEchoTopCeiling) {
            out.sample.state = kVolValue;
            out.sample.entry = chosen;
            out.aux = haveAbove ? (aboveCentre - centre) * 0.001f : -1.0f;
            out.pseudo = !haveAbove;
            out.sample.value = q.options.z == 1 ? metal::max(out.aux, 0.0f) : (top + t.earth.w) * 0.001f;
            return out;
        }
        if (g.state == kVolValue || g.state == kVolUndetect) { measured = true; }
        haveAbove = true;
        aboveCentre = centre;
    }
    out.sample.state = !any ? kVolOutside : (measured ? kVolUndetect : kVolNodata);
    return out;
}

static inline PlanResult planVILAt(float gamma, float2 en, PlanProductParameters q, constant VolumeTable& t,
                                   constant VolumeTextures& tex) {
    PlanResult out = planEmpty();
    out.covered = true;
    const float phi = gamma * t.earth.z;
    const float sinPhi = sinSmall(phi);
    const float cosPhiM1 = cosMinusOneSmall(phi);
    const float p = pseudoAngle(en.x, en.y);
    const float R = t.earth.x;
    bool any = false;
    bool anyValue = false;
    bool anyMeasured = false;
    bool havePrevious = false;
    float previousZ = 0.0f;
    float previousH = 0.0f;
    float total = 0.0f;
    int k = 0;
    while (k < t.counts.x) {
        const int size = t.entries[k].index.w;
        float r;
        const int chosen = coveringEntry(t, k, size, sinPhi, cosPhiM1, r);
        k += size;
        if (chosen < 0) { continue; }
        any = true;
        constant VolumeSweepEntry& e = t.entries[chosen];
        const VolumeGate g = readGate(t, tex, chosen, r, p);
        const float centre = rayHeight(e.elevation.y, e.elevation.z, sinPhi, cosPhiM1, R);
        bool hasZ = false;
        float z = 0.0f;
        if (g.state == kVolValue) {
            z = metal::exp2(metal::min(g.value, q.layer.w) * 0.33219280948873623f);   // 10^(dBZ/10)
            hasZ = true;
            anyValue = true;
            anyMeasured = true;
        } else if (g.state == kVolUndetect) {
            hasZ = true;
            anyMeasured = true;
        }
        if (hasZ && havePrevious) {
            const float mean = 0.5f * (previousZ + z);
            if (mean > 0.0f) {
                total += 3.44e-6f * metal::exp2(metal::log2(mean) * (4.0f / 7.0f)) * (centre - previousH);
            }
        }
        havePrevious = hasZ;
        previousZ = z;
        previousH = centre;
    }
    if (anyValue) {
        out.sample.state = kVolValue;
        out.sample.value = total;
    } else {
        out.sample.state = !any ? kVolOutside : (anyMeasured ? kVolUndetect : kVolNodata);
    }
    return out;
}

/// The lowest sweep over the column: the first elevation group (ascending) with a sweep whose beam centre
/// reaches this ground distance, its gate there. The "lowest-elevation" product a PPI of the lowest sweep shows.
static inline PlanResult planLowestAt(float gamma, float2 en, PlanProductParameters q, constant VolumeTable& t,
                                      constant VolumeTextures& tex) {
    PlanResult out = planEmpty();
    out.covered = true;
    const float phi = gamma * t.earth.z;
    const float sinPhi = sinSmall(phi);
    const float cosPhiM1 = cosMinusOneSmall(phi);
    int k = 0;
    while (k < t.counts.x) {
        const int size = t.entries[k].index.w;
        float r;
        const int chosen = coveringEntry(t, k, size, sinPhi, cosPhiM1, r);
        k += size;
        if (chosen < 0) { continue; }
        out.sample = sampleFromGate(readGate(t, tex, chosen, r, pseudoAngle(en.x, en.y)), chosen);
        return out;
    }
    return out;
}

static inline PlanResult planProductAt(int product, float gamma, float2 en, PlanProductParameters q,
                                       constant VolumeTable& t, constant VolumeTextures& tex) {
    switch (product) {
    case kPlanCAPPI: return planCAPPIAt(gamma, en, q, t, tex);
    case kPlanLayer: return planLayerAt(gamma, en, q, t, tex);
    case kPlanEchoTop: return planEchoTopAt(gamma, en, q, t, tex);
    case kPlanVIL: return planVILAt(gamma, en, q, t, tex);
    default: return planLowestAt(gamma, en, q, t, tex);
    }
}
