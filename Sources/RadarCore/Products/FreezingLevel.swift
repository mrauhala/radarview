import Foundation

/// Freezing level (0 °C, m MSL) from the melting-layer signature in a quasi-vertical profile, for POH.
///
/// The melting layer shows in a QVP as a dip in RHOHV (mixed-phase hydrometeors, typically 0.85–0.97 against
/// ≥ 0.98 in rain and dry snow) with a ZDR peak and a reflectivity peak (the bright band) inside it
/// (Ryzhkov et al. 2016; Giangrande et al. 2008, J. Appl. Meteor. Climatol. 47, 1354–1364). Melting starts at
/// the 0 °C level, so the freezing level is taken as the *top* of the dip (where RHOHV recovers above the
/// ambient value), linearly interpolated between bins; the bright-band peak is typically 200–500 m lower.
///
/// **Decision rule** (`estimate(profile:groundHeight:options:)`):
///
/// 1. Profile levels with precipitation: Z ≥ `precipitationReflectivity`, RHOHV ≥ `precipitationRhohv`
///    (biota and noise have lower RHOHV) and a valid fraction ≥ `minimumCoverage`. Fewer than
///    `minimumLevels` such levels → `notFound` ("no widespread precipitation").
/// 2. Ambient RHOHV = 90th percentile over those levels (≥ 0.97, else `notFound`); candidate melting levels
///    are local minima of the 3-level smoothed RHOHV (≥ `minimumRhohv`) at least `minimumDip` below it,
///    below `maximumHeight`.
/// 3. For each candidate: the layer extends up and down to where smoothed RHOHV is back within
///    `minimumDip` of ambient; the top must be observed (precipitation above it), thickness ≤
///    `maximumThickness`. Evidence: RHOHV dip depth, Z peak above Z just above the layer (bright band, needs
///    a peak ≥ `minimumPeakReflectivity`), ZDR peak above ZDR just above the layer; each scored 0…1 (full at
///    0.05, 6 dB, 0.8 dB). Confidence = mean of the available scores (ZDR missing: × 0.85) × coverage
///    × 0.8 when the bottom of the layer is not observed. A candidate needs the RHOHV dip and a Z or ZDR peak.
/// 4. No candidate, but precipitation reaches the lowest profiled levels with RHOHV ≥ 0.97 and no dip →
///    `belowProfile`: the freezing level is at or below `upperBound` (the lowest profiled height), usually at
///    or below ground in winter. Otherwise `notFound`.
///
/// **Limitations to show:** a QVP is a ring average (at 9°, 3 km of height ↔ 19 km away), so the estimate
/// describes widespread (stratiform) precipitation around the radar, not a convective core; convective
/// updraughts lift the 0 °C level locally. Beam broadening smooths the dip at long range. The result is a
/// diagnosis for one time and place; a user-entered value (sounding, NWP) takes precedence
/// (`level(user:estimate:minimumConfidence:)`), and POH stays undefined without either.
public enum FreezingLevel {
    public struct Options: Sendable, Hashable {
        /// Sweeps tried by `estimate(volume:)`: elevations in this range carrying RHOHV.
        public var elevations: ClosedRange<Double> = 5...30
        /// QVP settings (quantities are set to DBZH, ZDR, RHOHV).
        public var profile = QuasiVerticalProfile.Options()
        public var precipitationReflectivity: Double = 10
        /// RHOHV of a precipitation level (rain, dry snow); biota and noise stay below.
        public var precipitationRhohv: Double = 0.95
        /// Lowest RHOHV inside a melting layer.
        public var minimumRhohv: Double = 0.80
        public var minimumCoverage: Double = 0.6
        public var minimumLevels: Int = 5
        /// RHOHV below ambient for a melting-layer level.
        public var minimumDip: Double = 0.015
        public var minimumPeakReflectivity: Double = 15
        public var maximumThickness: Double = 1200
        /// Highest melting layer searched (m MSL).
        public var maximumHeight: Double = 6000

        public init() {}
    }

    public enum Kind: String, Sendable, Hashable, Codable {
        /// A melting layer was found: `height` is the freezing level.
        case brightBand
        /// Precipitation without a melting layer reaches the lowest profiled level: the freezing level is at or
        /// below `upperBound` (likely at or below ground).
        case belowProfile
        /// No usable signature (no widespread precipitation, or an ambiguous profile).
        case notFound
    }

    public struct Estimate: Sendable {
        public var kind: Kind
        /// Freezing level (m MSL): the melting-layer top; nil unless `brightBand`.
        public var height: Double?
        public var meltingLayerBottom: Double?
        public var meltingLayerTop: Double?
        /// Height of the reflectivity peak in the layer (m MSL).
        public var brightBandPeak: Double?
        /// `belowProfile`: the freezing level is at or below this height (m MSL).
        public var upperBound: Double?
        /// 0…1 (see the decision rule).
        public var confidence: Double
        /// One line for the UI: what was found, or why nothing was.
        public var reason: String
        /// Evidence: RHOHV below ambient (minimum), Z and ZDR peaks above the values just above the layer.
        public var rhohvDip: Double?
        public var reflectivityExcess: Double?
        public var zdrExcess: Double?
        public var sweepIndex: Int?
        public var elevation: Double?
        public var time: Date?
    }

    /// The freezing level to use for POH: the user's value when given, else a `brightBand` estimate with at
    /// least `minimumConfidence`; nil otherwise (POH undefined).
    public static func level(user: Double?, estimate: Estimate?, minimumConfidence: Double = 0.5) -> Double? {
        if let user, user.isFinite { return user }
        guard let estimate, estimate.kind == .brightBand, estimate.confidence >= minimumConfidence else { return nil }
        return estimate.height
    }

    /// The most confident estimate over the volume's sweeps with RHOHV in `options.elevations` (`notFound`
    /// when there is none).
    public static func estimate(volume: RadarVolume, options: Options = Options()) -> Estimate {
        var profileOptions = options.profile
        profileOptions.quantities = [.dbzh, .zdr, .rhohv]
        let candidates = volume.sweeps.indices.filter {
            options.elevations.contains(volume.sweeps[$0].elevation) && volume.sweeps[$0].moments[.rhohv] != nil
                && volume.sweeps[$0].moments[.dbzh] != nil
        }
        var best: Estimate?
        let preferred = options.profile.preferredElevation
        for index in candidates.sorted(by: {
            abs(volume.sweeps[$0].elevation - preferred) < abs(volume.sweeps[$1].elevation - preferred)
        }) {
            guard let profile = try? QuasiVerticalProfile.compute(volume: volume, sweepIndex: index, options: profileOptions)
            else { continue }
            let e = estimate(profile: profile, groundHeight: volume.site.height, options: options)
            if best == nil || rank(e) > rank(best!) { best = e }
        }
        return best ?? Estimate(kind: .notFound, confidence: 0,
                                reason: candidates.isEmpty ? "no sweep with RHOHV between \(Int(options.elevations.lowerBound))° and \(Int(options.elevations.upperBound))°"
                                    : "no profile", sweepIndex: nil)
    }

    static func rank(_ e: Estimate) -> Double {
        switch e.kind {
        case .brightBand: return 2 + e.confidence
        case .belowProfile: return 1 + e.confidence
        case .notFound: return e.confidence
        }
    }

    /// The estimate from one profile (needs DBZH and RHOHV; ZDR optional). `groundHeight` is the radar's
    /// height (m MSL), for the reason text.
    public static func estimate(profile: QuasiVerticalProfile.Profile, groundHeight: Double,
                                options: Options = Options()) -> Estimate {
        func make(_ kind: Kind, _ confidence: Double, _ reason: String) -> Estimate {
            Estimate(kind: kind, confidence: confidence, reason: reason, sweepIndex: profile.sweepIndex,
                     elevation: profile.elevation, time: profile.time)
        }
        guard let z = profile.values[.dbzh], let rho = profile.values[.rhohv] else {
            return make(.notFound, 0, "profile without DBZH or RHOHV")
        }
        let zdr = profile.values[.zdr]
        let coverage = profile.validFraction[.rhohv] ?? [Float](repeating: 1, count: rho.count)
        let h = profile.heights
        let n = h.count
        func smooth(_ v: [Float]) -> [Double] {
            (0..<n).map { k in
                var s = 0.0, c = 0
                for j in max(0, k - 1)...min(n - 1, k + 1) where !v[j].isNaN { s += Double(v[j]); c += 1 }
                return c > 0 ? s / Double(c) : .nan
            }
        }
        let zs = smooth(z), rs = smooth(rho)
        let ds = zdr.map(smooth)
        let precipitation = (0..<n).map { k in
            !z[k].isNaN && !rho[k].isNaN && Double(z[k]) >= options.precipitationReflectivity
                && Double(rho[k]) >= options.precipitationRhohv && Double(coverage[k]) >= options.minimumCoverage
        }
        let levels = precipitation.filter { $0 }.count
        if levels < options.minimumLevels {
            let zMax = z.filter { !$0.isNaN }.max().map { String(format: "%.0f", $0) } ?? "–"
            return make(.notFound, 0, "no widespread precipitation around the radar (QVP \(String(format: "%.1f", profile.elevation))°: \(levels) levels ≥ \(Int(options.precipitationReflectivity)) dBZ, max \(zMax) dBZ)")
        }
        let ambientValues = (0..<n).filter { precipitation[$0] }.map { Double(rho[$0]) }.sorted()
        let ambient = ambientValues[min(ambientValues.count - 1, Int(0.9 * Double(ambientValues.count)))]
        guard ambient >= 0.97 else {
            return make(.notFound, 0, String(format: "no melting-layer signature (QVP %.1f°, ambient RHOHV %.2f: not rain or snow)",
                                             profile.elevation, ambient))
        }
        let recovered = ambient - options.minimumDip

        var best: Estimate?
        for k in 1..<max(1, n - 1) where precipitation[k] || (!rs[k].isNaN && rs[k] >= options.minimumRhohv && !zs[k].isNaN
                                                             && zs[k] >= options.precipitationReflectivity) {
            guard h[k] <= options.maximumHeight, !rs[k].isNaN, rs[k] < recovered,
                  !(rs[k - 1] < rs[k]), !(rs[k + 1] < rs[k]) else { continue }
            // Layer top: first level above with RHOHV recovered and precipitation.
            var top: Int?
            var j = k + 1
            while j < n && h[j] - h[k] <= options.maximumThickness {
                if rs[j].isNaN { break }
                if rs[j] >= recovered { top = j; break }
                j += 1
            }
            guard let topIndex = top, precipitation[topIndex] || (zs[topIndex] >= options.precipitationReflectivity - 5) else { continue }
            var bottom: Int?
            j = k - 1
            while j >= 0 && h[k] - h[j] <= options.maximumThickness {
                if rs[j].isNaN { break }
                if rs[j] >= recovered { bottom = j; break }
                j -= 1
            }
            let lo = bottom ?? max(0, j + 1)
            func crossing(_ a: Int, _ b: Int) -> Double {
                let ra = rs[a], rb = rs[b]
                guard !ra.isNaN, !rb.isNaN, abs(rb - ra) > 1e-9 else { return h[b] }
                let f = min(1, max(0, (recovered - ra) / (rb - ra)))
                return h[a] + f * (h[b] - h[a])
            }
            let topHeight = crossing(topIndex - 1, topIndex)
            let bottomHeight = bottom.map { crossing($0 + 1, $0) }
            guard topHeight - (bottomHeight ?? h[lo]) <= options.maximumThickness else { continue }
            // Evidence above the layer: the next three levels (within 600 m).
            let aboveRange = (topIndex..<min(n, topIndex + 4)).filter { h[$0] - h[topIndex] <= 600 }
            func medianOf(_ v: [Double], _ r: [Int]) -> Double? {
                let x = r.map { v[$0] }.filter { !$0.isNaN }.sorted()
                return x.isEmpty ? nil : x[x.count / 2]
            }
            let inside = Array(lo...topIndex)
            let zPeakIndex = inside.filter { !zs[$0].isNaN }.max { zs[$0] < zs[$1] }
            let zPeak = zPeakIndex.map { zs[$0] } ?? .nan
            let zAbove = medianOf(zs, aboveRange)
            let dip = ambient - rs[k]
            let sRho = min(1, max(0, (dip - 0.005) / 0.045))
            var zExcess: Double?
            var sZ = 0.0
            if let zAbove, !zPeak.isNaN, zPeak >= options.minimumPeakReflectivity {
                zExcess = zPeak - zAbove
                sZ = min(1, max(0, (zPeak - zAbove) / 6))
            }
            var dExcess: Double?
            var sD: Double?
            if let ds {
                let dPeak = inside.map { ds[$0] }.filter { !$0.isNaN }.max()
                if let dPeak, let dAbove = medianOf(ds, aboveRange) {
                    dExcess = dPeak - dAbove
                    sD = min(1, max(0, (dPeak - dAbove) / 0.8))
                }
            }
            guard sRho > 0, sZ > 0 || (sD ?? 0) > 0 else { continue }
            var confidence = sD.map { (sRho + sZ + $0) / 3 } ?? (sRho + sZ) / 2 * 0.85
            let layerCoverage = inside.map { Double(coverage[$0]) }.min() ?? 0
            confidence *= min(1, max(0, (layerCoverage - 0.4) / 0.4))
            if bottom == nil { confidence *= 0.8 }
            guard confidence > (best?.confidence ?? 0) else { continue }
            var e = make(.brightBand, confidence, "")
            e.height = topHeight
            e.meltingLayerTop = topHeight
            e.meltingLayerBottom = bottomHeight
            e.brightBandPeak = zPeakIndex.map { h[$0] }
            e.rhohvDip = dip
            e.reflectivityExcess = zExcess
            e.zdrExcess = dExcess
            var parts = [String(format: "melting layer %.1f–%.1f km (QVP %.1f°): RHOHV %.2f (ambient %.2f)",
                                (bottomHeight ?? h[lo]) / 1000, topHeight / 1000, profile.elevation, rs[k], ambient)]
            if let zExcess { parts.append(String(format: "bright band %+.0f dB", zExcess)) }
            if let dExcess { parts.append(String(format: "ZDR %+.1f dB", dExcess)) }
            if bottom == nil { parts.append("bottom not observed") }
            e.reason = parts.joined(separator: ", ")
            best = e
        }
        if let best { return best }

        // No melting layer: does dry precipitation reach the lowest profiled levels?
        guard let first = (0..<n).first(where: { precipitation[$0] }) else {
            return make(.notFound, 0, "no precipitation levels")
        }
        let lowest = (0..<n).first { !z[$0].isNaN } ?? first
        let column = (first..<n).prefix { precipitation[$0] }
        let depth = column.last.map { h[$0] - h[first] } ?? 0
        let dry = column.allSatisfy { Double(rho[$0]) >= ambient - options.minimumDip } && ambient >= 0.97
        if first - lowest <= 2 && depth >= 1000 && dry {
            var e = make(.belowProfile, min(1, depth / 3000) * min(1, Double(column.count) / 10),
                         String(format: "no melting layer: precipitation with RHOHV ≥ %.2f from %.1f km up to %.1f km (QVP %.1f°); freezing level at or below %.1f km MSL (radar at %.0f m)",
                                ambient - options.minimumDip, h[first] / 1000, (h[first] + depth) / 1000, profile.elevation,
                                h[first] / 1000, groundHeight))
            e.upperBound = h[first]
            return e
        }
        return make(.notFound, 0, String(format: "no melting-layer signature (QVP %.1f°, ambient RHOHV %.2f)", profile.elevation, ambient))
    }
}

extension FreezingLevel.Estimate {
    /// An estimate from elsewhere (a sounding, NWP, a stored result).
    public init(kind: FreezingLevel.Kind, height: Double? = nil, confidence: Double, reason: String) {
        self.init(kind: kind, height: height, meltingLayerBottom: nil, meltingLayerTop: height, brightBandPeak: nil,
                  upperBound: nil, confidence: confidence, reason: reason, rhohvDip: nil, reflectivityExcess: nil,
                  zdrExcess: nil, sweepIndex: nil, elevation: nil, time: nil)
    }
}
