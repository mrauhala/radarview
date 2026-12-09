import Foundation
import RadarModel
import Testing
@testable import RadarCore

/// Defects found while the user manual was written: the cell table's order, the new-updraft cue and the VAD's scan
/// ceiling.
struct ManualDefectCoreTests {
    /// The cell table says "by VIL" and means it: VIL, then max dBZ, the 45 dBZ top, volume and position.
    @Test func cellRankingIsVILWithDeterministicTies() throws {
        let volume = Storms.volume([Storms.Core(x: 30_000, y: 40_000, peak: 55, sigma: 4000, top: 9000)])
        let cell = try #require(try CellSegmentation(volume: volume).segment().first)
        var a = cell, b = cell
        b.severityScore = cell.severityScore + 1
        #expect(CellSegmentation.ranksBefore(b, a) && !CellSegmentation.ranksBefore(a, b), "higher VIL first")
        b = cell
        b.maxReflectivity += 2
        #expect(CellSegmentation.ranksBefore(b, a), "same VIL: higher max dBZ first")
        b = cell
        b.echoTops[45] = (cell.echoTops[45] ?? 5000) + 1000
        #expect(CellSegmentation.ranksBefore(b, a), "then the higher 45 dBZ top")
        b = cell
        b.echoTops[45] = .nan
        #expect(CellSegmentation.ranksBefore(a, b), "a cell without a 45 dBZ top after one with it")
        b = cell
        b.volume += 1
        #expect(CellSegmentation.ranksBefore(b, a), "then the larger volume")
        b = cell
        b.centroid.position.latitude += 0.1
        #expect(CellSegmentation.ranksBefore(b, a), "all equal: north first")
        a = cell
        #expect(!CellSegmentation.ranksBefore(a, a), "strict: a cell does not rank before itself")
    }

    /// list_cells gave a null VIL density when the cell's largest-VIL column had no 18 dBZ top, or every VIL was 0.
    @Test func vilDensityComesFromAColumnWithATop() {
        let nan = Float.nan
        // Column 0 has the most VIL but no top; column 2 has a top.
        var r = CellSegmentation.vilAndDensity(vil: [30, 12, 20], density: [nan, 3.0, 2.5], points: [0, 1, 2])
        #expect(r.vil == 30 && r.density == 2.5)
        // All VIL 0 (one covering sweep), a top in one column: density 0, not null.
        r = CellSegmentation.vilAndDensity(vil: [0, 0], density: [nan, 0], points: [0, 1])
        #expect(r.vil == 0 && r.density == 0)
        // No column with a top: null, as before.
        r = CellSegmentation.vilAndDensity(vil: [5, nan], density: [nan, nan], points: [0, 1])
        #expect(r.vil == 5 && r.density.isNaN)
        // The usual case is unchanged: the largest-VIL column's density.
        r = CellSegmentation.vilAndDensity(vil: [10, 40], density: [1.0, 4.0], points: [0, 1])
        #expect(r.vil == 40 && r.density == 4)
    }

    /// A first echo aloft that does not grow (a passing fragment, a sidelobe) is no new updraft when growth is asked.
    @Test func newUpdraftMustGrow() throws {
        let t0 = Synthetic.time
        func columns(_ series: [(low: Double?, aloft: Double?)]) -> [ColumnHistory.Column] {
            series.enumerated().map { k, v in
                ColumnHistory.Column(time: t0.addingTimeInterval(Double(k) * 300),
                                     sweeps: ColumnHistory.sample(volume: ColumnHistoryTests.volume(low: v.low, aloft: v.aloft),
                                                                  centre: ColumnHistoryTests.centre, radius: 3000))
            }
        }
        // 38 → 48 aloft, then the lowest beam: grows.
        let growing = columns([(17, 5), (19, 38), (17, 48), (47, 45), (53, 49)])
        let found = try #require(ColumnHistory.firstEchoAloft(growing, threshold: 30, minimumGrowth: 5))
        #expect(found.time == t0.addingTimeInterval(300))
        #expect(found.laterMaxima.count == 2 && found.sweepIndex >= 0)
        // 38 aloft, then 36, 35: no growth.
        let fading = columns([(17, 5), (19, 38), (17, 36), (18, 35)])
        #expect(ColumnHistory.firstEchoAloft(fading, threshold: 30, minimumGrowth: 5) == nil)
        #expect(ColumnHistory.firstEchoAloft(fading, threshold: 30) != nil, "without the growth test: found")
        // 38, then 40, then 44: 6 dB within two volumes.
        let slow = columns([(17, 5), (19, 38), (17, 40), (17, 44)])
        #expect(ColumnHistory.firstEchoAloft(slow, threshold: 30, minimumGrowth: 5) != nil)
        // The newest volume: nothing after it to grow in.
        let latest = columns([(17, 5), (19, 38)])
        #expect(ColumnHistory.firstEchoAloft(latest, threshold: 30, minimumGrowth: 5) == nil)
    }

    /// The VAD's reach: FMI's 5-minute volumes stop at 9°, so the profile cannot reach 11 km whatever the echo.
    @Test func vadScanTopFollowsTheHighestSweep() throws {
        func sweep(_ e: Double) -> Sweep {
            Synthetic.sweep(elevation: e, bins: 500, rangeStep: 250, nyquist: 48,
                            moments: [.dealiasedVelocity: Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 500, rangeStep: 250,
                                                                           elevation: e) { _, _, _ in 5 }])
        }
        let options = VADProfiler.Options()
        let low = try #require(VADProfiler.scanTop(sweeps: [0.5, 1.5, 3, 5, 9].map(sweep), siteHeight: 0))
        let expected = options.beam.heightAboveAntenna(range: options.maximumRange, elevation: 9)
        #expect(abs(low - expected) < 1)
        #expect(low > 6000 && low < 7000)
        let high = try #require(VADProfiler.scanTop(sweeps: [0.5, 9, 25, 45].map(sweep), siteHeight: 100))
        #expect(high > 25_000)
        #expect(VADProfiler.scanTop(sweeps: [0.2].map(sweep), siteHeight: 0) == nil, "below the VAD's lowest elevation")
        let profile = VADProfiler.profile(volume: Synthetic.volume([0.5, 1.5, 3, 5, 9].map(sweep)))
        #expect(profile.scanTop.map { abs($0 - low - Synthetic.site.height) < 1 } == true)
    }

    /// Paula, fiuta 14:05: the 0.3° sweep (NI 7.6 m/s) was unfolded one interval too far (+3, 38–48 m/s) near
    /// Puolanka, 58–64 km east, with confidence 17 %, where the 0.5° and 0.7° sweeps and 14:00 agree on +2
    /// (25–33 m/s). Its coincident reference, the 0.4° dual-PRF sweep (NI 48), had residual unfolding errors there
    /// (−5 and −38 m/s among +30): a single reference gate voted them in; the median of the gates around does not.
    @Test(.enabled(if: ProductFixtures.exists("fmi-convective", "202106221405_fiuta_PVOL.h5"), ProductFixtures.missing))
    func paulaLowSweepNotUnfoldedTooFar() throws {
        let first = try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "202106221400_fiuta_PVOL.h5"))
        let second = try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "202106221405_fiuta_PVOL.h5"))
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        let previous = VelocityDealiaser.dealias(volume: first, options: options)
            .applied(to: first, includeFoldNumbers: true, includeConfidence: true)
        let result = VelocityDealiaser.dealias(volume: second, options: options, previous: previous)
        let k = try #require(second.sweeps.indices.first { abs(second.sweeps[$0].elevation - 0.3) < 0.05 })
        let sweep = try #require(result.sweeps[k])
        let geometry = SweepGeometry(second.sweeps[k])
        // Gates with a dealiased value (a +3 left out as low-confidence counts as not +3).
        let values = sweep.velocity.physicalValues()
        var folds: [Int: Int] = [:]
        for ray in 0..<geometry.rays where (67.5...79.5).contains(geometry.azimuthCenter[ray]) {
            for bin in 0..<geometry.bins where (58_500...64_500).contains(geometry.rangeCenter(bin: bin)) {
                let g = ray * geometry.bins + bin
                guard !values[g].isNaN else { continue }
                folds[Int(sweep.foldNumbers[g]), default: 0] += 1
            }
        }
        let total = folds.values.reduce(0, +)
        #expect(total > 100)
        #expect(Double(folds[3] ?? 0) < 0.1 * Double(total), "\(folds)")
        #expect((folds[2] ?? 0) > total / 2, "\(folds)")
    }
}
