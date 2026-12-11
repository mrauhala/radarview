import Foundation

/// Velocity-couplet measurement ("caliper") on one sweep: the strongest outbound and inbound gates of a
/// rotation (or convergence/divergence) signature and the standard derived numbers.
///
/// - **Vrot** = (V_out − V_in) / 2 (NWS convention, e.g. Smith et al. 2015, WAF 30, 914–932): the mean of the
///   two extremes' magnitudes when they have opposite signs. Invariant to subtracting a uniform storm motion.
/// - **ΔV** = V_out − V_in; **separation** = ground distance between the two gate centres; **shear** = ΔV /
///   separation (s⁻¹; a gate-to-gate couplet's shear is limited by the beam, not the vortex).
/// - **Range, height**: at the midpoint, beam centre (4/3 earth) above MSL; **beam width** across the beam
///   there (half-power), which bounds the smallest resolvable core: a couplet narrower than ~2 beam widths
///   is under-sampled and Vrot is underestimated (Wood & Brown 1997, WAF 12, 928–938).
/// - **Gate-to-gate**: the extremes are in neighbouring gates (adjacent rays, same or adjacent bin; or
///   adjacent bins of one ray).
/// - **Sense**: for an azimuthally oriented couplet, cyclonic when the outbound extreme is clockwise of the
///   inbound one (northern hemisphere; mirrored south of the equator); for a radially oriented one,
///   convergent when the outbound extreme is nearer the radar.
///
/// Velocities come from `VelocityInput.choose` (a trusted VRADDH, else VRADH): pass a volume with the
/// `VelocityDealiaser` output applied; aliased input gives nonsense here.
public enum CoupletCaliper {
    public enum Sense: String, Sendable, Hashable, Codable {
        case cyclonic, anticyclonic, convergent, divergent
    }

    public struct GatePick: Sendable, Hashable {
        public var ray: Int
        public var bin: Int
        /// m/s.
        public var velocity: Double
        public var azimuth: Double
        /// Slant range of the gate centre (m).
        public var range: Double
        public var position: LatLon
    }

    public struct Measurement: Sendable {
        public var sweepIndex: Int
        public var elevation: Double
        public var outbound: GatePick
        public var inbound: GatePick
        public var deltaV: Double
        public var rotationalVelocity: Double
        /// Metres (ground).
        public var separation: Double
        /// s⁻¹.
        public var shear: Double
        /// Slant range and ground distance of the midpoint (m).
        public var range: Double
        public var groundRange: Double
        /// Beam-centre height of the midpoint, m above MSL.
        public var beamHeight: Double
        /// Half-power beam width across the beam at the midpoint (m).
        public var beamWidthAcross: Double
        public var gateToGate: Bool
        public var sense: Sense
        /// Separation / beam width: below ~2 the core is under-resolved.
        public var resolution: Double
        public var velocityQuantity: Quantity
        /// `find` with the noise test on: the strongest outbound (inbound) gate of the search area when it is noise and
        /// stronger than the extreme kept; nil when the extreme kept is the strongest gate.
        public var outboundNoise: NoiseGate? = nil
        public var inboundNoise: NoiseGate? = nil
    }

    /// A gate `find` left out as noise: its velocity is not a wind measurement.
    public struct NoiseGate: Sendable, Hashable {
        public var gate: GatePick
        public var echo: GateEcho
        /// Why (`GateEcho.noise`): "no echo", "4.7 dBZ, RHOHV 0.45", …
        public var reason: String
    }

    /// One gate's own echo: reflectivity (−∞: no echo; nil: no reflectivity on the sweep or its same-elevation
    /// companion), RHOHV and SQI (nil: not measured).
    public struct GateEcho: Sendable, Hashable {
        public var dbz: Double?
        public var rhohv: Double?
        public var sqi: Double?

        public init(dbz: Double? = nil, rhohv: Double? = nil, sqi: Double? = nil) {
            self.dbz = dbz
            self.rhohv = rhohv
            self.sqi = sqi
        }

        /// Echo weaker than this (or `minimumDBZ` when lower) is noise at a single gate.
        public static let noiseDBZ = 5.0
        /// RHOHV below this in echo weaker than `strongEchoDBZ` is noise or non-meteorological echo; in stronger echo it
        /// is hail, mixed phase or debris (a tornadic debris signature), so it does not count there.
        public static let noiseRHOHV = 0.8
        public static let strongEchoDBZ = 35.0
        /// Without RHOHV (single polarisation): SQI below this.
        public static let noiseSQI = 0.5

        /// Why the gate's velocity is not a wind measurement, or nil: no echo or echo below 5 dBZ, RHOHV < 0.8 below
        /// 35 dBZ, or (no RHOHV) SQI < 0.5. Nil also when the gate has no reflectivity to test.
        public func noise(minimumDBZ: Double) -> String? {
            guard let dbz else { return nil }
            guard dbz.isFinite else { return "no echo" }
            if dbz < min(Self.noiseDBZ, minimumDBZ) { return String(format: "%.1f dBZ", dbz) }
            if let rhohv, rhohv < Self.noiseRHOHV, dbz < Self.strongEchoDBZ { return String(format: "%.1f dBZ, RHOHV %.2f", dbz, rhohv) }
            if rhohv == nil, let sqi, sqi < Self.noiseSQI { return String(format: "%.1f dBZ, SQI %.2f", dbz, sqi) }
            return nil
        }

        /// `noise(minimumDBZ:) != nil` without the text: the couplet search tests every gate it reads.
        public func isNoise(minimumDBZ: Double) -> Bool {
            Self.isNoise(minimumDBZ: minimumDBZ, dbz: { dbz }, rhohv: { rhohv }, sqi: { sqi })
        }

        /// The noise test over values read when needed (`dbz` first; RHOHV only for echo of at least 5 dBZ; SQI only
        /// without RHOHV): the same answer as `noise(minimumDBZ:) != nil` on all three.
        @inlinable public static func isNoise(minimumDBZ: Double, dbz readDBZ: () -> Double?, rhohv readRHOHV: () -> Double?,
                                              sqi readSQI: () -> Double?) -> Bool {
            guard let dbz = readDBZ() else { return false }
            guard dbz.isFinite else { return true }
            if dbz < min(noiseDBZ, minimumDBZ) { return true }
            if let rhohv = readRHOHV() { return rhohv < noiseRHOHV && dbz < strongEchoDBZ }
            if let sqi = readSQI() { return sqi < noiseSQI }
            return false
        }
    }

    /// Reads the `GateEcho` of gates of one sweep: on the sweep itself, else on the sweeps at the same elevation (within
    /// `sameElevation` degrees) that carry the quantity, nearest in time first, at the gate's position (NEXRAD's split
    /// cuts: dual-pol on the surveillance cut). Where DBZH has no data at the gate (FMI removes echo it judges
    /// non-meteorological), TH, the unfiltered reflectivity, is read; undetect in either is no echo.
    public struct GateEchoReader: Sendable {
        let volume: RadarVolume
        let sweepIndex: Int
        let others: [(index: Int, geometry: SweepGeometry)]
        /// Where each of reflectivity (DBZH, then TH), RHOHV and SQI is read: the first sweep of the sweep itself and
        /// `others` (in that order) that carries any of its quantities, with those moments in order; nil: none does.
        /// Chosen once here; `echo(at:)` then reads only that sweep, as a search over the sweeps per gate would.
        private let sources: [Source?]

        struct Source: Sendable {
            /// Nil: the gate's own sweep (its ray and bin); else the sweep the gate's position is looked up on.
            var geometry: SweepGeometry?
            var elevation: Double
            var moments: [Moment]
        }

        public init(volume: RadarVolume, sweepIndex s: Int, sameElevation: Double = 0.1) {
            self.volume = volume
            sweepIndex = s
            guard volume.sweeps.indices.contains(s) else { others = []; sources = [nil, nil, nil]; return }
            let sweep = volume.sweeps[s]
            func dt(_ k: Int) -> Double {
                abs((volume.sweeps[k].startTime ?? volume.nominalTime).timeIntervalSince(sweep.startTime ?? volume.nominalTime))
            }
            let others = volume.sweeps.indices.filter { $0 != s && abs(volume.sweeps[$0].elevation - sweep.elevation) <= sameElevation }
                .sorted { dt($0) < dt($1) }
                .map { ($0, SweepGeometry(volume.sweeps[$0])) }
            self.others = others
            let candidates: [(index: Int, geometry: SweepGeometry?)] = [(s, nil)] + others.map { ($0.0, $0.1) }
            sources = [[Quantity.dbzh, .th], [.rhohv], [.sqih]].map { quantities in
                for (i, geometry) in candidates {
                    let other = volume.sweeps[i]
                    let moments = quantities.compactMap { other.moments[$0] }
                    if !moments.isEmpty { return Source(geometry: geometry, elevation: other.elevation, moments: moments) }
                }
                return nil
            }
        }

        public func echo(at gate: GatePick) -> GateEcho {
            guard volume.sweeps.indices.contains(sweepIndex) else { return GateEcho() }
            var polar: (distance: Double, azimuth: Double)?
            /// The value of the first of the source's moments with data at the gate (`noEcho` for an undetect gate); nil
            /// for no data or a quantity not measured.
            func read(_ source: Source?, noEcho: Double?) -> Double? {
                guard let source else { return nil }
                var ray: Int? = gate.ray, bin: Int? = gate.bin
                if let geometry = source.geometry {
                    let p = polar ?? LatLon(volume.site).distanceAndAzimuth(to: gate.position)
                    polar = p
                    ray = geometry.ray(azimuth: p.azimuth)
                    bin = BeamGeometry.standard.slantRange(groundDistance: p.distance, elevation: source.elevation)
                        .flatMap { geometry.bin(slantRange: $0) }
                }
                guard let ray, let bin else { return nil }
                for moment in source.moments where ray < moment.plane.rays && bin < moment.plane.bins {
                    let code = moment.plane[ray, bin]
                    if let value = moment.encoding.value(code) { return value }
                    if code == MomentEncoding.undetectCode { return noEcho }
                }
                return nil
            }
            return GateEcho(dbz: read(sources[0], noEcho: -.infinity), rhohv: read(sources[1], noEcho: nil), sqi: read(sources[2], noEcho: nil))
        }

        /// `echo(at:).isNoise(minimumDBZ:)` for the gate at `ray`, `bin` of the sweep, reading only what the test needs
        /// (`position` only for a quantity read on another sweep).
        public func isNoise(ray: Int, bin: Int, minimumDBZ: Double, position: () -> LatLon) -> Bool {
            guard volume.sweeps.indices.contains(sweepIndex) else { return false }
            var polar: (distance: Double, azimuth: Double)?
            func read(_ source: Source?, noEcho: Double?) -> Double? {
                guard let source else { return nil }
                var ray: Int? = ray, bin: Int? = bin
                if let geometry = source.geometry {
                    let p = polar ?? LatLon(volume.site).distanceAndAzimuth(to: position())
                    polar = p
                    ray = geometry.ray(azimuth: p.azimuth)
                    bin = BeamGeometry.standard.slantRange(groundDistance: p.distance, elevation: source.elevation)
                        .flatMap { geometry.bin(slantRange: $0) }
                }
                guard let ray, let bin else { return nil }
                for moment in source.moments where ray < moment.plane.rays && bin < moment.plane.bins {
                    let code = moment.plane[ray, bin]
                    if let value = moment.encoding.value(code) { return value }
                    if code == MomentEncoding.undetectCode { return noEcho }
                }
                return nil
            }
            return GateEcho.isNoise(minimumDBZ: minimumDBZ, dbz: { read(sources[0], noEcho: -.infinity) },
                                    rhohv: { read(sources[1], noEcho: nil) }, sqi: { read(sources[2], noEcho: nil) })
        }
    }

    public struct Options: Sendable, Hashable {
        /// nil: dealiased velocity if present, else VRADH.
        public var velocityQuantity: Quantity? = nil
        /// Search radius around the clicked centre (m).
        public var searchRadius: Double = 4000
        /// `find` ignores isolated gates: an extreme must have at least this many of its 8 neighbours within
        /// max(5 m/s, 35 % of its speed) of it. Removes dual-PRF unfolding errors and noise spikes, which
        /// otherwise dominate any "maximum" (0 disables).
        public var minimumSupportingNeighbours: Int = 2
        /// Full half-power beam width (degrees); nil = volume horizontal width, else 1°.
        public var beamWidth: Double? = nil
        public var beam: BeamGeometry = .standard
        /// `find` picks its extremes among gates that pass the noise test (`GateEcho.noise(minimumDBZ:)`) and reports a
        /// stronger gate it left out (`Measurement.outboundNoise`, `inboundNoise`). Nil: every gate counts.
        public var noiseMinimumDBZ: Double? = 20
        public init() {}
    }

    /// Finds the extreme outbound and inbound gates within `searchRadius` of `centre` on sweep `sweepIndex`.
    /// Nil when the sweep lacks velocity or the area holds no valid gate of each sign.
    ///
    /// With `noiseMinimumDBZ` set (the default), the extremes are picked among gates that pass the noise test
    /// (`GateEcho.noise`, read by `echo`, or a `GateEchoReader` of the sweep when nil): a noise gate is never an extreme,
    /// so a pair is not built on one when a neighbouring echo gate gives a valid, slightly weaker one. A stronger noise
    /// gate that was left out is reported (`Measurement.outboundNoise`, `inboundNoise`). Gates with no reflectivity to
    /// test count as echo.
    public static func find(volume: RadarVolume, sweepIndex: Int, centre: LatLon,
                            options: Options = Options(), echo: GateEchoReader? = nil) -> Measurement? {
        guard volume.sweeps.indices.contains(sweepIndex) else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        guard let (quantity, moment) = velocity(sweep, options) else { return nil }
        let geometry = SweepGeometry(sweep)
        let origin = LatLon(volume.site)
        let (distance, azimuth) = origin.distanceAndAzimuth(to: centre)
        let cx = distance * sin(azimuth * .pi / 180), cy = distance * cos(azimuth * .pi / 180)
        let radius = options.searchRadius
        let beam = options.beam
        guard let centreRange = beam.slantRange(groundDistance: distance, elevation: sweep.elevation),
              let centreRay = geometry.ray(azimuth: azimuth) else { return nil }
        let rayRadius = min(geometry.rays / 2, Int((radius / max(distance, 100) * 180 / .pi / geometry.typicalRayWidth).rounded(.up)) + 1)
        let binRadius = Int((radius / geometry.rangeStep).rounded(.up)) + 1
        let binOffset = ((centreRange - geometry.rangeStart) / geometry.rangeStep).rounded(.down)
        guard binOffset.isFinite, abs(binOffset) < Double(Int32.max) else { return nil }
        let centreBin = Int(binOffset)
        // A centre beyond the sweep's last gate (or before its first) by more than the search radius leaves an
        // empty bin window: lo > hi would trap in the closed range below.
        let lo = max(0, centreBin - binRadius), hi = min(geometry.bins - 1, centreBin + binRadius)
        guard lo <= hi else { return nil }
        var best: (out: GatePick?, inb: GatePick?) = (nil, nil)
        var noise: (out: NoiseGate?, inb: NoiseGate?) = (nil, nil)
        let reader = options.noiseMinimumDBZ == nil ? nil : (echo ?? GateEchoReader(volume: volume, sweepIndex: sweepIndex))
        /// The noise test of a gate that would become an extreme (evaluated only then).
        func noiseGate(_ pick: GatePick) -> NoiseGate? {
            guard let reader, let minimum = options.noiseMinimumDBZ else { return nil }
            let e = reader.echo(at: pick)
            return e.noise(minimumDBZ: minimum).map { NoiseGate(gate: pick, echo: e, reason: $0) }
        }
        for dr in -rayRadius...rayRadius {
            guard let ray = geometry.neighbourRay(centreRay, dr) else { continue }
            let a = geometry.azimuthCenter[ray]
            for bin in lo...hi {
                guard let v = moment.encoding.value(moment.plane[ray, bin]) else { continue }
                if options.minimumSupportingNeighbours > 0 {
                    let tolerance = max(5, 0.35 * abs(v))
                    var support = 0
                    for d in -1...1 {
                        guard let rr = geometry.neighbourRay(ray, d) else { continue }
                        for db in -1...1 where !(d == 0 && db == 0) {
                            let b2 = bin + db
                            guard b2 >= 0, b2 < geometry.bins,
                                  let w = moment.encoding.value(moment.plane[rr, b2]), abs(w - v) <= tolerance else { continue }
                            support += 1
                        }
                    }
                    if support < options.minimumSupportingNeighbours { continue }
                }
                let r = geometry.rangeCenter(bin: bin)
                let s = beam.groundDistance(range: r, elevation: sweep.elevation)
                let x = s * sin(a * .pi / 180), y = s * cos(a * .pi / 180)
                guard hypot(x - cx, y - cy) <= radius else { continue }
                let pick = GatePick(ray: ray, bin: bin, velocity: v, azimuth: a, range: r,
                                    position: origin.point(x: x, y: y))
                if v > (best.out?.velocity ?? -.infinity) {
                    if let n = noiseGate(pick) {
                        if v > (noise.out?.gate.velocity ?? -.infinity) { noise.out = n }
                    } else {
                        best.out = pick
                    }
                }
                if v < (best.inb?.velocity ?? .infinity) {
                    if let n = noiseGate(pick) {
                        if v < (noise.inb?.gate.velocity ?? .infinity) { noise.inb = n }
                    } else {
                        best.inb = pick
                    }
                }
            }
        }
        guard let out = best.out, let inb = best.inb, out.velocity > inb.velocity else { return nil }
        var m = measurement(volume: volume, sweepIndex: sweepIndex, quantity: quantity, outbound: out, inbound: inb,
                            geometry: geometry, options: options)
        if let n = noise.out, n.gate.velocity > out.velocity { m.outboundNoise = n }
        if let n = noise.inb, n.gate.velocity < inb.velocity { m.inboundNoise = n }
        return m
    }

    /// Measures between two picked gates (e.g. the user's two clicks): each point snaps to the gate under it.
    public static func measure(volume: RadarVolume, sweepIndex: Int, from a: LatLon, to b: LatLon,
                               options: Options = Options()) -> Measurement? {
        guard volume.sweeps.indices.contains(sweepIndex) else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        guard let (quantity, moment) = velocity(sweep, options) else { return nil }
        let geometry = SweepGeometry(sweep)
        let origin = LatLon(volume.site)
        func pick(_ p: LatLon) -> GatePick? {
            let (s, az) = origin.distanceAndAzimuth(to: p)
            guard let r = options.beam.slantRange(groundDistance: s, elevation: sweep.elevation),
                  let ray = geometry.ray(azimuth: az), let bin = geometry.bin(slantRange: r),
                  let v = moment.encoding.value(moment.plane[ray, bin]) else { return nil }
            let rc = geometry.rangeCenter(bin: bin), a = geometry.azimuthCenter[ray]
            let sc = options.beam.groundDistance(range: rc, elevation: sweep.elevation)
            return GatePick(ray: ray, bin: bin, velocity: v, azimuth: a, range: rc,
                            position: origin.point(x: sc * sin(a * .pi / 180), y: sc * cos(a * .pi / 180)))
        }
        guard let p = pick(a), let q = pick(b) else { return nil }
        let (out, inb) = p.velocity >= q.velocity ? (p, q) : (q, p)
        return measurement(volume: volume, sweepIndex: sweepIndex, quantity: quantity, outbound: out, inbound: inb,
                           geometry: geometry, options: options)
    }

    /// An extreme gate measured against its surroundings (`peakCheck`).
    public struct PeakCheck: Sendable, Hashable {
        /// Median of the valid gates around the gate (m/s).
        public var background: Double
        /// Gate velocity − background (m/s).
        public var deviation: Double
        /// On a dual-PRF sweep: the unfolding-error step (2Vh, 2Vl, 4Vh or 4Vl, signed like the deviation, m/s)
        /// that the deviation matches; nil when none does or the sweep is not dual-PRF.
        public var dualPRFStep: Double?
        /// Valid gates the median was taken over.
        public var gates: Int
    }

    /// Checks an extreme gate against the median of the valid gates within `radius` of it (at least ±4 rays and
    /// ±8 bins; the gate's own 3 × 3 neighbourhood left out). On a dual-PRF sweep an extreme that deviates from
    /// that background by an unfolding step (within max(3 m/s, 0.2·Vl)) cannot be told from a dual-PRF error:
    /// errors the correction misses come in blocks a few rays wide and kilometres long, which pass `find`'s
    /// neighbour support (Kuopio, 28 June 2009 14:50, 2.0°: +33.4 m/s over a +2 m/s background, one 2·Vh step).
    /// A real vortex can deviate by such a step too, so this says "ambiguous", not "wrong": another sweep or
    /// volume decides. Nil when the sweep lacks the quantity or fewer than 12 gates around have a value.
    public static func peakCheck(volume: RadarVolume, sweepIndex: Int, gate: GatePick, quantity: Quantity,
                                 radius: Double = 3000) -> PeakCheck? {
        guard volume.sweeps.indices.contains(sweepIndex) else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        guard let moment = sweep.moments[quantity] else { return nil }
        let geometry = SweepGeometry(sweep)
        guard gate.ray >= 0, gate.ray < geometry.rays, gate.bin >= 0, gate.bin < geometry.bins else { return nil }
        let across = max(gate.range, 100) * geometry.typicalRayWidth * .pi / 180
        let rayRadius = min(geometry.rays / 2, max(4, Int((radius / across).rounded(.up))))
        let binRadius = max(8, Int((radius / geometry.rangeStep).rounded(.up)))
        var values: [Double] = []
        for dr in -rayRadius...rayRadius {
            guard let ray = geometry.neighbourRay(gate.ray, dr) else { continue }
            for db in -binRadius...binRadius where abs(dr) > 1 || abs(db) > 1 {
                let bin = gate.bin + db
                guard bin >= 0, bin < geometry.bins, let v = moment.encoding.value(moment.plane[ray, bin]) else { continue }
                values.append(v)
            }
        }
        guard values.count >= 12 else { return nil }
        values.sort()
        let n = values.count
        let median = n % 2 == 1 ? values[n / 2] : (values[n / 2 - 1] + values[n / 2]) / 2
        let deviation = gate.velocity - median
        var step: Double?
        if let p = DualPRFCorrection.Parameters.from(sweep: sweep, wavelength: volume.wavelength) {
            let tolerance = max(3, 0.2 * p.lowNyquist)
            let steps = [2 * p.highNyquist, 2 * p.lowNyquist, 4 * p.highNyquist, 4 * p.lowNyquist]
            if let s = steps.min(by: { abs(abs(deviation) - $0) < abs(abs(deviation) - $1) }), abs(abs(deviation) - s) <= tolerance {
                step = deviation < 0 ? -s : s
            }
        }
        return PeakCheck(background: median, deviation: deviation, dualPRFStep: step, gates: n)
    }

    static func velocity(_ sweep: Sweep, _ options: Options) -> (Quantity, Moment)? {
        let quantity = options.velocityQuantity ?? VelocityInput.choose(sweep)?.quantity ?? .vradh
        guard let moment = sweep.moments[quantity] else { return nil }
        return (quantity, moment)
    }

    static func measurement(volume: RadarVolume, sweepIndex: Int, quantity: Quantity, outbound out: GatePick,
                            inbound inb: GatePick, geometry: SweepGeometry, options: Options) -> Measurement {
        let sweep = volume.sweeps[sweepIndex]
        let beam = options.beam
        let origin = LatLon(volume.site)
        let po = origin.planeCoordinates(of: out.position), pi = origin.planeCoordinates(of: inb.position)
        let separation = hypot(po.x - pi.x, po.y - pi.y)
        let deltaV = out.velocity - inb.velocity
        let range = (out.range + inb.range) / 2
        let ground = beam.groundDistance(range: range, elevation: sweep.elevation)
        let height = beam.heightAboveAntenna(range: range, elevation: sweep.elevation) + volume.site.height
        let width = options.beamWidth ?? volume.beamWidthH ?? 1
        let across = 2 * range * tan(width / 2 * .pi / 180)
        let rayDelta = abs(Int((SweepGeometry.angleDifference(out.azimuth, inb.azimuth) / geometry.typicalRayWidth)
                                .rounded()))
        let binDelta = abs(out.bin - inb.bin)
        let gateToGate = (rayDelta == 1 && binDelta <= 1) || (rayDelta == 0 && binDelta == 1)
        // Orientation: azimuthal vs radial separation.
        let midAzimuth = atan2((po.x + pi.x) / 2, (po.y + pi.y) / 2)
        let ux = sin(midAzimuth), uy = cos(midAzimuth)             // radial unit vector
        let dx = po.x - pi.x, dy = po.y - pi.y                     // inbound → outbound
        let radial = dx * ux + dy * uy
        let azimuthal = dx * uy - dy * ux                          // clockwise component
        let sense: Sense
        if abs(azimuthal) >= abs(radial) {
            let clockwise = azimuthal > 0
            sense = (clockwise == (volume.site.latitude >= 0)) ? .cyclonic : .anticyclonic
        } else {
            sense = radial < 0 ? .convergent : .divergent
        }
        return Measurement(sweepIndex: sweepIndex, elevation: sweep.elevation, outbound: out, inbound: inb,
                           deltaV: deltaV, rotationalVelocity: deltaV / 2, separation: separation,
                           shear: separation > 0 ? deltaV / separation : .nan, range: range, groundRange: ground,
                           beamHeight: height, beamWidthAcross: across, gateToGate: gateToGate, sense: sense,
                           resolution: across > 0 ? separation / across : .nan, velocityQuantity: quantity)
    }
}

extension SweepGeometry {
    /// a − b wrapped to [−180, 180) degrees.
    @inlinable static func angleDifference(_ a: Double, _ b: Double) -> Double { wrap360(a - b + 180) - 180 }
}
