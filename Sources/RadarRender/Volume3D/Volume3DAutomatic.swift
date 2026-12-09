import Foundation
import RadarModel

/// Data-driven 3D defaults, applied wherever the user has not chosen (see `Volume3DParameters.automatic`).
public struct Volume3DDefaults: Hashable, Sendable {
    /// Transfer-function preset used while `Volume3DParameters.preset` is nil.
    public var preset: String?
    /// Top (m MSL) of the default region (whole coverage or a composite's) while `region` is nil.
    public var top: Double?
    /// Vertical exaggeration while `exaggeration` is nil.
    public var exaggeration: Double?
    /// Why, for the title's tooltip and logs ("99th percentile 21 dBZ; 99 % of echo below 3.1 km").
    public var reason: String

    public init(preset: String? = nil, top: Double? = nil, exaggeration: Double? = nil, reason: String = "") {
        self.preset = preset
        self.top = top
        self.exaggeration = exaggeration
        self.reason = reason
    }
}

/// Reflectivity (or any quantity's) distribution of a volume inside a 3D region: a 1-unit value histogram of
/// every valid gate and a 250 m height histogram of the gates at or above `echoThreshold`.
public struct EchoSummary: Hashable, Sendable {
    public static let valueLow = -40.0
    public static let valueBins = 141          // −40 … 100
    public static let heightStep = 250.0
    public static let heightBins = 96          // 0 … 24 km MSL
    /// "Echo": at least this (dBZ).
    public static let echoThreshold = 0.0

    public var values: [Int]
    public var heights: [Int]
    public var validGates: Int

    public init(values: [Int] = Array(repeating: 0, count: EchoSummary.valueBins),
                heights: [Int] = Array(repeating: 0, count: EchoSummary.heightBins), validGates: Int = 0) {
        self.values = values
        self.heights = heights
        self.validGates = validGates
    }

    public static func valueBin(_ v: Double) -> Int { min(valueBins - 1, max(0, Int((v - valueLow).rounded(.down)))) }

    /// Valid gates with a value of at least `v`.
    public func count(atLeast v: Double) -> Int {
        values[Self.valueBin(v)...].reduce(0, +)
    }

    /// Gates at or above `echoThreshold`.
    public var echoGates: Int { count(atLeast: Self.echoThreshold) }

    /// The value below which `p` (0…1) of the echo gates lie (bin upper edge); nil without echo.
    public func echoPercentile(_ p: Double) -> Double? {
        let first = Self.valueBin(Self.echoThreshold)
        let total = values[first...].reduce(0, +)
        guard total > 0 else { return nil }
        var n = 0
        for b in first..<Self.valueBins {
            n += values[b]
            if Double(n) >= p * Double(total) { return Self.valueLow + Double(b + 1) }
        }
        return Self.valueLow + Double(Self.valueBins)
    }

    /// The height (m MSL) below which `p` of the echo gates lie; nil without echo.
    public func echoHeightPercentile(_ p: Double) -> Double? {
        let total = heights.reduce(0, +)
        guard total > 0 else { return nil }
        var n = 0
        for b in heights.indices {
            n += heights[b]
            if Double(n) >= p * Double(total) { return Double(b + 1) * Self.heightStep }
        }
        return Double(Self.heightBins) * Self.heightStep
    }

    public static func + (a: EchoSummary, b: EchoSummary) -> EchoSummary {
        EchoSummary(values: zip(a.values, b.values).map(+), heights: zip(a.heights, b.heights).map(+),
                    validGates: a.validGates + b.validGates)
    }
}

/// Chooses 3D defaults from the data so a 3D view is never silently empty when the volume has echo:
///
/// - **Preset** (reflectivity only, while the user has not picked one): Cores (`TransferPreset.cores`) when a
///   meaningful amount of echo reaches its visibility threshold (≥ `minimumCoreGates` gates and ≥
///   `minimumCoreShare` of the echo gates at ≥ 32 dBZ, where Cores starts to show); otherwise, when there is
///   echo at all (≥ `minimumEchoGates` gates ≥ 0 dBZ), Winter / shallow with its Snow colour range. December
///   snow (Vihti 18:00, 2026-12-08) has ~0.02 % of its echo at ≥ 32 dBZ (clutter specks); Ahti 11:40 several %.
/// - **Vertical extent** (while `region` and `exaggeration` are nil): when 99 % of the echo lies below 8 km,
///   the default box ends 1.5 km above that height (rounded up to 1 km, at least 4 km), and the exaggeration
///   grows so the box keeps the apparent height of a 16 km box (≤ ×20): snow tops of 2–4 km fill the box
///   instead of a thin film at the bottom.
/// - **Empty-view hint**: when the transfer function in effect (preset, window, floor, ceiling) shows nothing
///   although there is echo — no gate reaches its visibility threshold — a hint names the threshold and the key.
public enum Volume3DAutomatic {
    public static let minimumEchoGates = 300
    public static let minimumCoreGates = 300
    public static let minimumCoreShare = 0.002
    /// Value at which Cores starts to show (opacity ≥ 0.015 per reference length).
    public static let coreThreshold = 32.0
    public static let shallowTop = 8_000.0
    /// Opacity per reference length below which a value counts as invisible.
    public static let visibleOpacity = 0.004

    /// The distribution of `quantity` in `volume` within `region`'s square (radar-local metres) and altitude
    /// range (both optional: nil = everything). Synchronous, a few milliseconds for a 13-sweep volume.
    public static func summary(volume: RadarVolume, quantity: Quantity, region: VolumeRegion? = nil,
                               verticalLimits: Bool = true, beam: BeamGeometry = .standard) -> EchoSummary {
        var s = EchoSummary()
        let siteHeight = volume.site.height
        let echoBin = EchoSummary.valueBin(EchoSummary.echoThreshold)
        for sweep in volume.sweeps {
            guard let m = sweep.moments[quantity], m.plane.rays == sweep.rayCount, m.plane.bins == sweep.binCount,
                  sweep.elevation < 89 else { continue }
            let bins = sweep.binCount
            var ground = [Double](repeating: 0, count: bins)
            var height = [Double](repeating: 0, count: bins)
            for b in 0..<bins {
                let r = sweep.rangeStart + (Double(b) + 0.5) * sweep.rangeStep
                ground[b] = beam.groundDistance(range: r, elevation: sweep.elevation)
                height[b] = beam.heightAboveAntenna(range: r, elevation: sweep.elevation) + siteHeight
            }
            // Bins within the altitude limits.
            var binRange = 0..<bins
            if let region, verticalLimits {
                let lo = height.firstIndex { $0 >= region.bottom } ?? bins
                let hi = height.lastIndex { $0 <= region.top }.map { $0 + 1 } ?? 0
                binRange = lo < hi ? lo..<hi : 0..<0
            }
            guard !binRange.isEmpty else { continue }
            let gain = m.encoding.gain, offset = m.encoding.offset
            let folded = m.encoding.rangeFoldedCode
            let samples = m.plane.samples
            for ray in 0..<sweep.rayCount {
                var first = binRange.lowerBound, last = binRange.upperBound
                if let region {
                    let start = Double(sweep.azimuthStart[safe: ray] ?? 0)
                    var stop = Double(sweep.azimuthStop[safe: ray] ?? 0)
                    if stop < start { stop += 360 }
                    let a = (start + stop) / 2 * .pi / 180
                    let sa = sin(a), ca = cos(a)
                    // The bins whose ground point lies in the square: a contiguous run along the ray (convex).
                    var lo = -1, hi = -1
                    for b in binRange {
                        let x = ground[b] * sa, y = ground[b] * ca
                        if abs(x - region.centre.x) <= region.halfSize && abs(y - region.centre.y) <= region.halfSize {
                            if lo < 0 { lo = b }
                            hi = b
                        } else if lo >= 0 { break }
                    }
                    guard lo >= 0 else { continue }
                    first = lo; last = hi + 1
                }
                let row = ray * bins
                for b in first..<last {
                    let code = samples[row + b]
                    if code == MomentEncoding.undetectCode || code == MomentEncoding.nodataCode || code == folded { continue }
                    let v = Double(code) * gain + offset
                    let vb = EchoSummary.valueBin(v)
                    s.values[vb] += 1
                    s.validGates += 1
                    if vb >= echoBin {
                        s.heights[min(EchoSummary.heightBins - 1, max(0, Int(height[b] / EchoSummary.heightStep)))] += 1
                    }
                }
            }
        }
        return s
    }

    /// The defaults for a viewport showing `quantity` over `coverage` (its default region).
    public static func defaults(summary: EchoSummary, quantity: Quantity, coverage: VolumeRegion) -> Volume3DDefaults {
        var d = Volume3DDefaults()
        let echo = summary.echoGates
        guard echo >= minimumEchoGates else {
            d.reason = "no echo"
            return d
        }
        var reasons: [String] = []
        if QuantityFamily(quantity) == .reflectivity {
            let cores = summary.count(atLeast: coreThreshold)
            let share = Double(cores) / Double(echo)
            if cores < minimumCoreGates || share < minimumCoreShare {
                d.preset = TransferPreset.winter.id
                reasons.append(String(format: "%.2f %% of echo ≥ %.0f dBZ", 100 * share, coreThreshold))
            }
            if let p99 = summary.echoPercentile(0.99) { reasons.append(String(format: "99th percentile %.0f dBZ", p99)) }
        }
        if let top99 = summary.echoHeightPercentile(0.99), top99 < shallowTop {
            let top = max(4_000, ((top99 + 1_500) / 1_000).rounded(.up) * 1_000)
            if top < coverage.top {
                d.top = top
                let depth = top - coverage.bottom
                let base = coverage.automaticExaggeration
                d.exaggeration = min(20, max(base, (base * (coverage.top - coverage.bottom) / depth * 2).rounded() / 2))
                reasons.append(String(format: "99 %% of echo below %.1f km", top99 / 1000))
            }
        }
        d.reason = reasons.joined(separator: "; ")
        return d
    }

    /// The lowest value the transfer function shows in `mode` (DVR: opacity ≥ `visibleOpacity`; isosurfaces:
    /// the lowest level); nil for MIP and when nothing in −40…100 is visible.
    public static func visibilityThreshold(_ p: Volume3DParameters, quantity: Quantity) -> Double? {
        let preset = p.transferPreset(for: quantity)
        switch p.mode {
        case .mip: return nil
        case .isosurface:
            return preset.windowedLevels(shift: p.opacityShift, gain: p.opacityGain).first?.value
        case .dvr:
            var v = EchoSummary.valueLow
            while v <= 100 {
                if preset.opacity(at: v, shift: p.opacityShift, gain: p.opacityGain) >= visibleOpacity { return v }
                v += 0.5
            }
            return nil
        }
    }

    /// A hint for a 3D view the transfer function leaves empty although `summary` (taken within the region,
    /// floor and ceiling) has echo; nil when something shows or there is no echo.
    public static func emptyHint(summary: EchoSummary, parameters p: Volume3DParameters, quantity: Quantity) -> String? {
        guard summary.echoGates >= minimumEchoGates || QuantityFamily(quantity) != .reflectivity,
              summary.validGates >= minimumEchoGates else { return nil }
        guard let threshold = visibilityThreshold(p, quantity: quantity) else {
            return p.mode == .mip ? nil : "Nothing is visible with this preset — U: next preset"
        }
        guard summary.count(atLeast: threshold) < 20 else { return nil }
        let unit = QuantityFamily(quantity) == .reflectivity ? " dBZ" : ""
        let where_ = (p.floor != nil || p.ceiling != nil) ? " between the floor and ceiling" : " in this region"
        return String(format: "No echo above %.0f%@%@ with this preset — U: next preset", threshold, unit, where_)
    }
}
