import Foundation
import RadarCore
import Testing

/// The 45 dBZ top POH is computed from (Lakshmanan et al. 2013 interpolation between tilts) when the tilt above
/// has a gate at the threshold that the echo-top rule did not accept (no supporting neighbour along the ray).
@Suite("Products: the hail echo top")
struct ProductsHailTopTests {
    /// A 5° tilt with 52 dBZ and a 9° tilt whose gate over the point reads 46.5 dBZ between `neighbours`.
    static func volume(neighbours: Double, ground: Double) -> RadarVolume {
        let beam = BeamGeometry.standard
        let target = Int((beam.slantRange(groundDistance: ground, elevation: 9)! / 500).rounded(.down))
        func sweep(_ elevation: Double, _ field: @escaping Synthetic.Field) -> Sweep {
            Synthetic.sweep(elevation: elevation, bins: 180, rangeStep: 500, moments: [
                .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 180, rangeStep: 500, elevation: elevation,
                                        encoding: DerivedEncoding.decibel, field: field)])
        }
        let low = sweep(5) { _, r, _ in r > 30_000 && r < 80_000 ? 52 : -.infinity }
        let high = sweep(9) { _, r, _ in
            let bin = Int(r / 500)
            if bin == target { return 46.5 }
            if abs(bin - target) == 1 { return neighbours }
            return r > 30_000 && r < 80_000 ? 30 : -.infinity
        }
        return Synthetic.volume([low, high])
    }

    static func column(neighbours: Double) throws -> (centre: Float, top: Float, upper: Float, interpolated: Float, poh: Float) {
        let ground = 55_000.0
        let grid = GroundGrid(spacing: 500, x: -500...500, y: (ground - 500)...(ground + 500))
        var options = ColumnProducts.Options()
        options.echoTopThresholds = [45]
        options.freezingLevel = 3000
        let volume = Self.volume(neighbours: neighbours, ground: ground)
        let p = try #require(grid.index(x: 0, y: ground))
        let r = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        options.echoTopReference = .beamCentre
        let c = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let e = r.echoTops[0]
        return (c.echoTops[0].top[p], e.top[p], e.upperBound[p], e.interpolated[p], try #require(r.probabilityOfHail)[p])
    }

    /// Regression (Kuopio 14:55, cell 0): the unaccepted 46.5 dBZ gate pinned the interpolated top to the upper
    /// beam's centre (f clamped to 1), whatever its neighbours. It now takes its neighbours' larger value: a
    /// marginal echo (44.5) keeps most of the height, a speckle gate (20) almost none.
    @Test func anUnacceptedGateAboveTakesItsNeighboursValue() throws {
        let marginal = try Self.column(neighbours: 44.5)
        // The beam-top echo top is the 5° gate's: the 9° gate is not accepted.
        #expect(marginal.top > marginal.centre && marginal.top < marginal.centre + 1000)
        let span = marginal.upper - marginal.centre
        #expect(span > 3000)
        let f = (52 - 45) / (52 - 44.5) as Float
        #expect(abs(marginal.interpolated - (marginal.centre + f * span)) < 60)
        #expect(marginal.interpolated < marginal.upper - 150)            // not pinned to the 9° centre
        let speckle = try Self.column(neighbours: 20)
        #expect(abs(speckle.interpolated - (speckle.centre + (7 / 32) * span)) < 60)
        // POH follows the interpolated top.
        for c in [marginal, speckle] {
            #expect(abs(c.poh - Float(min(1, max(0, 0.319 + 0.133 * (Double(c.interpolated) - 3000) / 1000)))) < 1e-4)
        }
        #expect(speckle.poh < marginal.poh)
    }

    /// Kuopio 28 June 2009, 14:55, the top cell (manual figure 6.x): POH 100 % with a beam-top ET45 of 5.9 km is
    /// right. Over the core the 5° tilt (5.3 km) has 52–54 dBZ and the 9° tilt (9.2 km) 44–46.5 dBZ: the 45 dBZ
    /// crossing lies near 8.7 km, so H45 − H0 ≈ 5.7 km (H0 3.0 km) and POH = 0.319 + 0.133 · 5.7 > 1. Nothing is
    /// extrapolated above the 9° beam.
    @Test(.enabled(if: ProductFixtures.hasSupercell, ProductFixtures.missing))
    func kuopio1455TopCellHasAHighInterpolatedTop() throws {
        let volume = try ODIMReader.read(url: ProductFixtures.url("fmi-supercell-2009", "200906281455_fikuo_PVOL.h5"))
        let grid = GroundGrid(spacing: 500, x: -8000...2000, y: 50_000...60_000)
        var options = ColumnProducts.Options()
        options.echoTopThresholds = [18, 45]
        options.freezingLevel = 3000
        let r = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let e45 = try #require(r.echoTop(threshold: 45))
        var highest: Float = 0, beamTop: Float = 0
        for p in 0..<grid.count where !e45.interpolated[p].isNaN {
            if !e45.upperBound[p].isNaN { #expect(e45.interpolated[p] <= e45.upperBound[p] + 0.5) }
            highest = max(highest, e45.interpolated[p])
            beamTop = max(beamTop, e45.top[p])
        }
        print(String(format: "[hail top] Kuopio 14:55 core: interpolated H45 up to %.0f m, beam-top ET45 up to %.0f m", highest, beamTop))
        #expect(beamTop < 6100)
        #expect(highest > 8100 && highest < 9300)
        // The cell's POH and the top behind it.
        var o = CellSegmentation.Options()
        o.freezingLevel = 3000
        let cells = try CellSegmentation(volume: volume, options: o).segment()
        let top = try #require(cells.max { $0.vil < $1.vil })
        #expect(top.probabilityOfHail == 1)
        let h45 = try #require(top.pohEchoTop)
        #expect(h45 > 8100 && h45 - (top.echoTops[45] ?? 0) > 2000)
    }
}
