import Foundation

/// A gust-front (outflow) passage at one station, with the numbers behind the verdict.
public struct GustFrontPassage: Sendable, Hashable, Codable {
    public var station: SurfaceObsStation
    /// First time the maximum gust is reached (with 10-minute data: the end of the 10 minutes holding the gust).
    public var time: Date
    public var maxGust: Double
    /// Median gust in the reference window before the passage.
    public var gustBefore: Double?
    public var gustRise: Double?
    /// Circular mean direction (deg) before, and around the maximum gust.
    public var directionBefore: Double?
    public var directionAfter: Double?
    /// Signed shortest turn from before to after, −180…180 (positive: clockwise, veering).
    public var directionShift: Double?
    /// Median temperature before, minimum around and after the maximum gust (°C).
    public var temperatureBefore: Double?
    public var temperatureAfter: Double?
    public var temperatureDrop: Double?
    /// Maximum around and after minus median before (hPa), when pressure was requested. Reported, not judged.
    public var pressureRise: Double?
    /// True when the criteria of `GustFrontDetector` hold.
    public var isPassage: Bool
    /// The criteria that held, in words.
    public var evidence: [String]
}

/// Simple, documented gust-front detection per station.
///
/// 1. `t*` = the first time of the station's largest gust (within `window` when given).
/// 2. Reference ("before"): samples in `[t* − 60 min, t* − 20 min]`: median gust, median temperature, circular mean
///    direction, median pressure.
/// 3. "After": circular mean direction in `[t*, t* + 10 min]`; minimum temperature and maximum pressure in
///    `[t* − 10 min, t* + 30 min]`.
/// 4. A passage when the maximum gust is ≥ `minimumGust` (8 m/s) and rose ≥ `minimumGustRise` (5 m/s) over the
///    reference median, and the temperature fell ≥ `minimumTemperatureDrop` (2 K) or the wind turned
///    ≥ `minimumDirectionShift` (45°).
///
/// Works with 10-minute or 1-minute data; with 10-minute data times are the ends of 10-minute periods. One
/// passage per station (the strongest gust): run it on a narrower `window` to look for a second one.
public enum GustFrontDetector {
    public static func detect(_ series: SurfaceObsSeries, window: DateInterval? = nil, minimumGust: Double = 8,
                              minimumGustRise: Double = 5, minimumTemperatureDrop: Double = 2,
                              minimumDirectionShift: Double = 45) -> GustFrontPassage? {
        func inWindow(_ t: Date) -> Bool { window?.contains(t) ?? true }
        var peak: (time: Date, value: Double)?
        for sample in series.samples(.windGust) where inWindow(sample.time) && sample.value > (peak?.value ?? -.infinity) {
            peak = sample
        }
        guard let peak else { return nil }
        let t = peak.time
        func values(_ p: SurfaceObsParameter, _ from: TimeInterval, _ to: TimeInterval) -> [Double] {
            let start = t.addingTimeInterval(from * 60), end = t.addingTimeInterval(to * 60)
            return series.samples(p).filter { $0.time >= start && $0.time <= end }.map(\.value)
        }
        let gustBefore = median(values(.windGust, -60, -20))
        let directionBefore = circularMean(values(.windDirection, -60, -20))
        let directionAfter = circularMean(values(.windDirection, 0, 10))
        let temperatureBefore = median(values(.temperature, -60, -20))
        let temperatureAfter = values(.temperature, -10, 30).min()
        let pressureBefore = median(values(.pressureMSL, -60, -20))
        let pressureAfter = values(.pressureMSL, -10, 30).max()

        let gustRise = gustBefore.map { peak.value - $0 }
        let drop = temperatureBefore.flatMap { before in temperatureAfter.map { before - $0 } }
        let shift = directionBefore.flatMap { before in directionAfter.map { turn(from: before, to: $0) } }
        let pressureRise = pressureBefore.flatMap { before in pressureAfter.map { $0 - before } }

        var evidence: [String] = []
        let strong = peak.value >= minimumGust
        if strong { evidence.append(String(format: "gust %.1f m/s", peak.value)) }
        let rose = (gustRise ?? 0) >= minimumGustRise
        if rose, let gustRise { evidence.append(String(format: "gust rose %.1f m/s", gustRise)) }
        let cooled = (drop ?? 0) >= minimumTemperatureDrop
        if cooled, let drop { evidence.append(String(format: "temperature fell %.1f K", drop)) }
        let turned = abs(shift ?? 0) >= minimumDirectionShift
        if turned, let shift { evidence.append(String(format: "wind turned %+.0f°", shift)) }

        return GustFrontPassage(station: series.station, time: t, maxGust: peak.value, gustBefore: gustBefore,
                                gustRise: gustRise, directionBefore: directionBefore, directionAfter: directionAfter,
                                directionShift: shift, temperatureBefore: temperatureBefore,
                                temperatureAfter: temperatureAfter, temperatureDrop: drop, pressureRise: pressureRise,
                                isPassage: strong && rose && (cooled || turned), evidence: evidence)
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// Mean direction in degrees [0, 360), nil when empty or without a mean (opposite directions cancel).
    static func circularMean(_ degrees: [Double]) -> Double? {
        guard !degrees.isEmpty else { return nil }
        let x = degrees.map { cos($0 * .pi / 180) }.reduce(0, +), y = degrees.map { sin($0 * .pi / 180) }.reduce(0, +)
        guard (x * x + y * y).squareRoot() > 1e-9 * Double(degrees.count) else { return nil }
        let mean = atan2(y, x) * 180 / .pi
        let wrapped = mean < 0 ? mean + 360 : mean
        return wrapped >= 360 ? wrapped - 360 : wrapped
    }

    /// Signed shortest turn in degrees, (−180, 180].
    static func turn(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d <= -180 { d += 360 }
        if d > 180 { d -= 360 }
        return d
    }
}

extension SurfaceObsData {
    /// Gust-front passages (`isPassage`) at every station, sorted by time. Needs the gust series; temperature and
    /// direction make it decisive.
    public func gustFronts(window: DateInterval? = nil) -> [GustFrontPassage] {
        series.compactMap { GustFrontDetector.detect($0, window: window) }.filter(\.isPassage).sorted { $0.time < $1.time }
    }
}
