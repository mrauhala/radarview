import Foundation

/// One storm cell: a connected 3D region of reflectivity ≥ threshold, with its statistics.
/// Heights are metres above MSL; plane coordinates (x east, y north, m) are relative to the radar.
public struct StormCell: Sendable, Identifiable {
    /// Rank within its volume (0 = highest severity score).
    public var id: Int
    public var time: Date
    public var threshold: Double
    /// Gate membership, run-length encoded per sweep (draw an outline on any sweep).
    public var mask: CellMask
    public var gateCount: Int
    /// km³. `volume` assigns each elevation group the elevation interval half-way to its neighbours (the gaps
    /// between beams are filled by the nearest sweep); `beamVolume` counts only the half-power beams (a lower
    /// bound when the elevation gaps exceed the beam width).
    public var volume: Double
    public var beamVolume: Double
    /// Horizontal area of the member gates per sweep index, km².
    public var areaBySweep: [Int: Double]
    /// Area of the cell's 2D footprint (column projection), km².
    public var footprintArea: Double
    /// The largest member value that is not a point target (`PointTargetFilter`), and where.
    public var maxReflectivity: Double
    public var maxLocation: CellPoint
    /// Point targets larger than `maxReflectivity` that were left out ("0.4° 125 m point target of 65.5 dBZ left
    /// out (22 dB above 0.5° 500 m)"), largest first, at most 3; `maxLeftOutCount` counts them all.
    public var maxLeftOut: [String] = []
    public var maxLeftOutCount = 0
    /// Every member gate a point target (a cell of clutter, at most 64 such gates per sweep): `maxReflectivity` is the
    /// largest of them, not weather.
    public var maxIsPointTarget = false
    /// The maximum of each sweep with member gates (elevation order), point targets left out.
    public var sweepMaxima: [SweepMaximum] = []
    /// Mass-weighted centroid (weights: gate volume × Z^(4/7), i.e. liquid water content, as SCIT).
    public var centroid: CellPoint
    /// Echo tops over the cell's footprint (highest over the footprint), keyed by threshold (dBZ); NaN where
    /// no gate reaches the threshold. `echoTopsOpen[t]` is true when that top came from the highest sweep
    /// covering the point (the echo may extend higher).
    public var echoTops: [Double: Double]
    public var echoTopsOpen: [Double: Bool]
    /// Highest column VIL over the footprint (kg m⁻²), and VIL density there (g m⁻³).
    public var vil: Double
    public var vilDensity: Double
    /// Highest POH over the footprint when a freezing level was given.
    public var probabilityOfHail: Double?
    /// The freezing level POH used for this cell (m MSL): at the footprint column that gave `probabilityOfHail`
    /// (`Options.freezingLevelField` there, else `Options.freezingLevel`); nil without one.
    public var freezingLevel: Double? = nil
    /// The 45 dBZ echo top POH was computed from where it is highest (m MSL; the interpolated top,
    /// `ColumnProducts.hailEchoTopReference`), which can lie well above the beam-top `echoTops[45]`; nil without POH.
    public var pohEchoTop: Double? = nil
    /// At that column: the POH values the beams allow (`ColumnProducts.Result.pohLow/High`) and the reliability
    /// 1 − (high − low); nil without POH.
    public var pohRange: ClosedRange<Double>? = nil
    public var pohReliability: Double? = nil
    /// Witt et al. (1998) hail indices and the −20 °C diagnostics; nil without a 0 and a −20 °C height.
    public var hail: CellHailIndices? = nil
    /// FMI's hail index HHI (`FMIHailIndex.hhi`, 0…15) at the footprint column with the largest H45 − H0 (the
    /// interpolated 45 dBZ top), with the range the beams allow there; 0 without a 45 dBZ echo, nil without POH.
    public var hhi: Double? = nil
    public var hhiRange: ClosedRange<Double>? = nil
    /// The 0 °C height at that column (m MSL), and FMI's THI there (`FMIHailIndex.thi`, 0…17) with its range.
    public var hhiFreezingLevel: Double? = nil
    public var thi: Double? = nil
    public var thiRange: ClosedRange<Double>? = nil
    /// FMI's open-top estimate (Saltikoff et al. 2010) when footprint columns have an open 45 dBZ top; nil otherwise.
    public var openTop45: OpenTop45Estimate? = nil
    /// Dual-polarisation statistics over the member gates, where the sweep has the quantity.
    public var dualPolarisation: DualPolarisationStatistics?
    /// Lat/lon box of the member gate centres, and the beam-centre height range.
    public var boundingBox: (south: Double, north: Double, west: Double, east: Double)
    public var heightRange: ClosedRange<Double>
    /// Elevations (degrees) with member gates, and all elevations that took part in the analysis.
    public var elevations: [Double]
    public var scanElevations: [Double]
    /// Footprint as 1 km plane-grid cells (`CellMask.footprintKey`), sorted; used by the tracker.
    public var footprint: [Int64]
    /// The value the cells are ranked by (see `CellSegmentation.Ranking`).
    public var severityScore: Double
}

/// FMI's estimate for a cell whose 45 dBZ top is open in some footprint columns (the highest beam that reached
/// 45 dBZ has nothing measured above it below 45 dBZ): there the top is extrapolated at 5 dBZ/km above that beam's
/// centre (`FMIHailIndex.extrapolatedTop`, Saltikoff et al. 2010), elsewhere the measured (interpolated) top is
/// kept; the column with the largest H45 − H0. An estimate FMI says can overestimate; the measured values stay.
public struct OpenTop45Estimate: Sendable, Hashable {
    /// Footprint columns with an open 45 dBZ top.
    public var columns: Int
    /// The estimated 45 dBZ top (m MSL), the 0 °C height there (m MSL), and whether that column was extrapolated.
    public var echoTop45: Double
    public var freezingLevel: Double
    public var extrapolated: Bool
    /// POH (0…1), HHI and THI from that top.
    public var poh: Double
    public var hhi: Double
    public var thi: Double

    public init(columns: Int, echoTop45: Double, freezingLevel: Double, extrapolated: Bool, poh: Double, hhi: Double, thi: Double) {
        self.columns = columns
        self.echoTop45 = echoTop45
        self.freezingLevel = freezingLevel
        self.extrapolated = extrapolated
        self.poh = poh
        self.hhi = hhi
        self.thi = thi
    }
}

/// A cell's hail indices (`ColumnProducts.HailIndices`) over its footprint columns.
public struct CellHailIndices: Sendable, Hashable {
    /// At the footprint column with the largest SHI: SHI (J m⁻¹ s⁻¹), MESH (mm), POSH (0…1, not rounded), each with
    /// the range the beams allow (`SevereHail.columnIndex`: high +∞ when the highest beam still has hail flux).
    public var shi: Double
    public var shiRange: ClosedRange<Double>
    public var mesh: Double
    public var meshRange: ClosedRange<Double>
    public var posh: Double
    public var poshRange: ClosedRange<Double>
    /// The 0 and −20 °C heights there (m MSL), and how the beams sample them there.
    public var freezingLevel: Double
    public var minus20Level: Double
    public var sampling: HailSampling
    /// The largest reflectivity at the −20 °C level over the footprint (dBZ; −∞ no echo), nil where no column
    /// measured that level; `minus20Sampling` at that column (or the centroid's column when none measured it).
    public var reflectivityAtMinus20: Double?
    public var minus20Sampling: HailSampling
    /// The highest 50 dBZ echo top above the −20 °C level over the footprint (m; negative: below it), nil without
    /// a 50 dBZ echo, with the range the beams allow (low −∞ … high +∞ possible).
    public var top50AboveMinus20: Double?
    public var top50AboveMinus20Range: ClosedRange<Double>?
}

/// A cell's largest value on one sweep.
public struct SweepMaximum: Sendable, Hashable {
    public var sweepIndex: Int
    public var elevation: Double
    public var gateLength: Double
    public var value: Double
    public var location: CellPoint
}

public struct CellPoint: Sendable, Hashable {
    public var position: LatLon
    /// Plane coordinates relative to the radar (m).
    public var x: Double
    public var y: Double
    /// m above MSL.
    public var height: Double
    /// The gate, when the point is one (sweep index, ray, bin); -1 otherwise.
    public var sweepIndex: Int
    public var ray: Int
    public var bin: Int
}

public struct DualPolarisationStatistics: Sendable, Hashable {
    public var meanZDR: Double?
    public var maxZDR: Double?
    public var meanKDP: Double?
    public var maxKDP: Double?
    public var minRHOHV: Double?
    /// Member gates that had a value of each quantity.
    public var zdrGates: Int
    public var kdpGates: Int
    public var rhohvGates: Int
}

/// Cell membership as runs of bins along rays: `[binStart, binEnd)` of `ray` in sweep `sweepIndex`.
public struct CellMask: Sendable, Hashable {
    public struct Run: Sendable, Hashable {
        public var sweepIndex: Int
        public var ray: Int
        public var binStart: Int
        public var binEnd: Int
    }
    /// Sorted by sweep, ray, bin.
    public var runs: [Run]

    public func runs(sweep: Int) -> [Run] { runs.filter { $0.sweepIndex == sweep } }
    public func contains(sweep: Int, ray: Int, bin: Int) -> Bool {
        runs.contains { $0.sweepIndex == sweep && $0.ray == ray && bin >= $0.binStart && bin < $0.binEnd }
    }

    /// 1 km plane-grid key of plane coordinates (m).
    @inlinable public static func footprintKey(x: Double, y: Double) -> Int64 {
        let i = Int64((x / 1000).rounded(.down)), j = Int64((y / 1000).rounded(.down))
        return (i + 1_000_000) * 2_000_000 + (j + 1_000_000)
    }
}

/// 3D storm-cell segmentation by thresholded region growing in native polar geometry — the radar analogue of
/// medical region growing (SCIT, Johnson et al. 1998, WAF 13, 263–276, and TITAN, Dixon & Wiener 1993,
/// JTECH 10, 785–797, segment the same way on other grids).
///
/// **Connectivity.** Within a sweep, gates are 8-connected (rays wrap on full circles). Between sweeps, two
/// gates are connected when their horizontal footprints overlap — azimuth intervals overlap and ground-range
/// intervals overlap — and their sweeps are in the same or adjacent elevation groups (`ElevationGroups`:
/// birdbath excluded, duplicated elevations split by range so each point is represented once).
///
/// **Modes.** `segment` finds every cell ≥ threshold with at least `minimumVolume`; `grow` grows the one cell
/// containing a seed (lat/lon or gate) — cheap enough to re-run while the user drags the threshold.
///
/// **Ranking** (`Ranking`, default `.vil`): a simple ordering, not a warning; the score is the chosen statistic.
///
/// **Caveats to show:** thresholds (35–40 dBZ default 35) are reflectivity values from the literature, not
/// tuned for C-band attenuation; cells touching through weak bridges merge (raise the threshold); statistics
/// depend on which sweeps exist (FMI's volume types differ — use `Options.sweeps` to compare like with like,
/// and `StormCell.scanElevations` records what was used).
public struct CellSegmentation: Sendable {
    public enum Ranking: String, Sendable, Hashable, Codable {
        case vil, maxReflectivity, echoTop45, volume
    }

    public struct Options: Sendable, Hashable {
        public var threshold: Double = 35
        public var quantity: Quantity = .dbzh
        /// Smallest cell kept by `segment`, km³ (`volume`).
        public var minimumVolume: Double = 2
        public var minimumGates: Int = 3
        public var ranking: Ranking = .vil
        /// Only these sweep indices (like-with-like over a loop); nil = all.
        public var sweeps: Set<Int>? = nil
        public var echoTopThresholds: [Double] = [18, 30, 45, 50]
        /// Echo-top guards, as `ColumnProducts.Options` (the GPU rule): a neighbour along the ray at the
        /// threshold, and a 20 km MSL ceiling.
        public var echoTopRequiresSupport: Bool = true
        public var echoTopCeiling: Double? = 20_000
        public var vilCap: Double? = 56
        /// Freezing level (m MSL) for POH.
        public var freezingLevel: Double? = nil
        /// The 0 °C surface over the area (a model grid): its height at each footprint column replaces
        /// `freezingLevel` there (where the surface has a value), as in the column products.
        public var freezingLevelField: IsothermSurface? = nil
        /// The −20 °C height (m MSL) and surface for the hail indices (`CellHailIndices`).
        public var minus20Level: Double? = nil
        public var minus20Field: IsothermSurface? = nil
        /// Spacing of the local column grid used for footprint, tops and VIL (m).
        public var columnGridSpacing: Double = 500
        public var beamWidth: Double? = nil
        public var beam: BeamGeometry = .standard
        public var zdrQuantity: Quantity = .zdr
        public var kdpQuantity: Quantity = .kdp
        public var rhohvQuantity: Quantity = .rhohv
        /// Leave point targets (`PointTargetFilter`) out of the maxima.
        public var pointTargets: Bool = true

        public init() {}
    }

    struct Layer {
        let sweepIndex: Int
        let group: Int
        let geometry: SweepGeometry
        let plane: PlaneBuffer
        let encoding: MomentEncoding
        let binLo: Int
        let binHi: Int
        let base: Int
        let elevation: Double
        /// Per bin: ground distance of the centre (m), ground length (m), centre height MSL (m),
        /// Voronoi and beam volume factors (km³ per radian of ray width).
        var groundCentre: [Double]
        var groundLength: [Double]
        var height: [Double]
        var voronoiFactor: [Double]
        var beamFactor: [Double]
        var partners: [Partner]
    }

    struct Partner {
        let layer: Int
        /// Per ray of this layer: first overlapping ray of the partner and how many.
        let rayStart: [Int32]
        let rayCount: [UInt8]
        /// Per bin of this layer: overlapping bins [lo, hi] of the partner, lo > hi when none.
        let binLo: [Int32]
        let binHi: [Int32]
    }

    public let volume: RadarVolume
    public let options: Options
    let layers: [Layer]
    let totalGates: Int
    let columnGeometry: ColumnGeometry
    let origin: LatLon
    /// Keeps point targets from standing as a cell's maximum.
    let pointTargets: PointTargetFilter

    /// Prepares the geometry (a few ms); reuse for several thresholds and seeds on the same volume.
    public init(volume: RadarVolume, options: Options = Options()) throws {
        self.volume = volume
        self.options = options
        origin = LatLon(volume.site)
        pointTargets = PointTargetFilter(volume: volume, quantity: options.quantity, beam: options.beam)
        columnGeometry = try ColumnGeometry(volume: volume, quantity: options.quantity, beamWidth: options.beamWidth,
                                            sweeps: options.sweeps, beam: options.beam)
        let groups = columnGeometry.groups
        let beam = options.beam
        let beamWidthRadians = columnGeometry.beamWidth * .pi / 180
        let groupElevations = groups.groups.map { $0[0].elevation }
        var layers: [Layer] = []
        var base = 0
        for (g, group) in groups.groups.enumerated() {
            // Elevation interval represented by the group: half-way to the neighbours, beam edge at the ends.
            let e = groupElevations[g]
            let lower = g > 0 ? (groupElevations[g - 1] + e) / 2 : e - columnGeometry.beamWidth / 2
            let upper = g + 1 < groupElevations.count ? (groupElevations[g + 1] + e) / 2 : e + columnGeometry.beamWidth / 2
            let span = (upper - lower) * .pi / 180
            for m in group {
                guard let active = groups.activeRange(sweepIndex: m.sweepIndex),
                      let moment = volume.sweeps[m.sweepIndex].moments[options.quantity] else { continue }
                let sweep = volume.sweeps[m.sweepIndex]
                let geometry = SweepGeometry(sweep)
                let lo = max(0, Int(((active.lowerBound - sweep.rangeStart) / sweep.rangeStep).rounded()))
                let hi = min(sweep.binCount, Int(((active.upperBound - sweep.rangeStart) / sweep.rangeStep).rounded()))
                guard lo < hi else { continue }
                var gc = [Double](repeating: 0, count: sweep.binCount), gl = gc, h = gc, vf = gc, bf = gc
                for b in 0..<sweep.binCount {
                    let r = geometry.rangeCenter(bin: b)
                    gc[b] = beam.groundDistance(range: r, elevation: sweep.elevation)
                    gl[b] = beam.groundDistance(range: r + sweep.rangeStep / 2, elevation: sweep.elevation)
                        - beam.groundDistance(range: max(0, r - sweep.rangeStep / 2), elevation: sweep.elevation)
                    h[b] = beam.heightAboveAntenna(range: r, elevation: sweep.elevation) + volume.site.height
                    let rk = r / 1000, dr = sweep.rangeStep / 1000
                    vf[b] = rk * rk * dr * span
                    bf[b] = rk * rk * dr * beamWidthRadians
                }
                layers.append(Layer(sweepIndex: m.sweepIndex, group: g, geometry: geometry, plane: moment.plane,
                                    encoding: moment.encoding, binLo: lo, binHi: hi, base: base,
                                    elevation: sweep.elevation, groundCentre: gc, groundLength: gl, height: h,
                                    voronoiFactor: vf, beamFactor: bf, partners: []))
                base += sweep.rayCount * sweep.binCount
            }
        }
        totalGates = base
        // Partners. Layer a connects to layer b at a ground distance when the beams overlap (|Δel| ≤ beam
        // width), or when no group between them covers that distance (b is the next sweep up or down there:
        // sweeps that end short of the maximum range, e.g. a 0.4° sweep to 124 km, must not cut the column).
        let coverage = layers.map { l in (l.group, l.groundCentre[l.binLo], l.groundCentre[l.binHi - 1]) }
        let width = columnGeometry.beamWidth
        let snapshot = layers
        let partnerSlots = ConcurrentSlots<[Partner]>(count: layers.count)
        parallelFor(snapshot.count) { a in
            var partners: [Partner] = []
            for b in snapshot.indices where b != a {
                let ga = snapshot[a].group, gb = snapshot[b].group
                let overlapping = abs(snapshot[a].elevation - snapshot[b].elevation) <= width * 1.01
                let lower = min(ga, gb), upper = max(ga, gb)
                let blocked: (Double) -> Bool = { ground in
                    if overlapping || upper - lower <= 1 { return false }
                    return coverage.contains { $0.0 > lower && $0.0 < upper && ground >= $0.1 && ground <= $0.2 }
                }
                if let partner = Self.makePartner(from: snapshot[a], to: snapshot[b], index: b, beam: beam, blocked: blocked) {
                    partners.append(partner)
                }
            }
            partnerSlots.set(a, partners)
        }
        let partnerLists = partnerSlots.values()
        for a in layers.indices { layers[a].partners = partnerLists[a] }
        self.layers = layers
    }

    static func makePartner(from a: Layer, to b: Layer, index: Int, beam: BeamGeometry,
                            blocked: (Double) -> Bool) -> Partner? {
        let ga = a.geometry, gb = b.geometry
        var rayStart = [Int32](repeating: 0, count: ga.rays)
        var rayCount = [UInt8](repeating: 0, count: ga.rays)
        for i in 0..<ga.rays {
            let half = ga.azimuthWidth[i] / 2 * 0.98
            guard let j0 = gb.ray(azimuth: ga.azimuthCenter[i] - half) ?? gb.ray(azimuth: ga.azimuthCenter[i]),
                  let j1 = gb.ray(azimuth: ga.azimuthCenter[i] + half) ?? gb.ray(azimuth: ga.azimuthCenter[i]) else { continue }
            var n = j1 - j0
            if n < 0 { n += gb.rays }
            rayStart[i] = Int32(j0)
            rayCount[i] = UInt8(min(n + 1, 8))
        }
        // Same group (duplicate elevation split by range): let footprints touch across the range boundary.
        let slack = a.group == b.group ? max(a.geometry.rangeStep, b.geometry.rangeStep) * 0.51 : 0
        var binLo = [Int32](repeating: 1, count: ga.bins), binHi = [Int32](repeating: 0, count: ga.bins)
        var any = false
        for bin in a.binLo..<a.binHi {
            if blocked(a.groundCentre[bin]) { continue }
            let r = ga.rangeCenter(bin: bin)
            let s0 = beam.groundDistance(range: max(0, r - ga.rangeStep / 2), elevation: a.elevation) - slack
            let s1 = beam.groundDistance(range: r + ga.rangeStep / 2, elevation: a.elevation) + slack
            guard let r0 = beam.slantRange(groundDistance: max(0, s0), elevation: b.elevation),
                  let r1 = beam.slantRange(groundDistance: s1, elevation: b.elevation) else { continue }
            let lo = max(b.binLo, Int(((r0 - gb.rangeStart) / gb.rangeStep).rounded(.down)))
            let hi = min(b.binHi - 1, Int(((r1 - gb.rangeStart) / gb.rangeStep).rounded(.up)) - 1)
            if lo <= hi {
                binLo[bin] = Int32(lo)
                binHi[bin] = Int32(hi)
                any = true
            }
        }
        guard any else { return nil }
        return Partner(layer: index, rayStart: rayStart, rayCount: rayCount, binLo: binLo, binHi: binHi)
    }

    // MARK: Threshold test

    @inline(__always) static func thresholdCode(_ threshold: Double, _ encoding: MomentEncoding) -> UInt16 {
        let c = ((threshold - encoding.offset) / encoding.gain - 1e-9).rounded(.up)
        return UInt16(min(65534, max(1, c)))
    }

    // MARK: Segmentation

    /// Every cell with reflectivity ≥ `threshold` (default `options.threshold`) and volume ≥ `minimumVolume`,
    /// sorted by severity score (descending); `id` is the rank.
    public func segment(threshold: Double? = nil) -> [StormCell] {
        let t = threshold ?? options.threshold
        var parent = [Int32](repeating: -1, count: totalGates)
        // Mark and union within each layer (layers are disjoint index ranges: parallel).
        parent.withUnsafeMutableBufferPointer { p in
            parallelFor(layers.count) { li in
                let layer = layers[li]
                let code = Self.thresholdCode(t, layer.encoding)
                let folded = layer.encoding.rangeFoldedCode ?? MomentEncoding.nodataCode
                let samples = layer.plane.samples
                let bins = layer.geometry.bins, rays = layer.geometry.rays
                for ray in 0..<rays {
                    for bin in layer.binLo..<layer.binHi {
                        let c = samples[ray * bins + bin]
                        if c >= code && c != MomentEncoding.nodataCode && c != folded {
                            let g = layer.base + ray * bins + bin
                            p[g] = Int32(g)
                        }
                    }
                }
                func find(_ x: Int) -> Int {
                    var x = x
                    while Int(p[x]) != x { p[x] = p[Int(p[x])]; x = Int(p[x]) }
                    return x
                }
                func union(_ a: Int, _ b: Int) {
                    let ra = find(a), rb = find(b)
                    if ra != rb { p[max(ra, rb)] = Int32(min(ra, rb)) }
                }
                for ray in 0..<rays {
                    let previous = layer.geometry.neighbourRay(ray, -1)
                    for bin in layer.binLo..<layer.binHi {
                        let g = layer.base + ray * bins + bin
                        if p[g] < 0 { continue }
                        if bin > layer.binLo, p[g - 1] >= 0 { union(g, g - 1) }
                        if let previous, previous != ray {
                            let pb = layer.base + previous * bins
                            for d in -1...1 {
                                let b2 = bin + d
                                if b2 >= layer.binLo && b2 < layer.binHi && p[pb + b2] >= 0 { union(g, pb + b2) }
                            }
                        }
                    }
                }
            }
        }
        // Between layers (serial; only gates above the threshold).
        func find(_ x: Int) -> Int {
            var x = x
            while Int(parent[x]) != x { parent[x] = parent[Int(parent[x])]; x = Int(parent[x]) }
            return x
        }
        for layer in layers {
            let bins = layer.geometry.bins
            // Both directions: partner tables are built from each side's gate footprints and differ slightly.
            for partner in layer.partners {
                let other = layers[partner.layer]
                let otherBins = other.geometry.bins
                for ray in 0..<layer.geometry.rays {
                    let n = Int(partner.rayCount[ray])
                    if n == 0 { continue }
                    let start = Int(partner.rayStart[ray])
                    for bin in layer.binLo..<layer.binHi {
                        let g = layer.base + ray * bins + bin
                        if parent[g] < 0 { continue }
                        let lo = Int(partner.binLo[bin]), hi = Int(partner.binHi[bin])
                        if lo > hi { continue }
                        for k in 0..<n {
                            let r2 = (start + k) % other.geometry.rays
                            for b2 in lo...hi {
                                let h = other.base + r2 * otherBins + b2
                                if parent[h] < 0 { continue }
                                let ra = find(g), rb = find(h)
                                if ra != rb { parent[max(ra, rb)] = Int32(min(ra, rb)) }
                            }
                        }
                    }
                }
            }
        }
        // Collect members per root.
        var membersByRoot: [Int: [Int32]] = [:]
        for g in 0..<totalGates where parent[g] >= 0 {
            membersByRoot[find(g), default: []].append(Int32(g))
        }
        let candidates = membersByRoot.values.filter { $0.count >= options.minimumGates }
        // Cheap volume filter before the full statistics.
        let kept = candidates.filter { quickVolume($0) >= options.minimumVolume }
        var label = [Int32](repeating: -1, count: totalGates)
        for (k, members) in kept.enumerated() { for g in members { label[Int(g)] = Int32(k) } }
        let slots = ConcurrentSlots<StormCell>(count: kept.count)
        let labels = label
        parallelFor(kept.count) { k in
            slots.set(k, statistics(members: kept[k], label: labels, labelValue: Int32(k), threshold: t))
        }
        var cells = slots.values()
        cells.sort(by: Self.ranksBefore)
        for i in cells.indices { cells[i].id = i }
        return cells
    }

    /// A cell's VIL and VIL density from its footprint columns. VIL: the largest. VIL density: that column's, or
    /// where it has no 18 dBZ echo top (an unsupported top gate, a top past the ceiling) the density of the column
    /// with the most VIL that has one; a cell whose columns all have VIL 0 (a single covering sweep: nothing to
    /// integrate) has density 0 where a column has a top. NaN (null) only when no column has an 18 dBZ top — before,
    /// the density of the largest-VIL column alone was taken, NaN whenever that column had no top or every VIL was 0.
    public static func vilAndDensity<C: Collection>(vil: [Float], density: [Float], points: C) -> (vil: Double, density: Double)
        where C.Element == Int {
        var best = 0.0, vild = Double.nan, bestWithDensity = -1.0
        for p in points {
            let v = Double(vil[p])
            guard !v.isNaN else { continue }
            best = max(best, v)
            let d = Double(density[p])
            if !d.isNaN && v > bestWithDensity {
                bestWithDensity = v
                vild = d
            }
        }
        return (best, vild)
    }

    /// The ranking order (`Ranking`, VIL by default), with deterministic ties: the score, then max reflectivity,
    /// then the 45 dBZ echo top (none last), then volume, then the centroid (north first, then west first).
    public static let rankingTieBreaks = "then max dBZ, the 45 dBZ echo top, volume"

    /// True when `a` ranks before `b` (see `rankingTieBreaks`).
    public static func ranksBefore(_ a: StormCell, _ b: StormCell) -> Bool {
        func top(_ c: StormCell) -> Double { c.echoTops[45].flatMap { $0.isFinite ? $0 : nil } ?? -1 }
        if a.severityScore != b.severityScore { return a.severityScore > b.severityScore }
        if a.maxReflectivity != b.maxReflectivity { return a.maxReflectivity > b.maxReflectivity }
        if top(a) != top(b) { return top(a) > top(b) }
        if a.volume != b.volume { return a.volume > b.volume }
        if a.centroid.position.latitude != b.centroid.position.latitude {
            return a.centroid.position.latitude > b.centroid.position.latitude
        }
        return a.centroid.position.longitude < b.centroid.position.longitude
    }

    /// The cell containing `seed` (lat/lon) at `threshold`: the lowest sweep's gate above the point if it is ≥
    /// threshold, else the lowest gate ≥ threshold in the column, else the nearest gate ≥ threshold within
    /// `searchRadius` metres on the lowest sweeps. Nil when there is none.
    public func grow(seed: LatLon, threshold: Double? = nil, searchRadius: Double = 3000) -> StormCell? {
        let t = threshold ?? options.threshold
        let (distance, azimuth) = origin.distanceAndAzimuth(to: seed)
        var best: (gate: Int, distance: Double)? = nil
        for layer in layers.sorted(by: { $0.elevation < $1.elevation }) {
            guard let r = options.beam.slantRange(groundDistance: distance, elevation: layer.elevation),
                  let bin = layer.geometry.bin(slantRange: r), bin >= layer.binLo, bin < layer.binHi,
                  let ray = layer.geometry.ray(azimuth: azimuth) else { continue }
            let code = Self.thresholdCode(t, layer.encoding)
            let bins = layer.geometry.bins
            // Search a small polar window around the point.
            let rayRadius = max(0, Int((searchRadius / max(distance, 1) * 180 / .pi / layer.geometry.typicalRayWidth).rounded(.up)))
            let binRadius = Int((searchRadius / layer.geometry.rangeStep).rounded(.up))
            for dr in -min(rayRadius, 20)...min(rayRadius, 20) {
                guard let rr = layer.geometry.neighbourRay(ray, dr) else { continue }
                for b in max(layer.binLo, bin - binRadius)...min(layer.binHi - 1, bin + binRadius) {
                    let c = layer.plane[rr, b]
                    guard c >= code && c != MomentEncoding.nodataCode && !layer.encoding.isRangeFolded(c) else { continue }
                    let ground = layer.groundCentre[b]
                    let a = layer.geometry.azimuthCenter[rr] * .pi / 180
                    let x = ground * sin(a), y = ground * cos(a)
                    let (sx, sy) = (distance * sin(azimuth * .pi / 180), distance * cos(azimuth * .pi / 180))
                    let d = ((x - sx) * (x - sx) + (y - sy) * (y - sy)).squareRoot()
                    if d <= searchRadius && d < (best?.distance ?? .infinity) {
                        best = (layer.base + rr * bins + b, d)
                    }
                }
            }
            if let best, best.distance <= (layer.geometry.rangeStep + distance * layer.geometry.typicalRayWidth * .pi / 180) {
                break   // a gate at the point itself on the lowest possible sweep
            }
        }
        guard let seedGate = best?.gate else { return nil }
        return grow(gate: seedGate, threshold: t)
    }

    /// The cell containing gate (`sweepIndex`, `ray`, `bin`), nil when that gate is below the threshold or not
    /// part of the analysis.
    public func grow(sweepIndex: Int, ray: Int, bin: Int, threshold: Double? = nil) -> StormCell? {
        guard let layer = layers.first(where: { $0.sweepIndex == sweepIndex && bin >= $0.binLo && bin < $0.binHi }),
              ray >= 0, ray < layer.geometry.rays else { return nil }
        return grow(gate: layer.base + ray * layer.geometry.bins + bin, threshold: threshold ?? options.threshold)
    }

    func layerIndex(of gate: Int) -> Int {
        var lo = 0, hi = layers.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if layers[mid].base <= gate { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    @inline(__always) func isOn(_ gate: Int, layer: Layer, code: UInt16) -> Bool {
        let local = gate - layer.base
        let bin = local % layer.geometry.bins
        guard bin >= layer.binLo && bin < layer.binHi else { return false }
        let c = layer.plane.samples[local]
        return c >= code && c != MomentEncoding.nodataCode && !layer.encoding.isRangeFolded(c)
    }

    func grow(gate seed: Int, threshold: Double) -> StormCell? {
        let codes = layers.map { Self.thresholdCode(threshold, $0.encoding) }
        let seedLayer = layerIndex(of: seed)
        guard isOn(seed, layer: layers[seedLayer], code: codes[seedLayer]) else { return nil }
        var visited = [Bool](repeating: false, count: totalGates)
        var queue: [Int32] = [Int32(seed)]
        visited[seed] = true
        var head = 0
        while head < queue.count {
            let g = Int(queue[head]); head += 1
            let li = layerIndex(of: g)
            let layer = layers[li]
            let bins = layer.geometry.bins
            let local = g - layer.base
            let ray = local / bins, bin = local % bins
            func visit(_ h: Int, _ lj: Int) {
                if visited[h] { return }
                if isOn(h, layer: layers[lj], code: codes[lj]) {
                    visited[h] = true
                    queue.append(Int32(h))
                }
            }
            for dr in -1...1 {
                guard let rr = layer.geometry.neighbourRay(ray, dr) else { continue }
                for db in -1...1 where !(dr == 0 && db == 0) {
                    let b2 = bin + db
                    if b2 < layer.binLo || b2 >= layer.binHi { continue }
                    visit(layer.base + rr * bins + b2, li)
                }
            }
            for partner in layer.partners {
                let n = Int(partner.rayCount[ray])
                let lo = Int(partner.binLo[bin]), hi = Int(partner.binHi[bin])
                if n == 0 || lo > hi { continue }
                let other = layers[partner.layer]
                for k in 0..<n {
                    let r2 = (Int(partner.rayStart[ray]) + k) % other.geometry.rays
                    for b2 in lo...hi { visit(other.base + r2 * other.geometry.bins + b2, partner.layer) }
                }
            }
        }
        var label = [Int32](repeating: -1, count: totalGates)
        for g in queue { label[Int(g)] = 0 }
        var cell = statistics(members: queue, label: label, labelValue: 0, threshold: threshold)
        cell.id = 0
        return cell
    }

    // MARK: Statistics

    /// The point of gate `gate` of layer `k`.
    func cellPoint(gate: Int, layer k: Int) -> CellPoint {
        let layer = layers[k]
        let local = gate - layer.base
        let ray = local / layer.geometry.bins, bin = local % layer.geometry.bins
        let ground = layer.groundCentre[bin], a = layer.geometry.azimuthCenter[ray] * .pi / 180
        let x = ground * sin(a), y = ground * cos(a)
        return CellPoint(position: origin.point(x: x, y: y), x: x, y: y, height: layer.height[bin],
                         sweepIndex: layer.sweepIndex, ray: ray, bin: bin)
    }

    /// The largest of `members` (gates of layer `k`) that is not a point target, starting from `first` (their
    /// largest), and the point targets above it (at most 64 are passed over; then the next value stands).
    func weatherMaximum(layer k: Int, members: ArraySlice<Int32>, first: (value: Double, gate: Int32),
                        threshold: Double) -> (best: (value: Double, gate: Int32)?, leftOut: [(value: Double, text: String)]) {
        let layer = layers[k]
        let sweep = volume.sweeps[layer.sweepIndex]
        func reason(_ value: Double, _ gate: Int32) -> PointTargetFilter.Reason? {
            let local = Int(gate) - layer.base
            return pointTargets.reason(sweepIndex: layer.sweepIndex, geometry: layer.geometry, ray: local / layer.geometry.bins,
                                       bin: local % layer.geometry.bins, value: value)
        }
        func text(_ r: PointTargetFilter.Reason, _ value: Double) -> String {
            PointTargetFilter.describe(r, elevation: sweep.elevation, gateLength: sweep.rangeStep, value: value)
        }
        guard options.pointTargets, let firstReason = reason(first.value, first.gate) else { return (first, []) }
        var leftOut = [(first.value, text(firstReason, first.value))]
        let ordered = members.map { g in (value: layer.encoding.value(layer.plane.samples[Int(g) - layer.base]) ?? threshold, gate: g) }
            .sorted { ($0.value, $1.gate) > ($1.value, $0.gate) }
        for candidate in ordered where candidate.gate != first.gate {
            if leftOut.count >= 64 { return (candidate, leftOut) }
            guard let r = reason(candidate.value, candidate.gate) else { return (candidate, leftOut) }
            leftOut.append((candidate.value, text(r, candidate.value)))
        }
        return (nil, leftOut)
    }

    func quickVolume(_ members: [Int32]) -> Double {
        var v = 0.0
        for g in members {
            let li = layerIndex(of: Int(g))
            let layer = layers[li]
            let local = Int(g) - layer.base
            let ray = local / layer.geometry.bins, bin = local % layer.geometry.bins
            v += layer.voronoiFactor[bin] * layer.geometry.azimuthWidth[ray] * .pi / 180
        }
        return v
    }

    func statistics(members: [Int32], label: [Int32], labelValue: Int32, threshold: Double) -> StormCell {
        let sorted = members.sorted()
        var runs: [CellMask.Run] = []
        var volume = 0.0, beamVolume = 0.0
        var areaBySweep: [Int: Double] = [:]
        var maxZ = -Double.infinity
        var maxPoint = CellPoint(position: origin, x: 0, y: 0, height: 0, sweepIndex: -1, ray: -1, bin: -1)
        var wSum = 0.0, wx = 0.0, wy = 0.0, wh = 0.0
        var south = 90.0, north = -90.0, west = 180.0, east = -180.0
        var minH = Double.infinity, maxH = -Double.infinity
        var elevations = Set<Double>()
        var minX = Double.infinity, maxX = -Double.infinity, minY = Double.infinity, maxY = -Double.infinity
        var zdrSum = 0.0, zdrMax = -Double.infinity, zdrN = 0
        var kdpSum = 0.0, kdpMax = -Double.infinity, kdpN = 0
        var rhoMin = Double.infinity, rhoN = 0
        var anyDualPol = false
        var currentLayer = -1
        var zdr: Moment? = nil, kdp: Moment? = nil, rho: Moment? = nil
        var areaByLayer = [Double](repeating: 0, count: layers.count)
        var layerMax = [(value: Double, gate: Int32)](repeating: (-.infinity, -1), count: layers.count)
        var li = 0
        for g in sorted {
            while li + 1 < layers.count && layers[li + 1].base <= Int(g) { li += 1 }
            let layer = layers[li]
            if li != currentLayer {
                currentLayer = li
                let sweep = volume_sweep(layer.sweepIndex)
                zdr = sweep.moments[options.zdrQuantity]
                kdp = sweep.moments[options.kdpQuantity]
                rho = sweep.moments[options.rhohvQuantity]
                if zdr != nil || kdp != nil || rho != nil { anyDualPol = true }
            }
            let bins = layer.geometry.bins
            let local = Int(g) - layer.base
            let ray = local / bins, bin = local % bins
            // Runs.
            if let last = runs.last, last.sweepIndex == layer.sweepIndex, last.ray == ray, last.binEnd == bin {
                runs[runs.count - 1].binEnd = bin + 1
            } else {
                runs.append(CellMask.Run(sweepIndex: layer.sweepIndex, ray: ray, binStart: bin, binEnd: bin + 1))
            }
            let width = layer.geometry.azimuthWidth[ray] * .pi / 180
            let gateVolume = layer.voronoiFactor[bin] * width
            volume += gateVolume
            beamVolume += layer.beamFactor[bin] * width
            let ground = layer.groundCentre[bin]
            areaByLayer[li] += ground * width * layer.groundLength[bin] / 1e6
            let dbz = layer.encoding.value(layer.plane.samples[local]) ?? threshold
            let a = layer.geometry.azimuthCenter[ray] * .pi / 180
            let x = ground * sin(a), y = ground * cos(a)
            let h = layer.height[bin]
            if dbz > layerMax[li].value { layerMax[li] = (dbz, g) }
            let w = gateVolume * pow(10, min(dbz, 56) / 10 * 4 / 7)
            wSum += w; wx += w * x; wy += w * y; wh += w * h
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            minH = min(minH, h); maxH = max(maxH, h)
            if let m = zdr, let v = m.encoding.value(m.plane.samples[local]) { zdrSum += v; zdrMax = max(zdrMax, v); zdrN += 1 }
            if let m = kdp, let v = m.encoding.value(m.plane.samples[local]) { kdpSum += v; kdpMax = max(kdpMax, v); kdpN += 1 }
            if let m = rho, let v = m.encoding.value(m.plane.samples[local]) { rhoMin = min(rhoMin, v); rhoN += 1 }
        }
        for (k, area) in areaByLayer.enumerated() where area > 0 {
            areaBySweep[layers[k].sweepIndex, default: 0] += area
            elevations.insert(layers[k].elevation)
        }
        // Each sweep's maximum with point targets left out, and the cell's from them.
        var sweepMaxima: [SweepMaximum] = []
        var rejected: [(value: Double, text: String)] = []
        var start = 0
        for k in layers.indices where layerMax[k].gate >= 0 {
            while start < sorted.count && Int(sorted[start]) < layers[k].base { start += 1 }
            var end = start
            let limit = layers[k].base + layers[k].geometry.rays * layers[k].geometry.bins
            while end < sorted.count && Int(sorted[end]) < limit { end += 1 }
            let found = weatherMaximum(layer: k, members: sorted[start..<end], first: layerMax[k], threshold: threshold)
            rejected += found.leftOut
            if let best = found.best {
                let point = cellPoint(gate: Int(best.gate), layer: k)
                sweepMaxima.append(SweepMaximum(sweepIndex: layers[k].sweepIndex, elevation: layers[k].elevation,
                                                gateLength: layers[k].geometry.rangeStep, value: best.value, location: point))
                if best.value > maxZ { maxZ = best.value; maxPoint = point }
            }
            start = end
        }
        sweepMaxima.sort { ($0.elevation, $0.sweepIndex) < ($1.elevation, $1.sweepIndex) }
        var maxIsPointTarget = false
        if maxZ == -.infinity, let first = layerMax.indices.max(by: { layerMax[$0].value < layerMax[$1].value }) {
            // Every gate a point target (a cell of clutter): its largest value stands, flagged, and is not also listed as left out.
            maxZ = layerMax[first].value
            maxPoint = cellPoint(gate: Int(layerMax[first].gate), layer: first)
            maxIsPointTarget = true
        }
        let leftOut = rejected.filter { $0.value > maxZ }.sorted { $0.value > $1.value }
        // Bounding box from the plane extremes (corners).
        for (x, y) in [(minX, minY), (minX, maxY), (maxX, minY), (maxX, maxY)] where x.isFinite && y.isFinite {
            let p = origin.point(x: x, y: y)
            south = min(south, p.latitude); north = max(north, p.latitude)
            west = min(west, p.longitude); east = max(east, p.longitude)
        }
        let cx = wSum > 0 ? wx / wSum : 0, cy = wSum > 0 ? wy / wSum : 0, ch = wSum > 0 ? wh / wSum : 0
        let centroid = CellPoint(position: origin.point(x: cx, y: cy), x: cx, y: cy, height: ch,
                                 sweepIndex: -1, ray: -1, bin: -1)

        // Column statistics on a local grid around the cell.
        let spacing = max(100, options.columnGridSpacing)
        let margin = spacing * 2
        let grid = GroundGrid(spacing: spacing, x: (minX - margin)...(maxX + margin), y: (minY - margin)...(maxY + margin))
        let plan = ColumnPlan(geometry: columnGeometry, grid: grid)
        var columnOptions = ColumnProducts.Options()
        columnOptions.quantity = options.quantity
        columnOptions.echoTopThresholds = Array(Set(options.echoTopThresholds + [18, 45])).sorted()
        columnOptions.vilCap = options.vilCap
        columnOptions.freezingLevel = options.freezingLevel
        columnOptions.freezingLevelField = options.freezingLevelField
        columnOptions.minus20Level = options.minus20Level
        columnOptions.minus20Field = options.minus20Field
        columnOptions.echoTopRequiresSupport = options.echoTopRequiresSupport
        columnOptions.echoTopCeiling = options.echoTopCeiling
        let columns = plan.evaluate(volume: volume_all(), options: columnOptions)
        // Footprint: grid points whose column contains a member gate.
        let groupCount = plan.groupCount
        var layerOfMember: [Int: Int] = [:]
        for (mi, sweepIndex) in plan.memberSweeps.enumerated() {
            if let li = layers.firstIndex(where: { $0.sweepIndex == sweepIndex }) { layerOfMember[mi] = li }
        }
        var footprintPoints: [Int] = []
        for p in 0..<grid.count {
            for gi in 0..<groupCount {
                let local = plan.gate[p * groupCount + gi]
                if local < 0 { continue }
                guard let li = layerOfMember[Int(plan.member[p * groupCount + gi])] else { continue }
                if label[layers[li].base + Int(local)] == labelValue { footprintPoints.append(p); break }
            }
        }
        var tops: [Double: Double] = [:], open: [Double: Bool] = [:]
        for field in columns.echoTops where options.echoTopThresholds.contains(where: { abs($0 - field.threshold) < 1e-9 }) {
            var best = -Double.infinity, bestOpen = false
            for p in footprintPoints {
                let v = Double(field.top[p])
                if !v.isNaN && v > best { best = v; bestOpen = field.upperBound[p].isNaN }
            }
            tops[field.threshold] = best.isFinite ? best : .nan
            open[field.threshold] = best.isFinite ? bestOpen : false
        }
        var poh: Double? = columns.probabilityOfHail == nil ? nil : 0
        var pohTop: Double?
        var pohPoint: Int?
        let h45 = columns.echoTops.first { abs($0.threshold - 45) < 0.5 }?.interpolated
        for p in footprintPoints {
            guard let ph = columns.probabilityOfHail, !ph[p].isNaN else { continue }
            let top = h45.map { Double($0[p]) }.flatMap { $0.isNaN ? nil : $0 }
            if pohPoint == nil || Double(ph[p]) > (poh ?? 0) || (Double(ph[p]) == poh && (top ?? 0) > (pohTop ?? 0)) {
                poh = Double(ph[p])
                pohTop = top
                pohPoint = p
            }
        }
        // The footprint column nearest the centroid (levels and sampling when no column stands out).
        let centroidPoint = footprintPoints.min { a, b in
            func d(_ p: Int) -> Double {
                let dx = grid.x(column: p % grid.nx) - cx, dy = grid.y(row: p / grid.nx) - cy
                return dx * dx + dy * dy
            }
            return d(a) < d(b)
        }
        var freezingLevel: Double? = nil
        if let levels = columns.freezingLevels, let p = pohPoint ?? centroidPoint, levels[p].isFinite {
            freezingLevel = Double(levels[p])
        }
        var pohRange: ClosedRange<Double>?, pohReliability: Double?
        if let p = pohPoint, let lo = columns.pohLow?[p], let hi = columns.pohHigh?[p], !lo.isNaN, !hi.isNaN, lo <= hi {
            pohRange = Double(lo)...Double(hi)
            pohReliability = columns.pohReliability.map { Double($0[p]) }
        }
        let hail = columns.hail.flatMap { Self.cellHail($0, points: footprintPoints, centroidPoint: centroidPoint, levels: columns.freezingLevels) }
        // HHI from the largest H45 − H0 over the footprint (not clipped like POH), and its range at that column.
        var hhi: Double? = poh == nil ? nil : 0, hhiRange: ClosedRange<Double>? = nil
        var thi: Double? = hhi, thiRange: ClosedRange<Double>? = nil, hhiH0: Double?
        var openTop: OpenTop45Estimate?
        if poh != nil, let levels = columns.freezingLevels, let e45 = columns.echoTops.first(where: { abs($0.threshold - 45) < 0.5 }) {
            var best = -Double.infinity, at: Int?
            // With FMI's open-top estimate where the top is open, the measured top elsewhere.
            var openColumns = 0, bestX = -Double.infinity, atX: Int?
            for p in footprintPoints where !e45.interpolated[p].isNaN && levels[p].isFinite {
                let d = Double(e45.interpolated[p]) - Double(levels[p])
                if d > best { best = d; at = p }
                let x = e45.extrapolated[p]
                if !x.isNaN { openColumns += 1 }
                let dx = x.isNaN ? d : Double(x) - Double(levels[p])
                if dx > bestX { bestX = dx; atX = p }
            }
            if let p = at {
                let h0 = Double(levels[p])
                hhi = FMIHailIndex.hhi(deltaH: best)
                thi = FMIHailIndex.thi(deltaH: best, freezingLevel: h0)
                hhiH0 = h0
                let lo = Double(e45.bracketLow[p]), hi = Double(e45.bracketHigh[p])
                if !lo.isNaN, !hi.isNaN {
                    let a = FMIHailIndex.hhi(deltaH: lo - h0), b = FMIHailIndex.hhi(deltaH: hi - h0)
                    hhiRange = min(a, b)...max(a, b)
                    let c = FMIHailIndex.thi(deltaH: lo - h0, freezingLevel: h0), d = FMIHailIndex.thi(deltaH: hi - h0, freezingLevel: h0)
                    thiRange = min(c, d)...max(c, d)
                }
            }
            if openColumns > 0, let p = atX {
                let h0 = Double(levels[p])
                openTop = OpenTop45Estimate(columns: openColumns, echoTop45: bestX + h0, freezingLevel: h0,
                                            extrapolated: !e45.extrapolated[p].isNaN,
                                            poh: ColumnProducts.probabilityOfHail(deltaH: bestX), hhi: FMIHailIndex.hhi(deltaH: bestX),
                                            thi: FMIHailIndex.thi(deltaH: bestX, freezingLevel: h0))
            }
        }
        let (vil, vild) = Self.vilAndDensity(vil: columns.vil, density: columns.vilDensity, points: footprintPoints)
        var footprintKeys = Set<Int64>()
        for p in footprintPoints {
            footprintKeys.insert(CellMask.footprintKey(x: grid.x(column: p % grid.nx), y: grid.y(row: p / grid.nx)))
        }
        let dual = anyDualPol ? DualPolarisationStatistics(
            meanZDR: zdrN > 0 ? zdrSum / Double(zdrN) : nil, maxZDR: zdrN > 0 ? zdrMax : nil,
            meanKDP: kdpN > 0 ? kdpSum / Double(kdpN) : nil, maxKDP: kdpN > 0 ? kdpMax : nil,
            minRHOHV: rhoN > 0 ? rhoMin : nil, zdrGates: zdrN, kdpGates: kdpN, rhohvGates: rhoN) : nil
        let et45 = tops[45] ?? .nan
        let score: Double
        switch options.ranking {
        case .vil: score = vil
        case .maxReflectivity: score = maxZ
        case .echoTop45: score = et45.isNaN ? 0 : et45
        case .volume: score = volume
        }
        return StormCell(id: 0, time: self.volume.nominalTime, threshold: threshold, mask: CellMask(runs: runs),
                         gateCount: members.count, volume: volume, beamVolume: beamVolume, areaBySweep: areaBySweep,
                         footprintArea: Double(footprintPoints.count) * spacing * spacing / 1e6,
                         maxReflectivity: maxZ, maxLocation: maxPoint,
                         maxLeftOut: Array(leftOut.prefix(3).map(\.text)), maxLeftOutCount: leftOut.count,
                         maxIsPointTarget: maxIsPointTarget, sweepMaxima: sweepMaxima, centroid: centroid, echoTops: tops,
                         echoTopsOpen: open, vil: vil, vilDensity: vild, probabilityOfHail: poh, freezingLevel: freezingLevel,
                         pohEchoTop: poh == nil ? nil : pohTop, pohRange: pohRange, pohReliability: pohReliability, hail: hail,
                         hhi: hhi, hhiRange: hhiRange, hhiFreezingLevel: hhiH0, thi: thi, thiRange: thiRange, openTop45: openTop,
                         dualPolarisation: dual, boundingBox: (south, north, west, east),
                         heightRange: minH <= maxH ? minH...maxH : 0...0, elevations: elevations.sorted(),
                         scanElevations: Array(Set(layers.map(\.elevation))).sorted(),
                         footprint: footprintKeys.sorted(), severityScore: score)
    }

    /// A cell's hail indices from its footprint columns: SHI, MESH and POSH where SHI is largest; the largest
    /// reflectivity at −20 °C and the highest 50 dBZ top above −20 °C. Nil when no footprint column has the levels.
    static func cellHail(_ h: ColumnProducts.HailIndices, points: [Int], centroidPoint: Int?, levels: [Float]?) -> CellHailIndices? {
        var best: Int?
        for p in points where !h.shi[p].isNaN {
            if best == nil || h.shi[p] > h.shi[best!] { best = p }
        }
        guard let levels, let p = best ?? centroidPoint, levels[p].isFinite, h.minus20Levels[p].isFinite else { return nil }
        func range(_ a: Float, _ b: Float) -> ClosedRange<Double> {
            let lo = a.isNaN ? 0 : Double(a), hi = b.isNaN ? lo : Double(b)
            return min(lo, hi)...max(lo, hi)
        }
        let shi = h.shi[p].isNaN ? 0 : Double(h.shi[p])
        let shiRange = best == nil ? 0...0 : range(h.shiLow[p], h.shiHigh[p])
        // POSH bounds from the SHI bounds with the column's warning threshold: POSH grows with SHI.
        func posh(_ s: Double) -> Double {
            h.warningThreshold[p].isNaN ? 0 : SevereHail.probability(shi: s, warningThreshold: Double(h.warningThreshold[p]))
        }
        var z20: Double? = nil
        var z20Point: Int?
        for q in points where !h.reflectivityAtMinus20[q].isNaN {
            let v = Double(h.reflectivityAtMinus20[q])
            if z20 == nil || v > z20! { z20 = v; z20Point = q }
        }
        var top: Double? = nil, topRange: ClosedRange<Double>? = nil
        for q in points where !h.top50AboveMinus20[q].isNaN {
            let v = Double(h.top50AboveMinus20[q])
            if top == nil || v > top! {
                top = v
                let lo = Double(h.top50AboveMinus20Low[q]), hi = Double(h.top50AboveMinus20High[q])
                topRange = lo.isNaN || hi.isNaN ? nil : lo...hi
            }
        }
        let samplingPoint = z20Point ?? centroidPoint ?? p
        return CellHailIndices(shi: shi, shiRange: shiRange, mesh: SevereHail.mesh(shi: shi),
                               meshRange: SevereHail.mesh(shi: shiRange.lowerBound)...SevereHail.mesh(shi: shiRange.upperBound),
                               posh: h.posh[p].isNaN ? 0 : Double(h.posh[p]),
                               poshRange: posh(shiRange.lowerBound)...posh(shiRange.upperBound),
                               freezingLevel: Double(levels[p]), minus20Level: Double(h.minus20Levels[p]),
                               sampling: HailSampling(rawValue: h.sampling[p]), reflectivityAtMinus20: z20,
                               minus20Sampling: HailSampling(rawValue: h.sampling[samplingPoint]),
                               top50AboveMinus20: top, top50AboveMinus20Range: topRange)
    }

    private func volume_sweep(_ index: Int) -> Sweep { volume.sweeps[index] }
    private func volume_all() -> RadarVolume { volume }
}
