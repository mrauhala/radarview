import Foundation

/// Rotation tracks: the largest LLSD azimuthal shear (`ASHR`, `LLSDShear`) in a height layer over each point of a
/// ground grid, per volume (`compute`), and its maximum over a sequence of volumes (`Accumulation`), so that the path of
/// a mesocyclone shows as one swath in one map. The MRMS product (Smith & Elmore 2004; Miller et al. 2013, Wea.
/// Forecasting 28) with its two layers, 0–2 km and 3–6 km.
///
/// **Per volume.** For every grid point and every sweep carrying ASHR (below 80° elevation, not terrain-following),
/// the gate over the point — the ray containing its azimuth and the range bin at which the beam centre is above it
/// (4/3-earth model, as `ColumnProducts`) — counts for a layer when the beam centre's height at that point lies in the
/// layer. Heights are metres **above the radar antenna** (`RadarSite.height`), as the VAD's 0–6 km mean wind: there is
/// no terrain model, so this stands for height above ground near a radar on level ground, and lies that much higher
/// above the ground around a radar on a hill or mast. The point takes the largest ASHR of its counting gates
/// (`cyclonic`, positive = counter-clockwise) and the smallest (`anticyclonic`, most negative). One gate per sweep
/// and point: the shear is already a plane fit over a kernel of about 2.5 × 0.75 km, so sampling it every 1 km
/// misses little, and the maximum does not grow near the radar just because more gates fall in a grid cell.
///
/// **Near the radar** (`Options.minimumRange`, default 10 km) every point is `notSampled`. The azimuthal derivative of
/// the radial velocity of a *uniform* wind is not zero but U⊥ / r (the wind across the beam over the range): 2 m s⁻¹
/// km⁻¹ at 10 km for 20 m/s, 8 at 2.5 km, and its maximum over the gates and times of a loop would draw a ring of false
/// rotation around the radar; the kernel there also spans up to 31 rays.
///
/// **Coverage** (`Coverage`, per point and layer): `notSampled` when no sweep has its beam centre in the layer over
/// the point with velocity measured there (the beam passes above the layer far out, below it near the radar for a
/// layer aloft — the cone of silence — or the point lies beyond the velocity range, in a gap between rays or within
/// `minimumRange`);
/// `sampled` when velocity was measured in the layer but no gate has a shear value that passes the reflectivity mask
/// (no echo, too few gates in the kernel); `shear` when at least one has. Values are NaN below `shear`.
///
/// **Reflectivity mask** (`Options.reflectivityMask`, default 20 dBZ): a gate counts only where the reflectivity of
/// the same gate (DBZH, else DBZHC, TH, DBZ) reaches the mask; undetect and nodata do not. A sweep without
/// reflectivity takes that of the sweep nearest in elevation within 0.25° (a split cut's other half); without one
/// the mask is not applied to it (noted). 20 dBZ at C-band keeps a hook echo and the edges of a supercell's
/// precipitation, which attenuation behind a heavy core can lower by 10 dB or more, and leaves out clear-air echo
/// (insects, birds, mostly below 10–15 dBZ) whose velocities make speckled shear. A higher mask (MRMS's S-band value
/// is in `LLSDShear`) suppresses more dealiasing errors and cuts more real rotation at C-band.
///
/// **One elevation scanned twice** (FMI's long-range scan at NI 7–8 m/s beside its Doppler scan at NI 48 m/s;
/// NEXRAD's split cuts): within the reach of the scan with the higher Nyquist velocity the other is not used
/// (`SweepUse.supersededBy`), and beyond it, it is. A maximum over sweeps takes the worst of them: on Kuopio
/// 2009-06-28 at 63.263 N 27.395 E (45 km north), the 0–2 km track over 14:00–15:30 read 12.2 m/s/km at 15:05 from
/// an island of gates of the 0.3° NI 7.6 scan among low-confidence ones, and reads 3.0 with this rule.
///
/// **Input.** The ASHR the volume carries (the app's analysis: dealiased velocity), with `dealiased` per sweep from
/// the caller; where a velocity sweep has none and `Options.shear` is set, ASHR is computed here from
/// `VelocityInput.choose` (a trusted VRADDH, else raw VRADH). A sweep whose shear did not come from dealiased velocity
/// is named in `Frame.notes`: every fold line of raw aliased velocity is a line of false shear.
///
/// **Limits.** The LLSD kernel is at least 3 rays wide, so beyond about 48 km (1° rays) it widens with range and a
/// vortex of a given size reads weaker the farther it is; dealiasing errors that survive the confidence mask and the
/// fold repair make false streaks along one radial; the low layer is seen only where the lowest beam centre is below
/// 2 km above the antenna (about 140 km for 0.3°, 120 km for 0.5°); volumes 5 min apart sample a mesocyclone moving
/// 15 m/s every 4.5 km, so the accumulated track of a fast or small one is a row of dots.
public enum RotationTrack {
    /// Heights above the radar antenna, metres. A bottom at or below 0 has no lower limit: beam centres below the
    /// antenna (negative elevations) count for the lowest layer.
    public struct Layer: Hashable, Sendable {
        public var bottom: Double
        public var top: Double

        public init(bottom: Double, top: Double) {
            self.bottom = bottom
            self.top = top
        }

        /// 0–2 km and 3–6 km (MRMS's low-level and mid-level rotation tracks).
        public static let low = Layer(bottom: 0, top: 2000)
        public static let mid = Layer(bottom: 3000, top: 6000)

        @inlinable public func contains(_ height: Double) -> Bool { height <= top && (bottom <= 0 || height >= bottom) }

        /// "0–2 km".
        public var title: String {
            func km(_ m: Double) -> String { String(format: m.truncatingRemainder(dividingBy: 1000) == 0 ? "%.0f" : "%.1f", m / 1000) }
            return km(bottom) + "–" + km(top) + " km"
        }
    }

    /// Cyclonic: the largest ASHR (positive, counter-clockwise); anticyclonic: the smallest (most negative).
    public enum Sense: String, Hashable, Sendable, CaseIterable {
        case cyclonic
        case anticyclonic
    }

    /// What the layer over a point holds (see the type's documentation).
    public enum Coverage: UInt8, Sendable, Comparable {
        case notSampled = 0
        case sampled = 1
        case shear = 2

        public static func < (a: Coverage, b: Coverage) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Options: Sendable, Hashable {
        public var layers: [Layer] = [.low, .mid]
        /// dBZ; nil: no mask.
        public var reflectivityMask: Double? = 20
        /// The reflectivity the mask reads, the first a sweep carries.
        public var reflectivityQuantities: [Quantity] = [.dbzh, Quantity("DBZHC"), .th, Quantity("DBZ")]
        /// Points nearer the radar than this (m of ground distance) are not sampled (see the type's documentation).
        public var minimumRange = 10_000.0
        /// A sweep without reflectivity reads the mask from the sweep nearest in elevation within this (degrees).
        public var maskPartnerTolerance = 0.25
        /// LLSD options for velocity sweeps without ASHR; nil: such sweeps are left out.
        public var shear: LLSDShear.Options? = LLSDShear.Options()
        public var beam: BeamGeometry = .standard

        /// Sweeps at or above this elevation (vertically pointing) are left out.
        public static let maximumElevation = 80.0

        public init() {}
    }

    /// How one sweep entered a frame.
    public struct SweepUse: Sendable, Hashable {
        /// Index into `RadarVolume.sweeps`.
        public var sweep: Int
        public var elevation: Double
        /// The ASHR was made from dealiased velocity; nil: not known (an ASHR the volume carried, without velocity).
        public var dealiased: Bool?
        /// ASHR computed here (the volume carried none for this sweep).
        public var computed: Bool
        /// The sweep whose reflectivity the mask read (itself, or a partner at the same elevation); nil: no mask.
        public var maskSweep: Int?
        /// The sweep at the same elevation (within `Options.maskPartnerTolerance`) with a higher Nyquist velocity that
        /// replaces this one within its reach; nil: this sweep is used wherever it reaches.
        public var supersededBy: Int?
    }

    /// One layer of one volume (or of an accumulation's frame) on the frame's grid.
    public struct LayerGrid: Sendable {
        public var layer: Layer
        /// Largest and smallest ASHR (m s⁻¹ km⁻¹) of the gates counted; NaN where `coverage` is below `.shear`.
        public var cyclonic: [Float]
        public var anticyclonic: [Float]
        /// `Coverage` raw values.
        public var coverage: [UInt8]

        public init(layer: Layer, cyclonic: [Float], anticyclonic: [Float], coverage: [UInt8]) {
            self.layer = layer
            self.cyclonic = cyclonic
            self.anticyclonic = anticyclonic
            self.coverage = coverage
        }

        @inlinable public func value(_ sense: Sense, at p: Int) -> Float { sense == .cyclonic ? cyclonic[p] : anticyclonic[p] }
        @inlinable public func coverage(at p: Int) -> Coverage { Coverage(rawValue: coverage[p]) ?? .notSampled }
    }

    /// The layers of one volume.
    public struct Frame: Sendable {
        public var grid: GroundGrid
        public var site: RadarSite
        public var time: Date
        public var layers: [LayerGrid]
        public var sweeps: [SweepUse]
        public var reflectivityMask: Double?
        /// What a reader must know: velocity not dealiased, a mask not applied, no velocity at all.
        public var notes: [String]

        public init(grid: GroundGrid, site: RadarSite, time: Date, layers: [LayerGrid], sweeps: [SweepUse], reflectivityMask: Double?,
                    notes: [String]) {
            self.grid = grid
            self.site = site
            self.time = time
            self.layers = layers
            self.sweeps = sweeps
            self.reflectivityMask = reflectivityMask
            self.notes = notes
        }

        /// Every sweep used carries shear from dealiased velocity (true when none was used: nothing to doubt).
        public var dealiased: Bool { sweeps.allSatisfy { $0.dealiased == true } }

        public func layer(_ layer: Layer) -> LayerGrid? { layers.first { $0.layer == layer } }

        /// Bytes held by the grids.
        public var byteCount: Int { layers.count * grid.count * (2 * MemoryLayout<Float>.stride + 1) }
    }

    // MARK: Per volume

    private struct Source {
        var use: SweepUse
        let geometry: SweepGeometry
        let shear: Moment
        let velocity: Moment?
        let mask: (geometry: SweepGeometry, elevation: Double, moment: Moment, same: Bool)?
        /// Ground distance of the far edge of the sweep (m).
        let reach: Double
        let nyquist: Double?
        /// Ground distance (m) within which a sweep at the same elevation with a higher Nyquist velocity is used
        /// instead of this one (`SweepUse.supersededBy`); 0: none.
        var superseded = 0.0
    }

    /// The layers of `volume` on `grid` (see the type's documentation). `dealiased`: per sweep index, whether the ASHR
    /// the volume carries was made from dealiased velocity (`VolumeAnalysis.shear`); a sweep not named is judged by
    /// `VelocityInput.choose`. `isCancelled` is polled per grid row: a cancelled frame is incomplete (the caller
    /// discards it).
    public static func compute(volume: RadarVolume, grid: GroundGrid, options: Options = Options(), dealiased known: [Int: Bool] = [:],
                               isCancelled: @Sendable () -> Bool = { false }) -> Frame {
        var sources: [Source] = []
        var notes: [String] = []
        var unmasked: [Double] = []
        func reflectivity(_ s: Sweep) -> Moment? { options.reflectivityQuantities.lazy.compactMap { s.moments[$0] }.first }
        for (i, sweep) in volume.sweeps.enumerated() {
            guard abs(sweep.elevation) < Options.maximumElevation, !sweep.isTerrainFollowing, sweep.rayCount > 0, sweep.binCount > 0,
                  !isCancelled() else { continue }
            let input = VelocityInput.choose(sweep)
            var shear = sweep.moments[.azimuthalShear]
            var dealiased = known[i]
            var computed = false
            if shear == nil, input != nil, let o = options.shear, let r = try? LLSDShear.compute(sweep: sweep, options: o) {
                shear = r.azimuthalShear
                dealiased = r.dealiased
                computed = true
            }
            guard let shear else { continue }
            let geometry = SweepGeometry(sweep)
            guard shear.plane.rays == geometry.rays, shear.plane.bins == geometry.bins else { continue }
            if dealiased == nil { dealiased = input?.dealiased }
            let velocity = input.flatMap { sweep.moments[$0.quantity] }
            var mask: (geometry: SweepGeometry, elevation: Double, moment: Moment, same: Bool)?
            var maskSweep: Int?
            if options.reflectivityMask != nil {
                if let z = reflectivity(sweep), z.plane.rays == geometry.rays, z.plane.bins == geometry.bins {
                    mask = (geometry, sweep.elevation, z, true)
                    maskSweep = i
                } else if let j = volume.sweeps.indices.filter({ j in
                    j != i && reflectivity(volume.sweeps[j]) != nil
                        && abs(volume.sweeps[j].elevation - sweep.elevation) <= options.maskPartnerTolerance
                }).min(by: { abs(volume.sweeps[$0].elevation - sweep.elevation) < abs(volume.sweeps[$1].elevation - sweep.elevation) }),
                          let z = reflectivity(volume.sweeps[j]) {
                    let g = SweepGeometry(volume.sweeps[j])
                    if z.plane.rays == g.rays, z.plane.bins == g.bins {
                        mask = (g, volume.sweeps[j].elevation, z, false)
                        maskSweep = j
                    }
                }
                if mask == nil { unmasked.append(sweep.elevation) }
            }
            let use = SweepUse(sweep: i, elevation: sweep.elevation, dealiased: dealiased, computed: computed, maskSweep: maskSweep)
            sources.append(Source(use: use, geometry: geometry, shear: shear, velocity: velocity, mask: mask,
                                  reach: options.beam.groundDistance(range: sweep.maxRange, elevation: sweep.elevation),
                                  nyquist: sweep.nyquistVelocity))
        }
        // One elevation scanned twice (FMI's long-range and Doppler scans, NEXRAD's split cuts): the scan with the
        // higher Nyquist velocity replaces the other within its reach, so the aliasing of the low-NI scan cannot set
        // the maximum where a better measurement of the same beam exists.
        for a in sources.indices {
            guard let na = sources[a].nyquist else { continue }
            let better = sources.indices.filter { b in
                b != a && abs(sources[b].use.elevation - sources[a].use.elevation) <= options.maskPartnerTolerance
                    && (sources[b].nyquist ?? 0) > na
            }
            guard let b = better.max(by: { sources[$0].reach < sources[$1].reach }) else { continue }
            sources[a].superseded = sources[b].reach
            sources[a].use.supersededBy = sources[b].use.sweep
        }

        let layers = options.layers, count = layers.count, n = grid.count
        var cyclonic = [Float](repeating: .nan, count: count * n)
        var anticyclonic = [Float](repeating: .nan, count: count * n)
        var coverage = [UInt8](repeating: 0, count: count * n)
        let beam = options.beam
        let threshold = options.reflectivityMask.map { Float($0) }
        let nearest = options.minimumRange
        cyclonic.withUnsafeMutableBufferPointer { cy in
            anticyclonic.withUnsafeMutableBufferPointer { an in
                coverage.withUnsafeMutableBufferPointer { cv in
                    parallelChunks(grid.ny, minimumChunk: 4) { rows in
                        var inLayer = [Bool](repeating: false, count: count)
                        for row in rows {
                            if isCancelled() { return }
                            let y = grid.y(row: row)
                            for column in 0..<grid.nx {
                                let x = grid.x(column: column)
                                let s = (x * x + y * y).squareRoot()
                                guard s >= nearest else { continue }
                                let azimuth = atan2(x, y) * 180 / .pi
                                let p = row * grid.nx + column
                                for source in sources {
                                    let elevation = source.use.elevation
                                    guard s <= source.reach, s > source.superseded,
                                          let r = beam.slantRange(groundDistance: s, elevation: elevation) else { continue }
                                    let h = beam.heightAboveAntenna(range: r, elevation: elevation)
                                    var any = false
                                    for k in 0..<count {
                                        inLayer[k] = layers[k].contains(h)
                                        any = any || inLayer[k]
                                    }
                                    guard any, let bin = source.geometry.bin(slantRange: r), let ray = source.geometry.ray(azimuth: azimuth) else {
                                        continue
                                    }
                                    let (state, value) = classify(source, ray: ray, bin: bin, groundDistance: s, azimuth: azimuth,
                                                                  threshold: threshold, beam: beam)
                                    guard state > 0 else { continue }
                                    for k in 0..<count where inLayer[k] {
                                        let q = k * n + p
                                        if state > cv[q] { cv[q] = state }
                                        guard state == Coverage.shear.rawValue else { continue }
                                        if !(cy[q] >= value) { cy[q] = value }
                                        if !(an[q] <= value) { an[q] = value }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let uses = sources.map(\.use)
        if uses.isEmpty {
            notes.append("no sweep carries velocity: the layers are not sampled")
        } else {
            let raw = uses.filter { $0.dealiased != true }
            if !raw.isEmpty {
                notes.append("ASHR from velocity not dealiased on \(raw.count) of \(uses.count) sweeps (" + elevations(raw.map(\.elevation))
                             + "): every fold line of aliased velocity is a line of false shear")
            }
        }
        if let mask = options.reflectivityMask, !unmasked.isEmpty {
            notes.append(String(format: "no reflectivity at %@: the %.0f dBZ mask not applied there", elevations(unmasked), mask))
        }
        let grids = layers.enumerated().map { k, layer in
            LayerGrid(layer: layer, cyclonic: Array(cyclonic[k * n..<(k + 1) * n]), anticyclonic: Array(anticyclonic[k * n..<(k + 1) * n]),
                      coverage: Array(coverage[k * n..<(k + 1) * n]))
        }
        return Frame(grid: grid, site: volume.site, time: volume.nominalTime, layers: grids, sweeps: uses,
                     reflectivityMask: options.reflectivityMask, notes: notes)
    }

    /// "0.3°, 0.7°".
    static func elevations(_ list: [Double]) -> String {
        var seen: [String] = []
        for e in list.sorted() {
            let text = String(format: "%.1f°", e)
            if !seen.contains(text) { seen.append(text) }
        }
        return seen.joined(separator: ", ")
    }

    /// The state of the gate (`ray`, `bin`) of `source` and its shear: 2 with the value when it has one that passes the
    /// mask, 1 when velocity was measured there (undetect too), 0 when not.
    private static func classify(_ source: Source, ray: Int, bin: Int, groundDistance s: Double, azimuth: Double, threshold: Float?,
                                 beam: BeamGeometry) -> (UInt8, Float) {
        let code = source.shear.plane[ray, bin]
        if let v = source.shear.encoding.value(code) {
            guard let threshold, let mask = source.mask else { return (Coverage.shear.rawValue, Float(v)) }
            var zCode: UInt16?
            if mask.same {
                zCode = mask.moment.plane[ray, bin]
            } else if let r = beam.slantRange(groundDistance: s, elevation: mask.elevation), let b = mask.geometry.bin(slantRange: r),
                      let a = mask.geometry.ray(azimuth: azimuth) {
                zCode = mask.moment.plane[a, b]
            }
            if let zCode, let z = mask.moment.encoding.value(zCode), Float(z) >= threshold { return (Coverage.shear.rawValue, Float(v)) }
            return (Coverage.sampled.rawValue, 0)
        }
        if code == MomentEncoding.undetectCode { return (Coverage.sampled.rawValue, 0) }
        // No shear value (too few gates in the kernel, range folded, no velocity): sampled when velocity was measured.
        if let velocity = source.velocity, velocity.plane.rays == source.geometry.rays, velocity.plane.bins == source.geometry.bins {
            let c = velocity.plane[ray, bin]
            if c == MomentEncoding.undetectCode || velocity.encoding.value(c) != nil { return (Coverage.sampled.rawValue, 0) }
        }
        return (Coverage.notSampled.rawValue, 0)
    }

    // MARK: Accumulation

    /// The point of a grid with the largest (cyclonic) or smallest (anticyclonic) value, and when it was reached.
    public struct Peak: Sendable, Hashable {
        public var value: Float
        /// Grid point, and its plane coordinates (m east and north of the radar).
        public var point: Int
        public var x: Double
        public var y: Double
        public var time: Date
    }

    /// A time and a position in the radar's plane (m east and north).
    public struct Position: Sendable, Hashable {
        public var time: Date
        public var x: Double
        public var y: Double
    }

    /// A connected set of grid points (8-neighbours) at or beyond a threshold in an accumulation: one track.
    public struct Swath: Sendable, Hashable {
        public var points: Int
        /// km².
        public var area: Double
        public var peak: Peak
        /// The earliest and latest time of the maximum among its points, and the mean position of the points that
        /// took their maximum then.
        public var first: Position
        public var last: Position

        /// Straight distance from the first to the last position, metres.
        public var length: Double { ((last.x - first.x) * (last.x - first.x) + (last.y - first.y) * (last.y - first.y)).squareRoot() }
    }

    /// A frame that could not be added to an accumulation, and why.
    public struct LeftOut: Sendable, Hashable {
        public var time: Date
        public var reason: String
    }

    /// The maximum of one layer over a set of frames: per point the largest cyclonic and smallest anticyclonic shear of
    /// any frame, the frame that had it (an index into `times`), the highest coverage and the number of frames in which
    /// the layer was sampled there. Frames may come in any order (a cache adds the ones it lacks); of equal values the
    /// earlier time stays, so the result does not depend on the order.
    public struct Accumulation: Sendable {
        public var grid: GroundGrid
        public var site: RadarSite
        public var layer: Layer
        /// The frames added, in the order added.
        public var times: [Date] = []
        public var cyclonic: [Float]
        public var cyclonicTime: [Int32]
        public var anticyclonic: [Float]
        public var anticyclonicTime: [Int32]
        public var coverage: [UInt8]
        public var sampledFrames: [UInt16]
        /// Frames added whose shear was not all from dealiased velocity.
        public var notDealiasedFrames = 0
        public var leftOut: [LeftOut] = []

        public init(grid: GroundGrid, site: RadarSite, layer: Layer) {
            self.grid = grid
            self.site = site
            self.layer = layer
            let n = grid.count
            cyclonic = [Float](repeating: .nan, count: n)
            anticyclonic = cyclonic
            cyclonicTime = [Int32](repeating: -1, count: n)
            anticyclonicTime = cyclonicTime
            coverage = [UInt8](repeating: 0, count: n)
            sampledFrames = [UInt16](repeating: 0, count: n)
        }

        /// The frames' layer accumulated on the largest of their grids; nil without frames.
        public static func accumulate(_ frames: [Frame], layer: Layer) -> Accumulation? {
            guard let widest = frames.max(by: { $0.grid.count < $1.grid.count }) else { return nil }
            var a = Accumulation(grid: widest.grid, site: widest.site, layer: layer)
            for f in frames { a.add(f) }
            return a
        }

        /// Whether `frame` lies on this grid (same spacing, aligned, wholly inside): `add` then loses nothing of it.
        public func covers(_ frame: Frame) -> Bool {
            let g = frame.grid
            guard abs(g.spacing - grid.spacing) < 1e-6 else { return false }
            let dx = (g.originX - grid.originX) / grid.spacing, dy = (g.originY - grid.originY) / grid.spacing
            guard abs(dx - dx.rounded()) < 1e-6, abs(dy - dy.rounded()) < 1e-6 else { return false }
            let ox = Int(dx.rounded()), oy = Int(dy.rounded())
            return ox >= 0 && oy >= 0 && ox + g.nx <= grid.nx && oy + g.ny <= grid.ny
        }

        /// Adds `frame`'s layer; false (and noted in `leftOut`) when it has none, another grid spacing, a grid not
        /// aligned with this one, or a radar more than 250 m away. Points of a frame outside this grid are dropped.
        @discardableResult
        public mutating func add(_ frame: Frame) -> Bool {
            guard let l = frame.layer(layer) else { return reject(frame, "no \(layer.title) layer") }
            let g = frame.grid
            guard abs(g.spacing - grid.spacing) < 1e-6 else { return reject(frame, "another grid spacing") }
            let dx = (g.originX - grid.originX) / grid.spacing, dy = (g.originY - grid.originY) / grid.spacing
            guard abs(dx - dx.rounded()) < 1e-6, abs(dy - dy.rounded()) < 1e-6 else { return reject(frame, "a grid not aligned") }
            let shift = LatLon(site).distanceAndAzimuth(to: LatLon(frame.site)).distance
            guard shift <= 250 else { return reject(frame, String(format: "the radar %.1f km away", shift / 1000)) }
            let index = Int32(times.count)
            times.append(frame.time)
            if !frame.dealiased { notDealiasedFrames += 1 }
            let ox = Int(dx.rounded()), oy = Int(dy.rounded())
            let time = frame.time, times = times
            let nx = grid.nx, ny = grid.ny
            // Of equal values the earlier time stays: the frame at `k` holds the point now.
            func earlier(_ k: Int32) -> Bool { k < 0 || time < times[Int(k)] }
            cyclonic.withUnsafeMutableBufferPointer { cy in
            anticyclonic.withUnsafeMutableBufferPointer { an in
            cyclonicTime.withUnsafeMutableBufferPointer { cyt in
            anticyclonicTime.withUnsafeMutableBufferPointer { ant in
            coverage.withUnsafeMutableBufferPointer { cv in
            sampledFrames.withUnsafeMutableBufferPointer { sf in
            l.cyclonic.withUnsafeBufferPointer { lcy in
            l.anticyclonic.withUnsafeBufferPointer { lan in
            l.coverage.withUnsafeBufferPointer { lcv in
                for row in max(0, -oy)..<min(g.ny, ny - oy) {
                    for column in max(0, -ox)..<min(g.nx, nx - ox) {
                        let p = row * g.nx + column, q = (row + oy) * nx + column + ox
                        let state = lcv[p]
                        guard state > 0 else { continue }
                        if state > cv[q] { cv[q] = state }
                        if sf[q] < .max { sf[q] += 1 }
                        let up = lcy[p], down = lan[p]
                        if up.isFinite, !(cy[q] >= up) || (cy[q] == up && earlier(cyt[q])) {
                            cy[q] = up
                            cyt[q] = index
                        }
                        if down.isFinite, !(an[q] <= down) || (an[q] == down && earlier(ant[q])) {
                            an[q] = down
                            ant[q] = index
                        }
                    }
                }
            } } } } } } } } }
            return true
        }

        private mutating func reject(_ frame: Frame, _ reason: String) -> Bool {
            leftOut.append(LeftOut(time: frame.time, reason: reason))
            return false
        }

        @inlinable public func value(_ sense: Sense, at p: Int) -> Float { sense == .cyclonic ? cyclonic[p] : anticyclonic[p] }
        @inlinable public func coverage(at p: Int) -> Coverage { Coverage(rawValue: coverage[p]) ?? .notSampled }

        /// When point `p` reached its value of `sense`; nil where it has none.
        public func time(_ sense: Sense, at p: Int) -> Date? {
            let k = Int(sense == .cyclonic ? cyclonicTime[p] : anticyclonicTime[p])
            return times.indices.contains(k) ? times[k] : nil
        }

        /// The value of `sense` as a magnitude in its own direction (cyclonic as it is, anticyclonic negated): larger is
        /// stronger. NaN without a value.
        @inlinable func strength(_ sense: Sense, at p: Int) -> Float { sense == .cyclonic ? cyclonic[p] : -anticyclonic[p] }

        /// The strongest point of `sense` (largest cyclonic, most negative anticyclonic); nil without any value.
        public func peak(_ sense: Sense) -> Peak? {
            var best = -1
            for p in 0..<grid.count {
                let v = strength(sense, at: p)
                if v.isFinite, best < 0 || v > strength(sense, at: best) { best = p }
            }
            return best < 0 ? nil : makePeak(sense, best)
        }

        private func makePeak(_ sense: Sense, _ p: Int) -> Peak {
            Peak(value: value(sense, at: p), point: p, x: grid.x(column: p % grid.nx), y: grid.y(row: p / grid.nx),
                 time: time(sense, at: p) ?? times.first ?? .distantPast)
        }

        /// The connected sets (8-neighbours) of points whose `sense` shear reaches `threshold` (m s⁻¹ km⁻¹, a magnitude:
        /// −threshold for anticyclonic), strongest first.
        public func swaths(_ sense: Sense, threshold: Double) -> [Swath] {
            let n = grid.count, nx = grid.nx, ny = grid.ny
            let t = Float(threshold)
            var label = [Int32](repeating: -1, count: n)
            var out: [Swath] = []
            var stack: [Int] = []
            for start in 0..<n where label[start] < 0 && strength(sense, at: start) >= t {
                let id = Int32(out.count)
                label[start] = id
                stack.append(start)
                var members: [Int] = []
                while let p = stack.popLast() {
                    members.append(p)
                    let r = p / nx, c = p % nx
                    for dr in -1...1 {
                        for dc in -1...1 where dr != 0 || dc != 0 {
                            let rr = r + dr, cc = c + dc
                            guard rr >= 0, rr < ny, cc >= 0, cc < nx else { continue }
                            let q = rr * nx + cc
                            if label[q] < 0 && strength(sense, at: q) >= t {
                                label[q] = id
                                stack.append(q)
                            }
                        }
                    }
                }
                let strongest = members.max { strength(sense, at: $0) < strength(sense, at: $1) } ?? start
                let when = members.map { time(sense, at: $0) ?? .distantPast }
                func position(_ t: Date) -> Position {
                    let at = zip(members, when).filter { $0.1 == t }.map(\.0)
                    let x = at.reduce(0.0) { $0 + grid.x(column: $1 % nx) } / Double(max(1, at.count))
                    let y = at.reduce(0.0) { $0 + grid.y(row: $1 / nx) } / Double(max(1, at.count))
                    return Position(time: t, x: x, y: y)
                }
                out.append(Swath(points: members.count, area: Double(members.count) * grid.spacing * grid.spacing / 1e6,
                                 peak: makePeak(sense, strongest), first: position(when.min() ?? .distantPast),
                                 last: position(when.max() ?? .distantPast)))
            }
            let sign: Float = sense == .cyclonic ? 1 : -1
            return out.sorted { sign * $0.peak.value > sign * $1.peak.value }
        }

        /// Bytes held.
        public var byteCount: Int { grid.count * (4 * 4 + 1 + 2) }
    }
}
