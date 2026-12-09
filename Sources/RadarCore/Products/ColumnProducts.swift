import Foundation

/// A regular ground grid around the radar in azimuthal-equidistant plane coordinates (x east, y north,
/// metres from the radar), the projection the renderer uses. Point index = `row · nx + column`; row 0 is the
/// southern edge (y grows with the row), column 0 the western edge.
public struct GroundGrid: Sendable, Hashable {
    public var spacing: Double
    public var nx: Int
    public var ny: Int
    /// Plane coordinates of the centre of point (0, 0).
    public var originX: Double
    public var originY: Double

    public init(spacing: Double, nx: Int, ny: Int, originX: Double, originY: Double) {
        self.spacing = spacing
        self.nx = nx
        self.ny = ny
        self.originX = originX
        self.originY = originY
    }

    /// A square grid centred on the radar reaching `halfExtent` metres in each direction.
    public init(spacing: Double, halfExtent: Double) {
        let n = max(1, Int((2 * halfExtent / spacing).rounded()))
        self.init(spacing: spacing, nx: n, ny: n, originX: -Double(n - 1) / 2 * spacing,
                  originY: -Double(n - 1) / 2 * spacing)
    }

    /// The grid covering a plane rectangle (metres from the radar).
    public init(spacing: Double, x: ClosedRange<Double>, y: ClosedRange<Double>) {
        let nx = max(1, Int(((x.upperBound - x.lowerBound) / spacing).rounded(.up)) + 1)
        let ny = max(1, Int(((y.upperBound - y.lowerBound) / spacing).rounded(.up)) + 1)
        self.init(spacing: spacing, nx: nx, ny: ny, originX: x.lowerBound, originY: y.lowerBound)
    }

    public var count: Int { nx * ny }
    @inlinable public func x(column: Int) -> Double { originX + Double(column) * spacing }
    @inlinable public func y(row: Int) -> Double { originY + Double(row) * spacing }

    /// The point nearest to plane coordinates (x, y), or nil outside the grid.
    public func index(x: Double, y: Double) -> Int? {
        let c = Int(((x - originX) / spacing).rounded()), r = Int(((y - originY) / spacing).rounded())
        guard c >= 0, c < nx, r >= 0, r < ny else { return nil }
        return r * nx + c
    }
}

/// Column products on a ground grid computed directly from the polar sweeps with exact beam geometry (CPU
/// reference; the GPU renders its own with the same rules, `VolumePlan.metal`):
///
/// - **Which sweeps.** `ElevationGroups`: birdbath (|el| ≥ 80°) excluded; duplicated elevations resolved per
///   point by the finest-gated sweep that reaches it (the renderer's `VolumeSweepTable` rule).
/// - For every grid point and elevation group: the gate above the point (slant range from the 4/3-earth beam
///   model at that ground distance; ray from the azimuth) and the beam heights there (centre, and the top and
///   bottom of the half-power beam). Heights are metres above mean sea level (antenna height added).
/// - **Echo top** (threshold T): from the highest group down, the first gate with Z ≥ T that passes the
///   renderer's guards (`echoTopRequiresSupport`: a neighbour along the ray, ±1 gate, also ≥ T, so a single-gate
///   point target — an aircraft, a ship, a mast — never sets a top; `echoTopCeiling`: the beam top at most 20 km
///   MSL); a rejected gate is skipped and the search continues downward. `top` is that beam's
///   *top* edge height (`EchoTopReference.beamTop`, as the GPU) or centre; `upperBound` is the centre height
///   of the next covering sweep above (where Z < T was measured), NaN when there is none ("open": the echo may
///   extend above the highest sweep, or the cone of silence). `interpolated` follows Lakshmanan et al. 2013
///   (Wea. Forecasting 28, 481–488): linear in height between the two beam centres to where Z crosses T
///   (undetect above counts as `undetectFloor`); the beam centre where no tilt above brackets it. A gate above
///   that reaches T but was not accepted (no supporting neighbour along the ray) takes its neighbours' larger
///   value. With FMI's 5° → 9° gap (4 km at 55 km) the interpolated top can lie kilometres above the beam top of
///   the highest accepted gate: Kuopio 14:55, 52.5 dBZ at 5.3 km and 44 dBZ at 9.2 km put 45 dBZ at 8.7 km
///   while the beam-top ET45 is 5.7 km.
/// - **VIL** (Greene & Clark 1972, Mon. Wea. Rev. 100, 548–552): Σ 3.44·10⁻⁶ · ((Zᵢ + Zᵢ₊₁)/2)^(4/7) · Δh over
///   consecutive covering sweeps (Z linear, mm⁶ m⁻³, capped at `vilCap` dBZ — 56 dBZ as the NWS, against hail
///   contamination), kg m⁻². Undetect counts as Z = 0; nodata breaks the chain; nothing is extrapolated below
///   the lowest or above the highest beam.
/// - **VIL density** (Amburn & Wolf 1997, WAF 12, 473–478): VIL / echo-top(18 dBZ) × 1000, g m⁻³ (echo top
///   in m above MSL, the *interpolated* top whatever `echoTopReference` says: `hailEchoTopReference`).
///   Amburn & Wolf's 3.5 g m⁻³ large-hail guide is US-derived.
/// - **Column maximum** of Z and the beam-centre height where it occurs.
/// - **POH** (Waldvogel et al. 1979; Holleman 2001, KNMI WR-2001-01): 0.319 + 0.133 · (H45 − H0) in km,
///   clipped to [0, 1]; H45 = 45 dBZ echo top (the interpolated top, `hailEchoTopReference`: the beam top
///   adds half a beam width — over 1 km at 100 km — and so tens of per cent of POH), H0 = freezing level (m MSL, from NWP or a sounding, or
///   `FreezingLevel.level(user:estimate:)`: a user value, else a confident bright-band estimate; nil leaves POH
///   undefined). The relation is from Swiss/Dutch data; local verification is advised.
///
/// **Limitations to show:** tops step with the elevation gaps and are too high at long range (beam width) and
/// too low near the radar (cone of silence); VIL depends on which sweeps exist (FMI's volume types differ), so
/// compare like with like (`Options.sweeps` from `CellTracker.commonSweeps`); C-band attenuation lowers everything behind intense cores.
public enum ColumnProducts {
    /// The height an echo-top gate gives the `top` field (the displayed echo top). POH and VIL density do not
    /// use it: they take the interpolated top (`hailEchoTopReference`).
    public enum EchoTopReference: String, Sendable, Hashable, Codable {
        /// Top edge of the half-power beam (the GPU echo top).
        case beamTop
        /// Beam centre.
        case beamCentre

        /// "beam top", "beam centre": for captions.
        public var title: String {
            switch self {
            case .beamTop: "beam top"
            case .beamCentre: "beam centre"
            }
        }
    }

    /// The echo top POH (45 dBZ) and VIL density (18 dBZ) are computed from, for captions and tool results.
    public static let hailEchoTopReference =
        "echo top interpolated between the bracketing tilts (Lakshmanan et al. 2013); beam centre where no tilt is above"
    /// Short form of `hailEchoTopReference`.
    public static let hailEchoTopReferenceShort = "interpolated echo top"


    public struct Options: Sendable, Hashable {
        public var quantity: Quantity = .dbzh
        public var echoTopThresholds: [Double] = [18, 45]
        /// Height of the `top` field only (POH and VIL density use `interpolated`).
        public var echoTopReference: EchoTopReference = .beamTop
        /// An echo-top gate needs a neighbour along the ray (±1 gate) at or above the threshold (the GPU rule,
        /// `VolumeSamplerReference.echoTopSupported`).
        public var echoTopRequiresSupport: Bool = true
        /// Echo-top gates whose beam top is above this height (m MSL) are skipped (GPU: 20 km); nil = no ceiling.
        public var echoTopCeiling: Double? = 20_000
        /// Value of an undetect gate above the top for the interpolated echo top (dBZ).
        public var undetectFloor: Double = 0
        /// VIL reflectivity cap (dBZ); nil = no cap.
        public var vilCap: Double? = 56
        /// Freezing level (m above MSL) for POH; nil = no POH.
        public var freezingLevel: Double? = nil
        /// Full half-power beam width (degrees); nil = the volume's vertical width, else horizontal, else 1°.
        public var beamWidth: Double? = nil
        /// Only these sweep indices (e.g. the elevations common to every volume of a loop); nil = all.
        public var sweeps: Set<Int>? = nil
        public var beam: BeamGeometry = .standard

        public init() {}
    }

    /// Echo-top field for one threshold. Heights in m above MSL; NaN where there is no echo ≥ threshold.
    public struct EchoTopField: Sendable {
        public var threshold: Double
        public var top: [Float]
        public var interpolated: [Float]
        /// Centre height of the next covering sweep above; NaN = open (nothing measured above).
        public var upperBound: [Float]
    }

    public struct Result: Sendable {
        public var grid: GroundGrid
        /// At least one sweep reaches the point.
        public var covered: [Bool]
        public var echoTops: [EchoTopField]
        /// kg m⁻²; NaN outside coverage or with only nodata; 0 where nothing was detected.
        public var vil: [Float]
        /// g m⁻³ (from the interpolated 18 dBZ top); NaN where there is no 18 dBZ echo top or no VIL.
        public var vilDensity: [Float]
        /// dBZ and m above MSL; NaN where nothing was detected.
        public var columnMax: [Float]
        public var columnMaxHeight: [Float]
        /// 0…1 (from the interpolated 45 dBZ top), nil when no freezing level was given; NaN outside coverage.
        public var probabilityOfHail: [Float]?
        /// Sweep indices that took part, and their elevations (degrees, ascending).
        public var sweepIndices: [Int]
        public var elevations: [Double]
        public var milliseconds: Double

        public func echoTop(threshold: Double) -> EchoTopField? { echoTops.first { abs($0.threshold - threshold) < 1e-9 } }
    }

    /// Computes all column products for `volume` on `grid`.
    public static func compute(volume: RadarVolume, grid: GroundGrid, options: Options = Options()) throws -> Result {
        let start = ContinuousClock.now
        let plan = try ColumnPlan(volume: volume, grid: grid, quantity: options.quantity, beamWidth: options.beamWidth,
                                  sweeps: options.sweeps, beam: options.beam)
        var result = plan.evaluate(volume: volume, options: options)
        let elapsed = ContinuousClock.now - start
        result.milliseconds = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3
        return result
    }
}

/// Beam geometry of the sweeps that take part in column products: elevation groups, per-member sweep geometry,
/// and tables of slant range and beam heights against ground distance. Independent of any grid; reusable for
/// every grid over the same volume (and for later volumes with the same scan geometry).
public struct ColumnGeometry: Sendable {
    public let quantity: Quantity
    public let groups: ElevationGroups
    /// Sweep indices of the members (all groups, in group order then preference order).
    public let memberSweeps: [Int]
    public let beamWidth: Double
    public let antennaHeight: Double
    public let beam: BeamGeometry
    let members: [ElevationGroups.Member]
    let memberGroup: [Int]
    let geometries: [SweepGeometry]
    let groupCount: Int
    /// Per member, flattened `member · tableCount + k`, sampled every `tableStep` m of ground distance:
    /// slant range, beam-centre height and half-power top height above the antenna.
    let rangeTable: [Float]
    let centreTable: [Float]
    let topTable: [Float]
    let tableCount: Int
    let tableStep: Double

    public init(volume: RadarVolume, quantity: Quantity = .dbzh, beamWidth: Double? = nil, sweeps: Set<Int>? = nil,
                beam: BeamGeometry = .standard) throws {
        var selected = volume
        if let sweeps {
            for i in selected.sweeps.indices where !sweeps.contains(i) { selected.sweeps[i].moments[quantity] = nil }
        }
        let groups = ElevationGroups(volume: selected, quantity: quantity)
        guard !groups.groups.isEmpty else { throw ProductError.noUsableSweeps("no sweep carries \(quantity.name)") }
        guard groups.groups.flatMap({ $0 }).count < 255 else { throw ProductError.invalidParameter("too many sweeps") }
        self.quantity = quantity
        self.groups = groups
        self.beam = beam
        self.beamWidth = beamWidth ?? volume.beamWidthV ?? volume.beamWidthH ?? 1
        antennaHeight = volume.site.height
        members = groups.groups.flatMap { $0 }
        memberGroup = groups.groups.enumerated().flatMap { g, list in list.map { _ in g } }
        memberSweeps = members.map(\.sweepIndex)
        geometries = members.map { SweepGeometry(volume.sweeps[$0.sweepIndex]) }
        groupCount = groups.groups.count

        // h(s) and r(s) are smooth: linear interpolation at 100 m steps is exact to a fraction of a millimetre.
        let maxGround = (members.map(\.maxRange).max() ?? 0) * 1.02 + 1000
        let step = 100.0
        let n = Int(maxGround / step) + 2
        tableStep = step
        tableCount = n
        let half = self.beamWidth / 2
        let list = members
        let tables = ConcurrentSlots<([Float], [Float], [Float])>(count: list.count)
        parallelFor(list.count) { mi in
            let m = list[mi]
            var r = [Float](repeating: .nan, count: n), c = r, t = r
            for k in 0..<n {
                let s = Double(k) * step
                if let slant = beam.slantRange(groundDistance: s, elevation: m.elevation) {
                    r[k] = Float(slant)
                    c[k] = Float(beam.heightAboveAntenna(range: slant, elevation: m.elevation))
                }
                if let slant = beam.slantRange(groundDistance: s, elevation: m.elevation + half) {
                    t[k] = Float(beam.heightAboveAntenna(range: slant, elevation: m.elevation + half))
                }
            }
            tables.set(mi, (r, c, t))
        }
        let built = tables.values()
        rangeTable = built.flatMap(\.0)
        centreTable = built.flatMap(\.1)
        topTable = built.flatMap(\.2)
    }

    @inline(__always) func lookup(_ table: [Float], member m: Int, ground s: Double) -> Float {
        let t = s / tableStep
        let k = Int(t)
        guard k >= 0, k + 1 < tableCount else { return .nan }
        let f = Float(t - Double(k))
        let base = m * tableCount
        return table[base + k] + f * (table[base + k + 1] - table[base + k])
    }

    /// Beam-centre height above MSL of member `m` above ground distance `s`.
    func centreHeight(member m: Int, ground s: Double) -> Double {
        Double(lookup(centreTable, member: m, ground: s)) + antennaHeight
    }
}

/// The precomputed mapping grid point × elevation group → gate (and beam heights), reusable for every product
/// and threshold, and for further volumes with the same scan geometry.
public struct ColumnPlan: Sendable {
    public let grid: GroundGrid
    public let geometry: ColumnGeometry
    public var quantity: Quantity { geometry.quantity }
    public var memberSweeps: [Int] { geometry.memberSweeps }
    var groupCount: Int { geometry.groupCount }
    var antennaHeight: Double { geometry.antennaHeight }
    var centreTable: [Float] { geometry.centreTable }
    var topTable: [Float] { geometry.topTable }
    var tableCount: Int { geometry.tableCount }
    var tableStep: Double { geometry.tableStep }
    /// `count × groupCount`: flat gate index in the member's plane, -1 none.
    let gate: [Int32]
    /// `count × groupCount`: index into `memberSweeps`.
    let member: [UInt8]
    /// Per point: ground distance (m).
    let ground: [Float]

    public init(volume: RadarVolume, grid: GroundGrid, quantity: Quantity = .dbzh, beamWidth: Double? = nil,
                sweeps: Set<Int>? = nil, beam: BeamGeometry = .standard) throws {
        try self.init(geometry: ColumnGeometry(volume: volume, quantity: quantity, beamWidth: beamWidth, sweeps: sweeps,
                                               beam: beam), grid: grid)
    }

    public init(geometry: ColumnGeometry, grid: GroundGrid) {
        self.grid = grid
        self.geometry = geometry
        let groupCount = geometry.groupCount
        let count = grid.count
        var ground = [Float](repeating: 0, count: count)
        var azimuth = [Double](repeating: 0, count: count)
        ground.withUnsafeMutableBufferPointer { groundOut in
            azimuth.withUnsafeMutableBufferPointer { azimuthOut in
                parallelChunks(grid.ny, minimumChunk: 8) { rows in
                    for row in rows {
                        let y = grid.y(row: row)
                        for column in 0..<grid.nx {
                            let x = grid.x(column: column)
                            let p = row * grid.nx + column
                            groundOut[p] = Float((x * x + y * y).squareRoot())
                            var a = atan2(x, y) * 180 / .pi
                            if a < 0 { a += 360 }
                            azimuthOut[p] = a
                        }
                    }
                }
            }
        }
        // One member at a time, members of a group in preference order: the first that covers a point wins.
        var gate = [Int32](repeating: -1, count: count * groupCount)
        var member = [UInt8](repeating: 0, count: count * groupCount)
        let n = geometry.tableCount, step = geometry.tableStep
        for mi in 0..<geometry.members.count {
            let m = geometry.members[mi]
            let gi = geometry.memberGroup[mi]
            let sweepGeometry = geometry.geometries[mi]
            let rangeStart = Float(m.rangeStart), maxRange = Float(m.maxRange)
            let rows = grid.ny, nx = grid.nx
            gate.withUnsafeMutableBufferPointer { gateOut in
                member.withUnsafeMutableBufferPointer { memberOut in
                    geometry.rangeTable.withUnsafeBufferPointer { rangeTable in
                        parallelChunks(rows, minimumChunk: 4) { chunk in
                            for row in chunk {
                                for p in (row * nx)..<(row * nx + nx) {
                                    let slot = p * groupCount + gi
                                    if gateOut[slot] >= 0 { continue }
                                    let t = Double(ground[p]) / step
                                    let k = Int(t)
                                    guard k + 1 < n else { continue }
                                    let a = rangeTable[mi * n + k], b = rangeTable[mi * n + k + 1]
                                    if a.isNaN || b.isNaN { continue }
                                    let r = a + Float(t - Double(k)) * (b - a)
                                    guard r >= rangeStart, r < maxRange,
                                          let ray = sweepGeometry.ray(azimuth: azimuth[p]),
                                          let bin = sweepGeometry.bin(slantRange: Double(r)) else { continue }
                                    gateOut[slot] = Int32(ray * sweepGeometry.bins + bin)
                                    memberOut[slot] = UInt8(mi)
                                }
                            }
                        }
                    }
                }
            }
        }
        self.gate = gate
        self.member = member
        self.ground = ground
    }

    @inline(__always) func height(_ table: UnsafeBufferPointer<Float>, member m: Int, ground s: Float) -> Float {
        let t = Double(s) / tableStep
        let k = Int(t)
        guard k + 1 < tableCount else { return .nan }
        let f = Float(t - Double(k))
        let base = m * tableCount
        return table[base + k] + f * (table[base + k + 1] - table[base + k])
    }

    /// Evaluates every column product.
    public func evaluate(volume: RadarVolume, options: ColumnProducts.Options = ColumnProducts.Options()) -> ColumnProducts.Result {
        let count = grid.count
        let groupCount = self.groupCount
        // Per member: decoded dBZ (NaN nodata, -inf undetect); decoding once is cheaper than per point.
        // Per member: its code plane and a lookup table code → dBZ (NaN nodata, −∞ undetect) shared by members
        // with the same encoding, and code → linear Z capped for VIL.
        let cap = Float(options.vilCap ?? 1e9)
        var tableIndex: [Int] = []
        var encodings: [MomentEncoding] = []
        var planes: [UncheckedSendable<UnsafePointer<UInt16>?>] = []
        var keep: [PlaneBuffer] = []
        for index in memberSweeps {
            guard let moment = volume.sweeps[index].moments[quantity] else {
                planes.append(UncheckedSendable(value: nil)); tableIndex.append(0); continue
            }
            keep.append(moment.plane)
            planes.append(UncheckedSendable(value: UnsafePointer(moment.plane.baseAddress.assumingMemoryBound(to: UInt16.self))))
            if let k = encodings.firstIndex(of: moment.encoding) { tableIndex.append(k) } else {
                tableIndex.append(encodings.count); encodings.append(moment.encoding)
            }
        }
        var dbzTable = [Float](repeating: .nan, count: max(1, encodings.count) * 65536)
        var linearTable = dbzTable
        for (k, e) in encodings.enumerated() {
            for code in 0..<65536 {
                let slot = k * 65536 + code
                if code == Int(MomentEncoding.nodataCode) { continue }
                if let folded = e.rangeFoldedCode, code == Int(folded) { continue }  // range folded: no value
                if code == Int(MomentEncoding.undetectCode) { dbzTable[slot] = -.infinity; linearTable[slot] = 0; continue }
                let dbz = Float(Double(code) * e.gain + e.offset)
                dbzTable[slot] = dbz
                linearTable[slot] = pow(10, min(dbz, cap) / 10)
            }
        }
        let thresholds = options.echoTopThresholds.map { Float($0) }
        let nt = thresholds.count
        let useTop = options.echoTopReference == .beamTop
        let requireSupport = options.echoTopRequiresSupport
        let ceiling = Float(options.echoTopCeiling ?? .infinity)
        let memberBins = geometry.geometries.map { $0.bins }
        let floor = Float(options.undetectFloor)
        let antenna = Float(antennaHeight)
        let out = ColumnBuffers(count: count, thresholds: nt)
        defer { out.deallocate() }

        dbzTable.withUnsafeBufferPointer { dbzLUT in
        linearTable.withUnsafeBufferPointer { linearLUT in
        centreTable.withUnsafeBufferPointer { centres in
        topTable.withUnsafeBufferPointer { topsTable in
        parallelChunks(count, minimumChunk: 512) { chunk in
            var columnZ = [Float](repeating: .nan, count: groupCount)
            var columnL = [Float](repeating: 0, count: groupCount)
            var columnH = [Float](repeating: .nan, count: groupCount)
            var columnT = [Float](repeating: .nan, count: groupCount)
            for p in chunk {
                let s = ground[p]
                var any = false
                for g in 0..<groupCount {
                    let gi = gate[p * groupCount + g]
                    if gi < 0 { continue }
                    any = true
                    let m = Int(member[p * groupCount + g])
                    if let plane = planes[m].value {
                        let slot = tableIndex[m] * 65536 + Int(plane[Int(gi)])
                        columnZ[g] = dbzLUT[slot]
                        columnL[g] = linearLUT[slot]
                    } else {
                        columnZ[g] = .nan
                    }
                    columnH[g] = height(centres, member: m, ground: s) + antenna
                    columnT[g] = height(topsTable, member: m, ground: s) + antenna
                }
                guard any else { continue }
                out.covered[p] = 1
                // Echo tops: from the highest covering group down.
                for ti in 0..<nt {
                    let tf = thresholds[ti]
                    var above = -1
                    var g = groupCount - 1
                    while g >= 0 {
                        if gate[p * groupCount + g] < 0 { g -= 1; continue }
                        let z = columnZ[g]
                        var accepted = z >= tf && columnT[g] <= ceiling
                        if accepted && requireSupport {
                            // A neighbour along the ray (±1 gate) must also reach the threshold.
                            accepted = false
                            let m = Int(member[p * groupCount + g])
                            if let plane = planes[m].value {
                                let gi = Int(gate[p * groupCount + g])
                                let bins = memberBins[m]
                                let bin = gi % bins
                                let base = tableIndex[m] * 65536
                                if bin > 0 && dbzLUT[base + Int(plane[gi - 1])] >= tf { accepted = true }
                                if !accepted && bin < bins - 1 && dbzLUT[base + Int(plane[gi + 1])] >= tf { accepted = true }
                            }
                        }
                        if accepted {
                            out.top[ti * count + p] = useTop ? columnT[g] : columnH[g]
                            var interpolated = columnH[g]
                            if above >= 0 {
                                out.upper[ti * count + p] = columnH[above]
                                var za = columnZ[above]
                                if za >= tf {
                                    // The gate above reached the threshold but was not accepted (no supporting
                                    // neighbour along the ray, or above the ceiling): its own value would pin the
                                    // top to its beam centre. It takes the larger of its neighbours along the ray
                                    // (the supported value there), so a lone speckle gate counts for little and a
                                    // marginal echo (44 46.5 44.5 dBZ at 45) keeps its height.
                                    za = .nan
                                    let m = Int(member[p * groupCount + above])
                                    if let plane = planes[m].value {
                                        let gi = Int(gate[p * groupCount + above])
                                        let bins = memberBins[m]
                                        let bin = gi % bins
                                        let base = tableIndex[m] * 65536
                                        for k in [gi - 1, gi + 1] where (k == gi - 1 ? bin > 0 : bin < bins - 1) {
                                            let v = dbzLUT[base + Int(plane[k])]
                                            if !v.isNaN { za = za.isNaN ? v : max(za, v) }
                                        }
                                    }
                                }
                                let zAbove = za == -.infinity ? floor : za
                                // The tilt above brackets the crossing only when it is below the threshold.
                                if !zAbove.isNaN && zAbove < tf && zAbove < z {
                                    let f = min(1, max(0, (z - tf) / (z - zAbove)))
                                    interpolated = columnH[g] + f * (columnH[above] - columnH[g])
                                }
                            }
                            out.interpolated[ti * count + p] = interpolated
                            break
                        }
                        above = g
                        g -= 1
                    }
                }
                // VIL and column maximum: bottom up.
                var total: Float = 0
                var havePrevious = false, anyMeasured = false
                var previousZ: Float = 0, previousH: Float = 0
                var best: Float = -.infinity, bestH: Float = .nan
                for g in 0..<groupCount {
                    if gate[p * groupCount + g] < 0 { continue }
                    let dbz = columnZ[g]
                    var hasZ = false
                    var z: Float = 0
                    if dbz == -.infinity {
                        hasZ = true
                        anyMeasured = true
                    } else if !dbz.isNaN {
                        z = columnL[g]
                        hasZ = true
                        anyMeasured = true
                        if dbz > best { best = dbz; bestH = columnH[g] }
                    }
                    if hasZ && havePrevious {
                        let mean = 0.5 * (previousZ + z)
                        if mean > 0 { total += 3.44e-6 * pow(mean, 4.0 / 7.0) * (columnH[g] - previousH) }
                    }
                    havePrevious = hasZ
                    previousZ = z
                    previousH = columnH[g]
                }
                if anyMeasured { out.vil[p] = total }
                if best > -.infinity { out.columnMax[p] = best; out.columnMaxHeight[p] = bestH }
            }
        }
        }
        }
        }
        }
        withExtendedLifetime(keep) {}

        let covered = (0..<count).map { out.covered[$0] != 0 }
        let tops = (0..<nt).map { ti in Array(UnsafeBufferPointer(start: out.top + ti * count, count: count)) }
        let interpolated = (0..<nt).map { ti in Array(UnsafeBufferPointer(start: out.interpolated + ti * count, count: count)) }
        let upper = (0..<nt).map { ti in Array(UnsafeBufferPointer(start: out.upper + ti * count, count: count)) }
        let vil = Array(UnsafeBufferPointer(start: out.vil, count: count))
        // VIL density and POH, from the interpolated echo tops (whatever `echoTopReference` gave `top`).
        var density = [Float](repeating: .nan, count: count)
        if let et18 = thresholds.firstIndex(where: { abs($0 - 18) < 0.5 }) {
            for p in 0..<count {
                let top = interpolated[et18][p]
                if !top.isNaN && top > 0 && !vil[p].isNaN { density[p] = vil[p] / top * 1000 }
            }
        }
        var poh: [Float]? = nil
        if let h0 = options.freezingLevel {
            var result = [Float](repeating: .nan, count: count)
            let h45: [Float]
            if let et45 = thresholds.firstIndex(where: { abs($0 - 45) < 0.5 }) {
                h45 = interpolated[et45]
            } else {
                var o = options
                o.echoTopThresholds = [45]
                o.freezingLevel = nil
                h45 = evaluate(volume: volume, options: o).echoTops[0].interpolated
            }
            for p in 0..<count where covered[p] {
                let h = h45[p]
                result[p] = h.isNaN ? 0 : Float(min(1, max(0, 0.319 + 0.133 * (Double(h) - h0) / 1000)))
            }
            poh = result
        }
        return ColumnProducts.Result(
            grid: grid, covered: covered,
            echoTops: (0..<nt).map {
                ColumnProducts.EchoTopField(threshold: options.echoTopThresholds[$0], top: tops[$0],
                                            interpolated: interpolated[$0], upperBound: upper[$0])
            },
            vil: vil, vilDensity: density,
            columnMax: Array(UnsafeBufferPointer(start: out.columnMax, count: count)),
            columnMaxHeight: Array(UnsafeBufferPointer(start: out.columnMaxHeight, count: count)),
            probabilityOfHail: poh, sweepIndices: memberSweeps,
            elevations: memberSweeps.map { volume.sweeps[$0].elevation }.sorted(), milliseconds: 0)
    }
}

/// Output buffers written from parallel chunks (each point by exactly one chunk).
final class ColumnBuffers: @unchecked Sendable {
    let covered: UnsafeMutablePointer<UInt8>
    let top: UnsafeMutablePointer<Float>
    let interpolated: UnsafeMutablePointer<Float>
    let upper: UnsafeMutablePointer<Float>
    let vil: UnsafeMutablePointer<Float>
    let columnMax: UnsafeMutablePointer<Float>
    let columnMaxHeight: UnsafeMutablePointer<Float>
    let count: Int
    let thresholds: Int

    init(count: Int, thresholds: Int) {
        self.count = count
        self.thresholds = thresholds
        func make(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: max(1, n))
            p.initialize(repeating: .nan, count: max(1, n))
            return p
        }
        covered = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, count))
        covered.initialize(repeating: 0, count: max(1, count))
        top = make(count * thresholds)
        interpolated = make(count * thresholds)
        upper = make(count * thresholds)
        vil = make(count)
        columnMax = make(count)
        columnMaxHeight = make(count)
    }

    func deallocate() {
        covered.deallocate(); top.deallocate(); interpolated.deallocate(); upper.deallocate()
        vil.deallocate(); columnMax.deallocate(); columnMaxHeight.deallocate()
    }
}
