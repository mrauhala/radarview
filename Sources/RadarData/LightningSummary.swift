import Foundation
import RadarCore

// Lightning statistics: counts, binned time series, per-cell (per-volume) rates and a lightning-jump cue.

/// Stroke counts for an area and time window.
public struct LightningCounts: Sendable, Hashable, Codable {
    public var total: Int
    public var cloudToGround: Int
    /// Intra-cloud / cloud pulses (everything not cloud-to-ground).
    public var intraCloud: Int
    /// Largest |peak current| in kA; nil when there are no strokes.
    public var maxAbsPeakCurrent: Double?
    public var firstStrokeTime: Date?
    public var lastStrokeTime: Date?

    public init(_ strokes: some Sequence<LightningStroke>) {
        var total = 0, cg = 0
        var maxCurrent: Double?
        var first: Date?, last: Date?
        for stroke in strokes {
            total += 1
            if stroke.isCloudToGround { cg += 1 }
            if let current = stroke.peakCurrent.map(abs), current.isFinite { maxCurrent = max(maxCurrent ?? current, current) }
            if first.map({ stroke.time < $0 }) ?? true { first = stroke.time }
            if last.map({ stroke.time > $0 }) ?? true { last = stroke.time }
        }
        self.total = total
        cloudToGround = cg
        intraCloud = total - cg
        maxAbsPeakCurrent = maxCurrent
        firstStrokeTime = first
        lastStrokeTime = last
    }

    /// Share of cloud-to-ground strokes (0…1), nil when there are none.
    public var cloudToGroundFraction: Double? { total > 0 ? Double(cloudToGround) / Double(total) : nil }
}

/// One time bin: strokes with `start ≤ time < end`. Bins are labelled by their start.
public struct LightningBin: Sendable, Hashable, Codable {
    public var start: Date
    public var end: Date
    public var counts: LightningCounts
}

/// A lightning time series for an area.
///
/// Binning: bins are `binMinutes` long, half-open `[start, start + bin)`, labelled by their **start**, and aligned
/// to multiples of the bin length since 00:00 UTC (for bin lengths that divide 24 h; others since 1970). The first
/// bin is the one containing `interval.start`; strokes before `interval.start` or at/after `interval.end` are not
/// counted, so the first and last bins can be partial when the interval is not aligned. Example: 12:30–15:30 UTC
/// with 5-min bins gives 36 bins 12:30, 12:35, … 15:25; a stroke at 13:44:59 counts in the 13:40 bin.
public struct LightningSummary: Sendable, Hashable, Codable {
    public var interval: DateInterval
    public var binMinutes: Int
    public var bins: [LightningBin]
    public var totals: LightningCounts
    /// Time of the first stroke (same as `totals.firstStrokeTime`).
    public var firstStrokeTime: Date? { totals.firstStrokeTime }
    /// Start of the first bin with at least one stroke.
    public var firstActiveBin: LightningBin? { bins.first { $0.counts.total > 0 } }
    /// The bin with the most strokes (the earliest on ties); nil when there are none.
    public var peakBin: LightningBin?
    /// The data's coverage verdict when computed from `LightningData` (`.none`: "no coverage", not "no lightning").
    public var coverage: ObservationCoverage?

    /// Bins the strokes inside `area` over `interval`.
    public static func compute(_ strokes: [LightningStroke], area: LatLonArea, interval: DateInterval,
                               binMinutes: Int = 5) -> LightningSummary {
        let minutes = max(1, binMinutes)
        let length = Double(minutes) * 60
        let first = (interval.start.timeIntervalSince1970 / length).rounded(.down) * length
        var starts: [Double] = []
        var t = first
        while t < interval.end.timeIntervalSince1970 || starts.isEmpty, starts.count < 1_000_000 {
            starts.append(t)
            t += length
        }
        var groups = [[LightningStroke]](repeating: [], count: starts.count)
        let box = area.boundingBox
        for stroke in strokes where stroke.time >= interval.start && stroke.time < interval.end {
            guard box.contains(latitude: stroke.latitude, longitude: stroke.longitude),
                  area.contains(latitude: stroke.latitude, longitude: stroke.longitude) else { continue }
            let index = Int(((stroke.time.timeIntervalSince1970 - first) / length).rounded(.down))
            if groups.indices.contains(index) { groups[index].append(stroke) }
        }
        let bins = zip(starts, groups).map { start, group in
            LightningBin(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + length),
                         counts: LightningCounts(group))
        }
        var peak: LightningBin?
        for bin in bins where bin.counts.total > (peak?.counts.total ?? 0) { peak = bin }
        return LightningSummary(interval: interval, binMinutes: minutes, bins: bins,
                                totals: LightningCounts(groups.joined()), peakBin: peak, coverage: nil)
    }

    /// Bins `data` (its whole box and interval unless `area` / `interval` narrow it) and carries its coverage.
    public static func compute(_ data: LightningData, area: LatLonArea? = nil, interval: DateInterval? = nil,
                               binMinutes: Int = 5) -> LightningSummary {
        let span = interval ?? data.interval
        var summary = compute(data.strokes(from: span.start, to: span.end), area: area ?? .box(data.box), interval: span,
                              binMinutes: binMinutes)
        summary.coverage = data.coverage
        return summary
    }
}

// MARK: - Per-cell rates and lightning jump

/// Where a tracked cell was at one time (e.g. one radar volume) and the area to count lightning in.
public struct LightningTrackPoint: Sendable, Hashable, Codable {
    public var time: Date
    public var area: LatLonArea

    public init(time: Date, area: LatLonArea) {
        self.time = time
        self.area = area
    }
}

/// Lightning in one period of a track: counts and the total rate per minute.
public struct LightningRateSample: Sendable, Hashable, Codable {
    /// Start of the period (the track point's time).
    public var time: Date
    public var periodMinutes: Double
    public var counts: LightningCounts
    /// All strokes (CG + IC) per minute over the period.
    public var ratePerMinute: Double

    public init(time: Date, periodMinutes: Double, counts: LightningCounts) {
        self.time = time
        self.periodMinutes = periodMinutes
        self.counts = counts
        ratePerMinute = periodMinutes > 0 ? Double(counts.total) / periodMinutes : 0
    }
}

extension LightningData {
    /// Counts per track point over `[time, time + periodMinutes)` in each point's area (the 5-min period that
    /// starts at a radar volume's nominal time, matching `LightningSummary` bins labelled by start).
    public func rateSamples(track: [LightningTrackPoint], periodMinutes: Double = 5) -> [LightningRateSample] {
        track.sorted { $0.time < $1.time }.map { point in
            LightningRateSample(time: point.time, periodMinutes: periodMinutes,
                                counts: counts(in: point.area, from: point.time,
                                               to: point.time.addingTimeInterval(periodMinutes * 60)))
        }
    }
}

/// One step of the lightning-jump evaluation.
public struct LightningJumpPoint: Sendable, Hashable, Codable {
    public var time: Date
    public var ratePerMinute: Double
    /// Rate change per minute since the previous sample (strokes/min²); nil for the first sample.
    public var rateChange: Double?
    /// Standard deviation of the previous `history` rate changes; nil until there are enough of them.
    public var sigma: Double?
    /// True when `rateChange > 2σ` and the rate is at least the activation rate.
    public var isJump: Bool
}

/// A lightning-jump cue after the "2σ" algorithm of Schultz et al. (2009, J. Appl. Meteor. Climatol. 48,
/// 2543–2563; evaluated further in Schultz et al. 2011, Wea. Forecasting 26, 744–755), adapted to the data at hand.
///
/// Schultz et al.: total-lightning flash rate in 2-min periods, DFRDT = change of rate between periods, σ of DFRDT
/// over the preceding 10 min; a jump when DFRDT > 2σ while the rate is ≥ 10 flashes/min.
///
/// Here: the rate is **located strokes and cloud pulses** per minute (FMI records, not grouped into flashes, so
/// numbers run higher than flash rates) over each sample's period (typically one 5-min radar volume); σ is over
/// the previous `history` rate changes (default 5, i.e. 25 min at a 5-min cadence) and needs at least
/// `minimumHistory` of them; `activationRate` defaults to 10 per minute. A cue for where to look, not a warning.
public enum LightningJump {
    public static func evaluate(_ samples: [LightningRateSample], history: Int = 5, minimumHistory: Int = 3,
                                activationRate: Double = 10) -> [LightningJumpPoint] {
        let sorted = samples.sorted { $0.time < $1.time }
        var changes: [Double] = []
        var points: [LightningJumpPoint] = []
        for (i, sample) in sorted.enumerated() {
            var change: Double?
            if i > 0 {
                let previous = sorted[i - 1]
                let minutes = max(sample.time.timeIntervalSince(previous.time) / 60, 1e-6)
                change = (sample.ratePerMinute - previous.ratePerMinute) / minutes
            }
            let past = Array(changes.suffix(max(1, history)))
            var sigma: Double?
            if past.count >= max(2, minimumHistory) {
                let mean = past.reduce(0, +) / Double(past.count)
                sigma = (past.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(past.count - 1)).squareRoot()
            }
            var isJump = false
            if let change, let sigma, sample.ratePerMinute >= activationRate {
                isJump = change > 2 * sigma && change > 0
            }
            points.append(LightningJumpPoint(time: sample.time, ratePerMinute: sample.ratePerMinute, rateChange: change,
                                             sigma: sigma, isJump: isJump))
            if let change { changes.append(change) }
        }
        return points
    }
}
