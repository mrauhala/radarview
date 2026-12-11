import Foundation
import RadarModel

/// The history of a column: per volume and per sweep, a statistic (max or 90th percentile) of a quantity over the
/// gates whose centres lie within a radius of a point, with the beam-centre height and position of the maximum.
/// The time–height view of a growing cell: echo appearing aloft before it reaches the lowest beam marks a new
/// updraft (`firstEchoAloft`).
///
/// Method (as the case-study script `column.py`, so its tables can be reproduced):
/// - Gate centres: ray centre azimuth (measured azimuths when the file has them), bin centre slant range, ground
///   distance and beam-centre height from the 4/3-earth model (`BeamGeometry`), height above sea level (antenna
///   height added). A gate belongs to the column when its centre lies within `radius` of the point, measured in the
///   radar's azimuthal-equidistant plane (within metres of the script's flat-earth 111.2 km/° rule at these scales).
/// - Values: no echo (undetect) and no data are not values; the statistic is over the gates with a value. `max`
///   also gives the gate's position, ground range and beam-centre height; `p90` is the 90th percentile.
/// - Every PPI sweep is reported (birdbath scans excluded), with its gate length, Nyquist velocity and PRFs, so
///   sweeps that share an elevation (FMI's 500 m long-range and 250 m short-range scans, a dual-PRF 0.7° added to
///   some volumes only) are told apart: `sameElevationAs` names the earlier sweep of that elevation (±0.1°). The
///   script kept only the first of them; tables built from different sweep types are not like with like.
///
/// - A terrain-following sweep (DWD's precipitation scan, `Sweep.isTerrainFollowing`) is sampled like any other,
///   but each gate's ground distance and height use its own ray's measured elevation (`Sweep.rayElevation`), and
///   `elevation` is the one of the ray over the point: the declared elevation is only a placeholder there.
///
/// Limits: the beam-centre height is not the height of the echo (the beam is about 1 km wide at 60 km); gaps
/// between elevations are unsampled; the lowest beam rises with range (the cone of silence hides the column near
/// the radar).
public enum ColumnHistory {
    public enum Statistic: String, Sendable, CaseIterable {
        case max, p90
    }

    public struct Options: Sendable {
        public var quantity: Quantity = .dbzh
        public var statistic: Statistic = .max
        public var beam: BeamGeometry = .standard
        /// Ray i centred at (i + ½) · 360° / rays, as scripts that ignore ODIM `startazA`/`stopazA` assume, instead
        /// of the sweep's measured azimuths. For comparing with such scripts; the measured azimuths are right.
        public var nominalAzimuths = false
        /// Low-confidence gates: those whose `quantity` on the same sweep is below `below` (VCONF < 50 under VRADDH).
        /// `SweepSample.lowConfidence` then says whether the statistic rests on one: the maximum on its own gate, the
        /// 90th percentile on the one or two gates it is interpolated from (the least reliable of them counts).
        public var confidence: (quantity: Quantity, below: Double)? = nil
        /// Find the point targets (`PointTargetFilter`) among the gates with a value: `SweepSample.weatherValue` is
        /// the statistic without them (`value` keeps them, as measured).
        public var pointTargets = true
        public init() {}
    }

    /// One sweep of one volume over the column.
    public struct SweepSample: Sendable {
        public var sweepIndex: Int
        /// Degrees: the sweep's elevation; on a terrain-following sweep, the measured elevation of the ray over the point.
        public var elevation: Double
        /// Gate length (m), Nyquist velocity (m/s) and PRFs of the sweep.
        public var gateLength: Double
        public var nyquist: Double?
        public var highPRF: Double?
        public var lowPRF: Double?
        public var startTime: Date?
        /// Gates within the radius, those with a value, and those measured as no echo.
        public var gates: Int
        public var valueGates: Int
        public var noEchoGates: Int
        /// The statistic over the gates with a value (nil: no value in the column).
        public var value: Double?
        /// The largest value, its gate centre, beam-centre height (m MSL) and ground range from the radar (m).
        public var maximum: Double?
        public var maximumLocation: LatLon?
        public var maximumHeight: Double?
        public var maximumGroundRange: Double?
        /// Beam-centre height (m MSL) at the point itself, and over the column's gates.
        public var centreHeight: Double
        public var heightRange: ClosedRange<Double>?
        /// An earlier sweep of this volume at the same elevation (±0.1°), if any.
        public var sameElevationAs: Int?
        /// With `Options.confidence` and that quantity on the sweep: whether `value` rests on a low-confidence gate
        /// (nil: not asked, or no confidence on this sweep).
        public var lowConfidence: Bool? = nil
        /// Gates with a value that are point targets (`PointTargetFilter`, with `Options.pointTargets`), the largest
        /// of them, and the statistic over the other gates (`value` when there are none); `firstEchoAloft` uses it.
        public var pointTargetGates = 0
        public var pointTargetMaximum: Double? = nil
        public var weatherValue: Double? = nil
        /// True when `value` itself is (or rests on) a point target.
        public var valueIsPointTarget: Bool { pointTargetGates > 0 && (pointTargetMaximum ?? -.infinity) >= (value ?? .infinity) }
    }

    /// Samples of every PPI sweep carrying `options.quantity` (elevation order), within `radius` (m) of `centre`.
    public static func sample(volume: RadarVolume, centre: LatLon, radius: Double, options: Options = Options()) -> [SweepSample] {
        let site = LatLon(volume.site)
        let c = site.planeCoordinates(of: centre)
        let d = (c.x * c.x + c.y * c.y).squareRoot()
        let centreAzimuth = atan2(c.x, c.y) * 180 / .pi
        let order = volume.sweeps.indices.filter { volume.sweeps[$0].elevation < 88 && volume.sweeps[$0].moments[options.quantity] != nil }
            .sorted { (volume.sweeps[$0].elevation, $0) < (volume.sweeps[$1].elevation, $1) }
        var result: [SweepSample] = []
        let filter = options.pointTargets && options.quantity == .dbzh
            ? PointTargetFilter(volume: volume, quantity: options.quantity, beam: options.beam) : nil
        for s in order {
            let sweep = volume.sweeps[s]
            guard let moment = sweep.moments[options.quantity] else { continue }
            let geometry = SweepGeometry(sweep)
            // A terrain-following sweep (DWD's precipitation scan) changes elevation with azimuth: its declared
            // elevation is a placeholder, so every gate's height comes from its own ray's measured elevation.
            let terrainFollowing = sweep.isTerrainFollowing
            func elevation(ray: Int?) -> Double {
                guard terrainFollowing, let ray else { return sweep.elevation }
                return sweep.rayElevation(ray)
            }
            let e = elevation(ray: geometry.ray(azimuth: centreAzimuth))
            let groundOfCentre = d
            let centreSlant = options.beam.slantRange(groundDistance: groundOfCentre, elevation: e) ?? groundOfCentre
            var sample = SweepSample(
                sweepIndex: s, elevation: e, gateLength: sweep.rangeStep, nyquist: sweep.nyquistVelocity, highPRF: sweep.highPRF,
                lowPRF: sweep.lowPRF, startTime: sweep.startTime, gates: 0, valueGates: 0, noEchoGates: 0,
                centreHeight: options.beam.heightAboveAntenna(range: centreSlant, elevation: e) + volume.site.height)
            sample.sameElevationAs = result.first { abs($0.elevation - e) <= 0.1 }?.sweepIndex
            // Bins whose ground distance can fall within the circle (per ray on a terrain-following sweep).
            let rays = min(moment.plane.rays, geometry.azimuthCenter.count), bins = moment.plane.bins
            let minGround = max(0, d - radius), maxGround = d + radius
            func binWindow(_ e: Double) -> ClosedRange<Int>? {
                let firstBin = max(0, options.beam.slantRange(groundDistance: minGround, elevation: e).flatMap { geometry.bin(slantRange: $0) } ?? 0)
                let lastBin = min(bins - 1, options.beam.slantRange(groundDistance: maxGround, elevation: e)
                    .map { Int((($0 - geometry.rangeStart) / geometry.rangeStep).rounded(.up)) } ?? (bins - 1))
                return firstBin <= lastBin ? firstBin...lastBin : nil
            }
            let sweepWindow = binWindow(e)
            guard terrainFollowing || sweepWindow != nil else {
                result.append(sample)
                continue
            }
            // Rays within the circle's angular half-width (all of them when the radar is inside or near it).
            let halfWidth = d > radius ? asin(min(1, radius / d)) * 180 / .pi + geometry.typicalRayWidth : 180
            // The companion plane (same layout) and its threshold as a code: codes below it, sentinels aside, are low.
            var companion: (plane: PlaneBuffer, below: Double, encoding: MomentEncoding)?
            if let c = options.confidence, let m = sweep.moments[c.quantity], m.plane.rays == moment.plane.rays,
               m.plane.bins == moment.plane.bins {
                companion = (m.plane, c.below, m.encoding)
            }
            func isLow(_ ray: Int, _ bin: Int) -> Bool {
                guard let companion, let v = companion.encoding.value(companion.plane[ray, bin]) else { return false }
                return v < companion.below
            }
            var values: [Double] = []
            var weather: [Double] = []
            var lows: [Bool] = []
            var best: (value: Double, ray: Int, bin: Int)?
            var lowest = Double.infinity, highest = -Double.infinity
            for ray in 0..<rays {
                let az = options.nominalAzimuths ? (Double(ray) + 0.5) * 360 / Double(rays) : geometry.azimuthCenter[ray]
                var delta = abs(az - centreAzimuth).truncatingRemainder(dividingBy: 360)
                if delta > 180 { delta = 360 - delta }
                guard delta <= halfWidth else { continue }
                let er = elevation(ray: ray)
                guard let window = terrainFollowing ? binWindow(er) : sweepWindow else { continue }
                let sinA = sin(az * .pi / 180), cosA = cos(az * .pi / 180)
                for bin in window {
                    let r = geometry.rangeCenter(bin: bin)
                    let g = options.beam.groundDistance(range: r, elevation: er)
                    let dx = g * sinA - c.x, dy = g * cosA - c.y
                    guard dx * dx + dy * dy <= radius * radius else { continue }
                    sample.gates += 1
                    let h = options.beam.heightAboveAntenna(range: r, elevation: er) + volume.site.height
                    lowest = min(lowest, h)
                    highest = max(highest, h)
                    let code = moment.plane[ray, bin]
                    guard let v = moment.encoding.value(code) else {
                        if code == MomentEncoding.undetectCode { sample.noEchoGates += 1 }
                        continue
                    }
                    values.append(v)
                    if let filter, !terrainFollowing, filter.reason(sweepIndex: s, geometry: geometry, ray: ray, bin: bin, value: v) != nil {
                        sample.pointTargetGates += 1
                        sample.pointTargetMaximum = max(sample.pointTargetMaximum ?? v, v)
                    } else {
                        weather.append(v)
                    }
                    if companion != nil { lows.append(isLow(ray, bin)) }
                    if v > (best?.value ?? -.infinity) { best = (v, ray, bin) }
                }
            }
            if sample.gates > 0 { sample.heightRange = lowest...highest }
            sample.valueGates = values.count
            switch options.statistic {
            case .max: sample.weatherValue = weather.max()
            case .p90: sample.weatherValue = percentile(weather, 0.9)
            }
            if let best {
                let r = geometry.rangeCenter(bin: best.bin)
                let er = elevation(ray: best.ray)
                let g = options.beam.groundDistance(range: r, elevation: er)
                // Where the gate was counted: the same azimuth convention as the selection above.
                let az = options.nominalAzimuths ? (Double(best.ray) + 0.5) * 360 / Double(rays) : geometry.azimuthCenter[best.ray]
                sample.maximum = best.value
                sample.maximumGroundRange = g
                sample.maximumHeight = options.beam.heightAboveAntenna(range: r, elevation: er) + volume.site.height
                sample.maximumLocation = site.destination(azimuth: az, distance: g)
                switch options.statistic {
                case .max:
                    sample.value = best.value
                    if companion != nil { sample.lowConfidence = isLow(best.ray, best.bin) }
                case .p90:
                    sample.value = percentile(values, 0.9)
                    if companion != nil {
                        // The order statistics the percentile is made of (ties: any of the tied gates may be it,
                        // so a low one among them counts).
                        let order = values.indices.sorted { values[$0] < values[$1] }
                        let x = 0.9 * Double(order.count - 1)
                        let i = Int(x.rounded(.down)), f = x - Double(i)
                        var used = [values[order[i]]]
                        if f > 0, i + 1 < order.count { used.append(values[order[i + 1]]) }
                        sample.lowConfidence = values.indices.contains { used.contains(values[$0]) && lows[$0] }
                    }
                }
            } else if companion != nil {
                sample.lowConfidence = false
            }
            result.append(sample)
        }
        return result
    }

    /// The `p` quantile (0…1) by linear interpolation between order statistics.
    public static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let x = p * Double(sorted.count - 1)
        let i = Int(x.rounded(.down)), f = x - Double(i)
        return i + 1 < sorted.count ? sorted[i] * (1 - f) + sorted[i + 1] * f : sorted[i]
    }

    // MARK: First echo aloft

    /// One volume's column for `firstEchoAloft`: its time and the sampled sweeps.
    public struct Column: Sendable {
        public var time: Date
        public var sweeps: [SweepSample]
        public init(time: Date, sweeps: [SweepSample]) {
            self.time = time
            self.sweeps = sweeps
        }
    }

    /// The sweep `firstEchoAloft` takes as the lowest beam: the lowest elevation; without `shortGate`, a short-gate
    /// sweep (< 400 m) only when no long-gate sweep is within 0.25° of it.
    public static func lowestBeam(_ c: Column, shortGate: Bool = false) -> SweepSample? {
        let ordered = c.sweeps.sorted { ($0.elevation, $0.sweepIndex) < ($1.elevation, $1.sweepIndex) }
        guard !shortGate else { return ordered.first }
        return ordered.first { s in
            s.gateLength >= PointTargetFilter.longGate
                || !ordered.contains { $0.gateLength >= PointTargetFilter.longGate && abs($0.elevation - s.elevation) <= 0.25 }
        }
    }

    /// Echo that appeared aloft before it reached the lowest beam (a new updraft's first echo).
    public struct FirstEchoAloft: Sendable {
        /// The first volume with echo ≥ threshold aloft while the lowest beam had none, the height (m MSL, beam
        /// centre at the point) and value of that echo, and the elevation that saw it.
        public var time: Date
        public var height: Double
        public var value: Double
        public var elevation: Double
        /// The volume before it (echo aloft below the threshold then), when there is one.
        public var previousTime: Date?
        /// The lowest beam's value at `time` (nil: no echo there).
        public var lowestBeamValueAtFirst: Double?
        /// The first later volume whose lowest beam reached the threshold (nil: not within the columns given),
        /// the lowest beam's height (m MSL) and value then, and the delay.
        public var lowestBeamTime: Date?
        public var lowestBeamHeight: Double?
        public var lowestBeamValue: Double?
        public var delay: TimeInterval? { lowestBeamTime.map { $0.timeIntervalSince(time) } }
        /// The sweep that saw the first echo, and the column's largest value in each of the next volumes.
        public var sweepIndex: Int = -1
        public var laterMaxima: [Double] = []
    }

    /// Finds echo appearing aloft before the lowest beam: the first column (time order) in which a sweep whose
    /// beam centre at the point is at least `minimumHeightAboveLowest` above the lowest beam's has a value ≥
    /// `threshold`, while the lowest beam's value is below it, and the column before it (if any) had no such echo
    /// aloft. Then the first later column whose lowest beam reaches `threshold`. The lowest beam is `lowestBeam`
    /// in each volume (its own height). Nil when echo was aloft already in the first column (it may have
    /// started earlier), when it reached the lowest beam first or at the same time, or when nothing reached the threshold.
    ///
    /// `minimumContrast` (dB): the echo aloft must exceed the lowest beam's value then by at least this much (no echo
    /// at the lowest beam always does). 15 dB separates a new updraft (echo aloft over a nearly empty low level) from
    /// the advancing, tilted edge of an existing core, where the low beam lags only a little; 0 turns it off.
    ///
    /// `minimumGrowth` (dB, 0 = off): the echo must grow over the next two volumes: the column's largest value does
    /// not fall in the next volume and is at least this much above the first echo's in one of the next two (a
    /// passing fragment or a sidelobe does not grow). Without a later volume there is no finding.
    ///
    /// Values are `weatherValue` (point targets left out). With `shortGateLowest` false, a short-gate sweep (< 400 m)
    /// is not the lowest beam when a long-gate sweep is in the same beam (within 0.25°): its maximum over four times
    /// the gates reads a few dB higher than the sweeps aloft (500 m) would, and sea clutter in it is not always a
    /// point target (Utö, 18 July 2017 09:30Z: 35 dBZ on 0.4° 125 m with 27 on 0.5° 500 m blocked the 09:35 first echo).
    public static func firstEchoAloft(_ columns: [Column], threshold: Double, minimumHeightAboveLowest: Double = 2000,
                                      minimumContrast: Double = 15, minimumGrowth: Double = 0,
                                      shortGateLowest: Bool = false) -> FirstEchoAloft? {
        let ordered = columns.sorted { $0.time < $1.time }
        func lowest(_ c: Column) -> SweepSample? { lowestBeam(c, shortGate: shortGateLowest) }
        func aloft(_ c: Column) -> SweepSample? {
            guard let low = lowest(c) else { return nil }
            return c.sweeps.filter { $0.centreHeight >= low.centreHeight + minimumHeightAboveLowest && ($0.weatherValue ?? -.infinity) >= threshold }
                .min { $0.centreHeight < $1.centreHeight }
        }
        for (k, column) in ordered.enumerated() {
            guard let low = lowest(column) else { continue }
            let lowReached = (low.weatherValue ?? -.infinity) >= threshold
            if lowReached { return nil }  // the lowest beam first (or both at once): not echo aloft first
            guard let up = aloft(column) else { continue }
            // Already aloft in the first column: it may have started before; not a first echo.
            guard k > 0 else { return nil }
            // Aloft only a little stronger than below: the edge of a core already there, not a new updraft.
            if let v = low.weatherValue, (up.weatherValue ?? threshold) - v < minimumContrast { return nil }
            var result = FirstEchoAloft(time: column.time, height: up.centreHeight, value: up.weatherValue ?? threshold,
                                        elevation: up.elevation, previousTime: ordered[k - 1].time, lowestBeamValueAtFirst: low.weatherValue)
            result.sweepIndex = up.sweepIndex
            result.laterMaxima = ordered[(k + 1)...].prefix(2).map { c in c.sweeps.compactMap(\.weatherValue).max() ?? -.infinity }
            if minimumGrowth > 0 {
                let start = column.sweeps.compactMap(\.weatherValue).max() ?? result.value
                guard let next = result.laterMaxima.first, next >= start,
                      result.laterMaxima.contains(where: { $0 >= start + minimumGrowth }) else { return nil }
            }
            for later in ordered[(k + 1)...] {
                if let l = lowest(later), let v = l.weatherValue, v >= threshold {
                    result.lowestBeamTime = later.time
                    result.lowestBeamHeight = l.centreHeight
                    result.lowestBeamValue = v
                    break
                }
            }
            return result
        }
        return nil
    }
}
