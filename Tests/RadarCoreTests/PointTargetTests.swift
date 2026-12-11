import Foundation
import RadarCore
import Testing

/// Point targets (`PointTargetFilter`): a ship on a 125 m sweep and a one-gate spot with clutter-like dual-pol are left
/// out of cell maxima and of the first-echo-aloft rule; rain and hail cores are not.
@Suite("Point targets")
struct PointTargetTests {
    /// Rain of `rain` dBZ within 6 km of (0, 40 km) on a 0.5° 500 m and a 0.4° 125 m sweep; on the 125 m sweep one gate
    /// at the centre reads `spot` dBZ.
    static func shipVolume(rain: Double, spot: Double) -> RadarVolume {
        func field(_ step: Double) -> Synthetic.Field {
            { azimuth, range, elevation in
                let p = Synthetic.xy(azimuth, range, elevation)
                guard hypot(p.x, p.y - 40_000) <= 6000 else { return -.infinity }
                if step < 400, Int(azimuth) == 0, Int((range - 40_000) / step) == 0, range >= 40_000 { return spot }
                return rain
            }
        }
        let sweeps = [(0.5, 500.0), (1.5, 500.0), (0.4, 125.0)].map { e, step in
            let bins = Int(80_000 / step)
            return Synthetic.sweep(elevation: e, bins: bins, rangeStep: step,
                                   moments: [.dbzh: Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: step, elevation: e,
                                                                     encoding: DerivedEncoding.decibel, field: field(step))])
        }
        return Synthetic.volume(sweeps)
    }

    @Test func shipOnShortGateSweepLeftOut() throws {
        let cell = try #require(try CellSegmentation(volume: Self.shipVolume(rain: 45, spot: 65)).segment().first)
        #expect(abs(cell.maxReflectivity - 45) < 0.6)
        #expect(cell.maxLeftOutCount == 1 && !cell.maxIsPointTarget)
        let text = try #require(cell.maxLeftOut.first)
        #expect(text.hasPrefix("0.4° 125 m point target of 65.0 dBZ left out (20 dB above 0.5° 500 m)"), "\(text)")
        // Per elevation: the 0.4° maximum is the rain, not the ship.
        #expect(cell.sweepMaxima.map(\.elevation) == [0.4, 0.5, 1.5])
        #expect(cell.sweepMaxima.allSatisfy { abs($0.value - 45) < 0.6 })
    }

    @Test func shortGatePeakWithinTheAveragingLimitStands() throws {
        // 9 dB above the 500 m gate: one 125 m gate can carry up to 6 dB more than the 500 m average, 12 dB with margin.
        let cell = try #require(try CellSegmentation(volume: Self.shipVolume(rain: 45, spot: 54)).segment().first)
        #expect(abs(cell.maxReflectivity - 54) < 0.6)
        #expect(cell.maxLeftOutCount == 0)
        #expect(cell.maxLocation.sweepIndex == 2)
    }

    /// A cell of clutter only: 6 rays × 8 bins of 50 dBZ with one gate of 65.5 on the 0.4° 125 m sweep, no echo on
    /// the 0.5° and 1.5° 500 m sweeps. Every gate is a point target (fewer than the 64 passed over), so the largest
    /// stands as the cell's maximum, flagged (`maxIsPointTarget`), and is not also listed as left out.
    @Test func cellOfPointTargetsOnlyKeepsItsMaximumOnce() throws {
        let volume = Synthetic.volume([(0.5, 500.0), (1.5, 500.0), (0.4, 125.0)].map { e, step in
            let bins = Int(80_000 / step)
            let field: Synthetic.Field = { azimuth, range, _ in
                let ray = Int(azimuth), bin = Int(range / step)
                guard step < 400, (0..<6).contains(ray), (320..<328).contains(bin) else { return -.infinity }
                return ray == 2 && bin == 323 ? 65.5 : 50
            }
            return Synthetic.sweep(elevation: e, bins: bins, rangeStep: step,
                                   moments: [.dbzh: Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: step, elevation: e,
                                                                     encoding: DerivedEncoding.decibel, field: field)])
        })
        var options = CellSegmentation.Options()
        options.minimumVolume = 0.01
        let cell = try #require(try CellSegmentation(volume: volume, options: options).segment().first)
        #expect(abs(cell.maxReflectivity - 65.5) < 0.6)
        #expect(cell.maxLocation.sweepIndex == 2)
        #expect(cell.maxLeftOutCount == 0 && cell.maxLeftOut.isEmpty, "\(cell.maxLeftOut)")
        #expect(cell.sweepMaxima.isEmpty)
        #expect(cell.maxIsPointTarget)
    }

    /// 500 m sweeps with ZDR and RHOHV: rain of 40 dBZ within 6 km of (0, 40 km); at its centre either one gate of
    /// 62 dBZ with RHOHV 0.7 (a ship), or a hail core of 62 dBZ, RHOHV 0.8, 3 rays × 5 bins.
    static func dualPolVolume(hailCore: Bool) -> RadarVolume {
        func inCore(_ azimuth: Double, _ range: Double) -> Bool {
            let ray = Int(azimuth), bin = Int(range / 500)
            return hailCore ? ((0...2).contains(ray) && (80...84).contains(bin)) : (ray == 1 && bin == 82)
        }
        func field(_ value: @escaping (Bool) -> Double) -> Synthetic.Field {
            { azimuth, range, elevation in
                let p = Synthetic.xy(azimuth, range, elevation)
                guard hypot(p.x, p.y - 41_000) <= 6000 else { return -.infinity }
                return value(inCore(azimuth, range))
            }
        }
        let sweeps = [0.5, 1.5].map { e in
            Synthetic.sweep(elevation: e, bins: 160, rangeStep: 500, moments: [
                .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 160, rangeStep: 500, elevation: e, encoding: DerivedEncoding.decibel,
                                        field: field { $0 ? 62 : 40 }),
                .rhohv: Synthetic.moment(.rhohv, rays: 360, bins: 160, rangeStep: 500, elevation: e,
                                         encoding: MomentEncoding(gain: 0.001, offset: 0), field: field { $0 ? (hailCore ? 0.8 : 0.7) : 0.98 }),
                .zdr: Synthetic.moment(.zdr, rays: 360, bins: 160, rangeStep: 500, elevation: e, encoding: DerivedEncoding.decibel,
                                       field: field { $0 ? (hailCore ? 0.5 : 3) : 1 }),
            ])
        }
        return Synthetic.volume(sweeps)
    }

    @Test func oneGateSpotWithLowRHOHVLeftOut() throws {
        let cell = try #require(try CellSegmentation(volume: Self.dualPolVolume(hailCore: false)).segment().first)
        #expect(abs(cell.maxReflectivity - 40) < 0.6)
        #expect(cell.maxLeftOutCount == 2)  // the spot on both sweeps
        #expect(cell.maxLeftOut.first?.contains("(1 gate, ZDR 3.0 dB, RHOHV 0.70)") == true, "\(cell.maxLeftOut)")
    }

    @Test func hailCoreKeepsItsMaximum() throws {
        let cell = try #require(try CellSegmentation(volume: Self.dualPolVolume(hailCore: true)).segment().first)
        #expect(abs(cell.maxReflectivity - 62) < 0.6)
        #expect(cell.maxLeftOutCount == 0)
    }

    /// Column history: a ship on the 125 m sweep is a point target; and a 125 m sweep sharing the lowest 500 m
    /// sweep's beam is not the lowest beam of the first-echo-aloft rule.
    @Test func columnLeavesShipOutAndPassesOverShortGateLowestBeam() throws {
        let centre = LatLon(Synthetic.site).point(x: 0, y: 40_000)
        let samples = ColumnHistory.sample(volume: Self.shipVolume(rain: 45, spot: 65), centre: centre, radius: 3000)
        let short = try #require(samples.first { $0.gateLength == 125 })
        #expect(short.value.map { abs($0 - 65) < 0.6 } == true)
        #expect(short.pointTargetGates == 1 && short.valueIsPointTarget)
        #expect(short.weatherValue.map { abs($0 - 45) < 0.6 } == true)
        #expect(ColumnHistory.lowestBeam(ColumnHistory.Column(time: Synthetic.time, sweeps: samples))?.elevation == 0.5)
        #expect(ColumnHistory.lowestBeam(ColumnHistory.Column(time: Synthetic.time, sweeps: samples), shortGate: true)?.elevation == 0.4)
    }

    @Test func firstEchoAloftNotBlockedByShortGateSweep() throws {
        // Echo aloft (4°) from the second volume; the 0.5° 500 m lowest beam reads 25 dBZ until the fourth (35), while
        // the 0.4° 125 m sweep in its beam reads 32 from the second: within 12 dB of the 500 m sweep, so not a point
        // target, but not the lowest beam either.
        func volume(_ k: Int) -> RadarVolume {
            func field(_ value: Double?) -> Synthetic.Field {
                { azimuth, range, elevation in
                    let p = Synthetic.xy(azimuth, range, elevation)
                    guard hypot(p.x, p.y - 40_000) <= 5000, let value else { return -.infinity }
                    return value
                }
            }
            let layers: [(Double, Double, Double?)] = [(0.5, 500, k >= 3 ? 35 : 25), (0.4, 125, k >= 1 ? 32 : 25),
                                                       (4, 500, k >= 1 ? 40 + 3 * Double(k) : nil)]
            return Synthetic.volume(layers.map { e, step, value in
                let bins = Int(60_000 / step)
                return Synthetic.sweep(elevation: e, bins: bins, rangeStep: step,
                                       moments: [.dbzh: Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: step, elevation: e,
                                                                         encoding: DerivedEncoding.decibel, field: field(value))])
            }, time: Synthetic.time.addingTimeInterval(Double(k) * 300))
        }
        let centre = LatLon(Synthetic.site).point(x: 0, y: 40_000)
        let columns = (0..<5).map { k in
            ColumnHistory.Column(time: Synthetic.time.addingTimeInterval(Double(k) * 300),
                                 sweeps: ColumnHistory.sample(volume: volume(k), centre: centre, radius: 3000))
        }
        #expect(columns[1].sweeps.first { $0.gateLength == 125 }?.pointTargetGates == 0)
        let found = try #require(ColumnHistory.firstEchoAloft(columns, threshold: 30))
        #expect(found.time == Synthetic.time.addingTimeInterval(300))
        #expect(found.lowestBeamTime == Synthetic.time.addingTimeInterval(900))
        #expect(found.lowestBeamHeight.map { $0 > 300 && $0 < 600 } == true)
        // With the 125 m sweep as the lowest beam it would have blocked the rule.
        #expect(ColumnHistory.firstEchoAloft(columns, threshold: 30, shortGateLowest: true) == nil)
    }
}

/// Real cases: the hail cores of Kuopio 2009 and Moore 2013 keep their maxima; in the Ahti hail storm of 2021 (125 m
/// sweeps scanned 4 minutes after the 500 m ones, the storm moving at 15–20 m/s) the top cells' maxima move by 1 dB or less.
/// A few volumes per case (each is segmented twice): Kuopio 14:00–14:55, Ahti 11:20–11:50 and three Moore volumes gave
/// the same results when the filter was written; the suite keeps two, two and one of them.
@Suite("Point targets, real data")
struct PointTargetRealDataTests {
    /// The top `count` cells' maxima with and without the filter, and the cells with anything left out.
    static func compare(_ volume: RadarVolume, count: Int = 3, freezingLevel: Double? = 3000) throws
        -> (with: [Double], without: [Double], leftOut: [StormCell]) {
        var options = CellSegmentation.Options()
        options.freezingLevel = freezingLevel
        let cells = try CellSegmentation(volume: volume, options: options).segment()
        options.pointTargets = false
        let raw = try CellSegmentation(volume: volume, options: options).segment()
        // Rank by VIL: the filter changes only maxima, so the same cells come first.
        return (cells.prefix(count).map(\.maxReflectivity), raw.prefix(count).map(\.maxReflectivity), cells.filter { $0.maxLeftOutCount > 0 })
    }

    static func line(_ name: String, _ r: (with: [Double], without: [Double], leftOut: [StormCell])) -> String {
        "[point targets] \(name): top " + r.with.map { String(format: "%.1f", $0) }.joined(separator: " ") + " (without the filter "
            + r.without.map { String(format: "%.1f", $0) }.joined(separator: " ") + "); left out in \(r.leftOut.count) cell(s): "
            + r.leftOut.prefix(3).map { String(format: "%.1f ← ", $0.maxReflectivity) + ($0.maxLeftOut.first ?? "") }.joined(separator: "; ")
    }

    @Test(.enabled(if: ProductFixtures.hasSupercell, ProductFixtures.missing))
    func kuopioCellsKeepTheirMaxima() throws {
        for url in ProductFixtures.all("fmi-supercell-2009") where ["200906281430", "200906281455"].contains(where: { url.lastPathComponent.hasPrefix($0) }) {
            let r = try Self.compare(ODIMReader.read(url: url))
            print(Self.line(url.lastPathComponent, r))
            #expect(r.with == r.without, "\(url.lastPathComponent)")
            if url.lastPathComponent.hasPrefix("200906281455") { #expect(r.with.first == 64) }
        }
    }

    @Test(.enabled(if: ProductFixtures.hasAhti, ProductFixtures.missing))
    func ahtiTopCellsMoveLittle() throws {
        for url in ProductFixtures.all("fmi-ahti-2021") where ["202106211120", "202106211140"].contains(where: { url.lastPathComponent.hasPrefix($0) }) {
            let r = try Self.compare(ODIMReader.read(url: url))
            print(Self.line(url.lastPathComponent, r))
            for (a, b) in zip(r.with, r.without) { #expect(b - a <= 1.0, "\(url.lastPathComponent): \(b) → \(a)") }
        }
    }

    @Test func mooreCellsKeepTheirMaxima() throws {
        for name in ["KTLX20130520_200811_V06.gz"] {
            let url = Fixtures.nexrad(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let r = try Self.compare(NEXRADReader.read(url: url), freezingLevel: nil)
            print(Self.line(name, r))
            #expect(r.with == r.without && r.leftOut.isEmpty, "\(name)")
        }
    }
}
