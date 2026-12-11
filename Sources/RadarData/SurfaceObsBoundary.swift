import Foundation
import RadarCore

// Boundary (wind-shift) passages in station observations, without a gust threshold, and the moving front their
// passage times describe. Thresholds were chosen on the Helsinki case of 2023-08-24 (a weak boundary moving south
// with gusts below 8 m/s) and checked against days without one; see `BoundaryDetector.Thresholds`.

/// How far a passage or a front fit can be trusted.
public enum BoundaryReliability: String, Sendable, Hashable, Codable, Comparable {
    case low, moderate, high

    public static func < (a: Self, b: Self) -> Bool {
        let order: [Self] = [.low, .moderate, .high]
        return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }

    func lowered() -> Self { self == .high ? .moderate : .low }
}

/// A wind shift at one station that held, with the thermal change that supports it.
public struct BoundaryPassage: Sendable, Hashable, Codable {
    public var station: SurfaceObsStation
    /// The first observation in the new direction (with 10-minute means: the shift happened in the 10 minutes
    /// before).
    public var time: Date
    /// Circular means (deg, from) of the 30 minutes before and of the `hold` minutes from `time`.
    public var directionBefore: Double
    public var directionAfter: Double
    /// Signed shortest turn, −180…180 (positive: clockwise, veering).
    public var turn: Double
    /// Mean speeds (m/s) of the same windows.
    public var speedBefore: Double
    public var speedAfter: Double
    /// How long (min) the wind stayed nearer the new direction than the old one, up to 60.
    public var heldMinutes: Double
    /// Median of 40–20 min before, minimum of 10 min before to 40 min after (°C); drop = before − after.
    public var temperatureBefore: Double?
    public var temperatureAfter: Double?
    public var temperatureDrop: Double?
    /// Median of 40–20 min before and of the 40 min after (°C); change = after − before.
    public var dewPointBefore: Double?
    public var dewPointAfter: Double?
    public var dewPointChange: Double?
    /// The thermal evidence in words ("temperature fell 2.0 K", "dew point rose 1.3 K"); empty: none.
    public var support: [String]
    public var reliability: BoundaryReliability
    /// Why: the evidence for and against, in words.
    public var reasons: [String]
    /// Observed minus fitted passage time (s), when the passage is part of the front fit.
    public var frontResidual: Double?

    public var isSupported: Bool { !support.isEmpty }
    public var isVeering: Bool { turn > 0 }
}

/// A straight front moving at constant velocity, fitted to passage times (a plane wave: t = t0 + s·x).
public struct BoundaryFront: Sendable, Hashable, Codable {
    /// The stations' centroid and the time the front passes it.
    public var centre: LatLon
    public var time: Date
    /// Direction the front moves toward and comes from (deg), and its speed (m/s).
    public var motionToward: Double
    public var motionFrom: Double
    public var speed: Double
    /// Root-mean-square of the time residuals (s) with n − 3 degrees of freedom; nil with 3 stations.
    public var residualRMS: Double?
    public var stations: Int
    /// Stations left out of the fit as outliers (their passages are still listed).
    public var excluded: [String]
    /// First and last passage of the fitted stations.
    public var first: Date
    public var last: Date
    /// Half the extent of the fitted stations across the motion (m): how long a line the fit describes.
    public var halfLength: Double
    public var reliability: BoundaryReliability
    public var reasons: [String]

    /// "wind shift 13:30–14:50Z, from 330° at 6 m/s, 5 stations, moderate".
    public var summary: String {
        String(format: "wind shift %@–%@Z, from %03.0f° at %@ m/s, %d stations, %@", Self.clock(first), Self.clock(last),
               motionFrom.rounded(), String(format: speed < 10 ? "%.1f" : "%.0f", speed), stations, reliability.rawValue)
    }

    /// The front's line at `date`: its centre (on the line through the stations' centroid along the motion) and the
    /// two ends; nil outside the passages ± `margin`.
    public func line(at date: Date, margin: TimeInterval = 1800) -> (centre: LatLon, ends: (LatLon, LatLon))? {
        guard date >= first.addingTimeInterval(-margin), date <= last.addingTimeInterval(margin) else { return nil }
        let along = speed * date.timeIntervalSince(time)
        let c = along >= 0 ? centre.destination(azimuth: motionToward, distance: along)
            : centre.destination(azimuth: motionToward + 180, distance: -along)
        let length = halfLength + 10_000
        return (c, (c.destination(azimuth: motionToward - 90, distance: length), c.destination(azimuth: motionToward + 90, distance: length)))
    }

    static func clock(_ date: Date) -> String {
        let c = Calendar.utc.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

/// The passages of one query and the front they make.
public struct BoundaryAnalysis: Sendable, Codable {
    /// Supported passages, and unsupported wind shifts that fall on the fitted front, by time.
    public var passages: [BoundaryPassage]
    public var front: BoundaryFront?
    /// Stations whose wind was too light (below the calm threshold) for most of the window to judge.
    public var calmStations: [String]
}

public enum BoundaryDetector {
    /// The detection rule. Chosen on Helsinki 2023-08-24 12:00–17:00 UTC:
    /// - `minimumTurn` 40°: the report asks for about 45°; the boundary's first step at Harmaja measures 44–46°
    ///   (the rest of the turn to 330° came 40 min later), the other stations turned 65–160°, and the 10-minute
    ///   mean directions of the steady winds before it scattered by at most ±15°.
    /// - `calmSpeed` 1.5 m/s: below it FMI's 10-minute mean directions wander by 40–100° from step to step (Malmi
    ///   after 14:00 at 0.3–1.2 m/s); every turn in the case's table had means of at least 1.5 m/s.
    /// - `hold` 20 min (three 10-minute means): all of them at or above `calmSpeed` and nearer the new direction
    ///   than the old, the means before nearer the old one (a step, not the end of a brief excursion); both windows
    ///   coherent (mean resultant length ≥ `minimumCoherence`, about ±40°).
    /// - Support: a temperature drop ≥ 1 K (median of 40–20 min before minus the minimum of 10 min before to 40 min
    ///   after: the cooling there started up to 20 min before the wind turned and went on for 40 min), or a
    ///   dew-point change ≥ 1 K either way (median 40–20 min before vs median of the 40 min after; at Kaisaniemi the
    ///   dew point rose 1.3 K while the temperature fell only 0.7 K).
    public struct Thresholds: Sendable, Hashable {
        public var minimumTurn = 40.0
        public var calmSpeed = 1.5
        public var hold: TimeInterval = 20 * 60
        public var before: TimeInterval = 30 * 60
        public var minimumCoherence = 0.8
        public var temperatureDrop = 1.0
        public var dewPointChange = 1.0

        public init() {}
    }

    public static let rule = "Wind shift: the 10-min mean direction turns ≥ 40° from the mean of the 30 min before and holds 20 min "
        + "(3 means ≥ 1.5 m/s, each nearer the new direction, those before nearer the old; calmer winds are not judged); supported by a temperature drop ≥ 1 K "
        + "(median 40–20 min before minus the minimum 10 min before to 40 min after) or a dew-point change ≥ 1 K (median 40–20 min "
        + "before vs the 40 min after). Time = first mean in the new direction. Unsupported shifts are listed only when they fall "
        + "on the front fitted to the supported ones (plane wave: passage time vs station position, for the largest group within "
        + "100 km turning the same way and within 20 min; outliers left out)."

    // MARK: Per station

    /// Every wind shift at the station (supported or not) whose time is in `window`; the data around the window is
    /// used as context. Reliabilities here do not yet count the front.
    public static func shifts(_ series: SurfaceObsSeries, window: DateInterval? = nil, thresholds k: Thresholds = .init()) -> [BoundaryPassage] {
        let winds: [(time: Date, direction: Double, speed: Double)] = {
            guard let d = series.values[.windDirection], let s = series.values[.windSpeed] else { return [] }
            return series.times.indices.compactMap { i in
                guard let direction = d[i], let speed = s[i], direction.isFinite, speed.isFinite else { return nil }
                return (series.times[i], direction, speed)
            }
        }()
        var found: [BoundaryPassage] = []
        var nextAllowed = Date.distantPast
        // Running sums of the steady winds' unit vectors: the mean before each sample in constant time, so most
        // samples (no turn) are passed over cheaply.
        var sums = [SIMD2<Double>.zero]
        sums.reserveCapacity(winds.count + 1)
        for w in winds {
            let r = w.direction * .pi / 180
            sums.append(sums[sums.count - 1] + (w.speed >= k.calmSpeed ? SIMD2(sin(r), cos(r)) : .zero))
        }
        var from = 0   // the first sample of the 30 min before (times increase)
        for (k0, sample) in winds.enumerated() {
            let t = sample.time
            while from < k0, winds[from].time < t.addingTimeInterval(-k.before) { from += 1 }
            guard t >= nextAllowed, window?.contains(t) ?? true, sample.speed >= k.calmSpeed else { continue }
            // The first wind after must be nearer the new mean than the old, so more than half the turn from the old.
            let v = sums[k0] - sums[from]
            guard v.x != 0 || v.y != 0,
                  distance(sample.direction, atan2(v.x, v.y) * 180 / .pi) > k.minimumTurn / 2 - 0.5 else { continue }
            let before = winds[from..<k0]
            let steady = before.filter { $0.speed >= k.calmSpeed }
            guard steady.count >= 2, steady.count * 2 >= before.count else { continue }
            let after = winds[k0...].prefix { $0.time <= t.addingTimeInterval(k.hold) }
            guard after.count >= 3, let last = after.last, last.time >= t.addingTimeInterval(k.hold - 60),
                  after.allSatisfy({ $0.speed >= k.calmSpeed }) else { continue }
            guard let b = circularStats(steady.map(\.direction)), let a = circularStats(after.map(\.direction)),
                  b.resultant >= k.minimumCoherence, a.resultant >= k.minimumCoherence else { continue }
            let turned = GustFrontDetector.turn(from: b.mean, to: a.mean)
            // A step: every mean before is nearer the old direction, every one after nearer the new one.
            guard abs(turned) >= k.minimumTurn,
                  steady.allSatisfy({ distance($0.direction, b.mean) < distance($0.direction, a.mean) }),
                  after.allSatisfy({ distance($0.direction, a.mean) < distance($0.direction, b.mean) }) else { continue }
            // How long it held: valid means stay nearer the new direction (calm ones are skipped), up to 60 min.
            var held = k.hold
            for w in winds[k0...] where w.time > last.time && w.time <= t.addingTimeInterval(3600) && w.speed >= k.calmSpeed {
                guard distance(w.direction, a.mean) < distance(w.direction, b.mean) else { break }
                held = w.time.timeIntervalSince(t)
            }
            var passage = BoundaryPassage(
                station: series.station, time: t, directionBefore: b.mean, directionAfter: a.mean, turn: turned,
                speedBefore: steady.map(\.speed).reduce(0, +) / Double(steady.count),
                speedAfter: after.map(\.speed).reduce(0, +) / Double(after.count), heldMinutes: held / 60,
                support: [], reliability: .low, reasons: [])
            thermal(&passage, series: series, thresholds: k)
            let lightest = min(steady.map(\.speed).min() ?? 0, after.map(\.speed).min() ?? 0)
            grade(&passage, lightest: lightest, front: nil)
            found.append(passage)
            nextAllowed = t.addingTimeInterval(k.before)
        }
        return found
    }

    /// Fills the temperature and dew-point numbers and the support.
    static func thermal(_ p: inout BoundaryPassage, series: SurfaceObsSeries, thresholds k: Thresholds) {
        func values(_ q: SurfaceObsParameter, _ from: TimeInterval, _ to: TimeInterval) -> [Double] {
            let start = p.time.addingTimeInterval(from * 60), end = p.time.addingTimeInterval(to * 60)
            return series.samples(q).filter { $0.time >= start && $0.time <= end }.map(\.value)
        }
        p.temperatureBefore = GustFrontDetector.median(values(.temperature, -40, -20))
        p.temperatureAfter = values(.temperature, -10, 40).min()
        if let b = p.temperatureBefore, let a = p.temperatureAfter { p.temperatureDrop = b - a }
        p.dewPointBefore = GustFrontDetector.median(values(.dewPoint, -40, -20))
        p.dewPointAfter = GustFrontDetector.median(values(.dewPoint, 0, 40))
        if let b = p.dewPointBefore, let a = p.dewPointAfter { p.dewPointChange = a - b }
        p.support = []
        if let drop = p.temperatureDrop, drop >= k.temperatureDrop { p.support.append(String(format: "temperature fell %.1f K", drop)) }
        if let change = p.dewPointChange, abs(change) >= k.dewPointChange {
            p.support.append(String(format: "dew point %@ %.1f K", change > 0 ? "rose" : "fell", abs(change)))
        }
    }

    /// Reliability from the evidence: thermal support (two kinds count twice), a turn of 60° or more, winds of
    /// 2.5 m/s or more throughout, and how well the passage falls on the fitted front.
    static func grade(_ p: inout BoundaryPassage, lightest: Double, front: (fitted: Bool, residual: Double?, tolerance: Double)?) {
        var score = 0
        var reasons: [String] = [String(format: "turned %+.0f° (%03.0f° → %03.0f°), held %.0f min", p.turn, p.directionBefore.rounded(),
                                        p.directionAfter.rounded(), p.heldMinutes)]
        score += min(2, p.support.count)
        reasons += p.support.isEmpty ? ["no temperature or dew-point change"] : p.support
        if abs(p.turn) >= 60 { score += 1 }
        if lightest >= 2.5 { score += 1 } else { reasons.append(String(format: "light wind (%.1f m/s)", lightest)) }
        if let front {
            if front.fitted, let r = front.residual {
                if abs(r) <= front.tolerance { score += 1 }
                reasons.append(String(format: "%.0f min %@ the fitted front", abs(r) / 60, r >= 0 ? "after" : "before"))
            } else if !front.fitted {
                score -= 1
                reasons.append("not on the fitted front")
            }
        }
        p.reliability = score >= 4 ? .high : score >= 2 ? .moderate : .low
        p.reasons = reasons
    }

    // MARK: All stations

    /// Supported passages at every station, the front fitted to them (when 3 or more stations), and unsupported
    /// shifts that fall on that front.
    public static func analyse(_ series: [SurfaceObsSeries], window: DateInterval? = nil, thresholds k: Thresholds = .init()) -> BoundaryAnalysis {
        var byStation: [String: [BoundaryPassage]] = [:]
        var lightest: [String: Double] = [:]
        var calm: [String] = []
        for s in series {
            let shifts = shifts(s, window: window, thresholds: k)
            byStation[s.station.id] = shifts
            for p in shifts { lightest["\(s.station.id)|\(p.time.timeIntervalSince1970)"] = min(p.speedBefore, p.speedAfter) }
            let speeds = s.samples(.windSpeed).filter { window?.contains($0.time) ?? true }.map(\.value)
            if speeds.count >= 6, Double(speeds.filter { $0 < k.calmSpeed }.count) > 0.5 * Double(speeds.count) {
                calm.append(s.station.name ?? s.station.id)
            }
        }
        // The supported passages that make one front (several boundaries, or none, may pass a large area), one per
        // station.
        var members = BoundaryFrontFit.consensus(byStation.values.flatMap { $0.filter(\.isSupported) })
        var excluded: [String] = []
        var fit = BoundaryFrontFit.fit(Array(members.values))
        // Outliers: with 5 or more stations, the worst one when it is off by more than 10 min and 2.5 × the rest's
        // scatter (at most a quarter of the stations, at least one).
        let maximumExcluded = max(1, members.count / 4)
        while let f = fit, members.count >= 5, excluded.count < maximumExcluded {
            let residuals = members.mapValues { f.residual($0) }
            guard let worst = residuals.max(by: { abs($0.value) < abs($1.value) }) else { break }
            let others = residuals.filter { $0.key != worst.key }.map(\.value)
            let scatter = (others.map { $0 * $0 }.reduce(0, +) / Double(max(1, others.count - 3))).squareRoot()
            guard abs(worst.value) > max(600, 2.5 * scatter) else { break }
            excluded.append(members[worst.key]!.station.name ?? worst.key)
            members[worst.key] = nil
            fit = BoundaryFrontFit.fit(Array(members.values))
        }
        // The front's neighbourhood: within 25 km of the farthest member from the members' centre.
        func near(_ s: SurfaceObsStation?) -> Bool {
            guard let s, fit != nil, !members.isEmpty else { return false }
            let points = members.values.map { LatLon(latitude: $0.station.latitude, longitude: $0.station.longitude) }
            let centre = LatLon(latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                                longitude: points.map(\.longitude).reduce(0, +) / Double(points.count))
            let extent = points.map { centre.distanceAndAzimuth(to: $0).0 }.max() ?? 0
            return centre.distanceAndAzimuth(to: LatLon(latitude: s.latitude, longitude: s.longitude)).0 <= extent + 25_000
        }
        // Stations without a member nearby: a shift (supported or not) within the fit's tolerance joins; then once
        // more against the refitted front.
        for _ in 0..<2 {
            guard let f = fit else { break }
            var joined: [String: BoundaryPassage] = [:]
            for (id, list) in byStation where members[id] == nil && !excluded.contains(list.first?.station.name ?? id) && near(list.first?.station) {
                if let near = list.min(by: { abs(f.residual($0)) < abs(f.residual($1)) }), abs(f.residual(near)) <= f.tolerance {
                    joined[id] = near
                }
            }
            guard !joined.isEmpty, let refit = BoundaryFrontFit.fit(Array(members.values) + Array(joined.values)) else { break }
            fit = refit
            members.merge(joined) { a, _ in a }
        }
        // Stations nearby whose supported passages are not on the front.
        for (id, list) in byStation where members[id] == nil && list.contains(where: \.isSupported) && near(list.first?.station) {
            let name = list.first?.station.name ?? id
            if !excluded.contains(name) { excluded.append(name) }
        }
        // Grade everything listed against the front.
        var listed: [BoundaryPassage] = []
        for (id, list) in byStation {
            for var p in list {
                let isMember = members[id].map { $0.time == p.time } ?? false
                guard p.isSupported || isMember else { continue }
                let light = lightest["\(id)|\(p.time.timeIntervalSince1970)"] ?? 0
                if let f = fit {
                    p.frontResidual = isMember ? f.residual(p) : nil
                    grade(&p, lightest: light, front: (isMember, p.frontResidual, f.tolerance))
                    if isMember, !p.isSupported { p.reasons.append("listed because it falls on the front") }
                }
                listed.append(p)
            }
        }
        listed.sort { ($0.time, $0.station.id) < ($1.time, $1.station.id) }
        let front = fit.map { $0.front(members: Array(members.values), excluded: excluded) }
        return BoundaryAnalysis(passages: listed, front: front, calmStations: calm.sorted())
    }

    // MARK: Circular statistics

    /// Circular mean (deg, [0, 360)) and mean resultant length (0…1); nil when empty or without a mean.
    static func circularStats(_ degrees: [Double]) -> (mean: Double, resultant: Double)? {
        guard !degrees.isEmpty, let mean = GustFrontDetector.circularMean(degrees) else { return nil }
        let x = degrees.map { cos($0 * .pi / 180) }.reduce(0, +), y = degrees.map { sin($0 * .pi / 180) }.reduce(0, +)
        return (mean, (x * x + y * y).squareRoot() / Double(degrees.count))
    }

    /// Unsigned angle between two directions (0…180).
    static func distance(_ a: Double, _ b: Double) -> Double { abs(GustFrontDetector.turn(from: a, to: b)) }
}

/// Least-squares plane wave through passage times: t_i = t0 + sx·x_i + sy·y_i with x, y (m, east and north) from
/// the stations' centroid.
struct BoundaryFrontFit {
    var centre: LatLon
    var t0: Double
    var sx: Double
    var sy: Double
    var residualRMS: Double?
    var count: Int

    /// Times may be off by this much and still fall on the front: 2.5 × the scatter, at least two 10-minute steps
    /// (the times are 10-minute means), at most 30 min.
    var tolerance: Double { min(1800, max(1200, 2.5 * (residualRMS ?? 480))) }

    static func position(_ s: SurfaceObsStation, from centre: LatLon) -> (x: Double, y: Double) {
        let (d, az) = centre.distanceAndAzimuth(to: LatLon(latitude: s.latitude, longitude: s.longitude))
        return (d * sin(az * .pi / 180), d * cos(az * .pi / 180))
    }

    /// How far from the three stations that define a trial front its other stations may be, and how far apart the
    /// three may be (m): a straight front at constant speed is a local description, and over a few hundred
    /// kilometres scattered passages line up by chance.
    static let reach = 100_000.0

    /// The largest set of passages, one per station, within 20 min of a front through three of them that moves at
    /// 1–30 m/s, all turning the same way and within `reach` of the three (all triples of the 60 clearest passages
    /// are tried; ties go to the smaller squared residuals). Empty when fewer than three stations, or no three make
    /// such a front. Only sets that determine a front count (`fit` is not nil: not nearly in a line).
    static func consensus(_ passages: [BoundaryPassage], tolerance: Double = 1200) -> [String: BoundaryPassage] {
        func strength(_ p: BoundaryPassage) -> Double { abs(p.turn) / 45 + max(0, p.temperatureDrop ?? 0) + abs(p.dewPointChange ?? 0) }
        let pool = Array(passages.sorted { strength($0) > strength($1) }.prefix(60))
        guard Set(pool.map(\.station.id)).count >= 3 else { return [:] }
        let lat = pool.map(\.station.latitude).reduce(0, +) / Double(pool.count)
        let lon = pool.map(\.station.longitude).reduce(0, +) / Double(pool.count)
        let xy = pool.map { position($0.station, from: LatLon(latitude: lat, longitude: lon)) }
        let base = pool[0].time.timeIntervalSince1970
        let ts = pool.map { $0.time.timeIntervalSince1970 - base }
        let ids = Array(Set(pool.map(\.station.id)))
        let station = pool.map { p in ids.firstIndex(of: p.station.id)! }
        // Per station the nearest passage to the trial front: its index in `pool` and its residual.
        var nearest = [(index: Int, residual: Double)](repeating: (-1, .infinity), count: ids.count)
        var best: (members: [Int], squares: Double)?
        func apart(_ i: Int, _ j: Int) -> Double { ((xy[i].x - xy[j].x) * (xy[i].x - xy[j].x) + (xy[i].y - xy[j].y) * (xy[i].y - xy[j].y)).squareRoot() }
        for a in 0..<pool.count {
            for b in (a + 1)..<pool.count where station[b] != station[a] && pool[b].isVeering == pool[a].isVeering && apart(a, b) <= reach {
                for c in (b + 1)..<pool.count where station[c] != station[a] && station[c] != station[b]
                    && pool[c].isVeering == pool[a].isVeering && apart(a, c) <= reach && apart(b, c) <= reach {
                    let dx1 = xy[b].x - xy[a].x, dy1 = xy[b].y - xy[a].y, dx2 = xy[c].x - xy[a].x, dy2 = xy[c].y - xy[a].y
                    let det = dx1 * dy2 - dx2 * dy1
                    guard abs(det) >= 8e6 else { continue }   // a triangle of less than 4 km²
                    let dt1 = ts[b] - ts[a], dt2 = ts[c] - ts[a]
                    let sx = (dt1 * dy2 - dt2 * dy1) / det, sy = (dx1 * dt2 - dx2 * dt1) / det
                    let slowness = (sx * sx + sy * sy).squareRoot()
                    guard slowness >= 1.0 / 30, slowness <= 1 else { continue }
                    let t0 = ts[a] - sx * xy[a].x - sy * xy[a].y
                    for k in nearest.indices { nearest[k] = (-1, .infinity) }
                    let mx = (xy[a].x + xy[b].x + xy[c].x) / 3, my = (xy[a].y + xy[b].y + xy[c].y) / 3
                    for i in pool.indices where pool[i].isVeering == pool[a].isVeering {
                        guard (xy[i].x - mx) * (xy[i].x - mx) + (xy[i].y - my) * (xy[i].y - my) <= reach * reach else { continue }
                        let r = abs(ts[i] - t0 - sx * xy[i].x - sy * xy[i].y)
                        if r <= tolerance, r < nearest[station[i]].residual { nearest[station[i]] = (i, r) }
                    }
                    var count = 0, squares = 0.0
                    for q in nearest where q.index >= 0 {
                        count += 1
                        squares += q.residual * q.residual
                    }
                    if best == nil || count > best!.members.count || (count == best!.members.count && squares < best!.squares) {
                        let chosen = nearest.filter { $0.index >= 0 }.map(\.index)
                        // Only sets that determine a front (not nearly in a line).
                        guard fit(chosen.map { pool[$0] }) != nil else { continue }
                        best = (chosen, squares)
                    }
                }
            }
        }
        guard let best, best.members.count >= 3 else { return [:] }
        return Dictionary(uniqueKeysWithValues: best.members.map { (pool[$0].station.id, pool[$0]) })
    }

    /// nil with fewer than 3 stations, stations nearly in a line, or passages all at one time.
    static func fit(_ passages: [BoundaryPassage]) -> BoundaryFrontFit? {
        guard passages.count >= 3 else { return nil }
        let lat = passages.map(\.station.latitude).reduce(0, +) / Double(passages.count)
        let lon = passages.map(\.station.longitude).reduce(0, +) / Double(passages.count)
        let centre = LatLon(latitude: lat, longitude: lon)
        let xy = passages.map { position($0.station, from: centre) }
        let ts = passages.map(\.time.timeIntervalSince1970)
        let tMean = ts.reduce(0, +) / Double(ts.count)
        let xm = xy.map(\.x).reduce(0, +) / Double(xy.count), ym = xy.map(\.y).reduce(0, +) / Double(xy.count)
        var sxx = 0.0, sxy = 0.0, syy = 0.0, sxt = 0.0, syt = 0.0
        for (p, t) in zip(xy, ts) {
            let dx = p.x - xm, dy = p.y - ym, dt = t - tMean
            sxx += dx * dx; sxy += dx * dy; syy += dy * dy; sxt += dx * dt; syt += dy * dt
        }
        let det = sxx * syy - sxy * sxy
        // Nearly collinear stations (the smaller spread under 2 km): the direction is not determined.
        let trace = sxx + syy
        // trace² − 4·det = (sxx − syy)² + 4·sxy² ≥ 0; for stations spread evenly (a square) it is 0 and rounding can
        // make it a tiny negative, whose root is NaN.
        let smaller = (trace - max(0, trace * trace - 4 * det).squareRoot()) / 2
        guard det > 0, smaller / Double(xy.count) > 2000 * 2000 else { return nil }
        let sx = (syy * sxt - sxy * syt) / det, sy = (sxx * syt - sxy * sxt) / det
        guard (sx * sx + sy * sy).squareRoot() > 1e-6 else { return nil }   // slower than 1 km per 1000 s: undetermined
        var fit = BoundaryFrontFit(centre: centre, t0: tMean - sx * xm - sy * ym, sx: sx, sy: sy, residualRMS: nil, count: passages.count)
        if passages.count > 3 {
            let ss = passages.map { fit.residual($0) }.map { $0 * $0 }.reduce(0, +)
            fit.residualRMS = (ss / Double(passages.count - 3)).squareRoot()
        }
        return fit
    }

    func predicted(_ s: SurfaceObsStation) -> Double {
        let p = Self.position(s, from: centre)
        return t0 + sx * p.x + sy * p.y
    }

    /// Observed minus fitted time (s).
    func residual(_ p: BoundaryPassage) -> Double { p.time.timeIntervalSince1970 - predicted(p.station) }

    func front(members: [BoundaryPassage], excluded: [String]) -> BoundaryFront {
        let slowness = (sx * sx + sy * sy).squareRoot()
        let speed = 1 / slowness
        var toward = atan2(sx, sy) * 180 / .pi
        if toward < 0 { toward += 360 }
        let from = (toward + 180).truncatingRemainder(dividingBy: 360)
        // Extent across the motion and along it.
        let positions = members.map { Self.position($0.station, from: centre) }
        let ux = sin(toward * .pi / 180), uy = cos(toward * .pi / 180)
        let across = positions.map { abs($0.x * uy - $0.y * ux) }
        let along = positions.map { $0.x * ux + $0.y * uy }
        let alongSpread = (along.max() ?? 0) - (along.min() ?? 0)
        let times = members.map(\.time)
        let first = times.min()!, last = times.max()!

        var reasons: [String] = ["\(count) stations"]
        var level: BoundaryReliability
        if let rms = residualRMS {
            reasons.append(String(format: "passage times within ±%.0f min of the fit (rms)", rms / 60))
            if rms <= 360 && count >= 5 { level = .high } else if rms <= 720 { level = .moderate } else {
                level = .low
                reasons.append("poor fit")
            }
        } else {
            level = .low
            reasons.append("3 stations fit exactly: nothing checks the fit")
        }
        if count < 4 { level = .low }
        let veering = members.filter(\.isVeering).count
        if veering != 0 && veering != members.count {
            level = .low
            reasons.append("inconsistent turns: \(veering) veer, \(members.count - veering) back")
        } else {
            reasons.append(veering == members.count ? "all veer" : "all back")
        }
        if alongSpread < 10_000 {
            level = .low
            reasons.append(String(format: "stations span only %.0f km along the motion", alongSpread / 1000))
        }
        if speed < 1 || speed > 30 {
            level = .low
            reasons.append(String(format: "implausible speed %.1f m/s", speed))
        }
        let unsupported = members.filter { !$0.isSupported }.count
        if unsupported * 2 > members.count {
            level = level.lowered()
            reasons.append("\(unsupported) of \(members.count) passages lack thermal support")
        }
        if !excluded.isEmpty { reasons.append("left out as outliers: " + excluded.joined(separator: ", ")) }
        return BoundaryFront(centre: centre, time: Date(timeIntervalSince1970: t0), motionToward: toward, motionFrom: from, speed: speed,
                             residualRMS: residualRMS, stations: count, excluded: excluded, first: first, last: last,
                             halfLength: across.max() ?? 0, reliability: level, reasons: reasons)
    }
}

extension SurfaceObsSeries {
    /// The series with only the times `interval` contains (both ends included); nil when none is left.
    public func trimmed(to interval: DateInterval) -> SurfaceObsSeries? {
        let keep = times.indices.filter { interval.contains(times[$0]) }
        guard !keep.isEmpty else { return nil }
        return SurfaceObsSeries(station: station, times: keep.map { times[$0] }, values: values.mapValues { column in keep.map { column[$0] } })
    }
}

extension SurfaceObsData {
    /// Boundary passages (wind shifts with thermal support, and shifts on the fitted front) in `window` (default:
    /// the whole query), with the front. Needs wind direction and speed; temperature and dew point give support.
    public func boundaries(window: DateInterval? = nil) -> BoundaryAnalysis {
        BoundaryDetector.analyse(series, window: window)
    }
}

extension Calendar {
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
}
