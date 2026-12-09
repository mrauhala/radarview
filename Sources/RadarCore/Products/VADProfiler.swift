import Foundation

/// Velocity–azimuth display (VAD) wind profiles (Browning & Wexler 1968, J. Appl. Meteor. 7, 105–113).
///
/// For each sweep and range ring (default 1 km wide), `V(az) = a0 + a1 cos az + b1 sin az` (optionally plus
/// the second harmonics, Browning & Wexler's deformation terms) is fitted by least squares with iterative
/// rejection of gates more than `rejectionSigma` residual RMS from the fit (at least `minimumRejection` m/s).
/// For a horizontally uniform wind (u, v) seen at elevation e: `b1 = u cos e`, `a1 = v cos e`, and
/// `a0 = w sin e + (r cos² e / 2) · divergence`. A ring is accepted when it has enough gates, enough of the 36
/// 10° sectors are occupied and the largest empty sector run is small; the ring's height is its beam-centre
/// height above mean sea level.
///
/// Ring fits are aggregated into layers (default 200 m): weighted mean of u and v, weights = gates / RMS².
/// Each level reports the fit RMS, ring count, gate count, mean azimuthal coverage and the spread of the ring
/// winds (a consistency check).
///
/// **Input must be dealiased** (an aliased ring is not a sinusoid). By default `VRADDH` is used where
/// present; otherwise, with `dealiasIfNeeded`, the volume is dealiased first (`VelocityDealiaser`) — note that
/// the dealiaser's own anchoring uses a VAD of the high-Nyquist sweeps, so on low-NI-only volumes the profile
/// and the dealiasing are not independent.
///
/// **Limitations:** assumes the wind is uniform over each ring (fails in convection, fronts, near the radar
/// in complex terrain); needs scatterers all around (sparse in clear-air winter); birds and insects bias it.
public enum VADProfiler {
    public struct Options: Sendable, Hashable {
        /// Velocity quantity; nil = `VRADDH` when present, else `VRADH` (dealiased first when allowed).
        public var velocityQuantity: Quantity? = nil
        public var dealiasIfNeeded: Bool = true
        public var dealiasing = VelocityDealiaser.Options()
        /// Slant-range limits of the rings (m).
        public var minimumRange: Double = 5_000
        public var maximumRange: Double = 40_000
        /// Elevation limits (degrees); birdbath scans are always excluded.
        public var minimumElevation: Double = 0.4
        public var maximumElevation: Double = 45
        /// Ring width along the beam (m).
        public var ringWidth: Double = 1_000
        /// 1: a0, a1, b1. 2: adds a2, b2.
        public var harmonics: Int = 1
        /// Acceptance of a ring.
        public var minimumGates: Int = 30
        public var minimumSectors: Int = 18
        public var maximumGap: Double = 90
        /// Rejection of outliers.
        public var rejectionSigma: Double = 2.5
        public var minimumRejection: Double = 2
        public var iterations: Int = 3
        /// Layers of the aggregated profile (m) and its top (m above MSL).
        public var layerThickness: Double = 200
        public var top: Double = 12_000
        public var beam: BeamGeometry = .standard

        public init() {}
    }

    public struct RingFit: Sendable, Hashable {
        public var sweepIndex: Int
        public var elevation: Double
        /// Slant range of the ring centre (m) and its beam-centre height above MSL (m).
        public var range: Double
        public var height: Double
        public var wind: WindVector
        /// Fourier coefficients: [a0, a1, b1] or [a0, a1, b1, a2, b2], m/s.
        public var coefficients: [Double]
        /// RMS of the accepted gates' residuals (m/s).
        public var rms: Double
        public var gates: Int
        public var rejectedGates: Int
        /// Occupied fraction of the 36 10° sectors, and the largest empty run (degrees).
        public var coverage: Double
        public var largestGap: Double
    }

    public struct Level: Sendable, Hashable {
        /// Layer centre, m above MSL.
        public var height: Double
        public var wind: WindVector
        /// Weighted mean of the rings' RMS (m/s).
        public var rms: Double
        public var rings: Int
        public var gates: Int
        /// Mean sector coverage of the rings (0…1).
        public var coverage: Double
        /// Standard deviation of the ring winds' u and v around the level wind (m/s); 0 with one ring.
        public var spread: Double
    }

    public struct Profile: Sendable {
        public var site: RadarSite
        public var time: Date
        public var levels: [Level]
        public var rings: [RingFit]
        public var velocityQuantity: Quantity
        /// True when the volume was dealiased by this call.
        public var dealiasedHere: Bool
        /// The highest the scan can reach (m MSL): the beam centre of the highest sweep used, at the outer range
        /// limit (`Options.maximumRange` or the sweep's end). A scan strategy without high elevations stops lower
        /// (FMI's 5-minute volumes: 9° → about 6.5 km), however deep the echo. nil without a usable sweep.
        public var scanTop: Double? = nil

        /// The profile as a `WindProfile` (e.g. as the dealiaser's environmental reference).
        public var windProfile: WindProfile {
            WindProfile(levels: levels.map { WindProfile.Level(height: $0.height, wind: $0.wind) })
        }
    }

    /// Ring fits of one sweep from physical velocity values (`rays × bins`, NaN = no value).
    public static func ringFits(sweep: Sweep, sweepIndex: Int, values: [Float], siteHeight: Double,
                                options: Options = Options()) -> [RingFit] {
        let geometry = SweepGeometry(sweep)
        let rays = geometry.rays, bins = geometry.bins
        guard values.count == rays * bins, abs(sweep.elevation) >= options.minimumElevation,
              abs(sweep.elevation) <= options.maximumElevation else { return [] }
        let ringBins = max(1, Int((options.ringWidth / geometry.rangeStep).rounded()))
        var cosA = [Double](repeating: 0, count: rays), sinA = cosA
        for i in 0..<rays {
            cosA[i] = cos(geometry.azimuthCenter[i] * .pi / 180)
            sinA[i] = sin(geometry.azimuthCenter[i] * .pi / 180)
        }
        let cosEl = cos(sweep.elevation * .pi / 180)
        var firstBin = max(0, Int(((options.minimumRange - geometry.rangeStart) / geometry.rangeStep).rounded(.up)))
        let lastBin = min(bins, Int(((options.maximumRange - geometry.rangeStart) / geometry.rangeStep).rounded(.down)))
        var out: [RingFit] = []
        var samples: [(c: Double, s: Double, az: Double, v: Double)] = []
        while firstBin + ringBins <= lastBin {
            let b0 = firstBin, b1 = firstBin + ringBins
            firstBin = b1
            samples.removeAll(keepingCapacity: true)
            for ray in 0..<rays {
                for b in b0..<b1 {
                    let x = values[ray * bins + b]
                    if !x.isNaN { samples.append((cosA[ray], sinA[ray], geometry.azimuthCenter[ray], Double(x))) }
                }
            }
            guard samples.count >= options.minimumGates else { continue }
            var keep = [Bool](repeating: true, count: samples.count)
            var coefficients: [Double]? = nil
            var rms = 0.0
            var fit = HarmonicFit(harmonics: options.harmonics)
            for _ in 0..<max(1, options.iterations) {
                fit = HarmonicFit(harmonics: options.harmonics)
                for (k, s) in samples.enumerated() where keep[k] { fit.add(cos: s.c, sin: s.s, azimuth: s.az, value: s.v) }
                guard let c = fit.solve() else { coefficients = nil; break }
                coefficients = c
                var ss = 0.0, n = 0
                for (k, s) in samples.enumerated() where keep[k] {
                    let r = s.v - HarmonicFit.evaluate(c, cos: s.c, sin: s.s)
                    ss += r * r; n += 1
                }
                rms = (ss / Double(max(1, n))).squareRoot()
                let limit = max(options.rejectionSigma * rms, options.minimumRejection)
                var changed = false
                for (k, s) in samples.enumerated() {
                    let r = abs(s.v - HarmonicFit.evaluate(c, cos: s.c, sin: s.s))
                    let accept = r <= limit
                    if accept != keep[k] { keep[k] = accept; changed = true }
                }
                if !changed { break }
            }
            guard let c = coefficients else { continue }
            // Final statistics with the accepted set.
            var final = HarmonicFit(harmonics: options.harmonics)
            var ss = 0.0
            for (k, s) in samples.enumerated() where keep[k] {
                final.add(cos: s.c, sin: s.s, azimuth: s.az, value: s.v)
                let r = s.v - HarmonicFit.evaluate(c, cos: s.c, sin: s.s)
                ss += r * r
            }
            guard final.n >= options.minimumGates, final.coveredSectors >= options.minimumSectors,
                  final.largestGap <= options.maximumGap, let cf = final.solve() else { continue }
            let range = geometry.rangeStart + (Double(b0 + b1) / 2) * geometry.rangeStep
            let height = options.beam.heightAboveAntenna(range: range, elevation: sweep.elevation) + siteHeight
            out.append(RingFit(sweepIndex: sweepIndex, elevation: sweep.elevation, range: range, height: height,
                               wind: WindVector(u: cf[2] / cosEl, v: cf[1] / cosEl), coefficients: cf,
                               rms: (ss / Double(final.n)).squareRoot(), gates: final.n,
                               rejectedGates: samples.count - final.n,
                               coverage: Double(final.coveredSectors) / 36, largestGap: final.largestGap))
        }
        return out
    }

    /// Wind profile of a volume.
    public static func profile(volume: RadarVolume, options: Options = Options()) -> Profile {
        var vol = volume
        var quantity = options.velocityQuantity ?? .dealiasedVelocity
        var dealiasedHere = false
        // A VRADDH counts only where `VelocityInput` trusts it (FMI 2021's is not dealiased).
        let hasRequested = options.velocityQuantity != nil
            ? volume.sweeps.contains { $0.moments[quantity] != nil }
            : volume.sweeps.contains { VelocityInput.choose($0)?.quantity == .dealiasedVelocity }
        if !hasRequested {
            if options.velocityQuantity == nil && options.dealiasIfNeeded {
                vol = VelocityDealiaser.dealias(volume: volume, options: options.dealiasing).applied(to: volume)
                dealiasedHere = true
                quantity = .dealiasedVelocity
            } else if options.velocityQuantity == nil {
                quantity = .vradh
            }
        }
        let indices = vol.sweeps.indices.filter {
            let s = vol.sweeps[$0]
            return s.moments[quantity] != nil && abs(s.elevation) < ElevationGroups.maxElevation
        }
        let slots = ConcurrentSlots<[RingFit]>(count: indices.count)
        let source = vol
        parallelFor(indices.count) { k in
            let i = indices[k]
            let sweep = source.sweeps[i]
            let values = sweep.moments[quantity]?.physicalValues() ?? []
            slots.set(k, ringFits(sweep: sweep, sweepIndex: i, values: values, siteHeight: source.site.height,
                                  options: options))
        }
        let rings = slots.values().flatMap { $0 }.sorted { $0.height < $1.height }
        return Profile(site: volume.site, time: volume.nominalTime, levels: aggregate(rings, options: options),
                       rings: rings, velocityQuantity: quantity, dealiasedHere: dealiasedHere,
                       scanTop: scanTop(sweeps: indices.map { vol.sweeps[$0] }, siteHeight: volume.site.height, options: options))
    }

    /// `Profile.scanTop` of `sweeps` (those with the velocity).
    public static func scanTop(sweeps: [Sweep], siteHeight: Double, options: Options = Options()) -> Double? {
        sweeps.compactMap { sweep -> Double? in
            guard abs(sweep.elevation) >= options.minimumElevation, abs(sweep.elevation) <= options.maximumElevation else { return nil }
            let g = SweepGeometry(sweep)
            let end = min(options.maximumRange, g.rangeStart + Double(g.bins) * g.rangeStep)
            guard end > options.minimumRange else { return nil }
            return options.beam.heightAboveAntenna(range: end, elevation: sweep.elevation) + siteHeight
        }.max()
    }

    /// Layer aggregation of ring fits.
    public static func aggregate(_ rings: [RingFit], options: Options = Options()) -> [Level] {
        let thickness = max(10, options.layerThickness)
        var byLayer: [Int: [RingFit]] = [:]
        for ring in rings where ring.height <= options.top { byLayer[Int((ring.height / thickness).rounded(.down)), default: []].append(ring) }
        return byLayer.keys.sorted().compactMap { layer in
            guard let members = byLayer[layer], !members.isEmpty else { return nil }
            var wu = 0.0, wv = 0.0, w = 0.0, wr = 0.0, gates = 0, coverage = 0.0
            for m in members {
                let weight = Double(m.gates) / max(m.rms * m.rms, 0.25)
                wu += weight * m.wind.u; wv += weight * m.wind.v; w += weight; wr += weight * m.rms
                gates += m.gates; coverage += m.coverage
            }
            let u = wu / w, v = wv / w
            var spread = 0.0
            if members.count > 1 {
                for m in members { spread += (m.wind.u - u) * (m.wind.u - u) + (m.wind.v - v) * (m.wind.v - v) }
                spread = (spread / Double(2 * (members.count - 1))).squareRoot()
            }
            return Level(height: (Double(layer) + 0.5) * thickness, wind: WindVector(u: u, v: v), rms: wr / w,
                         rings: members.count, gates: gates, coverage: coverage / Double(members.count), spread: spread)
        }
    }

    /// A time–height table of wind over several volumes of one radar, on a common height grid.
    public struct TimeHeightTable: Sendable {
        /// Layer centres, m above MSL.
        public var heights: [Double]
        public var times: [Date]
        /// `winds[t][h]`, nil where the layer had no accepted ring.
        public var winds: [[WindVector?]]
        public var profiles: [Profile]
    }

    /// Profiles of several volumes (in time order) on the layer grid `0…options.top`.
    public static func timeHeight(volumes: [RadarVolume], options: Options = Options()) -> TimeHeightTable {
        let thickness = max(10, options.layerThickness)
        let count = Int((options.top / thickness).rounded(.up))
        let heights = (0..<count).map { (Double($0) + 0.5) * thickness }
        let sorted = volumes.sorted { $0.nominalTime < $1.nominalTime }
        let profiles = sorted.map { profile(volume: $0, options: options) }
        let winds = profiles.map { p -> [WindVector?] in
            var row = [WindVector?](repeating: nil, count: count)
            for level in p.levels {
                let k = Int((level.height / thickness).rounded(.down))
                if k >= 0 && k < count { row[k] = level.wind }
            }
            return row
        }
        return TimeHeightTable(heights: heights, times: sorted.map(\.nominalTime), winds: winds, profiles: profiles)
    }
}
