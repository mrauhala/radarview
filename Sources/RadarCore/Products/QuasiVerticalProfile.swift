import Foundation

/// Quasi-vertical profiles (Ryzhkov et al. 2016, J. Appl. Meteor. Climatol. 55, 1391–1408): azimuthal averages
/// of each moment per range bin of one high-elevation sweep, plotted against beam-centre height; a time series
/// of them forms a time–height section of the precipitation microphysics (melting layer, dendritic growth zone).
///
/// Averaging per quantity (`Averaging`): reflectivity in linear units (mm⁶ m⁻³) and back to dBZ; ZDR in linear
/// ratio and back to dB (Ryzhkov et al. average Z and ZDR linearly; `.decibel` is available); PHIDP as a
/// circular mean (period 360°, folding-safe); RHOHV, KDP and others as plain means. Undetect gates are not
/// averaged (Ryzhkov et al. average detected echo); a bin's value is NaN when fewer than `minimumValidFraction`
/// of its rays have a value (`validFraction` reports the fraction for the UI).
///
/// Limitations to show: the profile is a ring average at ground distance ≈ height / tan(elevation) (at 15°,
/// 4 km of height ↔ 15 km away), so it is representative only for widespread, horizontally uniform
/// precipitation; height resolution is the beam's (at 15°, 1° beam: ~0.25 km at 15 km).
public enum QuasiVerticalProfile {
    public enum Averaging: String, Sendable, Hashable, Codable {
        /// 10^(x/10) averaged, back to 10·log10.
        case linear
        case decibel
        /// Circular mean, period 360°.
        case circular
        case arithmetic
    }

    public struct Options: Sendable, Hashable {
        public var quantities: [Quantity] = [.dbzh, .zdr, .rhohv, .kdp, .phidp]
        public var minimumValidFraction: Double = 0.5
        /// Elevation to use when `compute` is not given a sweep: the one closest to this (degrees, < 80).
        public var preferredElevation: Double = 15
        public var minimumRange: Double = 1000
        public var beam: BeamGeometry = .standard
        public var zdrAveraging: Averaging = .linear
        /// Reflectivity (dBZ) counted in `Profile.strongEchoFraction`: convective cores, which a stratiform ring does
        /// not hold (a bright band's own gates stay below it).
        public var strongEchoReflectivity: Double = 45
        public init() {}

        public func averaging(for quantity: Quantity) -> Averaging {
            switch quantity.name {
            case "DBZH", "DBZV", "TH", "TV", "DBZHC": return .linear
            case "ZDR", "UZDR", "ZDRC": return zdrAveraging
            case "PHIDP", "UPHIDP": return .circular
            default: return .arithmetic
            }
        }
    }

    public struct Profile: Sendable {
        public var time: Date
        public var sweepIndex: Int
        public var elevation: Double
        /// Beam-centre height of each bin (m above MSL), ascending.
        public var heights: [Double]
        /// Ground distance of each bin (m).
        public var groundRanges: [Double]
        public var values: [Quantity: [Float]]
        public var validFraction: [Quantity: [Float]]
        /// Per bin, the fraction of the sweep's rays whose DBZH is at least `Options.strongEchoReflectivity` (nil
        /// without DBZH among the quantities): convective echo in the ring, which the mean hides.
        public var strongEchoFraction: [Float]? = nil
        /// The reflectivity `strongEchoFraction` counts (dBZ).
        public var strongEchoThreshold: Double = 45
    }

    /// The profile of sweep `sweepIndex` (nil: the sweep closest to `preferredElevation` that has the first
    /// available quantity).
    public static func compute(volume: RadarVolume, sweepIndex: Int? = nil,
                               options: Options = Options()) throws -> Profile {
        let index: Int
        if let sweepIndex {
            guard volume.sweeps.indices.contains(sweepIndex) else { throw ProductError.invalidParameter("sweep \(sweepIndex)") }
            index = sweepIndex
        } else {
            let usable = volume.sweeps.indices.filter { i in
                abs(volume.sweeps[i].elevation) < ElevationGroups.maxElevation
                    && options.quantities.contains { volume.sweeps[i].moments[$0] != nil }
            }
            guard let best = usable.min(by: {
                abs(volume.sweeps[$0].elevation - options.preferredElevation) < abs(volume.sweeps[$1].elevation - options.preferredElevation)
            }) else { throw ProductError.noUsableSweeps("no sweep with \(options.quantities.map(\.name))") }
            index = best
        }
        let sweep = volume.sweeps[index]
        let geometry = SweepGeometry(sweep)
        let first = max(0, Int(((options.minimumRange - sweep.rangeStart) / sweep.rangeStep).rounded(.up)))
        let bins = Array(first..<sweep.binCount)
        let heights = bins.map {
            options.beam.heightAboveAntenna(range: geometry.rangeCenter(bin: $0), elevation: sweep.elevation) + volume.site.height
        }
        let ground = bins.map { options.beam.groundDistance(range: geometry.rangeCenter(bin: $0), elevation: sweep.elevation) }
        var values: [Quantity: [Float]] = [:], fractions: [Quantity: [Float]] = [:]
        var strong: [Float]?
        for quantity in options.quantities {
            guard let moment = sweep.moments[quantity] else { continue }
            let mode = options.averaging(for: quantity)
            var out = [Float](repeating: .nan, count: bins.count), fraction = out
            let countStrong = quantity == .dbzh
            var strongFraction = [Float](repeating: 0, count: countStrong ? bins.count : 0)
            for (k, bin) in bins.enumerated() {
                var n = 0, strongCount = 0
                var sum = 0.0, sumSin = 0.0, sumCos = 0.0
                for ray in 0..<sweep.rayCount {
                    guard let v = moment.encoding.value(moment.plane[ray, bin]) else { continue }
                    n += 1
                    if countStrong, v >= options.strongEchoReflectivity { strongCount += 1 }
                    switch mode {
                    case .linear: sum += pow(10, v / 10)
                    case .circular:
                        sumSin += sin(v * .pi / 180)
                        sumCos += cos(v * .pi / 180)
                    case .decibel, .arithmetic: sum += v
                    }
                }
                let f = Double(n) / Double(max(1, sweep.rayCount))
                fraction[k] = Float(f)
                if countStrong { strongFraction[k] = Float(Double(strongCount) / Double(max(1, sweep.rayCount))) }
                guard n > 0, f >= options.minimumValidFraction else { continue }
                switch mode {
                case .linear: out[k] = Float(10 * log10(sum / Double(n)))
                case .circular:
                    var a = atan2(sumSin, sumCos) * 180 / .pi
                    if a < 0 { a += 360 }
                    out[k] = Float(a)
                case .decibel, .arithmetic: out[k] = Float(sum / Double(n))
                }
            }
            values[quantity] = out
            fractions[quantity] = fraction
            if countStrong { strong = strongFraction }
        }
        guard !values.isEmpty else { throw ProductError.missingQuantity(options.quantities.first ?? .dbzh, sweep: index) }
        return Profile(time: sweep.startTime ?? volume.nominalTime, sweepIndex: index, elevation: sweep.elevation,
                       heights: heights, groundRanges: ground, values: values, validFraction: fractions,
                       strongEchoFraction: strong, strongEchoThreshold: options.strongEchoReflectivity)
    }

    /// Profiles of a series of volumes resampled (linearly between bin heights; circularly for PHIDP) onto a
    /// common height grid `heightStep` apart up to `top` metres MSL: `values[quantity][time][level]`.
    public struct TimeHeightTable: Sendable {
        public var heights: [Double]
        public var times: [Date]
        public var values: [Quantity: [[Float]]]
        public var profiles: [Profile]
    }

    public static func timeHeight(volumes: [RadarVolume], heightStep: Double = 100, top: Double = 10_000,
                                  options: Options = Options()) -> TimeHeightTable {
        let ordered = volumes.sorted { $0.nominalTime < $1.nominalTime }
        let slots = ConcurrentSlots<Profile>(count: ordered.count)
        parallelFor(ordered.count) { k in
            if let p = try? compute(volume: ordered[k], options: options) { slots.set(k, p) }
        }
        let profiles = slots.values()
        let levels = Array(stride(from: heightStep / 2, through: top, by: heightStep))
        var values: [Quantity: [[Float]]] = [:]
        for quantity in options.quantities {
            let circular = options.averaging(for: quantity) == .circular
            var rows: [[Float]] = []
            for p in profiles {
                guard let column = p.values[quantity] else { rows.append([Float](repeating: .nan, count: levels.count)); continue }
                rows.append(levels.map { resample(p.heights, column, at: $0, circular: circular) })
            }
            values[quantity] = rows
        }
        return TimeHeightTable(heights: levels, times: profiles.map(\.time), values: values, profiles: profiles)
    }

    static func resample(_ heights: [Double], _ column: [Float], at h: Double, circular: Bool) -> Float {
        guard let first = heights.first, let last = heights.last, h >= first, h <= last else { return .nan }
        var lo = 0, hi = heights.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if heights[mid] <= h { lo = mid } else { hi = mid }
        }
        let a = column[lo], b = column[hi]
        if a.isNaN || b.isNaN { return abs(h - heights[lo]) <= abs(h - heights[hi]) ? a : b }
        let f = Float((h - heights[lo]) / max(1e-9, heights[hi] - heights[lo]))
        if circular {
            var d = b - a
            if d > 180 { d -= 360 } else if d < -180 { d += 360 }
            var v = a + f * d
            if v < 0 { v += 360 } else if v >= 360 { v -= 360 }
            return v
        }
        return a + f * (b - a)
    }
}
