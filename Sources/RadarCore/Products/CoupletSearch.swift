import Foundation

/// The couplet search of `find_couplets`: the distinct velocity couplets of one sweep whose midpoints lie in a circle.
///
/// Built so that the answer does not depend on the circle: any circle that covers a couplet returns it with the same
/// numbers. There is no grid of search windows. Every gate that is a local velocity maximum (minimum) among the gates
/// that may be extremes is paired with its best partner of each sense, the local minimum (maximum) giving the largest
/// ΔV within the separation limit (also the best one beyond it, broad shear, when asked). A pair is kept when no
/// stronger pair of the same sense shares one of its gates or lies within `mergeDistance`. A pair's fate thus depends
/// only on gates within a fixed distance of it, and those are all read whatever the circle (`find` reads around the
/// circle by that distance).
///
/// A gate may be an extreme when it has a value, at least `minimumSupportingNeighbours` of its 8 neighbours within
/// max(5 m/s, 35 % of its speed) (no isolated spikes or dual-PRF errors) and passes the noise test
/// (`CoupletCaliper.GateEcho.noise`), as in `CoupletCaliper.find`.
///
/// Separation limit (`limit`): a pair is a vortex candidate up to max(3 km, 4 beam widths at its range) apart, or
/// farther (up to 8 km) when its shear ΔV/separation is at least 2.5 m/s per km (2.5 × 10⁻³ s⁻¹): mesocyclone-scale
/// rotation. Wider and weaker pairs are broad, storm-scale shear. Chosen from the manual's cases: every mesocyclone
/// pair rated "higher" at Ahti (21 June 2021) is 2.6–7.5 km apart at 2.9–8.3 m/s/km, while the broad pairs of the Utö
/// waterspout search (18 July 2017) are 6.7–7.3 km apart at 1.0 m/s/km.
public enum CoupletSearch {
    public struct Options: Sendable, Hashable {
        /// nil: dealiased velocity if present, else VRADH.
        public var velocityQuantity: Quantity? = nil
        /// Smallest ΔV of a pair (m/s); Vrot is ΔV/2.
        public var minimumDeltaV: Double = 20
        /// The separation limit (m); nil: automatic (`limit`).
        public var maximumSeparation: Double? = nil
        /// Also return the best pairs beyond the limit (broad shear), up to `broadReach` (or the limit when larger).
        public var includeBroad = false
        public var minimumSupportingNeighbours = 2
        /// The noise test's minimum (`GateEcho.noise`); nil: every gate may be an extreme.
        public var noiseMinimumDBZ: Double? = 20
        /// Pairs whose reflectivity (median of the two extreme gates and the midpoint; no echo counts as none) is below
        /// this are counted apart (`Result.weak`) and do not suppress the others.
        public var minimumDBZ: Double = -.infinity
        /// Midpoints nearer the radar or farther than these are not returned (m).
        public var minimumGroundRange = 5000.0
        public var maximumGroundRange = 250_000.0
        /// Also return the pairs whose midpoints lie this far outside the circle (m; `Pair.inside` false).
        public var margin = 0.0
        public init() {}

        public static let minimumLimit = 3000.0
        public static let beamWidths = 4.0
        /// Shear (s⁻¹) at which a pair wider than the compact limit is still a vortex candidate.
        public static let mesocycloneShear = 0.0025
        /// The widest pair searched (m): mesocyclones and, when asked, broad shear.
        public static let broadReach = 8000.0
        /// A stronger pair of the same sense within this distance (midpoints) absorbs a weaker one (m).
        public static let mergeDistance = 3000.0
        /// A noise gate stronger than an extreme within this distance of it is named (`Measurement.outboundNoise`) (m).
        public static let noiseBeside = 2000.0
    }

    public struct Pair: Sendable {
        public var measurement: CoupletCaliper.Measurement
        public var midpoint: LatLon
        /// Median of the two extreme gates' and the midpoint's reflectivity (dBZ; −∞: no echo; nil: none on the sweep).
        public var reflectivity: Double?
        /// The separation limit at this pair (m): what it may span and still be a vortex candidate.
        public var limit: Double
        /// Beyond the limit: broad shear, not a vortex candidate.
        public var broad: Bool
        /// The midpoint lies within `radius` (false: in the `Options.margin` around it).
        public var inside = true
    }

    public struct Result: Sendable {
        /// Pairs at or above `minimumDBZ` (and with no reflectivity to test), within the limit, then the broad ones.
        public var pairs: [Pair] = []
        /// Distinct pairs within the limit below `minimumDBZ` (midpoints within `radius`).
        public var weak = 0
    }

    /// The automatic separation limit (m) for a pair of ΔV `deltaV` (m/s) where the half-power beam is
    /// `beamWidthAcross` (m) wide: max(3 km, 4 beam widths, ΔV / 2.5 m/s/km up to 8 km).
    public static func limit(deltaV: Double, beamWidthAcross: Double) -> Double {
        max(Options.minimumLimit, Options.beamWidths * beamWidthAcross, min(Options.broadReach, deltaV / Options.mesocycloneShear))
    }

    /// The compact part of the automatic limit: max(3 km, 4 beam widths) (m).
    public static func compactLimit(beamWidthAcross: Double) -> Double {
        max(Options.minimumLimit, Options.beamWidths * beamWidthAcross)
    }

    /// The couplets of sweep `sweepIndex` whose midpoints lie within `radius` (m) of `centre`, and those within
    /// `options.margin` around it (`Pair.inside` false: for continuity and shared gates near the circle's edge).
    public static func find(volume: RadarVolume, sweepIndex: Int, centre: LatLon, radius: Double, options: Options = Options(),
                            echo: CoupletCaliper.GateEchoReader? = nil, isCancelled: (() -> Bool)? = nil) -> Result {
        guard volume.sweeps.indices.contains(sweepIndex) else { return Result() }
        let sweep = volume.sweeps[sweepIndex]
        var caliper = CoupletCaliper.Options()
        caliper.velocityQuantity = options.velocityQuantity
        guard let (quantity, moment) = CoupletCaliper.velocity(sweep, caliper) else { return Result() }
        let geometry = SweepGeometry(sweep)
        guard geometry.rays > 0, geometry.bins > 0 else { return Result() }
        let site = LatLon(volume.site)
        let beam = BeamGeometry.standard
        let width = volume.beamWidthH ?? 1
        let halfWidth = tan(width / 2 * .pi / 180)
        let fixed = options.maximumSeparation
        let reach = fixed.map { options.includeBroad ? max($0, Options.broadReach) : $0 } ?? Options.broadReach
        let c = site.planeCoordinates(of: centre)
        let centreDistance = hypot(c.x, c.y)
        // Endpoints of every pair that can absorb one in the circle (midpoint within the merge distance of it, or a
        // shared gate); their partners lie within `reach` beyond.
        let region = radius + options.margin + max(Options.mergeDistance + reach / 2, 1.5 * reach)
        let outer = region + reach + 2 * geometry.rangeStep

        // The box of gates read: bins by ground distance, rays by azimuth.
        let ground = (0..<geometry.bins).map { beam.groundDistance(range: geometry.rangeCenter(bin: $0), elevation: sweep.elevation) }
        let lowGround = max(0, centreDistance - outer), highGround = centreDistance + outer
        guard let lo = ground.firstIndex(where: { $0 >= lowGround }) else { return Result() }
        let hi = ground.lastIndex(where: { $0 <= highGround }) ?? lo
        guard lo <= hi else { return Result() }
        var boxRays: [Int]
        if centreDistance <= outer || !geometry.isFullCircle {
            boxRays = Array(0..<geometry.rays)
        } else {
            let spread = asin(min(1, outer / centreDistance)) * 180 / .pi + 2 * geometry.typicalRayWidth
            let centreAzimuth = atan2(c.x, c.y) * 180 / .pi
            boxRays = (0..<geometry.rays).filter { abs(SweepGeometry.angleDifference(geometry.azimuthCenter[$0], centreAzimuth)) <= spread }
        }
        guard !boxRays.isEmpty else { return Result() }
        var rayPosition = [Int](repeating: -1, count: geometry.rays)
        for (k, r) in boxRays.enumerated() { rayPosition[r] = k }
        let nb = hi - lo + 1
        let count = boxRays.count * nb
        @inline(__always) func index(_ ray: Int, _ bin: Int) -> Int? {
            guard bin >= lo, bin <= hi else { return nil }
            let p = rayPosition[ray]
            return p < 0 ? nil : p * nb + (bin - lo)
        }
        let sinA = geometry.azimuthCenter.map { sin($0 * .pi / 180) }, cosA = geometry.azimuthCenter.map { cos($0 * .pi / 180) }
        @inline(__always) func x(_ ray: Int, _ bin: Int) -> Double { ground[bin] * sinA[ray] }
        @inline(__always) func y(_ ray: Int, _ bin: Int) -> Double { ground[bin] * cosA[ray] }

        // Velocities, support, the noise test.
        var v = [Double](repeating: .nan, count: count)
        for (k, ray) in boxRays.enumerated() {
            for bin in lo...hi {
                if let value = moment.encoding.value(moment.plane[ray, bin]) { v[k * nb + bin - lo] = value }
            }
        }
        @inline(__always) func value(_ ray: Int, _ bin: Int) -> Double? {
            guard let i = index(ray, bin) else {
                guard bin >= 0, bin < geometry.bins else { return nil }
                return moment.encoding.value(moment.plane[ray, bin])
            }
            let x = v[i]
            return x.isNaN ? nil : x
        }
        // Neighbour support, tested when first asked (0: not tested, 1: supported, 2: not): only the gates near the
        // ones that can be endpoints or partners are.
        var supportState = [UInt8](repeating: 0, count: count)
        func supported(_ ray: Int, _ bin: Int, _ i: Int) -> Bool {
            if supportState[i] == 0 {
                let w = v[i]
                if w.isNaN {
                    supportState[i] = 2
                } else if options.minimumSupportingNeighbours <= 0 {
                    supportState[i] = 1
                } else {
                    let tolerance = max(5, 0.35 * abs(w))
                    var support = 0
                    for d in -1...1 {
                        guard let rr = geometry.neighbourRay(ray, d) else { continue }
                        for db in -1...1 where !(d == 0 && db == 0) {
                            if let u = value(rr, bin + db), abs(u - w) <= tolerance { support += 1 }
                        }
                    }
                    supportState[i] = support >= options.minimumSupportingNeighbours ? 1 : 2
                }
            }
            return supportState[i] == 1
        }
        let gateEcho = GateEchoAccess(volume: volume, sweepIndex: sweepIndex, reader: echo)
        func position(_ ray: Int, _ bin: Int) -> LatLon { site.point(x: x(ray, bin), y: y(ray, bin)) }
        func pick(_ ray: Int, _ bin: Int) -> CoupletCaliper.GatePick {
            CoupletCaliper.GatePick(ray: ray, bin: bin, velocity: v[index(ray, bin)!], azimuth: geometry.azimuthCenter[ray],
                                    range: geometry.rangeCenter(bin: bin), position: position(ray, bin))
        }
        // 0: not tested, 1: passes, 2: noise.
        var noiseState = [UInt8](repeating: 0, count: count)
        func noise(_ ray: Int, _ bin: Int, _ i: Int) -> Bool {
            guard let minimum = options.noiseMinimumDBZ else { return false }
            if noiseState[i] == 0 {
                noiseState[i] = gateEcho.isNoise(ray: ray, bin: bin, minimumDBZ: minimum) { position(ray, bin) } ? 2 : 1
            }
            return noiseState[i] == 2
        }
        func eligible(_ ray: Int, _ bin: Int) -> Bool {
            guard let i = index(ray, bin), supported(ray, bin, i) else { return false }
            return !noise(ray, bin, i)
        }

        // Local extrema among the eligible gates, listed per ray (bins ascending). Only the gates within `outer` of the
        // centre: an endpoint lies within `region` of it and its partner within `reach` of the endpoint, so no gate
        // farther can be either (the box is a polar rectangle around the circle, all rays when it holds the radar).
        var maxima = [[Int]](repeating: [], count: geometry.rays)
        var minima = [[Int]](repeating: [], count: geometry.rays)
        // A gate is a maximum (minimum) when it is eligible and no eligible neighbour is higher (lower). The tests run
        // cheapest first and only while they can change the answer: a neighbour's eligibility only while it could
        // still take the gate's flag, the gate's own noise test only when a flag remains.
        for ray in boxRays {
            for bin in lo...hi where hypot(x(ray, bin) - c.x, y(ray, bin) - c.y) <= outer {
                let i = index(ray, bin)!
                guard supported(ray, bin, i) else { continue }
                let w = v[i]
                var isMax = true, isMin = true
                neighbours: for d in -1...1 {
                    guard let rr = geometry.neighbourRay(ray, d) else { continue }
                    for db in -1...1 where !(d == 0 && db == 0) {
                        guard let u = index(rr, bin + db).map({ v[$0] }), !u.isNaN, u > w || u < w else { continue }
                        if u > w ? !isMax : !isMin { continue }
                        guard eligible(rr, bin + db) else { continue }
                        if u > w { isMax = false } else { isMin = false }
                        if !isMax && !isMin { break neighbours }
                    }
                }
                guard isMax || isMin, !noise(ray, bin, i) else { continue }
                if isMax { maxima[ray].append(bin) }
                if isMin { minima[ray].append(bin) }
            }
        }
        if isCancelled?() == true { return Result() }

        // The best partner of each sense of every endpoint within the region: within the limit (class 0), beyond it (1).
        struct Best {
            var partner = -1
            var deltaV = -Double.infinity
            var separation = Double.infinity
            var id = Int.max
        }
        struct Candidate: Hashable {
            var outbound: Int   // box index
            var inbound: Int
        }
        var candidates = Set<Candidate>()
        let classes = options.includeBroad ? 2 : 1
        let rayWidth = geometry.typicalRayWidth * .pi / 180
        func sense(_ ox: Double, _ oy: Double, _ ix: Double, _ iy: Double) -> Int {
            let midAzimuth = atan2((ox + ix) / 2, (oy + iy) / 2)
            let ux = sin(midAzimuth), uy = cos(midAzimuth)
            let dx = ox - ix, dy = oy - iy
            let radial = dx * ux + dy * uy, azimuthal = dx * uy - dy * ux
            if abs(azimuthal) >= abs(radial) { return azimuthal > 0 ? 0 : 1 }   // clockwise / anticlockwise
            return radial < 0 ? 2 : 3                                          // convergent / divergent
        }
        /// The separation limit of a pair of ΔV `deltaV` whose gates' slant ranges average `slant` (the beam width is
        /// taken there). The one definition: the pairing, the `within` class and `Pair.limit` all use it.
        func pairLimit(deltaV: Double, slant: Double) -> Double {
            fixed ?? limit(deltaV: deltaV, beamWidthAcross: 2 * slant * halfWidth)
        }
        func inLimit(deltaV: Double, separation: Double, slant: Double) -> Bool {
            separation <= pairLimit(deltaV: deltaV, slant: slant)
        }
        // The extrema of each kind flattened by ray (bins ascending), with their values, positions and box indices,
        // and per block of 8 entries the value nearest a partner's (the minimum of minima, the maximum of maxima): a
        // block whose nearest value is not ΔV away from the endpoint's holds no partner and is skipped whole.
        struct Extrema {
            var start: [Int] = []
            var bin: [Int] = []
            var value: [Double] = []
            var px: [Double] = []
            var py: [Double] = []
            var box: [Int] = []
            var block: [Double] = []
            /// Per ray and per group of 8 rays, per 16 bins: the value nearest a partner's (±∞: none).
            var rayCells: [Double] = []
            var groupCells: [Double] = []
        }
        let binBlocks = (geometry.bins + 15) / 16
        let rayGroups = (geometry.rays + 7) / 8
        func flatten(_ lists: [[Int]], minimum: Bool) -> Extrema {
            var e = Extrema()
            e.start.reserveCapacity(lists.count + 1)
            for (ray, list) in lists.enumerated() {
                e.start.append(e.bin.count)
                for bin in list {
                    let i = index(ray, bin)!
                    e.bin.append(bin); e.value.append(v[i]); e.px.append(x(ray, bin)); e.py.append(y(ray, bin)); e.box.append(i)
                }
            }
            e.start.append(e.bin.count)
            e.block = stride(from: 0, to: e.value.count, by: 8).map { k in
                let slice = e.value[k..<min(k + 8, e.value.count)]
                return minimum ? slice.min()! : slice.max()!
            }
            let none = minimum ? Double.infinity : -Double.infinity
            e.rayCells = [Double](repeating: none, count: geometry.rays * binBlocks)
            e.groupCells = [Double](repeating: none, count: rayGroups * binBlocks)
            for ray in 0..<geometry.rays {
                for k in e.start[ray]..<e.start[ray + 1] {
                    let cell = ray * binBlocks + e.bin[k] >> 4, group = (ray >> 3) * binBlocks + e.bin[k] >> 4
                    e.rayCells[cell] = minimum ? min(e.rayCells[cell], e.value[k]) : max(e.rayCells[cell], e.value[k])
                    e.groupCells[group] = minimum ? min(e.groupCells[group], e.value[k]) : max(e.groupCells[group], e.value[k])
                }
            }
            return e
        }
        let flatMaxima = flatten(maxima, minimum: false), flatMinima = flatten(minima, minimum: true)
        let rangeCentre = (0..<geometry.bins).map { geometry.rangeCenter(bin: $0) }
        let binReach = Int((reach / geometry.rangeStep).rounded(.up)) + 1
        var best = [Best](repeating: Best(), count: 4 * classes)
        // Per endpoint (`stamp`): whether a group of 8 rays holds no partner over the endpoint's bins.
        var groupStamp = [Int](repeating: -1, count: rayGroups), groupEmpty = [Bool](repeating: false, count: rayGroups)
        var stamp = 0
        for (side, lists) in [(0, maxima), (1, minima)] {
            let others = side == 0 ? flatMinima : flatMaxima
            for ray in boxRays {
                if isCancelled?() == true { return Result() }
                for bin in lists[ray] {
                    let ex = x(ray, bin), ey = y(ray, bin)
                    guard hypot(ex - c.x, ey - c.y) <= region else { continue }
                    let ve = v[index(ray, bin)!]
                    for k in best.indices { best[k] = Best() }
                    let rayReach = min(geometry.rays / 2, Int((reach / max(ground[bin], 100) / rayWidth).rounded(.up)) + 1)
                    let bLo = bin - binReach, bHi = bin + binReach
                    // A cell (a ray or 8 rays, 16 bins) whose nearest value is not ΔV away from the endpoint's holds no
                    // partner (ΔV is monotonic in the partner's value); a ray or group whose cells over bLo...bHi all
                    // fail is skipped.
                    let cellLo = max(0, bLo) >> 4, cellHi = min(geometry.bins - 1, bHi) >> 4
                    func noPartner(_ cells: [Double], _ row: Int) -> Bool {
                        guard cellLo <= cellHi else { return true }
                        for cell in cellLo...cellHi {
                            let nearest = cells[row * binBlocks + cell]
                            if (side == 0 ? ve - nearest : nearest - ve) >= options.minimumDeltaV { return false }
                        }
                        return true
                    }
                    stamp += 1
                    for d in -rayReach...rayReach {
                        guard let rr = geometry.neighbourRay(ray, d) else { continue }
                        let g = rr >> 3
                        if groupStamp[g] != stamp {
                            groupStamp[g] = stamp
                            groupEmpty[g] = noPartner(others.groupCells, g)
                        }
                        if groupEmpty[g] || noPartner(others.rayCells, rr) { continue }
                        let end = others.start[rr + 1]
                        // First bin ≥ bLo.
                        var a = others.start[rr], b = end
                        guard a < b else { continue }
                        while a < b { let m = (a + b) / 2; if others.bin[m] < bLo { a = m + 1 } else { b = m } }
                        var k = a
                        while k < end, others.bin[k] <= bHi {
                            // A whole block too near the endpoint's value: none of it is a partner (ΔV is monotonic).
                            if k & 7 == 0 {
                                let nearest = others.block[k >> 3]
                                if (side == 0 ? ve - nearest : nearest - ve) < options.minimumDeltaV {
                                    k += 8
                                    continue
                                }
                            }
                            let j = k
                            k += 1
                            let vp = others.value[j]
                            let deltaV = side == 0 ? ve - vp : vp - ve
                            guard deltaV >= options.minimumDeltaV else { continue }
                            let px = others.px[j], py = others.py[j]
                            let separation = hypot(px - ex, py - ey)
                            guard separation <= reach else { continue }
                            let pb = others.bin[j]
                            let slant = (rangeCentre[bin] + rangeCentre[pb]) / 2
                            let within = inLimit(deltaV: deltaV, separation: separation, slant: slant)
                            guard within || classes == 2 else { continue }
                            let (ox, oy, ix, iy) = side == 0 ? (ex, ey, px, py) : (px, py, ex, ey)
                            let slot = (within ? 0 : 4) + sense(ox, oy, ix, iy)
                            let id = rr * geometry.bins + pb
                            let current = best[slot]
                            if deltaV > current.deltaV || (deltaV == current.deltaV && (separation < current.separation
                                || (separation == current.separation && id < current.id))) {
                                best[slot] = Best(partner: others.box[j], deltaV: deltaV, separation: separation, id: id)
                            }
                        }
                    }
                    let me = index(ray, bin)!
                    for b in best where b.partner >= 0 {
                        candidates.insert(side == 0 ? Candidate(outbound: me, inbound: b.partner) : Candidate(outbound: b.partner, inbound: me))
                    }
                }
            }
        }

        // The candidates measured, with their echo and class.
        struct Measured {
            var outbound: (ray: Int, bin: Int)
            var inbound: (ray: Int, bin: Int)
            var outIndex: Int
            var inIndex: Int
            var outID: Int
            var inID: Int
            var deltaV: Double
            var separation: Double
            var mid: (x: Double, y: Double)
            var sense: Int
            /// The separation limit (`pairLimit`) and whether the pair is within it.
            var limit: Double
            var within: Bool
            var reflectivity: Double?
        }
        let dbzMoment = sweep.moments[.dbzh] ?? sweep.moments[.th]
        func z(_ ray: Int?, _ bin: Int?) -> Double {
            guard let dbzMoment, let ray, let bin, ray < dbzMoment.plane.rays, bin >= 0, bin < dbzMoment.plane.bins else { return -.infinity }
            return dbzMoment.encoding.value(dbzMoment.plane[ray, bin]) ?? -.infinity
        }
        func rayBin(_ i: Int) -> (ray: Int, bin: Int) { (boxRays[i / nb], lo + i % nb) }
        /// A gate's id independent of the box (ties are broken by it, the same whatever the circle).
        func gateID(_ i: Int) -> Int { let g = rayBin(i); return g.ray * geometry.bins + g.bin }
        var measured: [Measured] = candidates.map { cand in
            let o = rayBin(cand.outbound), i = rayBin(cand.inbound)
            let ox = x(o.ray, o.bin), oy = y(o.ray, o.bin), ix = x(i.ray, i.bin), iy = y(i.ray, i.bin)
            let deltaV = v[cand.outbound] - v[cand.inbound]
            let separation = hypot(ox - ix, oy - iy)
            // The mean slant range of the two gate centres (`CoupletCaliper.Measurement.range` is the same).
            let slant = (geometry.rangeCenter(bin: o.bin) + geometry.rangeCenter(bin: i.bin)) / 2
            let limit = pairLimit(deltaV: deltaV, slant: slant)
            let mid = ((ox + ix) / 2, (oy + iy) / 2)
            var reflectivity: Double?
            if dbzMoment != nil {
                let midGround = hypot(mid.0, mid.1)
                let midRay = geometry.ray(azimuth: SweepGeometry.wrap360(atan2(mid.0, mid.1) * 180 / .pi))
                let midBin = beam.slantRange(groundDistance: midGround, elevation: sweep.elevation).flatMap { geometry.bin(slantRange: $0) }
                let values = [z(o.ray, o.bin), z(i.ray, i.bin), z(midRay, midBin)].sorted()
                reflectivity = values[1]
            }
            return Measured(outbound: o, inbound: i, outIndex: cand.outbound, inIndex: cand.inbound, outID: gateID(cand.outbound),
                            inID: gateID(cand.inbound), deltaV: deltaV,
                            separation: separation, mid: mid, sense: sense(ox, oy, ix, iy),
                            limit: limit, within: separation <= limit, reflectivity: reflectivity)
        }
        // Strongest first; ties: the narrower, then by gate.
        measured.sort {
            if $0.deltaV != $1.deltaV { return $0.deltaV > $1.deltaV }
            if $0.separation != $1.separation { return $0.separation < $1.separation }
            if $0.outID != $1.outID { return $0.outID < $1.outID }
            return $0.inID < $1.inID
        }
        let strong = { (m: Measured) in m.reflectivity.map { $0 >= options.minimumDBZ } ?? true }

        // A pair is kept unless a stronger pair of its sense and echo group (one within the limit, for a pair within it)
        // shares a gate with it or lies within the merge distance. Local, so the same wherever the circle is.
        let cell = Options.mergeDistance
        struct Key: Hashable { var gx: Int; var gy: Int }
        var grid: [Key: [Int]] = [:]
        var byGate: [Int: [Int]] = [:]
        for (k, m) in measured.enumerated() {
            grid[Key(gx: Int((m.mid.x / cell).rounded(.down)), gy: Int((m.mid.y / cell).rounded(.down))), default: []].append(k)
            byGate[m.outIndex, default: []].append(k)
            byGate[m.inIndex, default: []].append(k)
        }
        func suppressed(_ k: Int) -> Bool {
            let m = measured[k]
            let group = strong(m)
            func absorbs(_ j: Int) -> Bool {
                guard j < k else { return false }   // sorted: only earlier ones are stronger
                let o = measured[j]
                return o.sense == m.sense && strong(o) == group && (o.within || !m.within)
            }
            for j in (byGate[m.outIndex] ?? []) + (byGate[m.inIndex] ?? []) where absorbs(j) {
                let o = measured[j]
                if o.outIndex == m.outIndex || o.inIndex == m.inIndex { return true }
            }
            let gx = Int((m.mid.x / cell).rounded(.down)), gy = Int((m.mid.y / cell).rounded(.down))
            for dx in -1...1 {
                for dy in -1...1 {
                    for j in grid[Key(gx: gx + dx, gy: gy + dy)] ?? [] where absorbs(j) {
                        let o = measured[j]
                        if hypot(o.mid.x - m.mid.x, o.mid.y - m.mid.y) < Options.mergeDistance { return true }
                    }
                }
            }
            return false
        }

        /// The strongest gate beyond `velocity` (above for the outbound extreme, below for the inbound one) within
        /// `noiseBeside` of the gate that has neighbour support but fails the noise test.
        func noiseBeside(_ gate: (ray: Int, bin: Int), beyond velocity: Double, outbound: Bool) -> CoupletCaliper.NoiseGate? {
            guard let minimum = options.noiseMinimumDBZ else { return nil }
            let gx = x(gate.ray, gate.bin), gy = y(gate.ray, gate.bin)
            let rayReach = min(geometry.rays / 2, Int((Options.noiseBeside / max(ground[gate.bin], 100) / rayWidth).rounded(.up)) + 1)
            let binReach = Int((Options.noiseBeside / geometry.rangeStep).rounded(.up)) + 1
            var best: (ray: Int, bin: Int, v: Double)?
            for d in -rayReach...rayReach {
                guard let rr = geometry.neighbourRay(gate.ray, d) else { continue }
                for bin in (gate.bin - binReach)...(gate.bin + binReach) {
                    guard let i = index(rr, bin), supported(rr, bin, i) else { continue }
                    let w = v[i]
                    guard outbound ? w > max(velocity, best?.v ?? -.infinity) : w < min(velocity, best?.v ?? .infinity) else { continue }
                    guard hypot(x(rr, bin) - gx, y(rr, bin) - gy) <= Options.noiseBeside, noise(rr, bin, i) else { continue }
                    best = (rr, bin, w)
                }
            }
            guard let best else { return nil }
            let p = pick(best.ray, best.bin)
            let e = gateEcho.echo(ray: best.ray, bin: best.bin) { p.position }
            return e.noise(minimumDBZ: minimum).map { CoupletCaliper.NoiseGate(gate: p, echo: e, reason: $0) }
        }

        var result = Result()
        var broad: [Pair] = []
        for (k, m) in measured.enumerated() {
            let fromCentre = hypot(m.mid.x - c.x, m.mid.y - c.y)
            guard fromCentre <= radius + options.margin else { continue }
            let midGround = hypot(m.mid.x, m.mid.y)
            guard midGround >= options.minimumGroundRange, midGround <= options.maximumGroundRange, !suppressed(k) else { continue }
            guard strong(m) else {
                if m.within, fromCentre <= radius { result.weak += 1 }
                continue
            }
            let out = pick(m.outbound.ray, m.outbound.bin), inb = pick(m.inbound.ray, m.inbound.bin)
            var measurement = CoupletCaliper.measurement(volume: volume, sweepIndex: sweepIndex, quantity: quantity, outbound: out,
                                                         inbound: inb, geometry: geometry, options: caliper)
            // The strongest noise gates beside the extremes that the noise test left out.
            if options.noiseMinimumDBZ != nil {
                measurement.outboundNoise = noiseBeside(m.outbound, beyond: out.velocity, outbound: true)
                measurement.inboundNoise = noiseBeside(m.inbound, beyond: inb.velocity, outbound: false)
            }
            let pair = Pair(measurement: measurement, midpoint: site.point(x: m.mid.x, y: m.mid.y), reflectivity: m.reflectivity,
                            limit: m.limit, broad: !m.within, inside: fromCentre <= radius)
            if m.within { result.pairs.append(pair) } else { broad.append(pair) }
        }
        result.pairs += broad
        return result

    }
}

/// A gate's `GateEcho`: read from the sweep's own planes when it carries reflectivity, RHOHV and SQI or has no
/// same-elevation companion (what `GateEchoReader` reads then), else through the reader.
struct GateEchoAccess {
    let dbz: Moment?
    let th: Moment?
    let rhohv: Moment?
    let sqi: Moment?
    let direct: Bool
    let reader: CoupletCaliper.GateEchoReader

    init(volume: RadarVolume, sweepIndex s: Int, reader: CoupletCaliper.GateEchoReader?) {
        let sweep = volume.sweeps[s]
        dbz = sweep.moments[.dbzh]
        th = sweep.moments[.th]
        rhohv = sweep.moments[.rhohv]
        sqi = sweep.moments[.sqih]
        let r = reader ?? CoupletCaliper.GateEchoReader(volume: volume, sweepIndex: s, sameElevation: 0.1)
        self.reader = r
        direct = r.others.isEmpty || ((dbz != nil || th != nil) && rhohv != nil && sqi != nil)
    }

    /// `echo(ray:bin:position:).isNoise(minimumDBZ:)`, reading only what the test needs.
    func isNoise(ray: Int, bin: Int, minimumDBZ: Double, position: () -> LatLon) -> Bool {
        guard direct else { return reader.isNoise(ray: ray, bin: bin, minimumDBZ: minimumDBZ, position: position) }
        func read(_ moments: [Moment?], noEcho: Double?) -> Double? {
            let present = moments.compactMap { $0 }
            guard !present.isEmpty else { return nil }
            for m in present where ray < m.plane.rays && bin < m.plane.bins {
                let code = m.plane[ray, bin]
                if let value = m.encoding.value(code) { return value }
                if code == MomentEncoding.undetectCode { return noEcho }
            }
            return nil
        }
        return CoupletCaliper.GateEcho.isNoise(minimumDBZ: minimumDBZ, dbz: { read([dbz, th], noEcho: -.infinity) },
                                               rhohv: { read([rhohv], noEcho: nil) }, sqi: { read([sqi], noEcho: nil) })
    }

    func echo(ray: Int, bin: Int, position: () -> LatLon) -> CoupletCaliper.GateEcho {
        guard direct else {
            return reader.echo(at: CoupletCaliper.GatePick(ray: ray, bin: bin, velocity: 0, azimuth: 0, range: 0, position: position()))
        }
        func read(_ moments: [Moment?], noEcho: Double?) -> Double? {
            let present = moments.compactMap { $0 }
            guard !present.isEmpty else { return nil }
            for m in present where ray < m.plane.rays && bin < m.plane.bins {
                let code = m.plane[ray, bin]
                if let value = m.encoding.value(code) { return value }
                if code == MomentEncoding.undetectCode { return noEcho }
            }
            return nil
        }
        return CoupletCaliper.GateEcho(dbz: read([dbz, th], noEcho: -.infinity), rhohv: read([rhohv], noEcho: nil), sqi: read([sqi], noEcho: nil))
    }
}
