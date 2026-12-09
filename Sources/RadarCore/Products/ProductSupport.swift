import Foundation

// Shared plumbing for the CPU analysis products (milestone M5).
//
// Conventions used by every product in this directory:
//   - Inputs are model types (`RadarVolume`, `Sweep`, `Moment`); outputs are model types (a derived `Moment`
//     with the sweep's geometry, so the GPU path can display it like any other quantity) or plain result
//     structs.
//   - Physical values are decoded to `Float`, with NaN for "no value". Undetect and nodata are never turned
//     into numbers silently: each product documents what it does with them.
//   - Heights are metres above mean sea level unless a name says otherwise (`…AboveRadar`); ground distances
//     and slant ranges are metres; angles are degrees, azimuth clockwise from north.
//   - Radial velocity is positive away from the radar (ODIM).
//   - Thresholds are parameters with documented defaults. Most published thresholds were derived for S-band
//     radars in the US and need local tuning for C-band and the Nordic climate (features.md).

// MARK: - Errors

/// Why a product could not be computed.
public enum ProductError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The sweep (index into `RadarVolume.sweeps`, or -1 for a lone sweep) lacks a required quantity.
    case missingQuantity(Quantity, sweep: Int)
    /// Velocity products need the sweep's Nyquist velocity (`how/NI`).
    case missingNyquistVelocity(sweep: Int)
    /// A parameter is out of its valid range.
    case invalidParameter(String)
    /// No sweep of the volume qualifies (e.g. none carries the quantity, or all are birdbath scans).
    case noUsableSweeps(String)

    public var description: String {
        switch self {
        case .missingQuantity(let q, let s): "sweep \(s) has no \(q.name)"
        case .missingNyquistVelocity(let s): "sweep \(s) has no Nyquist velocity"
        case .invalidParameter(let text): "invalid parameter: \(text)"
        case .noUsableSweeps(let text): "no usable sweeps: \(text)"
        }
    }
}

// MARK: - Wind

/// A horizontal wind (or storm motion) vector, m/s. `u` is eastward, `v` northward.
public struct WindVector: Sendable, Hashable, Codable, CustomStringConvertible {
    public var u: Double
    public var v: Double

    public init(u: Double, v: Double) {
        self.u = u
        self.v = v
    }

    /// From speed (m/s) and the meteorological direction the air (or storm) comes *from* (degrees).
    public init(speed: Double, directionFrom: Double) {
        let d = directionFrom * .pi / 180
        u = -speed * sin(d)
        v = -speed * cos(d)
    }

    /// From speed (m/s) and the heading the storm moves *towards* (degrees clockwise from north).
    public init(speed: Double, heading: Double) {
        let d = heading * .pi / 180
        u = speed * sin(d)
        v = speed * cos(d)
    }

    public static let zero = WindVector(u: 0, v: 0)

    public var speed: Double { (u * u + v * v).squareRoot() }

    /// Meteorological direction the wind blows *from*, degrees in [0, 360).
    public var directionFrom: Double {
        var d = atan2(-u, -v) * 180 / .pi
        if d < 0 { d += 360 }
        return d
    }

    /// Direction of motion (*towards*), degrees in [0, 360).
    public var heading: Double {
        var d = atan2(u, v) * 180 / .pi
        if d < 0 { d += 360 }
        return d
    }

    /// The radial (along-beam) component seen by a radar at `azimuth`/`elevation` (degrees): positive away
    /// from the radar, `(u sin az + v cos az) cos el`.
    @inlinable public func radialComponent(azimuth: Double, elevation: Double) -> Double {
        let a = azimuth * .pi / 180
        return (u * sin(a) + v * cos(a)) * cos(elevation * .pi / 180)
    }

    public var description: String {
        String(format: "%.1f m/s from %.0f° (u %.1f, v %.1f)", speed, directionFrom, u, v)
    }
}

/// A wind profile: horizontal wind against height (m above mean sea level), e.g. from NWP, a sounding or
/// `VADProfiler`. Used as the environmental reference by the dealiaser.
public struct WindProfile: Sendable, Hashable, Codable {
    public struct Level: Sendable, Hashable, Codable {
        /// Metres above mean sea level.
        public var height: Double
        public var wind: WindVector
        public init(height: Double, wind: WindVector) {
            self.height = height
            self.wind = wind
        }
    }

    /// Levels sorted by height.
    public private(set) var levels: [Level]

    public init(levels: [Level]) {
        self.levels = levels.filter { $0.height.isFinite && $0.wind.u.isFinite && $0.wind.v.isFinite }
            .sorted { $0.height < $1.height }
    }

    /// A single wind at all heights.
    public init(uniform wind: WindVector) {
        levels = [Level(height: 0, wind: wind)]
    }

    public var isEmpty: Bool { levels.isEmpty }

    /// Linear interpolation in height; constant beyond the lowest and highest levels. Nil when empty.
    public func wind(atHeight h: Double) -> WindVector? {
        guard let first = levels.first, let last = levels.last else { return nil }
        if h <= first.height { return first.wind }
        if h >= last.height { return last.wind }
        var lo = 0, hi = levels.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if levels[mid].height <= h { lo = mid } else { hi = mid }
        }
        let a = levels[lo], b = levels[hi]
        let t = (h - a.height) / max(b.height - a.height, 1e-9)
        return WindVector(u: a.wind.u + t * (b.wind.u - a.wind.u), v: a.wind.v + t * (b.wind.v - a.wind.v))
    }
}

// MARK: - Geographic positions

/// A latitude/longitude in degrees on a spherical earth (radius `LatLon.earthRadius`), the same sphere the
/// renderer's azimuthal-equidistant projection uses.
public struct LatLon: Sendable, Hashable, Codable, CustomStringConvertible {
    public static let earthRadius: Double = 6_371_000

    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public init(_ site: RadarSite) {
        latitude = site.latitude
        longitude = site.longitude
    }

    /// The point `distance` metres along the great circle leaving this point at `azimuth` degrees.
    public func destination(azimuth: Double, distance: Double) -> LatLon {
        let phi1 = latitude * .pi / 180, lambda1 = longitude * .pi / 180
        let theta = azimuth * .pi / 180
        let delta = distance / Self.earthRadius
        let sinPhi2 = sin(phi1) * cos(delta) + cos(phi1) * sin(delta) * cos(theta)
        let phi2 = asin(max(-1, min(1, sinPhi2)))
        let lambda2 = lambda1 + atan2(sin(theta) * sin(delta) * cos(phi1), cos(delta) - sin(phi1) * sinPhi2)
        var lon = lambda2 * 180 / .pi
        lon = (lon + 540).truncatingRemainder(dividingBy: 360) - 180
        return LatLon(latitude: phi2 * 180 / .pi, longitude: lon)
    }

    /// Great-circle distance (m) and initial bearing (degrees in [0, 360)) from this point to `other`.
    public func distanceAndAzimuth(to other: LatLon) -> (distance: Double, azimuth: Double) {
        let phi1 = latitude * .pi / 180, phi2 = other.latitude * .pi / 180
        let dLambda = (other.longitude - longitude) * .pi / 180
        let a = sin((phi2 - phi1) / 2) * sin((phi2 - phi1) / 2) + cos(phi1) * cos(phi2) * sin(dLambda / 2) * sin(dLambda / 2)
        let c = 2 * atan2(a.squareRoot(), max(0, 1 - a).squareRoot())
        var bearing = atan2(sin(dLambda) * cos(phi2), cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)) * 180 / .pi
        if bearing < 0 { bearing += 360 }
        return (c * Self.earthRadius, bearing)
    }

    /// Azimuthal-equidistant plane coordinates (x east, y north, metres) of `point` around this origin.
    public func planeCoordinates(of point: LatLon) -> (x: Double, y: Double) {
        let (d, az) = distanceAndAzimuth(to: point)
        let a = az * .pi / 180
        return (d * sin(a), d * cos(a))
    }

    /// Inverse of `planeCoordinates(of:)`.
    public func point(x: Double, y: Double) -> LatLon {
        let d = (x * x + y * y).squareRoot()
        guard d > 0 else { return self }
        return destination(azimuth: atan2(x, y) * 180 / .pi, distance: d)
    }

    public var description: String { String(format: "%.4f°N %.4f°E", latitude, longitude) }
}

// MARK: - Sweep geometry

/// Precomputed polar geometry of one sweep: ray centres and widths, gate ranges, a fast azimuth → ray lookup.
///
/// **Assumption shared by every neighbourhood operation in the products** (dealiasing, LLSD, segmentation,
/// dual-PRF correction): consecutive rows of the plane are neighbouring rays in azimuth, and when
/// `isFullCircle` the last row neighbours the first. This holds for ODIM files from every provider in
/// `Fixtures/` (rows sorted clockwise from north); `isAzimuthOrdered` reports it.
public struct SweepGeometry: Sendable {
    public let rays: Int
    public let bins: Int
    /// Degrees.
    public let elevation: Double
    /// Metres to the near edge of the first bin, and per bin.
    public let rangeStart: Double
    public let rangeStep: Double
    /// Ray centre azimuth, degrees in [0, 360).
    public let azimuthCenter: [Double]
    /// Sector represented by the ray, degrees: the larger of stop − start and the mean spacing to the
    /// neighbouring ray centres (capped at three median spacings).
    public let azimuthWidth: [Double]
    /// Rays cover the whole circle (ordered, ≥ 350° of median spacing, no gap between the last and the first
    /// ray): row 0 and the last row are neighbours.
    public let isFullCircle: Bool
    /// Consecutive rows advance clockwise by less than three median ray spacings.
    public let isAzimuthOrdered: Bool
    /// Median ray width (`azimuthWidth`), degrees.
    public let typicalRayWidth: Double

    /// Azimuth (0.05° cells) → a ray near it, refined by `ray(azimuth:)`.
    private let lookup: [Int32]
    private static let lookupCells = 7200

    public init(_ sweep: Sweep) {
        rays = sweep.rayCount
        bins = sweep.binCount
        elevation = sweep.elevation
        rangeStart = sweep.rangeStart
        rangeStep = sweep.rangeStep
        var centres = [Double](repeating: 0, count: rays)
        var widths = [Double](repeating: 360 / Double(max(rays, 1)), count: rays)
        let haveAngles = sweep.azimuthStart.count == rays && sweep.azimuthStop.count == rays
        for i in 0..<rays {
            if haveAngles {
                let start = Double(sweep.azimuthStart[i])
                var stop = Double(sweep.azimuthStop[i])
                if stop < start { stop += 360 }
                var width = stop - start
                if !(width > 0 && width < 45) { width = 360 / Double(rays) }
                widths[i] = width
                centres[i] = Self.wrap360(start + width / 2)
            } else {
                centres[i] = Self.wrap360((Double(i) + 0.5) * 360 / Double(rays))
            }
        }
        // The sector a ray represents is set by the spacing of the ray centres, not by stop − start: some
        // providers record the antenna's movement during the dwell only (FMI 2009: 0.66–0.79° wide rays every
        // 1°), which would leave gaps between rays.
        var ordered = true
        var full = false
        if rays >= 3 {
            let rays = self.rays, list = centres
            var steps = [Double](repeating: 0, count: rays)
            for i in 0..<rays { steps[i] = Self.wrap360(list[(i + 1) % rays] - list[i]) }
            let medianStep = steps.sorted()[rays / 2]
            for i in 0..<(rays - 1) where !(steps[i] > 0 && steps[i] < 3 * medianStep) { ordered = false; break }
            if ordered && medianStep > 0 {
                let wrapStep = steps[rays - 1]
                full = wrapStep > 0 && wrapStep < 3 * medianStep && medianStep * Double(rays) >= 350
                for i in 0..<rays {
                    let before = i > 0 ? steps[i - 1] : (full ? steps[rays - 1] : steps[0])
                    let after = i < rays - 1 ? steps[i] : (full ? steps[rays - 1] : steps[rays - 2])
                    widths[i] = max(widths[i], min((before + after) / 2, 3 * medianStep))
                }
            }
        } else {
            full = widths.reduce(0, +) >= 350
        }
        azimuthCenter = centres
        azimuthWidth = widths
        isFullCircle = full
        isAzimuthOrdered = ordered
        let sortedWidths = widths.sorted()
        typicalRayWidth = sortedWidths.isEmpty ? 1 : sortedWidths[sortedWidths.count / 2]

        // Lookup: each cell gets the ray whose centre is nearest to the cell centre.
        var table = [Int32](repeating: -1, count: Self.lookupCells)
        var best = [Double](repeating: .infinity, count: Self.lookupCells)
        let cellsPerDegree = Double(Self.lookupCells) / 360
        for i in 0..<rays {
            let half = widths[i] * 0.75
            let first = Int(((centres[i] - half) * cellsPerDegree).rounded(.down))
            let last = Int(((centres[i] + half) * cellsPerDegree).rounded(.up))
            var c = first
            while c <= last {
                let cell = ((c % Self.lookupCells) + Self.lookupCells) % Self.lookupCells
                let cellAzimuth = (Double(cell) + 0.5) / cellsPerDegree
                let d = Self.angularDistance(cellAzimuth, centres[i])
                if d < best[cell] {
                    best[cell] = d
                    table[cell] = Int32(i)
                }
                c += 1
            }
        }
        lookup = table
    }

    /// Slant range of the centre of `bin`, metres.
    @inlinable public func rangeCenter(bin: Int) -> Double { rangeStart + (Double(bin) + 0.5) * rangeStep }

    /// Bin containing slant range `r`, or nil outside the sweep.
    @inlinable public func bin(slantRange r: Double) -> Int? {
        let b = ((r - rangeStart) / rangeStep).rounded(.down)
        guard b >= 0, b < Double(bins) else { return nil }
        return Int(b)
    }

    /// The ray covering `azimuth` (degrees): the ray whose centre is nearest, if it lies within 0.6 ray
    /// widths (so the small gaps between measured rays are covered but sector-scan gaps are not).
    public func ray(azimuth: Double) -> Int? {
        let a = Self.wrap360(azimuth)
        let cell = min(Self.lookupCells - 1, Int(a * Double(Self.lookupCells) / 360))
        let candidate = Int(lookup[cell])
        guard candidate >= 0 else { return nil }
        var bestRay = candidate
        var bestDistance = Self.angularDistance(a, azimuthCenter[candidate])
        let previous = candidate == 0 ? rays - 1 : candidate - 1
        let next = candidate == rays - 1 ? 0 : candidate + 1
        let dp = Self.angularDistance(a, azimuthCenter[previous])
        if dp < bestDistance { bestDistance = dp; bestRay = previous }
        let dn = Self.angularDistance(a, azimuthCenter[next])
        if dn < bestDistance { bestDistance = dn; bestRay = next }
        return bestDistance <= 0.6 * azimuthWidth[bestRay] ? bestRay : nil
    }

    /// Neighbouring row of `ray` (`delta` = ±1, ±2 …), wrapping when the sweep is a full circle.
    @inlinable public func neighbourRay(_ ray: Int, _ delta: Int) -> Int? {
        let j = ray + delta
        if j >= 0 && j < rays { return j }
        guard isFullCircle else { return nil }
        return ((j % rays) + rays) % rays
    }

    @inlinable static func wrap360(_ a: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    @inlinable static func angularDistance(_ a: Double, _ b: Double) -> Double {
        let d = abs(wrap360(a - b))
        return min(d, 360 - d)
    }
}

// MARK: - Decoding and encoding

extension MomentEncoding {
    /// True for the sentinels: undetect, nodata and (where the source has the state, NEXRAD) range folded.
    /// Products treat range folded as nodata (the value is unknown) unless they say otherwise.
    func isSentinel(_ code: UInt16) -> Bool {
        code == Self.undetectCode || code == Self.nodataCode || code == rangeFoldedCode
    }

    /// True for nodata and range folded (no usable value, but not "nothing detected").
    func isNodataOrRangeFolded(_ code: UInt16) -> Bool {
        code == Self.nodataCode || (code == rangeFoldedCode && code != Self.undetectCode)
    }
}

extension Moment {
    /// Physical values, `rays × bins` row-major, NaN at undetect, nodata and range-folded gates.
    public func physicalValues() -> [Float] {
        let n = plane.count
        let gain = encoding.gain, offset = encoding.offset
        let folded = encoding.rangeFoldedCode
        let samples = plane.samples
        return [Float](unsafeUninitializedCapacity: n) { buffer, count in
            for i in 0..<n {
                let c = samples[i]
                buffer[i] = (c == MomentEncoding.undetectCode || c == MomentEncoding.nodataCode || c == folded)
                    ? .nan : Float(Double(c) * gain + offset)
            }
            count = n
        }
    }

    /// Physical values with undetect replaced by `undetectValue` (e.g. a reflectivity floor); nodata and range
    /// folded are NaN.
    public func physicalValues(undetectAs undetectValue: Float) -> [Float] {
        let n = plane.count
        let gain = encoding.gain, offset = encoding.offset
        let folded = encoding.rangeFoldedCode
        let samples = plane.samples
        return [Float](unsafeUninitializedCapacity: n) { buffer, count in
            for i in 0..<n {
                let c = samples[i]
                buffer[i] = c == MomentEncoding.undetectCode ? undetectValue
                    : (c == MomentEncoding.nodataCode || c == folded ? .nan : Float(Double(c) * gain + offset))
            }
            count = n
        }
    }
}

/// Canonical encodings for derived moments. All keep the model's convention (`0` undetect, `65535` nodata,
/// physical = code × gain + offset) so the GPU path displays them unchanged.
public enum DerivedEncoding {
    /// m/s, resolution 0.01, range ±327.66 (velocity, storm-relative velocity, velocity corrections).
    public static let velocity = MomentEncoding(gain: 0.01, offset: -327.68)
    /// m s⁻¹ km⁻¹ (= 10⁻³ s⁻¹), resolution 0.01, range ±327.66 (ODIM `ASHR`, `RSHR`).
    public static let shear = MomentEncoding(gain: 0.01, offset: -327.68)
    /// dB, resolution 0.01, range ±327.66 (differences such as TH − DBZH).
    public static let decibel = MomentEncoding(gain: 0.01, offset: -327.68)
    /// Integers −32767…32766 (fold numbers, flags): code 32768 is 0.
    public static let integer = MomentEncoding(gain: 1, offset: -32768)

    /// The finest linear encoding covering `range` with codes 1…65534.
    public static func fitting(_ range: ClosedRange<Double>) -> MomentEncoding {
        let span = max(range.upperBound - range.lowerBound, 1e-9)
        let gain = span / 65533
        return MomentEncoding(gain: gain, offset: range.lowerBound - gain)
    }

    // MARK: Adaptive velocity range

    /// Velocity encoding covering exactly ±`limit` m/s (code 1 = −limit, code 65534 = +limit; resolution
    /// 2·limit/65533, 0.003 m/s at 100). VRADDH and SRV use it so the encoding states the field's range:
    /// `velocityLimit(of:)` reads it back for the colour scale.
    public static func velocity(limit: Double) -> MomentEncoding { fitting(-limit...limit) }

    /// The symmetric range of a velocity field whose largest magnitude is `maximumMagnitude`: rounded up to a
    /// multiple of `step`, at least `minimum`, at most `cap` (values beyond are clamped by the encoder).
    public static func velocityLimit(maximumMagnitude: Double, minimum: Double = 32, cap: Double = 100,
                                     step: Double = 8) -> Double {
        let m = maximumMagnitude.isFinite ? maximumMagnitude : 0
        let rounded = step > 0 ? (m / step).rounded(.up) * step : m
        return min(cap, max(minimum, rounded))
    }

    /// `velocityLimit(maximumMagnitude:)` of the finite values.
    public static func velocityLimit(of values: [Float], minimum: Double = 32, cap: Double = 100,
                                     step: Double = 8) -> Double {
        var m: Float = 0
        for v in values where v.isFinite { m = max(m, abs(v)) }
        return velocityLimit(maximumMagnitude: Double(m), minimum: minimum, cap: cap, step: step)
    }

    /// The limit L of an encoding made by `velocity(limit:)` (codes 1 and 65534 decode to −L and +L); nil for
    /// any other encoding, the fixed `velocity` (−327.67…327.66) included. The colour scale of a derived
    /// velocity should span ±L.
    public static func velocityLimit(of encoding: MomentEncoding) -> Double? {
        let low = 1 * encoding.gain + encoding.offset
        let high = 65534 * encoding.gain + encoding.offset
        guard encoding.gain > 0, high > 0, abs(low + high) <= 1e-6 * high else { return nil }
        return high
    }

    /// `velocityLimit(of: moment.encoding)`.
    public static func velocityLimit(of moment: Moment) -> Double? { velocityLimit(of: moment.encoding) }
}

/// Encodes `[Float]` physical values into a derived `Moment` with the canonical sample encoding.
public enum MomentEncoder {
    /// Marks a gate as undetect (radiated, nothing detected) in the values passed to `encode`.
    public static let undetect: Float = -.infinity
    /// Marks a gate as nodata in the values passed to `encode`.
    public static let nodata: Float = .infinity

    /// Builds a moment from physical values (`rays × bins`, row-major).
    ///
    /// - A finite value is rounded to the nearest code and clamped to the encodable range (codes 1…65534).
    /// - `MomentEncoder.undetect` / `MomentEncoder.nodata` force that sentinel.
    /// - NaN means "no value": the gate copies the sentinel of `sentinels` at the same index (undetect stays
    ///   undetect, nodata stays nodata); where `sentinels` is nil or held a value there, it becomes
    ///   `invalidCode` (default nodata).
    /// - `rangeFoldedCode`: the range-folded code of `sentinels` (the `MomentEncoding.rangeFoldedCode` of the
    ///   moment it came from, NEXRAD). NaN gates there stay range folded: the result's encoding gets
    ///   `rangeFoldedCode` = `MomentEncoding.nexradRangeFoldedCode` (1) unless `encoding` names one. nil (the
    ///   default): range-folded gates become `invalidCode` like any other value. Values never take the
    ///   result's range-folded code (they move to the next code).
    public static func encode(_ values: [Float], rays: Int, bins: Int, quantity: Quantity,
                              encoding: MomentEncoding, sentinels: PlaneBuffer? = nil,
                              invalidCode: UInt16 = MomentEncoding.nodataCode,
                              rangeFoldedCode: UInt16? = nil) -> Moment {
        precondition(values.count == rays * bins, "values must hold rays × bins samples")
        let source = sentinels.flatMap { $0.rays == rays && $0.bins == bins ? $0.samples : nil }
        var encoding = encoding
        let sourceFolded: UInt16? = source == nil ? nil : rangeFoldedCode.flatMap {
            $0 == MomentEncoding.undetectCode || $0 == MomentEncoding.nodataCode ? nil : $0
        }
        if encoding.rangeFoldedCode == MomentEncoding.undetectCode || encoding.rangeFoldedCode == MomentEncoding.nodataCode {
            encoding.rangeFoldedCode = nil
        }
        if sourceFolded != nil && encoding.rangeFoldedCode == nil {
            encoding.rangeFoldedCode = MomentEncoding.nexradRangeFoldedCode
        }
        // Values never take the range-folded code.
        let outFolded = encoding.rangeFoldedCode.map { Double($0) } ?? -1
        let outFoldedCode = encoding.rangeFoldedCode ?? MomentEncoding.nodataCode
        let inverseGain = 1 / encoding.gain
        let offset = encoding.offset
        let plane = values.withUnsafeBufferPointer { v in
            PlaneBuffer(rays: rays, bins: bins) { out in
                for i in 0..<out.count {
                    let x = v[i]
                    if x.isFinite {
                        var code = min(65534, max(1, ((Double(x) - offset) * inverseGain).rounded()))
                        if code == outFolded { code += code < 65534 ? 1 : -1 }
                        out[i] = UInt16(code)
                    } else if x.isNaN {
                        if let source {
                            let c = source[i]
                            if c == MomentEncoding.undetectCode || c == MomentEncoding.nodataCode {
                                out[i] = c
                            } else if let sourceFolded, c == sourceFolded {
                                out[i] = outFoldedCode
                            } else {
                                out[i] = invalidCode
                            }
                        } else {
                            out[i] = invalidCode
                        }
                    } else {
                        out[i] = x < 0 ? MomentEncoding.undetectCode : MomentEncoding.nodataCode
                    }
                }
            }
        }
        return Moment(quantity: quantity, sourceName: quantity.name, encoding: encoding,
                      sourceEncoding: SourceEncoding(dataType: "derived", gain: encoding.gain, offset: encoding.offset,
                                                     nodata: Double(MomentEncoding.nodataCode),
                                                     undetect: Double(MomentEncoding.undetectCode)),
                      plane: plane)
    }
}

// MARK: - Sweep choice shared by column products, segmentation and QVP

/// The sweeps of a volume that carry a quantity, organised by elevation the way the renderer's
/// `VolumeSweepTable` does it, so CPU products and GPU views agree on which sweep supplies a point:
///
/// - Sweeps at |elevation| ≥ 80° (birdbath) are excluded, and terrain-following sweeps (DWD's precipitation
///   scan, `Sweep.isTerrainFollowing`): the products assume one elevation per sweep.
/// - Sweeps whose elevations differ by at most 0.05° form one *elevation group* (FMI scans 0.7° twice).
///   Inside a group the finest gates come first, then the longer range, then file order (newest first in a
///   group with a NEXRAD supplemental cut, `attributes["supplemental"]`: SAILS/MRLE); for a point at slant
///   range r the group is represented by its first sweep that covers r (range start ≤ r < max range). So
///   FMI's 0.7° comes from the 250 m Doppler scan out to 187 km and from the 500 m low-PRF scan beyond.
public struct ElevationGroups: Sendable {
    public struct Member: Sendable, Hashable {
        /// Index into `RadarVolume.sweeps`.
        public var sweepIndex: Int
        public var elevation: Double
        public var rangeStart: Double
        public var maxRange: Double
        public var rangeStep: Double
    }

    public static let elevationTolerance = 0.05
    public static let maxElevation = 80.0

    /// Groups in ascending elevation; members in preference order.
    public let groups: [[Member]]
    /// Sweeps carrying the quantity that were left out (birdbath, terrain-following).
    public let excluded: [Int]

    public init(volume: RadarVolume, quantity: Quantity) {
        let carrying = volume.sweeps.indices.filter { volume.sweeps[$0].moments[quantity] != nil }
        var candidates = carrying.filter {
            let s = volume.sweeps[$0]
            return abs(s.elevation) < Self.maxElevation && s.rangeStep > 0 && s.binCount > 0 && s.rayCount > 0
                && !s.isTerrainFollowing
        }
        excluded = carrying.filter { !candidates.contains($0) }
        candidates.sort { (volume.sweeps[$0].elevation, $0) < (volume.sweeps[$1].elevation, $1) }
        var grouped: [[Int]] = []
        for index in candidates {
            if let last = grouped.last?.last,
               volume.sweeps[index].elevation - volume.sweeps[last].elevation <= Self.elevationTolerance {
                grouped[grouped.count - 1].append(index)
            } else {
                grouped.append([index])
            }
        }
        groups = grouped.map { members in
            // NEXRAD supplemental cuts (SAILS/MRLE repeats of the base tilts) are newer looks with the same
            // geometry: in such a group the newest wins ties; otherwise file order.
            let newestFirst = members.contains { volume.sweeps[$0].attributes["supplemental"] != nil }
            return members.sorted { a, b in
                let sa = volume.sweeps[a], sb = volume.sweeps[b]
                if sa.rangeStep != sb.rangeStep { return sa.rangeStep < sb.rangeStep }
                if sa.maxRange != sb.maxRange { return sa.maxRange > sb.maxRange }
                if newestFirst {
                    if let ta = sa.startTime, let tb = sb.startTime, ta != tb { return ta > tb }
                    return a > b
                }
                return a < b
            }.map { index in
                let s = volume.sweeps[index]
                return Member(sweepIndex: index, elevation: s.elevation, rangeStart: s.rangeStart,
                              maxRange: s.maxRange, rangeStep: s.rangeStep)
            }
        }
    }

    /// The member of `group` that supplies slant range `r`, or nil when none covers it.
    @inlinable public func member(group: Int, slantRange r: Double) -> Member? {
        groups[group].first { r >= $0.rangeStart && r < $0.maxRange }
    }

    /// For each sweep index, the slant-range interval in which that sweep represents its group (empty when
    /// another member of the group always wins). Used to decide which gates of duplicated elevations take part.
    public func activeRange(sweepIndex: Int) -> Range<Double>? {
        for group in groups {
            guard let k = group.firstIndex(where: { $0.sweepIndex == sweepIndex }) else { continue }
            let m = group[k]
            // Preceding members win wherever they cover; with contiguous coverage from the radar outwards
            // (true for every provider seen) the active interval starts where the preceding coverage ends.
            var start = m.rangeStart
            for p in group[..<k] where p.rangeStart <= start && p.maxRange > start { start = p.maxRange }
            return start < m.maxRange ? start..<m.maxRange : nil
        }
        return nil
    }
}

// MARK: - Parallel loops

/// Carries a non-Sendable value into `concurrentPerform`. Every use in this directory writes disjoint
/// indices of buffers that outlive the call and reads shared inputs only, which is data-race free.
struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

/// Runs `body` for `0..<count` on all cores (`DispatchQueue.concurrentPerform`), serially when tiny.
/// `body` must only write state that no other iteration touches.
func parallelFor(_ count: Int, _ body: (Int) -> Void) {
    if count <= 1 {
        for i in 0..<count { body(i) }
        return
    }
    withoutActuallyEscaping(body) { escapable in
        let box = UncheckedSendable(value: escapable)
        DispatchQueue.concurrentPerform(iterations: count) { box.value($0) }
    }
}

/// Splits `0..<count` into contiguous chunks processed in parallel: `body(range)`.
func parallelChunks(_ count: Int, minimumChunk: Int = 8, _ body: (Range<Int>) -> Void) {
    guard count > 0 else { return }
    let cores = ProcessInfo.processInfo.activeProcessorCount
    let chunks = max(1, min(cores * 4, count / max(1, minimumChunk)))
    if chunks == 1 { body(0..<count); return }
    let size = (count + chunks - 1) / chunks
    parallelFor(chunks) { c in
        let lo = c * size
        let hi = min(count, lo + size)
        if lo < hi { body(lo..<hi) }
    }
}

/// Wraps `x` into [−half, half) for a period of `2 · half`.
@inlinable func wrapSymmetric(_ x: Double, half: Double) -> Double {
    let period = 2 * half
    return x - period * ((x + half) / period).rounded(.down)
}

@inlinable func wrapSymmetric(_ x: Float, half: Float) -> Float {
    let period = 2 * half
    return x - period * ((x + half) / period).rounded(.down)
}

/// Median of a small array (copies and sorts). NaN when empty.
func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .nan }
    let s = values.sorted()
    let n = s.count
    return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
}

// MARK: - Velocity input

/// Chooses the velocity field for derived products (SRV, LLSD shear, VAD, couplets).
///
/// A `VRADDH` moment is trusted when it was made here (`VelocityDealiaser`, source data type "derived"), when
/// the sweep's Nyquist velocity is high (≥ 25 m/s: folds are rare either way) or unknown, or when it evidently
/// holds unfolded values (≥ 0.5 % of its gates beyond 1.3 × NI). Otherwise it is ignored and `VRADH` is used
/// (flagged as possibly aliased). Reason: FMI's 2021 files carry a "VRADDH" that is VRADH plus ~1–1.5 m/s and
/// never unfolded (attribute `f_unfold_Vc`): products built on it would silently use aliased velocities.
public enum VelocityInput {
    public struct Choice: Sendable, Hashable {
        public var quantity: Quantity
        /// The values are dealiased (or the Nyquist velocity is high enough not to matter).
        public var dealiased: Bool
        /// A provider VRADDH was present but rejected as not dealiased.
        public var rejectedProviderField: Bool
    }

    public static func choose(_ sweep: Sweep) -> Choice? {
        let ni = sweep.nyquistVelocity
        if let d = sweep.moments[.dealiasedVelocity] {
            if trusted(d, nyquist: ni) { return Choice(quantity: .dealiasedVelocity, dealiased: true, rejectedProviderField: false) }
            if sweep.moments[.vradh] != nil {
                return Choice(quantity: .vradh, dealiased: (ni ?? 0) >= 25, rejectedProviderField: true)
            }
            return Choice(quantity: .dealiasedVelocity, dealiased: false, rejectedProviderField: false)
        }
        guard sweep.moments[.vradh] != nil else { return nil }
        return Choice(quantity: .vradh, dealiased: ni.map { $0 >= 25 } ?? false, rejectedProviderField: false)
    }

    /// Whether a VRADDH moment can be taken as dealiased (see the type's documentation).
    public static func trusted(_ moment: Moment, nyquist: Double?) -> Bool {
        if moment.sourceEncoding.dataType == "derived" { return true }
        guard let ni = nyquist, ni > 0, ni < 25 else { return true }
        let limit = 1.3 * ni
        var valid = 0, beyond = 0
        for c in moment.plane.samples {
            guard let v = moment.encoding.value(c) else { continue }
            valid += 1
            if abs(v) > limit { beyond += 1 }
        }
        return valid > 0 && Double(beyond) >= 0.005 * Double(valid)
    }
}

// MARK: - Nyquist velocity

extension Sweep {
    /// The Nyquist velocity (m/s): the declared one; else λ·PRF/4 from a single PRF (`highPRF`, with `lowPRF`
    /// absent or equal) and `wavelength` (cm) — TDWR Level II files declare none — provided the radial
    /// velocity (`VRADH`, when present) is consistent with it: at most 0.1 % of its values beyond the derived
    /// interval. Velocities well beyond it mean the field is not aliased at that interval (already dealiased
    /// by the signal processor, or another PRF), so dealiasing or refolding with it would corrupt them. nil
    /// when nothing usable is known (`nyquistDerivationProblem(wavelength:)` says why).
    public func nyquistVelocity(wavelength: Double?) -> Double? {
        if let ni = nyquistVelocity, ni > 0 { return ni }
        guard let ni = prfNyquistVelocity(wavelength: wavelength) else { return nil }
        return velocityFractionBeyond(ni) <= 0.001 ? ni : nil
    }

    /// Why `nyquistVelocity(wavelength:)` is nil (nil when it is not).
    public func nyquistDerivationProblem(wavelength: Double?) -> String? {
        if let ni = nyquistVelocity, ni > 0 { return nil }
        guard let ni = prfNyquistVelocity(wavelength: wavelength) else {
            if wavelength == nil { return "no Nyquist velocity and no wavelength" }
            if highPRF == nil { return "no Nyquist velocity and no PRF" }
            return "no Nyquist velocity, and dual PRF"
        }
        let beyond = velocityFractionBeyond(ni)
        guard beyond > 0.001 else { return nil }
        return String(format: "no Nyquist velocity declared; λ·PRF/4 = %.1f m/s, but %.1f %% of the velocities exceed it (already dealiased, or another PRF): left as is",
                      ni, beyond * 100)
    }

    func prfNyquistVelocity(wavelength: Double?) -> Double? {
        guard let wavelength, wavelength > 0, let prf = highPRF, prf > 0 else { return nil }
        if let low = lowPRF, low > 0, abs(low - prf) > 0.5 { return nil }
        return wavelength / 100 * prf / 4
    }

    func velocityFractionBeyond(_ ni: Double) -> Double {
        guard let moment = moments[.vradh] else { return 0 }
        let limit = ni * 1.01 + moment.encoding.gain
        var valid = 0, beyond = 0
        for c in moment.plane.samples {
            guard let v = moment.encoding.value(c) else { continue }
            valid += 1
            if abs(v) > limit { beyond += 1 }
        }
        return valid > 0 ? Double(beyond) / Double(valid) : 0
    }
}

extension RadarVolume {
    /// A copy in which every sweep without a Nyquist velocity gets the one derived from its PRF and the
    /// volume's wavelength (`Sweep.nyquistVelocity(wavelength:)`) — only when no sweep of the volume has
    /// velocities beyond its derived interval (a radar whose processor already dealiases, as TDWR appears to,
    /// does so on every sweep); `self` when nothing changes. `nyquistDerivationProblems()` says why not.
    public func withDerivedNyquistVelocities() -> RadarVolume {
        let (derived, problems) = nyquistDerivation()
        guard problems.isEmpty, derived.contains(where: { $0 != nil }) else { return self }
        var copy = self
        for i in copy.sweeps.indices where copy.sweeps[i].nyquistVelocity == nil {
            copy.sweeps[i].nyquistVelocity = derived[i]
        }
        return copy
    }

    /// Per sweep with velocity but no declared Nyquist velocity: why none can be derived (empty when every
    /// such sweep gets one from `withDerivedNyquistVelocities()`).
    public func nyquistDerivationProblems() -> [Int: String] { nyquistDerivation().problems }

    func nyquistDerivation() -> (derived: [Double?], problems: [Int: String]) {
        var derived = [Double?](repeating: nil, count: sweeps.count)
        var problems: [Int: String] = [:]
        var contradicted = false
        for (i, s) in sweeps.enumerated() where s.nyquistVelocity == nil && s.moments[.vradh] != nil {
            if let problem = s.nyquistDerivationProblem(wavelength: wavelength) {
                problems[i] = problem
                if s.prfNyquistVelocity(wavelength: wavelength) != nil { contradicted = true }
            } else {
                derived[i] = s.nyquistVelocity(wavelength: wavelength)
            }
        }
        if contradicted {
            for i in derived.indices where derived[i] != nil {
                problems[i] = String(format: "no Nyquist velocity declared; λ·PRF/4 = %.1f m/s, but other sweeps of the volume have velocities beyond theirs (already dealiased?): left as is",
                                     derived[i]!)
                derived[i] = nil
            }
        }
        return (derived, problems)
    }
}
