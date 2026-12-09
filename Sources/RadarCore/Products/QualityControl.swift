import Foundation

/// Quality-control helpers: threshold masks across quantities, the clutter-filter difference TH − DBZH, solar
/// position and sun-contaminated rays, and a 2D histogram (e.g. Z–ZDR) for spotting non-meteorological echo.
public enum QualityControl {

    // MARK: Threshold masks

    /// A gate passes when `quantity` at that gate lies in [minimum, maximum] (either bound optional).
    /// When the sweep lacks the quantity, or the gate has no value (undetect/nodata), `passWhenMissing` decides.
    public struct Condition: Sendable, Hashable, Codable {
        public var quantity: Quantity
        public var minimum: Double?
        public var maximum: Double?
        public var passWhenMissing: Bool

        public init(quantity: Quantity, minimum: Double? = nil, maximum: Double? = nil, passWhenMissing: Bool = true) {
            self.quantity = quantity
            self.minimum = minimum
            self.maximum = maximum
            self.passWhenMissing = passWhenMissing
        }
    }

    /// Per-gate bit mask: bit i set when condition i fails (up to 16 conditions), as a `QCFLAGS` moment
    /// (integer encoding; 0 = all passed, gates where the target sweep has no data at all keep 0).
    public static func flags(sweep: Sweep, conditions: [Condition]) throws -> Moment {
        guard conditions.count <= 16 else { throw ProductError.invalidParameter("at most 16 conditions") }
        let count = sweep.rayCount * sweep.binCount
        var bits = [UInt16](repeating: 0, count: count)
        for (i, c) in conditions.enumerated() {
            let bit = UInt16(1) << UInt16(i)
            guard let m = sweep.moments[c.quantity] else {
                if !c.passWhenMissing { for g in 0..<count { bits[g] |= bit } }
                continue
            }
            let samples = m.plane.samples
            for g in 0..<min(count, samples.count) {
                guard let v = m.encoding.value(samples[g]) else {
                    if !c.passWhenMissing { bits[g] |= bit }
                    continue
                }
                if let lo = c.minimum, v < lo { bits[g] |= bit }
                if let hi = c.maximum, v > hi { bits[g] |= bit }
            }
        }
        let plane = PlaneBuffer(rays: sweep.rayCount, bins: sweep.binCount) { out in
            for g in 0..<count { out[g] = bits[g] }
        }
        // Codes are the bit masks themselves; 0 would read as "undetect", which for a flag plane means "no
        // condition failed" — callers read the raw codes (`plane.samples`).
        return Moment(quantity: .qcFlags, sourceName: Quantity.qcFlags.name,
                      encoding: MomentEncoding(gain: 1, offset: 0),
                      sourceEncoding: SourceEncoding(dataType: "derived", gain: 1, offset: 0, nodata: 65535, undetect: 0),
                      plane: plane)
    }

    /// `quantity` with every gate that fails any condition set to nodata (the others unchanged).
    public static func masked(sweep: Sweep, quantity: Quantity, conditions: [Condition]) throws -> Moment {
        guard let moment = sweep.moments[quantity] else { throw ProductError.missingQuantity(quantity, sweep: -1) }
        let f = try flags(sweep: sweep, conditions: conditions)
        let source = moment.plane.samples, bits = f.plane.samples
        let plane = PlaneBuffer(rays: sweep.rayCount, bins: sweep.binCount) { out in
            for g in 0..<out.count { out[g] = bits[g] != 0 ? MomentEncoding.nodataCode : source[g] }
        }
        return Moment(quantity: quantity, sourceName: moment.sourceName, encoding: moment.encoding,
                      sourceEncoding: moment.sourceEncoding, plane: plane)
    }

    // MARK: TH − DBZH

    /// Reflectivity removed by the signal processor (clutter filter and other corrections), TH − DBZH in dB, as
    /// `THMDBZH`. Where TH has a value and DBZH is undetect, the whole TH above `undetectReflectivity` was
    /// removed: the difference uses `undetectReflectivity` (default −32 dBZ) for DBZH. Undetect where TH is
    /// undetect; nodata where either is nodata. Large values mark ground clutter (or, where DBZH also had
    /// attenuation correction added, negative values mark that correction).
    public static func clutterRemoved(sweep: Sweep, total: Quantity = .th, corrected: Quantity = .dbzh,
                                      undetectReflectivity: Double = -32) throws -> Moment {
        guard let t = sweep.moments[total] else { throw ProductError.missingQuantity(total, sweep: -1) }
        guard let z = sweep.moments[corrected] else { throw ProductError.missingQuantity(corrected, sweep: -1) }
        let count = sweep.rayCount * sweep.binCount
        var values = [Float](repeating: MomentEncoder.nodata, count: count)
        let ts = t.plane.samples, zs = z.plane.samples
        for g in 0..<count {
            let tc = ts[g], zc = zs[g]
            if t.encoding.isNodataOrRangeFolded(tc) || z.encoding.isNodataOrRangeFolded(zc) { continue }
            if tc == MomentEncoding.undetectCode { values[g] = MomentEncoder.undetect; continue }
            let tv = Double(tc) * t.encoding.gain + t.encoding.offset
            let zv = zc == MomentEncoding.undetectCode ? undetectReflectivity : Double(zc) * z.encoding.gain + z.encoding.offset
            values[g] = Float(tv - zv)
        }
        return MomentEncoder.encode(values, rays: sweep.rayCount, bins: sweep.binCount, quantity: .clutterRemoved,
                                    encoding: DerivedEncoding.decibel)
    }

    // MARK: Sun

    public struct SolarPosition: Sendable, Hashable {
        /// Degrees above the horizon (apparent when computed with refraction).
        public var elevation: Double
        /// Degrees clockwise from north.
        public var azimuth: Double
        public var zenith: Double { 90 - elevation }
    }

    /// Solar position from the NOAA algorithm (Meeus, *Astronomical Algorithms*, 1991; as in the NOAA solar
    /// calculator): about 0.01° from 1800 to 2100. Refraction (optional) uses the NOAA approximation for a
    /// standard atmosphere. Height and parallax are ignored (< 0.003°).
    public static func solarPosition(date: Date, latitude: Double, longitude: Double,
                                     refraction: Bool = true) -> SolarPosition {
        let jd = date.timeIntervalSince1970 / 86400 + 2440587.5
        let t = (jd - 2451545) / 36525
        let deg = Double.pi / 180
        let l0 = (280.46646 + t * (36000.76983 + t * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let m = 357.52911 + t * (35999.05029 - 0.0001537 * t)
        let e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
        let c = sin(m * deg) * (1.914602 - t * (0.004817 + 0.000014 * t)) + sin(2 * m * deg) * (0.019993 - 0.000101 * t)
            + sin(3 * m * deg) * 0.000289
        let trueLongitude = l0 + c
        let omega = 125.04 - 1934.136 * t
        let lambda = trueLongitude - 0.00569 - 0.00478 * sin(omega * deg)
        let seconds = 21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))
        let epsilon0 = 23 + (26 + seconds / 60) / 60
        let epsilon = epsilon0 + 0.00256 * cos(omega * deg)
        let declination = asin(sin(epsilon * deg) * sin(lambda * deg)) / deg
        let y = pow(tan(epsilon * deg / 2), 2)
        let equationOfTime = 4 / deg * (y * sin(2 * l0 * deg) - 2 * e * sin(m * deg)
            + 4 * e * y * sin(m * deg) * cos(2 * l0 * deg) - 0.5 * y * y * sin(4 * l0 * deg)
            - 1.25 * e * e * sin(2 * m * deg))                                      // minutes
        let minutesUTC = (jd + 0.5 - (jd + 0.5).rounded(.down)) * 1440
        var trueSolarTime = (minutesUTC + equationOfTime + 4 * longitude).truncatingRemainder(dividingBy: 1440)
        if trueSolarTime < 0 { trueSolarTime += 1440 }
        var hourAngle = trueSolarTime / 4 - 180
        if hourAngle < -180 { hourAngle += 360 }
        let lat = latitude * deg, dec = declination * deg, ha = hourAngle * deg
        let cosZenith = min(1, max(-1, sin(lat) * sin(dec) + cos(lat) * cos(dec) * cos(ha)))
        let zenith = acos(cosZenith) / deg
        var azimuth: Double
        let denominator = cos(lat) * sin(zenith * deg)
        if abs(denominator) > 1e-9 {
            let cosAz = min(1, max(-1, (sin(lat) * cosZenith - sin(dec)) / denominator))
            azimuth = acos(cosAz) / deg
            azimuth = hourAngle > 0 ? (azimuth + 180).truncatingRemainder(dividingBy: 360) : (540 - azimuth).truncatingRemainder(dividingBy: 360)
        } else {
            azimuth = latitude > 0 ? 180 : 0
        }
        var elevation = 90 - zenith
        if refraction {
            let te = tan(elevation * deg)
            var correction: Double                                                   // arc seconds
            if elevation > 85 { correction = 0 }
            else if elevation > 5 { correction = 58.1 / te - 0.07 / pow(te, 3) + 0.000086 / pow(te, 5) }
            else if elevation > -0.575 {
                correction = 1735 + elevation * (-518.2 + elevation * (103.4 + elevation * (-12.79 + elevation * 0.711)))
            } else { correction = -20.772 / te }
            elevation += correction / 3600
        }
        return SolarPosition(elevation: elevation, azimuth: azimuth)
    }

    public struct SunHit: Sendable, Hashable {
        public var sweepIndex: Int
        public var ray: Int
        public var time: Date
        public var rayAzimuth: Double
        public var rayElevation: Double
        public var sunAzimuth: Double
        public var sunElevation: Double
        /// Angular distance beam axis → sun centre (degrees).
        public var offset: Double
        /// Fraction of the ray's gates beyond `farRange` that have a value (a sun spike fills the ray).
        public var farValidFraction: Double?
    }

    /// Rays whose beam axis passed within `tolerance` degrees of the sun. Ray times are interpolated: the scan
    /// starts with row `firstRayIndex` (ODIM a1gate) at `startTime` and ends at `endTime`, rows in azimuth order.
    /// Sweeps without times are skipped; when start = end (DMI), every ray gets that time (azimuth error up to
    /// one sweep duration × 0.25°/min — negligible). `quantity` (default TH, else DBZH) is used for
    /// `farValidFraction` beyond `farRange` metres.
    public static func sunContaminatedRays(volume: RadarVolume, tolerance: Double = 1.0, quantity: Quantity? = nil,
                                           farRange: Double = 50_000) -> [SunHit] {
        var hits: [SunHit] = []
        for (index, sweep) in volume.sweeps.enumerated() {
            guard let start = sweep.startTime else { continue }
            let end = sweep.endTime ?? start
            let duration = max(0, end.timeIntervalSince(start))
            let geometry = SweepGeometry(sweep)
            let rays = geometry.rays
            guard rays > 0 else { continue }
            let moment = quantity.flatMap { sweep.moments[$0] } ?? sweep.moments[.th] ?? sweep.moments[.dbzh]
            // The sun moves ~0.25°/min: one position per sweep at mid-scan decides whether to look closer.
            let mid = solarPosition(date: start.addingTimeInterval(duration / 2), latitude: volume.site.latitude,
                                    longitude: volume.site.longitude)
            if abs(mid.elevation - sweep.elevation) > tolerance + 1 + duration / 240 { continue }
            for ray in 0..<rays {
                let order = ((ray - sweep.firstRayIndex) % rays + rays) % rays
                let time = start.addingTimeInterval(duration * (Double(order) + 0.5) / Double(rays))
                let sun = solarPosition(date: time, latitude: volume.site.latitude, longitude: volume.site.longitude)
                let dEl = sun.elevation - sweep.elevation
                let dAz = SweepGeometry.angleDifference(sun.azimuth, geometry.azimuthCenter[ray])
                    * cos(sweep.elevation * .pi / 180)
                let offset = (dEl * dEl + dAz * dAz).squareRoot()
                guard offset <= tolerance else { continue }
                var fraction: Double? = nil
                if let moment {
                    let first = max(0, Int(((farRange - sweep.rangeStart) / sweep.rangeStep).rounded(.up)))
                    if first < sweep.binCount {
                        var n = 0
                        for b in first..<sweep.binCount where moment.encoding.value(moment.plane[ray, b]) != nil { n += 1 }
                        fraction = Double(n) / Double(sweep.binCount - first)
                    }
                }
                hits.append(SunHit(sweepIndex: index, ray: ray, time: time, rayAzimuth: geometry.azimuthCenter[ray],
                                   rayElevation: sweep.elevation, sunAzimuth: sun.azimuth,
                                   sunElevation: sun.elevation, offset: offset, farValidFraction: fraction))
            }
        }
        return hits
    }

    // MARK: Histogram

    public struct Histogram2D: Sendable {
        public var xQuantity: Quantity
        public var yQuantity: Quantity
        /// Bin edges (count + 1 each).
        public var xEdges: [Double]
        public var yEdges: [Double]
        /// Row-major `counts[yBin · xBins + xBin]`.
        public var counts: [Int]
        public var total: Int
        public var xBins: Int { xEdges.count - 1 }
        public var yBins: Int { yEdges.count - 1 }
        public func count(xBin: Int, yBin: Int) -> Int { counts[yBin * xBins + xBin] }
    }

    /// Joint histogram of two quantities over gates where both have values (e.g. DBZH–ZDR: rain follows a
    /// rising ZDR(Z) curve; clutter, biological echo and sun spikes fall off it). Out-of-range values are
    /// clamped into the end bins. `sweeps` (nil = all), ground-range and height limits (m MSL) select gates.
    public static func histogram(volume: RadarVolume, x: Quantity = .dbzh, y: Quantity = .zdr,
                                 xRange: ClosedRange<Double> = -10...70, xStep: Double = 1,
                                 yRange: ClosedRange<Double> = -4...8, yStep: Double = 0.2,
                                 sweeps: Set<Int>? = nil, groundRange: ClosedRange<Double>? = nil,
                                 height: ClosedRange<Double>? = nil, beam: BeamGeometry = .standard) throws -> Histogram2D {
        guard xStep > 0, yStep > 0, xRange.upperBound > xRange.lowerBound, yRange.upperBound > yRange.lowerBound else {
            throw ProductError.invalidParameter("histogram ranges and steps must be positive")
        }
        let nx = Int(((xRange.upperBound - xRange.lowerBound) / xStep).rounded(.up))
        let ny = Int(((yRange.upperBound - yRange.lowerBound) / yStep).rounded(.up))
        var counts = [Int](repeating: 0, count: nx * ny)
        var total = 0
        for (index, sweep) in volume.sweeps.enumerated() {
            if let sweeps, !sweeps.contains(index) { continue }
            guard let mx = sweep.moments[x], let my = sweep.moments[y] else { continue }
            let geometry = SweepGeometry(sweep)
            for bin in 0..<sweep.binCount {
                let r = geometry.rangeCenter(bin: bin)
                if let groundRange, !groundRange.contains(beam.groundDistance(range: r, elevation: sweep.elevation)) { continue }
                if let height, !height.contains(beam.heightAboveAntenna(range: r, elevation: sweep.elevation) + volume.site.height) { continue }
                for ray in 0..<sweep.rayCount {
                    guard let a = mx.encoding.value(mx.plane[ray, bin]), let b = my.encoding.value(my.plane[ray, bin]) else { continue }
                    let i = min(nx - 1, max(0, Int(((a - xRange.lowerBound) / xStep).rounded(.down))))
                    let j = min(ny - 1, max(0, Int(((b - yRange.lowerBound) / yStep).rounded(.down))))
                    counts[j * nx + i] += 1
                    total += 1
                }
            }
        }
        return Histogram2D(xQuantity: x, yQuantity: y,
                           xEdges: (0...nx).map { xRange.lowerBound + Double($0) * xStep },
                           yEdges: (0...ny).map { yRange.lowerBound + Double($0) * yStep },
                           counts: counts, total: total)
    }
}
