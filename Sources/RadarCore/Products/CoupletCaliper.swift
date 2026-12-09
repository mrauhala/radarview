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
        public init() {}
    }

    /// Finds the extreme outbound and inbound gates within `searchRadius` of `centre` on sweep `sweepIndex`.
    /// Nil when the sweep lacks velocity or the area holds no valid gate of each sign.
    public static func find(volume: RadarVolume, sweepIndex: Int, centre: LatLon,
                            options: Options = Options()) -> Measurement? {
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
        let centreBin = Int(((centreRange - geometry.rangeStart) / geometry.rangeStep).rounded(.down))
        var best: (out: GatePick?, inb: GatePick?) = (nil, nil)
        for dr in -rayRadius...rayRadius {
            guard let ray = geometry.neighbourRay(centreRay, dr) else { continue }
            let a = geometry.azimuthCenter[ray]
            for bin in max(0, centreBin - binRadius)...min(geometry.bins - 1, centreBin + binRadius) {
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
                if v > (best.out?.velocity ?? -.infinity) { best.out = pick }
                if v < (best.inb?.velocity ?? .infinity) { best.inb = pick }
            }
        }
        guard let out = best.out, let inb = best.inb, out.velocity > inb.velocity else { return nil }
        return measurement(volume: volume, sweepIndex: sweepIndex, quantity: quantity, outbound: out, inbound: inb,
                           geometry: geometry, options: options)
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
