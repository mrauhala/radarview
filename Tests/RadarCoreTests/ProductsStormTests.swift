import Foundation
import RadarCore
import Testing

/// Synthetic 3D reflectivity: Gaussian cores with flat tops, sampled through a small PPI volume.
enum Storms {
    struct Core {
        var x: Double
        var y: Double
        var peak: Double
        var sigma: Double
        var top: Double
        var zdr: Double = 1
    }

    static let elevations: [Double] = [0.5, 1.5, 2.5, 4, 6, 9, 13, 19]

    static func reflectivity(_ cores: [Core], x: Double, y: Double, h: Double) -> Double {
        var best = -Double.infinity
        for c in cores where h <= c.top {
            let d2 = ((x - c.x) * (x - c.x) + (y - c.y) * (y - c.y)) / (c.sigma * c.sigma)
            best = max(best, c.peak - 6 * d2)                    // −6 dB per σ² (parabolic in dB)
        }
        return best
    }

    static func volume(_ cores: [Core], time: Date = Synthetic.time, bins: Int = 240, rangeStep: Double = 500,
                       extraSweeps: [Sweep] = []) -> RadarVolume {
        let sweeps = elevations.map { el -> Sweep in
            let field: Synthetic.Field = { a, r, e in
                let p = Synthetic.xy(a, r, e)
                let z = reflectivity(cores, x: p.x, y: p.y, h: Synthetic.height(r, e))
                return z < 0 ? -.infinity : z
            }
            let zdrField: Synthetic.Field = { a, r, e in
                let p = Synthetic.xy(a, r, e)
                let h = Synthetic.height(r, e)
                guard reflectivity(cores, x: p.x, y: p.y, h: h) >= 0 else { return -.infinity }
                return cores.min { hypot(p.x - $0.x, p.y - $0.y) < hypot(p.x - $1.x, p.y - $1.y) }?.zdr
            }
            return Synthetic.sweep(elevation: el, bins: bins, rangeStep: rangeStep, startTime: time, endTime: time, moments: [
                .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: rangeStep, elevation: el,
                                        encoding: DerivedEncoding.decibel, field: field),
                .zdr: Synthetic.moment(.zdr, rays: 360, bins: bins, rangeStep: rangeStep, elevation: el,
                                       encoding: DerivedEncoding.decibel, field: zdrField),
            ])
        }
        return Synthetic.volume(sweeps + extraSweeps, time: time)
    }
}

@Suite("Products: column products")
struct ColumnProductsTests {
    /// Independent single-column reference: every sweep's gate above (x, y), beam heights from BeamGeometry.
    static func reference(_ volume: RadarVolume, x: Double, y: Double, threshold: Double, cap: Double)
        -> (top: Double?, vil: Double?, maxZ: Double?) {
        let beam = BeamGeometry.standard
        let s = (x * x + y * y).squareRoot()
        var azimuth = atan2(x, y) * 180 / .pi
        if azimuth < 0 { azimuth += 360 }
        var column: [(h: Double, top: Double, z: Double?)] = []
        for sweep in volume.sweeps.sorted(by: { $0.elevation < $1.elevation }) where sweep.elevation < 80 {
            guard let r = beam.slantRange(groundDistance: s, elevation: sweep.elevation),
                  let m = sweep.moments[.dbzh], let bin = SweepGeometry(sweep).bin(slantRange: r),
                  let ray = SweepGeometry(sweep).ray(azimuth: azimuth) else { continue }
            let code = m.plane[ray, bin]
            let z: Double? = code == MomentEncoding.undetectCode ? -.infinity : m.encoding.value(code)
            let rt = beam.slantRange(groundDistance: s, elevation: sweep.elevation + 0.5) ?? r
            column.append((beam.heightAboveAntenna(range: r, elevation: sweep.elevation) + volume.site.height,
                           beam.heightAboveAntenna(range: rt, elevation: sweep.elevation + 0.5) + volume.site.height, z))
        }
        let top = column.last { ($0.z ?? -.infinity) >= threshold }?.top
        var vil = 0.0
        for k in 1..<column.count {
            guard let a = column[k - 1].z, let b = column[k].z else { continue }
            let za = a == -.infinity ? 0 : pow(10, min(a, cap) / 10), zb = b == -.infinity ? 0 : pow(10, min(b, cap) / 10)
            let mean = (za + zb) / 2
            if mean > 0 { vil += 3.44e-6 * pow(mean, 4.0 / 7) * (column[k].h - column[k - 1].h) }
        }
        let maxZ = column.compactMap(\.z).filter { $0 > -.infinity }.max()
        return (top, vil, maxZ)
    }

    @Test func matchesAnIndependentColumnComputation() throws {
        let cores = [Storms.Core(x: 20_000, y: 45_000, peak: 62, sigma: 6000, top: 9000),
                     Storms.Core(x: -60_000, y: -30_000, peak: 48, sigma: 4000, top: 6000)]
        let volume = Storms.volume(cores)
        let grid = GroundGrid(spacing: 1000, halfExtent: 110_000)
        var options = ColumnProducts.Options()
        options.echoTopThresholds = [18, 45]
        options.freezingLevel = 3000
        let result = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let et18 = try #require(result.echoTop(threshold: 18)), et45 = try #require(result.echoTop(threshold: 45))
        var checked = 0
        for (x, y) in [(20_000.0, 45_000.0), (24_000, 41_000), (-60_000, -30_000), (-57_000, -28_000), (5000, 30_000)] {
            let p = try #require(grid.index(x: x, y: y))
            let px = grid.x(column: p % grid.nx), py = grid.y(row: p / grid.nx)
            let ref = Self.reference(volume, x: px, y: py, threshold: 18, cap: 56)
            #expect(result.covered[p])
            if let top = ref.top { #expect(abs(Double(et18.top[p]) - top) < 1, "ET18 at \(x), \(y)") }
            else { #expect(et18.top[p].isNaN) }
            #expect(abs(Double(result.vil[p]) - (ref.vil ?? 0)) < 0.01 * max(1, ref.vil ?? 0), "VIL at \(x), \(y)")
            if let z = ref.maxZ { #expect(abs(Double(result.columnMax[p]) - z) < 0.01) }
            checked += 1
        }
        #expect(checked == 5)
        // Storm A reaches 45 dBZ high up; B (peak 48 at 6 km) lower; POH follows ET45 − H0 (interpolated tops).
        let a = try #require(grid.index(x: 20_000, y: 45_000)), b = try #require(grid.index(x: -60_000, y: -30_000))
        #expect(et45.top[a] > et45.top[b])
        let poh = try #require(result.probabilityOfHail)
        #expect(approx(Double(poh[a]), min(1, max(0, 0.319 + 0.133 * (Double(et45.interpolated[a]) - 3000) / 1000)), 1e-4))
        #expect(result.vilDensity[a] > 0
                && approx(Double(result.vilDensity[a]), Double(result.vil[a] / et18.interpolated[a] * 1000), 1e-4))
        // The open/closed top: the upper bound is the next beam centre above, NaN only above the highest sweep.
        #expect(!et18.upperBound[a].isNaN && et18.upperBound[a] > et18.top[a] - 2000)
        #expect(result.elevations == Storms.elevations)
    }

    /// Regression: POH and VIL density took the displayed echo top, the beam's *top* edge by default — half a beam
    /// width (over 1 km at 100 km) above the gate — which enlarged the area with POH ≥ 50 % in the 2009 Kuopio case
    /// by about 40 % (14:30, 2 km grid ±200 km, H0 3.0 km: 53 points with the beam top, 38 with the interpolated
    /// top). They now use the interpolated top (Lakshmanan et al. 2013) whatever `echoTopReference` says.
    @Test func hailProductsUseTheInterpolatedTopWhateverTheReference() throws {
        let volume = Storms.volume([Storms.Core(x: 20_000, y: 85_000, peak: 62, sigma: 8000, top: 9000)])
        let grid = GroundGrid(spacing: 2000, halfExtent: 110_000)
        var options = ColumnProducts.Options()
        options.freezingLevel = 3000
        let beamTop = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        options.echoTopReference = .beamCentre
        let beamCentre = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let pohTop = try #require(beamTop.probabilityOfHail), pohCentre = try #require(beamCentre.probabilityOfHail)
        let et45 = try #require(beamTop.echoTop(threshold: 45)), centre45 = try #require(beamCentre.echoTop(threshold: 45))
        func poh(_ top: Float) -> Float { Float(min(1, max(0, 0.319 + 0.133 * (Double(top) - 3000) / 1000))) }
        var compared = 0, differFromBeamTop = 0
        for p in 0..<grid.count where !et45.top[p].isNaN {
            #expect(pohTop[p] == pohCentre[p] && beamTop.vilDensity[p].bitPattern == beamCentre.vilDensity[p].bitPattern)
            // The interpolated top lies between the top gate's centre and the next beam centre above.
            #expect(et45.interpolated[p] >= centre45.top[p] - 0.01)
            if !et45.upperBound[p].isNaN { #expect(et45.interpolated[p] <= et45.upperBound[p] + 0.01) }
            #expect(abs(pohTop[p] - poh(et45.interpolated[p])) < 1e-5)
            if abs(poh(et45.top[p]) - pohTop[p]) > 0.01 { differFromBeamTop += 1 }
            compared += 1
        }
        #expect(compared > 20)
        #expect(differFromBeamTop > 0)          // the reference matters in this storm
    }

    @Test func capAndExcludedSweeps() throws {
        let hot = Storms.volume([Storms.Core(x: 0, y: 40_000, peak: 72, sigma: 30_000, top: 5000)])
        let capped = Storms.volume([Storms.Core(x: 0, y: 40_000, peak: 56, sigma: 1e9, top: 5000)])
        let grid = GroundGrid(spacing: 2000, x: -2000...2000, y: 38_000...42_000)
        let a = try ColumnProducts.compute(volume: hot, grid: grid)
        let b = try ColumnProducts.compute(volume: capped, grid: grid)
        let p = try #require(grid.index(x: 0, y: 40_000))
        #expect(approx(Double(a.vil[p]), Double(b.vil[p]), 0.05 * Double(b.vil[p])))
        // A birdbath sweep full of echo changes nothing.
        let bird = Synthetic.sweep(elevation: 90, bins: 100, rangeStep: 100, moments: [
            .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 100, rangeStep: 100, elevation: 90,
                                    encoding: DerivedEncoding.decibel) { _, _, _ in 60 }])
        let withBird = Storms.volume([Storms.Core(x: 0, y: 40_000, peak: 56, sigma: 1e9, top: 5000)], extraSweeps: [bird])
        let c = try ColumnProducts.compute(volume: withBird, grid: grid)
        #expect(c.vil == b.vil && c.echoTops[0].top == b.echoTops[0].top)
        #expect(!c.sweepIndices.contains(Storms.elevations.count))
    }
}

@Suite("Products: cells and tracking")
struct CellTests {
    @Test func segmentsTwoStormsWithStatistics() throws {
        let a = Storms.Core(x: 30_000, y: 40_000, peak: 58, sigma: 5000, top: 10_000, zdr: 2)
        let b = Storms.Core(x: -50_000, y: -20_000, peak: 46, sigma: 3000, top: 6000, zdr: 0.5)
        let volume = Storms.volume([a, b])
        var options = CellSegmentation.Options()
        options.freezingLevel = 3000
        let segmentation = try CellSegmentation(volume: volume, options: options)
        let cells = segmentation.segment()
        #expect(cells.count == 2)
        let first = try #require(cells.first), second = try #require(cells.last)
        #expect(first.id == 0 && second.id == 1)
        #expect(abs(first.maxReflectivity - 58) < 1 && abs(second.maxReflectivity - 46) < 1)
        #expect(hypot(first.centroid.x - a.x, first.centroid.y - a.y) < 1500)
        #expect(hypot(second.centroid.x - b.x, second.centroid.y - b.y) < 1500)
        #expect(hypot(first.maxLocation.x - a.x, first.maxLocation.y - a.y) < 1500)
        #expect(first.vil > second.vil && first.volume > second.volume)
        #expect((first.echoTops[45] ?? 0) > (second.echoTops[45] ?? .infinity) || second.echoTops[45]?.isNaN == true)
        #expect((first.echoTops[18] ?? 0) > 8000)
        #expect(approx(first.dualPolarisation?.meanZDR, 2, 0.02) && approx(second.dualPolarisation?.meanZDR, 0.5, 0.02))
        #expect(first.heightRange.upperBound <= 10_000 + 600)
        #expect(Set(first.areaBySweep.keys) == Set(first.mask.runs.map(\.sweepIndex)))
        #expect(first.gateCount == first.mask.runs.reduce(0) { $0 + $1.binEnd - $1.binStart })
        // Footprint of a parabolic core above 35 dBZ: radius σ·√((58 − 35)/6) ≈ 9.8 km at the base.
        #expect(abs(first.footprintArea - .pi * 9.8 * 9.8) < 0.35 * .pi * 9.8 * 9.8)
        #expect((first.probabilityOfHail ?? 0) > 0.9)
        // Seeded growth reproduces the segmented cell; raising the threshold shrinks it.
        let grown = try #require(segmentation.grow(seed: first.centroid.position))
        #expect(grown.gateCount == first.gateCount)
        let core = try #require(segmentation.grow(seed: first.centroid.position, threshold: 50))
        #expect(core.gateCount < first.gateCount && core.maxReflectivity == first.maxReflectivity)
        #expect(segmentation.grow(seed: LatLon(Synthetic.site).point(x: 80_000, y: 80_000)) == nil)
    }

    static func frames(_ positions: [[(Double, Double)]], peak: Double = 52, sigma: Double = 3500) throws -> [[StormCell]] {
        try positions.enumerated().map { k, list in
            let volume = Storms.volume(list.map { Storms.Core(x: $0.0, y: $0.1, peak: peak, sigma: sigma, top: 8000) },
                                       time: Synthetic.time.addingTimeInterval(Double(k) * 300))
            return try CellSegmentation(volume: volume).segment()
        }
    }

    @Test func tracksMotion() throws {
        // A moves at (10, 5) m/s, B stays.
        let centres: [[(Double, Double)]] = (0..<6).map { (k: Int) -> [(Double, Double)] in
            let step = Double(k)
            let moving: (Double, Double) = (20_000 + 3000 * step, 30_000 + 1500 * step)
            return [moving, (-40_000, -10_000)]
        }
        let frames = try Self.frames(centres)
        let result = CellTracker.track(frames: frames)
        let long = result.tracks.filter { $0.points.count == 6 }
        #expect(long.count == 2)
        let moving = try #require(long.first { ($0.motion?.speed ?? 0) > 5 })
        let still = try #require(long.first { ($0.motion?.speed ?? 99) < 1 })
        let u: Double = moving.motion?.u ?? 0
        let v: Double = moving.motion?.v ?? 0
        #expect(abs(u - 10) < 1)
        #expect(abs(v - 5) < 1)
        #expect(still.points.allSatisfy { $0.event == .start || $0.event == .continued })
        #expect(result.trackIDs.allSatisfy { Set($0).count == $0.count })
    }

    @Test func mergeAndSplit() throws {
        // C and D approach at 15 m/s each and merge; reversed in time they split.
        let positions: [[(Double, Double)]] = (0..<6).map { k in
            let half = max(0, 14_000 - 4500 * Double(k))
            return half > 0 ? [(-half, 40_000), (half, 40_000)] : [(0, 40_000)]
        }
        let merging = CellTracker.track(frames: try Self.frames(positions))
        #expect(merging.tracks.contains { $0.mergedInto != nil })
        #expect(merging.tracks.contains { t in t.points.contains { $0.event == .merger && !$0.mergedFrom.isEmpty } })
        let splitting = CellTracker.track(frames: try Self.frames(positions.reversed()))
        let fragment = try #require(splitting.tracks.first { $0.splitFrom != nil })
        #expect(fragment.points.first?.event == .split)
        #expect(splitting.tracks.filter { $0.points.count >= 4 }.count >= 1)
    }

    @Test func commonSweepsCompareLikeWithLike() {
        func volume(_ layout: [(Double, Double)]) -> RadarVolume {
            Synthetic.volume(layout.map { el, step in
                Synthetic.sweep(elevation: el, bins: 10, rangeStep: step, moments: [
                    .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 10, rangeStep: step, elevation: el,
                                            encoding: DerivedEncoding.decibel) { _, _, _ in 0 }])
            })
        }
        // FMI 2009: base 0.3/1.5/3/5/9 at 500 m in every file, extras differ.
        let a = volume([(0.3, 500), (1.5, 500), (3, 500), (5, 500), (9, 500), (2, 500), (7, 500), (45, 500)])
        let b = volume([(0.3, 500), (1.5, 500), (3, 500), (5, 500), (9, 500), (6, 250), (2, 250), (0.3, 125)])
        let c = volume([(0.3, 500), (1.5, 500), (3, 500), (5, 500), (9, 500)])
        let common = CellTracker.commonSweeps([a, b, c])
        #expect(common == [Set(0...4), Set(0...4), Set(0...4)])
    }
}
