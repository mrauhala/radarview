// Native sampling of a whole radar volume at a point. Mirrors VolumeSamplerReference (CPU, double).
//
// A point is given by its ground angle from the radar (on the earth sphere), its direction (east, north in
// the radar's ENU frame) and its height above the antenna. Under the effective-earth (4/3) model the beam is
// a straight line over a sphere of radius R' = k·a, so the point's slant range r and elevation angle θ follow
// in closed form from the central angle φ = s / R' and the height h:
//     dx = (R' + h) sin φ,   dy = (R' + h) cos φ − R' = h cos φ + R' (cos φ − 1),
//     r  = √(dx² + dy²),     θ = atan2(dy, dx).
// Range gates are the spherical shells of constant r; a sweep's half-power beam is |θ − e| ≤ b.
//
// Sweep choice: the slant range r selects a band (precomputed on the CPU) listing the sweeps that cover r,
// one per elevation group (the finest-gated one), ascending in elevation; θ is then located in that list by
// binary search. O(log bands + log sweeps), no per-pixel scan.
//
// Small angles use short Taylor series (exact to fp32 rounding, cheap), as in PolarLookup.h; θ uses an
// accurate reduced-series atan (elevationAtan2) so beam edges match the double-precision reference.
#pragma once
#include <metal_stdlib>
#include "ShaderTypes.h"
#include "ColourMapping.h"
#include "PolarLookup.h"
#include "VolumeTypes.h"

enum VolumeStateCode : int {
    kVolOutside = 0,    // no sweep reaches this slant range
    kVolValue = 1,
    kVolUndetect = 2,
    kVolNodata = 3,
    kVolNoRay = 4,      // azimuth gap
    kVolGap = 5,        // between beams (beam mode)
    kVolBelow = 6,      // below the lowest beam's bottom edge
    kVolAbove = 7,      // above the highest beam's top edge (cone of silence, overshoot)
    kVolRangeFolded = 8,// the moment's range-folded code (NEXRAD): echo present, value unknown
};

enum VolumeModeCode : int {
    kModeBeam = 0,
    kModeNearest = 1,
    kModeInterpolated = 2,
};

enum VolumeOperatorCode : int {
    kOpNone = 0,
    kOpMax = 1,
    kOpMean = 2,
    kOpMin = 3,
};

/// A point in the radar's frame.
struct VolumePoint {
    float r;            // slant range from the antenna (m)
    float theta;        // elevation angle (rad)
    float pseudo;       // azimuth pseudo-angle in [0, 4)
    float sinPhi;       // effective-earth central angle φ = s / R'
    float cosPhiM1;     // cos φ − 1
};

struct VolumeSample {
    float value;
    int state;
    int entry;          // nearest (or lower) table entry; −1 when none
    int entry2;         // upper entry when interpolating; −1 otherwise
    float weight;       // weight of entry2
    int floored;        // 1 when interpolated against an undetect side at the undetect floor
    float dim;          // low-confidence dimming of the value (0 = none): the table's strength when any gate the value
                        // came from is below the confidence threshold (the minimum over contributing gates)
};

struct VolumeGate {
    float value;
    int state;
    float dim;          // the table's dimming strength when this value gate is low-confidence, else 0
};

// MARK: Small-angle helpers (|x| ≤ 0.12)

static inline float atanSmall(float t) {
    const float t2 = t * t;
    return t * (1.0f + t2 * (-1.0f / 3.0f + t2 * (1.0f / 5.0f + t2 * (-1.0f / 7.0f + t2 * (1.0f / 9.0f)))));
}

static inline float sinSmall(float x) {
    const float x2 = x * x;
    return x * (1.0f + x2 * (-1.0f / 6.0f + x2 * (1.0f / 120.0f + x2 * (-1.0f / 5040.0f))));
}

static inline float cosMinusOneSmall(float x) {
    const float x2 = x * x;
    return x2 * (-0.5f + x2 * (1.0f / 24.0f + x2 * (-1.0f / 720.0f + x2 * (1.0f / 40320.0f))));
}

/// atan2(y, x) for x ≥ 0, i.e. θ ∈ [−π/2, π/2] (elevation angles), to ~1e-7 rad: two half-angle reductions
/// (atan t = 2 atan(t / (1 + √(1 + t²)))) bring |t| ≤ tan(π/16), where the series to t⁹ is exact to fp32.
/// About three times cheaper than precise::atan2, which dominated the sampling cost.
static inline float elevationAtan2(float y, float x) {
    const float ay = metal::fabs(y);
    if (ay == 0.0f && x == 0.0f) { return 0.0f; }
    const bool steep = ay > x;
    float t = steep ? x / ay : ay / x;
    t = t / (1.0f + metal::sqrt(1.0f + t * t));
    t = t / (1.0f + metal::sqrt(1.0f + t * t));
    float a = 4.0f * atanSmall(t);
    if (steep) { a = 1.5707963267948966f - a; }
    return y < 0.0f ? -a : a;
}

// MARK: Geometry

/// Point from its central angle (sin φ, cos φ − 1), pseudo-angle and height above the antenna (m).
static inline VolumePoint volumePointAt(float sinPhi, float cosPhiM1, float pseudo, float h, constant VolumeTable& t) {
    VolumePoint p;
    p.sinPhi = sinPhi;
    p.cosPhiM1 = cosPhiM1;
    const float R = t.earth.x;
    const float dx = (R + h) * sinPhi;
    const float dy = h * (1.0f + cosPhiM1) + R * cosPhiM1;
    p.r = metal::sqrt(dx * dx + dy * dy);
    p.theta = elevationAtan2(dy, dx);
    p.pseudo = pseudo;
    return p;
}

/// Point from its ground angle γ (rad, on the earth sphere), direction and height above the antenna (m).
static inline VolumePoint volumePoint(float gamma, float east, float north, float h, constant VolumeTable& t) {
    const float phi = gamma * t.earth.z;
    return volumePointAt(sinSmall(phi), cosMinusOneSmall(phi), pseudoAngle(east, north), h, t);
}

/// Ground angle (rad) of a unit vector given in the radar's ENU frame (radar at +z).
static inline float groundAngleOf(float3 v) {
    const float rho = metal::sqrt(v.x * v.x + v.y * v.y);
    if (v.z <= 0.0f) { return 10.0f; }
    const float t = rho / v.z;
    return t > 0.12f ? 10.0f : atanSmall(t);
}

/// Beam-centre slant range of an entry at central angle φ; negative where the beam never gets there.
static inline float beamCentreRange(constant VolumeSweepEntry& e, float sinPhi, float cosPhiM1, float R) {
    const float den = (1.0f + cosPhiM1) * e.elevation.z - sinPhi * e.elevation.y;   // cos(φ + e)
    return den > 1.0e-6f ? R * sinPhi / den : -1.0f;
}

/// Height above the antenna (m) of the ray at elevation α at central angle φ: R' (cos α / cos(φ + α) − 1).
static inline float rayHeight(float sinA, float cosA, float sinPhi, float cosPhiM1, float R) {
    const float den = (1.0f + cosPhiM1) * cosA - sinPhi * sinA;
    if (den <= 1.0e-6f) { return 1.0e9f; }
    return R * (sinPhi * sinA - cosPhiM1 * cosA) / den;
}

// MARK: Table access

static inline int bandEntry(constant VolumeBand& b, int i) {
    const uint word = b.entries[i >> 4][(i >> 2) & 3];
    return int((word >> uint((i & 3) * 8)) & 0xffu);
}

/// Band containing slant range r: the last band whose start is ≤ r (range-cell lookup, then a short walk).
static inline int findBand(constant VolumeTable& t, float r) {
    const int cell = metal::clamp(int(r * t.reserved.y), 0, kVolumeRangeCells - 1);
    const uint word = t.rangeCells[cell >> 4][(cell >> 2) & 3];
    int band = int((word >> uint((cell & 3) * 8)) & 0xffu);
    const int last = t.counts.y - 1;
    while (band < last && t.bands[band + 1].limits.x <= r) { ++band; }
    return band;
}

/// The gate of entry k at slant range r and pseudo-angle p.
static inline VolumeGate readGate(constant VolumeTable& t, constant VolumeTextures& tex, int k, float r, float p) {
    VolumeGate g;
    g.value = 0.0f;
    g.state = kVolOutside;
    g.dim = 0.0f;
    constant VolumeSweepEntry& e = t.entries[k];
    const float binPosition = (r - e.range.x) * e.range.y;
    if (!(binPosition >= 0.0f) || binPosition >= e.grid.x) { return g; }
    const int bin = int(binPosition);
    const int cell = metal::clamp(int(p * 900.0f), 0, 3599);
    const float4 lut = tex.luts[k].read(uint(cell));
    const float ray = p < lut.z ? lut.x : lut.y;
    if (ray < 0.0f || ray >= e.grid.y) {
        g.state = kVolNoRay;
        return g;
    }
    const uint index = uint(ray) * uint(e.grid.x) + uint(bin);
    const ushort code = tex.planes[k][index];
    if (code == 0) { g.state = kVolUndetect; return g; }
    if (code == 65535) { g.state = kVolNodata; return g; }
    if (t.beam.w > 0.0f && float(code) == t.beam.w) { g.state = kVolRangeFolded; return g; }
    g.state = kVolValue;
    g.value = float(code) * e.grid.z + e.grid.w;
    // Low confidence (VCONF below the threshold at the same gate): uniform branch, skipped when dimming is off.
    if (t.reserved.w > 0.0f) {
        const uint below = tex.dimBelow[k];
        if (below != 0u) {
            const ushort d = tex.dimPlanes[k][index];
            if (d != 0 && d != 65535 && uint(d) < below) { g.dim = t.reserved.w; }
        }
    }
    return g;
}

/// The first entry of elevation group starting at `first` (size `count`) whose beam centre covers central
/// angle φ (finest gates first); −1 when none. `r` receives that entry's beam-centre slant range.
static inline int coveringEntry(constant VolumeTable& t, int first, int count, float sinPhi, float cosPhiM1,
                                thread float& r) {
    for (int k = first; k < first + count; ++k) {
        constant VolumeSweepEntry& e = t.entries[k];
        const float rk = beamCentreRange(e, sinPhi, cosPhiM1, t.earth.x);
        if (rk >= e.range.x && rk < e.range.z) {
            r = rk;
            return k;
        }
    }
    return -1;
}

// MARK: Sampling

/// Entries bracketing θ in the band of r: x = largest with e ≤ θ, y = the next one up (−1 where none);
/// z = band index, w = entry count of the band.
static inline int4 bracket(VolumePoint p, constant VolumeTable& t) {
    const int band = findBand(t, p.r);
    constant VolumeBand& b = t.bands[band];
    const int n = int(b.limits.z);
    // Number of elevations ≤ θ (unused slots hold 1e9): independent vector compares.
    int below = 0;
    for (int i = 0; i < ((n + 3) >> 2); ++i) {
        const metal::bool4 le = b.elevations[i] <= p.theta;
        below += int(le.x) + int(le.y) + int(le.z) + int(le.w);
    }
    const int lo = below - 1;
    const int kLow = lo >= 0 ? bandEntry(b, lo) : -1;
    const int kHigh = lo + 1 < n ? bandEntry(b, lo + 1) : -1;
    return int4(kLow, kHigh, band, n);
}

/// Elevation (rad) in slot i of a band.
static inline float bandElevation(constant VolumeBand& b, int i) {
    return b.elevations[i >> 2][i & 3];
}

static inline VolumeSample sampleFromGate(VolumeGate g, int entry) {
    VolumeSample s;
    s.value = g.value;
    s.state = g.state;
    s.entry = entry;
    s.entry2 = -1;
    s.weight = 0.0f;
    s.floored = 0;
    s.dim = g.state == kVolValue ? g.dim : 0.0f;
    return s;
}

/// The volume at point p under `mode` (see VolumeSamplerReference for the rules), given p's bracket.
static inline VolumeSample sampleBracketed(VolumePoint p, int4 br, int mode, constant VolumeTable& t,
                                           constant VolumeTextures& tex) {
    VolumeSample out;
    out.value = 0.0f;
    out.state = kVolOutside;
    out.entry = -1;
    out.entry2 = -1;
    out.weight = 0.0f;
    out.floored = 0;
    out.dim = 0.0f;

    if (br.w == 0) { return out; }
    constant VolumeBand& band = t.bands[br.z];
    const float b = t.beam.x;
    const float eLowest = band.elevations[0].x;
    const float eHighest = bandElevation(band, br.w - 1);
    if (p.theta < eLowest - b) { out.state = kVolBelow; return out; }
    if (p.theta > eHighest + b) { out.state = kVolAbove; return out; }

    const int kLow = br.x;
    const int kHigh = br.y;
    int kNear;
    float w = 0.0f;
    if (kLow < 0) {
        kNear = kHigh;
    } else if (kHigh < 0) {
        kNear = kLow;
    } else {
        const float eL = t.entries[kLow].elevation.x;
        const float eH = t.entries[kHigh].elevation.x;
        w = (p.theta - eL) / (eH - eL);
        kNear = (p.theta - eL <= eH - p.theta) ? kLow : kHigh;
    }

    if (mode == kModeBeam) {
        if (metal::fabs(p.theta - t.entries[kNear].elevation.x) > b) {
            out.state = kVolGap;
            out.entry = kNear;
            return out;
        }
        return sampleFromGate(readGate(t, tex, kNear, p.r, p.pseudo), kNear);
    }
    const bool interpolable = (t.counts.z & 1) != 0;
    if (mode == kModeNearest || !interpolable || kLow < 0 || kHigh < 0) {
        return sampleFromGate(readGate(t, tex, kNear, p.r, p.pseudo), kNear);
    }

    // Interpolated: linear in elevation angle on physical values.
    const VolumeGate gL = readGate(t, tex, kLow, p.r, p.pseudo);
    const VolumeGate gH = readGate(t, tex, kHigh, p.r, p.pseudo);
    const bool floorUndetect = (t.counts.z & 2) != 0;
    const bool lowUsable = gL.state == kVolValue || (floorUndetect && gL.state == kVolUndetect);
    const bool highUsable = gH.state == kVolValue || (floorUndetect && gH.state == kVolUndetect);
    if (lowUsable && highUsable) {
        if (gL.state == kVolUndetect && gH.state == kVolUndetect) {
            out.state = kVolUndetect;
        } else {
            const float vL = gL.state == kVolValue ? gL.value : t.beam.y;
            const float vH = gH.state == kVolValue ? gH.value : t.beam.y;
            out.state = kVolValue;
            out.value = vL + (vH - vL) * w;
            out.floored = (gL.state == kVolUndetect || gH.state == kVolUndetect) ? 1 : 0;
            // Interpolation never launders a low-confidence gate: the value is dimmed when either gate that carries
            // weight in it is (the minimum confidence of the contributing gates is below the threshold).
            out.dim = metal::max(w < 1.0f ? gL.dim : 0.0f, w > 0.0f ? gH.dim : 0.0f);
        }
        out.entry = kLow;
        out.entry2 = kHigh;
        out.weight = w;
        return out;
    }
    // A sentinel that cannot be interpolated: the nearer sweep decides (never invents echo from nodata).
    return kNear == kLow ? sampleFromGate(gL, kLow) : sampleFromGate(gH, kHigh);
}

static inline VolumeSample sampleVolume(VolumePoint p, int mode, constant VolumeTable& t, constant VolumeTextures& tex) {
    return sampleBracketed(p, bracket(p, t), mode, t, tex);
}

// MARK: Combining samples (slabs, layers)

struct VolumeAccumulator {
    float value;
    float sum;
    int count;
    int state;          // best non-value state seen so far (priority below)
    int entry;
    float dim;          // the extreme value's dimming (max / min: the value shown comes from that gate alone)
    float anyDim;       // the largest dimming of any value (mean: every value contributes)
};

static inline VolumeAccumulator makeAccumulator() {
    VolumeAccumulator a;
    a.value = 0.0f;
    a.sum = 0.0f;
    a.count = 0;
    a.state = kVolOutside;
    a.entry = -1;
    a.dim = 0.0f;
    a.anyDim = 0.0f;
    return a;
}

/// Priority of non-value states when nothing has a value: undetect > nodata (= range folded) > no ray > gap >
/// below/above > outside.
static inline int statePriority(int s) {
    switch (s) {
    case kVolUndetect: return 6;
    case kVolNodata:
    case kVolRangeFolded: return 5;
    case kVolNoRay: return 4;
    case kVolGap: return 3;
    case kVolBelow: return 2;
    case kVolAbove: return 1;
    default: return 0;
    }
}

static inline void accumulate(thread VolumeAccumulator& a, float value, int state, int entry, int op, float dim = 0.0f) {
    if (state == kVolValue) {
        if (a.count == 0) {
            a.value = value;
            a.entry = entry;
            a.dim = dim;
        } else if ((op == kOpMin && value < a.value) || (op != kOpMin && value > a.value)) {
            a.value = value;
            a.entry = entry;
            a.dim = dim;
        }
        a.anyDim = metal::max(a.anyDim, dim);
        a.sum += value;
        a.count += 1;
        return;
    }
    // Layers, slabs and projections leave range-folded gates out, like nodata.
    if (state == kVolRangeFolded) { state = kVolNodata; }
    if (statePriority(state) > statePriority(a.state)) { a.state = state; }
}

static inline VolumeSample finish(VolumeAccumulator a, int op) {
    VolumeSample s;
    s.entry2 = -1;
    s.weight = 0.0f;
    s.floored = 0;
    s.dim = 0.0f;
    if (a.count > 0) {
        s.state = kVolValue;
        s.value = op == kOpMean ? a.sum / float(a.count) : a.value;
        s.entry = a.entry;
        s.dim = op == kOpMean ? a.anyDim : a.dim;
    } else {
        s.state = a.state;
        s.value = 0.0f;
        s.entry = -1;
    }
    return s;
}

// MARK: Colours

static inline float4 volumeHatch(float2 px, float period, float width, float4 line, float4 base) {
    const float phase = metal::fmod(px.x + px.y, period);
    return phase < width ? line : base;
}

/// Colour of a sample; `pseudo` overlays the pseudo hatch (other diagonal). An interpolated value that leaned
/// on the undetect floor and falls below the colour scale is drawn as undetect: it marks echo fading out
/// towards a sweep that detected nothing, not a measured weak echo.
static inline float4 volumeColour(VolumeSample s, bool pseudo, float2 px, constant VolumeStyleUniforms& st,
                                  metal::texture2d<float> palette) {
    float4 c;
    switch (s.state) {
    case kVolValue:
        if (s.floored != 0 && st.scale.modes.z == 0 && (transformValue(s.value, st.scale) - st.scale.axis.x) * st.scale.axis.y < 0.0f) {
            c = st.undetectColor;
        } else {
            c = colourForValue(s.value, st.scale, palette);
            // Low confidence: towards the background, as the PPI's dimming.
            if (s.dim > 0.0f) { c = float4(metal::mix(c.rgb, st.nodataColor.rgb, s.dim), c.a); }
        }
        break;
    case kVolUndetect: c = st.undetectColor; break;
    case kVolRangeFolded: c = st.foldedColor; break;
    case kVolNodata:
    case kVolNoRay: c = volumeHatch(px, st.hatch.x, st.hatch.y, st.hatchColor, st.nodataColor); break;
    case kVolGap: c = st.gapColor; break;
    default: c = st.outsideColor; break;
    }
    if (pseudo) {
        const float phase = metal::fmod(px.x - px.y + 4096.0f * st.hatch.z, st.hatch.z);
        if (phase < st.hatch.w) { c = float4(metal::mix(c.rgb, st.pseudoColor.rgb, st.pseudoColor.a), c.a); }
    }
    return float4(c.rgb, 1.0f);
}

/// Debug output: (value, state (+32 when dimmed for low confidence), entry + 64 · (entry2 + 1), weight).
static inline float4 debugOutput(VolumeSample s) {
    return float4(s.value, float(s.state) + (s.dim > 0.0f ? 32.0f : 0.0f), float(s.entry + 64 * (s.entry2 + 1)), s.weight);
}

struct VolumeQuadOut {
    float4 position [[position]];
};

/// Clip-space corner of a pixel rectangle; vid 0…3 as a triangle strip.
static inline float4 volumeQuadCorner(uint vid, float4 rect, float4 target) {
    const float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    const float2 px = metal::mix(rect.xy, rect.zw, corner);
    return float4(px.x / target.x * 2.0f - 1.0f, 1.0f - px.y / target.y * 2.0f, 0.0f, 1.0f);
}
