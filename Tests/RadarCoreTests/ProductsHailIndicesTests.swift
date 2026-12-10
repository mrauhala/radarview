import Foundation
import RadarCore
import Testing

/// The Witt et al. (1998) hail indices (SHI, MESH, POSH), the −20 °C diagnostics of Stumpf et al. (2004), the
/// freezing level per grid point and the per-point POH reliability from the beam geometry.
@Suite("Products: hail indices and POH reliability")
struct ProductsHailIndicesTests {
    // MARK: Witt et al. (1998) equations

    /// Eqs. 1, 2, 4, 5 and 6 against values worked by hand from the paper.
    @Test func wittEquations() {
        // Eq. 1: Ė = 5e-6 · 10^(0.084 Z) · W(Z); W = 0 at 40 dBZ, 0.5 at 45, 1 from 50.
        #expect(SevereHail.kineticEnergyFlux(dbz: 40) == 0)
        #expect(SevereHail.kineticEnergyFlux(dbz: -.infinity) == 0)
        #expect(abs(SevereHail.kineticEnergyFlux(dbz: 45) - 0.5 * 5e-6 * pow(10, 3.78)) < 1e-9)
        #expect(abs(SevereHail.kineticEnergyFlux(dbz: 50) - 0.0792447) < 1e-6)
        #expect(abs(SevereHail.kineticEnergyFlux(dbz: 60) - 0.548239) < 1e-5)
        // Eq. 2.
        #expect(SevereHail.temperatureWeight(height: 2900, freezingLevel: 3000, minus20: 6000) == 0)
        #expect(SevereHail.temperatureWeight(height: 4500, freezingLevel: 3000, minus20: 6000) == 0.5)
        #expect(SevereHail.temperatureWeight(height: 6500, freezingLevel: 3000, minus20: 6000) == 1)
        // Eq. 4: WT = 57.5 H0 − 121 (km above the radar), at least 20.
        #expect(abs(SevereHail.warningThreshold(freezingLevelAboveRadar: 4000) - 109) < 1e-9)
        #expect(SevereHail.warningThreshold(freezingLevelAboveRadar: 2000) == 20)
        // Eq. 5: POSH 50 % at SHI = WT, 29 ln(e) + 50 = 79 % at SHI = e · WT, clipped.
        #expect(abs(SevereHail.probability(shi: 109, warningThreshold: 109) - 0.5) < 1e-12)
        #expect(abs(SevereHail.probability(shi: 109 * M_E, warningThreshold: 109) - 0.79) < 1e-12)
        #expect(SevereHail.probability(shi: 1, warningThreshold: 109) == 0)
        #expect(SevereHail.probability(shi: 1e6, warningThreshold: 109) == 1)
        #expect(SevereHail.probability(shi: .infinity, warningThreshold: 109) == 1)
        // Eq. 6: MESH = 2.54 · SHI^0.5 mm.
        #expect(abs(SevereHail.mesh(shi: 100) - 25.4) < 1e-12)
        #expect(SevereHail.mesh(shi: 0) == 0)
    }

    /// Eq. 3 with Witt's layer depths, worked by hand: 55 dBZ at 2, 4, 6 and 8 km, H0 3 km, H−20 7 km.
    @Test func severeHailIndexLayerDepths() throws {
        let e = 5e-6 * pow(10, 0.084 * 55)                              // 0.208435
        let half: [Float] = [100, 100, 100, 100]
        let r = try #require(SevereHail.columnIndex(heights: [2000, 4000, 6000, 8000], dbz: [55, 55, 55, 55], halfWidths: half,
                                                    count: 4, freezingLevel: 3000, minus20: 7000))
        // Depths 2000 (bottom, below H0: weight 0), 2000, 2000 (interior), 2000 (top); weights 0, 0.25, 0.75, 1.
        let shi = 0.1 * e * 2000 * (0.25 + 0.75 + 1)
        #expect(abs(Double(r.shi) - shi) < 1e-3 * shi)
        // Beam edges ±100 m: weights 0.225, 0.725, 1 at the lower edges; the top level has flux: open above.
        #expect(abs(Double(r.low) - 0.1 * e * 2000 * (0.225 + 0.725 + 1)) < 1e-3 * shi)
        #expect(r.high == .infinity)
        // The lowest level above H0: its depth is (H1 + H2)/2 − H0.
        let above = try #require(SevereHail.columnIndex(heights: [4000, 6000], dbz: [55, 30], halfWidths: [100, 100], count: 2,
                                                        freezingLevel: 3000, minus20: 7000))
        #expect(abs(Double(above.shi) - 0.1 * e * 0.25 * 2000) < 1e-3)
        #expect(above.high.isFinite && above.high > above.shi && above.low < above.shi)
        // Fewer than two levels: not computed (Witt).
        #expect(SevereHail.columnIndex(heights: [4000], dbz: [60], halfWidths: [100], count: 1, freezingLevel: 3000,
                                       minus20: 7000) == nil)
    }

    /// Where the −20 °C height falls among the beams.
    @Test func minus20Sampling() {
        let h: [Float] = [2000, 5000, 9000], z: [Float] = [60, 55, 35], half: [Float] = [300, 300, 300]
        // Inside the 5 km beam.
        let inside = HailSampling.minus20(heights: h, dbz: z, halfWidths: half, count: 3, freezingLevel: 3000, minus20: 5200)
        #expect(inside.dbz == 55 && inside.sampling.isEmpty)
        // Between the 5 and 9 km beams: linear in dBZ, flagged.
        let gap = HailSampling.minus20(heights: h, dbz: z, halfWidths: half, count: 3, freezingLevel: 3000, minus20: 6000)
        #expect(abs(gap.dbz - (55 + 0.25 * (35 - 55))) < 1e-4 && gap.sampling == .minus20InGap)
        // No echo above: the floor stands in for it.
        let empty = HailSampling.minus20(heights: h, dbz: [60, 55, -.infinity], halfWidths: half, count: 3, freezingLevel: 3000,
                                         minus20: 6000, floor: 0)
        #expect(abs(empty.dbz - 55 * 0.75) < 1e-4)
        // Above every beam (near the radar) and below every beam (far range).
        let above = HailSampling.minus20(heights: h, dbz: z, halfWidths: half, count: 3, freezingLevel: 3000, minus20: 10_000)
        #expect(above.dbz.isNaN && above.sampling.contains(.minus20AboveBeams))
        let below = HailSampling.minus20(heights: [7000, 9000], dbz: [50, 40], halfWidths: [300, 300], count: 2, freezingLevel: 3000,
                                         minus20: 6000)
        #expect(below.dbz.isNaN && below.sampling.contains(.minus20BelowBeams))
        // A beam deeper than the 0 to −20 °C layer.
        let deep = HailSampling.minus20(heights: [3500, 6600], dbz: [55, 50], halfWidths: [1600, 1600], count: 2, freezingLevel: 4000,
                                        minus20: 6500)
        #expect(deep.sampling.contains(.layerUnresolved) && deep.dbz == 50)
        #expect(!HailSampling([.openTop, .layerUnresolved]).phrases.isEmpty)
    }

    /// FMI's HHI (Tuovinen et al. 2020, Eq. 2, read as POH in per cent, not clipped, ÷ 10): near the paper's anchors
    /// (10.5 for its 10 at Δh 5.5 km, 15.2 capped to 15 at 9 km), capped at 0 and 15; the warm/cold caveat only outside 1.5–3.5 km
    /// and only for Finnish radars.
    @Test func fmiHailIndex() {
        #expect(abs(FMIHailIndex.hhi(deltaH: 5500) - 10.505) < 1e-9)
        #expect(FMIHailIndex.hhi(deltaH: 9000) == 15)
        #expect(abs(FMIHailIndex.hhi(deltaH: 0) - 3.19) < 1e-9)
        #expect(FMIHailIndex.hhi(deltaH: -3000) == 0)
        #expect(FMIHailIndex.hhi(deltaH: -.infinity) == 0 && FMIHailIndex.hhi(deltaH: .infinity) == 15)
        // HHI × 10 is POH in per cent where POH is not clipped.
        #expect(abs(FMIHailIndex.hhi(deltaH: 2000) * 10 - (31.9 + 13.3 * 2)) < 1e-9)
        #expect(FMIHailIndex.freezingLevelCaveat(3000) == nil && FMIHailIndex.freezingLevelCaveat(3400) == nil)
        #expect(FMIHailIndex.freezingLevelCaveat(3600)?.contains("overestimated") == true)
        #expect(FMIHailIndex.freezingLevelCaveat(1400)?.contains("underestimated") == true)
        #expect(FMIHailIndex.applies(siteID: "fikuo") && !FMIHailIndex.applies(siteID: "KTLX"))
        // The caveat names THI's correction where it has one, and the cold side Holleman's 2 km restriction.
        #expect(FMIHailIndex.freezingLevelCaveat(3600)?.contains("THI corrects HHI by -1") == true)
        #expect(FMIHailIndex.freezingLevelCaveat(1400)?.contains("THI corrects HHI by +1") == true)
        #expect(FMIHailIndex.freezingLevelCaveat(1100)?.contains("THI corrects HHI by +2") == true)
        #expect(FMIHailIndex.freezingLevelCaveat(1400)?.contains("2 km") == true)
        #expect(FMIHailIndex.freezingLevelCaveat(3500)?.contains("THI") == false, "THI's −1 starts above 3500 m")
    }

    /// THI from FMI's interpretation guide: HHI +2 below 1200 m, +1 below 1700 m, 0 to 3500 m, −1 above; boundaries
    /// 1200 → +1, 1700 → 0, 3500 → 0. The offset goes after HHI's 15 cap and before its 0 floor (0…17); HHI itself
    /// is unchanged.
    @Test func fmiTunedHailIndex() {
        let rows: [(h0: Double, offset: Double)] = [(800, 2), (1199, 2), (1200, 1), (1500, 1), (1699, 1), (1700, 0), (3000, 0),
                                                    (3500, 0), (3501, -1), (4300, -1)]
        for row in rows {
            #expect(FMIHailIndex.thiOffset(freezingLevel: row.h0) == row.offset, "offset at \(row.h0) m")
            #expect(abs(FMIHailIndex.thi(deltaH: 5500, freezingLevel: row.h0) - (10.505 + row.offset)) < 1e-9)
        }
        // HHI unchanged.
        #expect(abs(FMIHailIndex.hhi(deltaH: 5500) - 10.505) < 1e-9 && FMIHailIndex.hhi(deltaH: 9000) == 15)
        // Cap and floor: 15 + 2 = 17 in cold air, 14 in warm air; an HHI saturated by a 20 km Δh stays at 15 + offset.
        #expect(FMIHailIndex.thi(deltaH: .infinity, freezingLevel: 1000) == 17 && FMIHailIndex.thiMaximum == 17)
        #expect(FMIHailIndex.thi(deltaH: 20_000, freezingLevel: 1000) == 17)
        #expect(FMIHailIndex.thi(deltaH: .infinity, freezingLevel: 4000) == 14)
        #expect(FMIHailIndex.thi(deltaH: 20_000, freezingLevel: 4000) == 14)
        // A 45 dBZ top 3 km below 0 °C: HHI 0 (raw −0.8); THI 1.2 in cold air, 0 in warm air; no echo: 0.
        #expect(abs(FMIHailIndex.thi(deltaH: -3000, freezingLevel: 1000) - 1.2) < 1e-9)
        #expect(FMIHailIndex.thi(deltaH: -3000, freezingLevel: 4000) == 0)
        #expect(FMIHailIndex.thi(deltaH: -.infinity, freezingLevel: 1000) == 0)
        // Never more than the offset away from HHI, never the other way.
        for dh in stride(from: -4000.0, through: 12_000, by: 250) {
            for h0 in [1000.0, 1400, 3000, 4000] {
                let d = FMIHailIndex.thi(deltaH: dh, freezingLevel: h0) - FMIHailIndex.hhi(deltaH: dh)
                let o = FMIHailIndex.thiOffset(freezingLevel: h0)
                #expect(abs(d) <= abs(o) + 1e-9 && d * o >= -1e-12)
            }
        }
    }

    // MARK: Columns of a synthetic storm

    /// Ten tilts like a C-band scan; 55 dBZ below `top45` m MSL, 30 dBZ up to 10 km; echo within `radius` of
    /// `centre` (plane metres), or everywhere.
    static let elevations: [Double] = [0.5, 1.5, 2.5, 3.5, 4.5, 6, 8, 10, 13, 17]
    static func storm(top45: Double = 7000, centre: (x: Double, y: Double)? = nil, radius: Double = 8000) -> RadarVolume {
        let sweeps = elevations.map { e in
            Synthetic.sweep(elevation: e, bins: 230, rangeStep: 1000, moments: [
                .dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 230, rangeStep: 1000, elevation: e,
                                        encoding: DerivedEncoding.decibel) { azimuth, r, el in
                    if let centre {
                        let p = Synthetic.xy(azimuth, r, el)
                        guard hypot(p.x - centre.x, p.y - centre.y) < radius else { return -.infinity }
                    }
                    let h = Synthetic.height(r, el)
                    return h < top45 ? 55 : h < 10_000 ? 30 : -.infinity
                }])
        }
        return Synthetic.volume(sweeps)
    }

    static let wholeDisk = storm()

    /// POH's bracket and reliability follow the beam geometry: the true 45 dBZ top (7 km, POH 0.718 with H0 4 km)
    /// lies within the POH range everywhere; at 40 km the tilts pin it, at 140 and 180 km (1.2–1.6 km half-widths,
    /// 2–3 km between tilts) they do not, with no fixed range threshold.
    @Test func pohReliabilityFollowsTheBeams() throws {
        let grid = GroundGrid(spacing: 1000, x: -1000...1000, y: 9000...181_000)
        var options = ColumnProducts.Options()
        options.freezingLevel = 4000
        options.minus20Level = 6500
        let r = try ColumnProducts.compute(volume: Self.wholeDisk, grid: grid, options: options)
        let poh = try #require(r.probabilityOfHail), low = try #require(r.pohLow), high = try #require(r.pohHigh)
        let reliability = try #require(r.pohReliability)
        let truth: Float = 0.319 + 0.133 * 3
        for km in [40.0, 100, 140, 180] {
            let p = try #require(grid.index(x: 0, y: km * 1000))
            print(String(format: "[poh reliability] %.0f km: POH %.2f, range %.2f–%.2f, reliability %.2f", km, poh[p], low[p], high[p],
                         reliability[p]))
            #expect(low[p] <= truth + 1e-3 && truth <= high[p] + 1e-3, "the true POH lies in the range at \(km) km")
            #expect(low[p] <= poh[p] + 1e-4 && poh[p] <= high[p] + 1e-4)
            #expect(abs(reliability[p] - (1 - (high[p] - low[p]))) < 1e-4)
        }
        let near = try #require(grid.index(x: 0, y: 40_000)), far = try #require(grid.index(x: 0, y: 180_000))
        // Not monotonic in range: it depends on where the top falls among the tilts, and POH saturates at 1.
        #expect(reliability[near] >= 0.6)
        #expect(reliability[far] < 0.5)
        #expect(try reliability[#require(grid.index(x: 0, y: 140_000))] < 0.5)
        // The hail indices: −20 °C between the 8° and 10° tilts at 40 km; the beams deeper than the 0 to −20 °C
        // layer (2.5 km) at 180 km; above the highest tilt at 9 km, where the top is open.
        let hail = try #require(r.hail)
        #expect(HailSampling(rawValue: hail.sampling[near]).contains(.minus20InGap))
        #expect(!HailSampling(rawValue: hail.sampling[near]).contains(.layerUnresolved))
        #expect(HailSampling(rawValue: hail.sampling[far]).contains(.layerUnresolved))
        let close = try #require(grid.index(x: 0, y: 9000))
        #expect(HailSampling(rawValue: hail.sampling[close]).isSuperset(of: [.minus20AboveBeams, .openTop]))
        #expect(hail.shiHigh[close] == .infinity && hail.meshReliability[close] == 0)
        // MESH, POSH and the 50 dBZ top against their definitions at 40 km (H0 3.9 km above the radar).
        #expect(abs(hail.mesh[near] - Float(SevereHail.mesh(shi: Double(hail.shi[near])))) < 1e-3)
        #expect(abs(hail.warningThreshold[near] - Float(57.5 * 3.9 - 121)) < 1e-3)
        #expect(abs(hail.posh[near] - Float(SevereHail.probability(shi: Double(hail.shi[near]), warningThreshold: 103.25))) < 1e-4)
        #expect(hail.shiLow[near] <= hail.shi[near] && hail.shi[near] <= hail.shiHigh[near])
        // The true 50 dBZ top is 0.5 km above −20 °C; the interpolated one lies within what the beams allow.
        #expect(hail.top50AboveMinus20Low[near] <= 500 && 500 <= hail.top50AboveMinus20High[near])
        // A continuous profile gives SHI = 0.1 · Ė(55) · 1750 m = 36.5 (MESH 15 mm); the tilts give the same order.
        print(String(format: "[hail] 40 km: SHI %.1f (%.1f–%.1f), MESH %.1f mm, POSH %.2f, Z(−20 °C) %.1f, H50 − H−20 %.0f m",
                     hail.shi[near], hail.shiLow[near], hail.shiHigh[near], hail.mesh[near], hail.posh[near],
                     hail.reflectivityAtMinus20[near], hail.top50AboveMinus20[near]))
        #expect(hail.mesh[near] > 8 && hail.mesh[near] < 25)
        #expect(r.freezingLevelUse == .single(4000) && hail.minus20Use == .single(6500))
        // FMI's open-top estimate (Saltikoff et al. 2010) only where the 45 dBZ top is open (9 km: the 17° tilt still
        // has 55 dBZ): the top beam centre + (55 − 45) / 5 km; POH from it next to the measured POH, whose bracket
        // and reliability are unchanged.
        let e45 = try #require(r.echoTop(threshold: 45)), extrapolated = try #require(r.pohExtrapolated)
        #expect(e45.bracketHigh[close] == .infinity)
        #expect(abs(e45.extrapolated[close] - (e45.interpolated[close] + 2000)) < 1)
        #expect(abs(extrapolated[close] - Float(ColumnProducts.probabilityOfHail(deltaH: Double(e45.extrapolated[close]) - 4000))) < 1e-5)
        #expect(extrapolated[close] > poh[close])
        #expect(abs(poh[close] - Float(ColumnProducts.probabilityOfHail(deltaH: Double(e45.interpolated[close]) - 4000))) < 1e-5)
        #expect(high[close] == 1 && abs(reliability[close] - (1 - (1 - low[close]))) < 1e-5)
        for p in [near, far] { #expect(e45.extrapolated[p].isNaN && extrapolated[p].isNaN) }
        #expect(abs(FMIHailIndex.extrapolatedTop(beamCentre: 8000, reflectivity: 55, threshold: 45) - 10_000) < 1e-9)
    }

    /// The 0 °C height per grid point from a sloping surface (2 km at 58° N to 6 km at 66° N): each point's POH is
    /// what one value at that point's height gives; points outside the surface's grid take the single value; with
    /// no surface (the user's value, which overrides the model) every point takes the single value.
    @Test func freezingLevelPerGridPoint() throws {
        let surface = IsothermSurface(temperature: 0, latitudes: [58, 66], longitudes: [20, 30], heights: [2000, 2000, 6000, 6000])
        let grid = GroundGrid(spacing: 1000, x: -1000...1000, y: -101_000...101_000)
        let site = LatLon(Synthetic.site)
        var options = ColumnProducts.Options()
        options.freezingLevel = 3000
        options.freezingLevelField = surface
        let r = try ColumnProducts.compute(volume: Self.wholeDisk, grid: grid, options: options)
        let poh = try #require(r.probabilityOfHail), levels = try #require(r.freezingLevels)
        let north = try #require(grid.index(x: 0, y: 100_000)), south = try #require(grid.index(x: 0, y: -100_000))
        for p in [north, south] {
            let h = try #require(surface.height(at: site.point(x: grid.x(column: p % grid.nx), y: grid.y(row: p / grid.nx))))
            #expect(abs(Double(levels[p]) - h) < 1)
            var one = ColumnProducts.Options()
            one.freezingLevel = h
            let single = try ColumnProducts.compute(volume: Self.wholeDisk, grid: grid, options: one)
            #expect(abs(try #require(single.probabilityOfHail)[p] - poh[p]) < 1e-4)
        }
        #expect(levels[north] > levels[south] + 800)
        #expect(poh[north] < poh[south])
        guard case let .field(lowest, highest, fallbackPoints, _) = r.freezingLevelUse else {
            Issue.record("expected a per-point freezing level, got \(r.freezingLevelUse)")
            return
        }
        #expect(lowest < highest && fallbackPoints == 0)
        // A surface covering only the north: the south falls back to the single value, and says so.
        let partial = IsothermSurface(temperature: 0, latitudes: [62.2, 66], longitudes: [20, 30], heights: [4000, 4000, 6000, 6000])
        options.freezingLevelField = partial
        let p = try ColumnProducts.compute(volume: Self.wholeDisk, grid: grid, options: options)
        #expect(try #require(p.freezingLevels)[south] == 3000)
        if case let .field(_, _, n, fallback) = p.freezingLevelUse { #expect(n > 0 && fallback == 3000) } else { Issue.record("no field") }
        // No surface: one value everywhere.
        options.freezingLevelField = nil
        let user = try ColumnProducts.compute(volume: Self.wholeDisk, grid: grid, options: options)
        #expect(user.freezingLevelUse == .single(3000))
        #expect(try #require(user.freezingLevels).allSatisfy { $0 == 3000 || $0.isNaN })
        #expect(user.hail == nil, "no −20 °C height: no hail indices")
    }

    /// A cell 50 km north: POH with its range, and the hail indices only with a −20 °C height.
    @Test func cellCarriesHailIndicesAndPOHRange() throws {
        let volume = Self.storm(centre: (0, 50_000))
        var o = CellSegmentation.Options()
        o.freezingLevel = 4000
        let without = try CellSegmentation(volume: volume, options: o).segment()
        let plain = try #require(without.max { $0.vil < $1.vil })
        #expect(plain.hail == nil)
        o.minus20Level = 6500
        let cells = try CellSegmentation(volume: volume, options: o).segment()
        let cell = try #require(cells.max { $0.vil < $1.vil })
        let poh = try #require(cell.probabilityOfHail), range = try #require(cell.pohRange)
        #expect(range.contains(poh) && range.contains(0.718))
        #expect(abs(try #require(cell.pohReliability) - (1 - (range.upperBound - range.lowerBound))) < 1e-3)
        #expect(cell.freezingLevel == 4000)
        let hail = try #require(cell.hail)
        #expect(hail.meshRange.contains(hail.mesh) && hail.poshRange.contains(hail.posh) && hail.shiRange.contains(hail.shi))
        #expect(hail.freezingLevel == 4000 && hail.minus20Level == 6500)
        #expect(hail.mesh > 5 && hail.mesh < 30)
        #expect(try #require(hail.reflectivityAtMinus20) > 35)
        #expect(try #require(hail.top50AboveMinus20Range).contains(500))
        // HHI: the true 45 dBZ top is 3 km above H0, HHI 7.18; the interpolated one gives HHI within the beams' range.
        let hhi = try #require(cell.hhi), hhiRange = try #require(cell.hhiRange)
        #expect(hhiRange.contains(hhi) && hhiRange.contains(FMIHailIndex.hhi(deltaH: 3000)))
        #expect(abs(hhi - FMIHailIndex.hhi(deltaH: try #require(cell.pohEchoTop) - 4000)) < 0.05)
        #expect(plain.hhi != nil, "HHI needs only the freezing level")
        // THI at the HHI column: 0 °C 4 km, so HHI − 1; no open top 50 km out.
        #expect(cell.hhiFreezingLevel == 4000)
        #expect(abs(try #require(cell.thi) - (hhi - 1)) < 1e-9)
        let thiRange = try #require(cell.thiRange)
        #expect(abs(thiRange.upperBound - (hhiRange.upperBound - 1)) < 1e-9)
        #expect(cell.openTop45 == nil)
    }

    /// A cell 9 km from the radar, its 45 dBZ top above the highest tilt: FMI's estimate (Saltikoff et al. 2010) next
    /// to the measured values, which it never replaces.
    @Test func cellOpenTopEstimate() throws {
        var o = CellSegmentation.Options()
        o.freezingLevel = 3000
        let cells = try CellSegmentation(volume: Self.storm(centre: (0, 9000), radius: 3000), options: o).segment()
        let cell = try #require(cells.max { $0.vil < $1.vil })
        let e = try #require(cell.openTop45)
        let hhi = try #require(cell.hhi), poh = try #require(cell.probabilityOfHail), measured = try #require(cell.pohEchoTop)
        #expect(e.columns > 0)
        #expect(e.hhi >= hhi && e.poh >= poh)
        #expect(e.echoTop45 > measured)
        #expect(abs(e.hhi - FMIHailIndex.hhi(deltaH: e.echoTop45 - e.freezingLevel)) < 1e-9)
        #expect(abs(e.thi - FMIHailIndex.thi(deltaH: e.echoTop45 - e.freezingLevel, freezingLevel: e.freezingLevel)) < 1e-9)
        // The measured range stays open above (POH up to 1) and the reliability is the measured one.
        let range = try #require(cell.pohRange), reliability = try #require(cell.pohReliability)
        #expect(range.upperBound == 1 && abs(reliability - range.lowerBound) < 1e-6)
    }

    // MARK: Real cases

    /// Kuopio 28 June 2009, 14:55, the storm 54 km north of the radar (ERA5 at the radar: 0 °C 2.98 km, −20 °C
    /// 6.06 km MSL). Ground truth (Rauhala 2011, ECSS, FMI's 33 hail reports): over 1.5 cm in Siilinjärvi and
    /// Kuopio, up to 3 cm at the time of the downbursts, 8 cm later (16:55–17:25 UTC) in Leppävirta.
    @Test(.enabled(if: ProductFixtures.hasSupercell, ProductFixtures.missing))
    func kuopio1455HailIndices() throws {
        let volume = try ODIMReader.read(url: ProductFixtures.url("fmi-supercell-2009", "200906281455_fikuo_PVOL.h5"))
        var o = CellSegmentation.Options()
        o.freezingLevel = 2980
        o.minus20Level = 6060
        let cells = try CellSegmentation(volume: volume, options: o).segment()
        let top = try #require(cells.max { $0.vil < $1.vil })
        let hail = try #require(top.hail)
        print(String(format: "[hail] Kuopio 14:55 top cell: POH %.2f (%.2f–%.2f), MESH %.0f mm (%.0f–%.0f), POSH %.2f, Z(−20 °C) %.1f dBZ, "
                     + "H50 − H−20 %.1f km, %@", top.probabilityOfHail ?? .nan, top.pohRange?.lowerBound ?? .nan,
                     top.pohRange?.upperBound ?? .nan, hail.mesh, hail.meshRange.lowerBound, hail.meshRange.upperBound, hail.posh,
                     hail.reflectivityAtMinus20 ?? .nan, (hail.top50AboveMinus20 ?? .nan) / 1000,
                     hail.sampling.union(hail.minus20Sampling).phrases.joined(separator: "; ")))
        #expect(hail.mesh >= 15 && hail.mesh <= 45, "reports 1.5–3 cm along the track at this time")
        #expect(hail.posh >= 0.5)
        #expect(try #require(hail.reflectivityAtMinus20) >= 45)
        #expect(hail.meshRange.upperBound.isFinite, "the 9° tilt tops the core at 54 km")
    }

    /// Moore 20 May 2013, KTLX 20:08 (ERA5 at the radar: 0 °C 4.28 km, −20 °C 7.08 km MSL) near two SPC hail
    /// reports: 108 mm 9 N Bigheart (20:15, 206 km from the radar) and 64 mm 3 NNW Moore (20:06, 21 km). MESH is
    /// fitted so that 75 % of reports are smaller (Witt et al. 1998): it is not a size forecast of the largest stone.
    @Test(.enabled(if: Fixtures.hasNEXRAD, Fixtures.missing))
    func moore2008HailIndicesNearReports() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KTLX20130520_200811_V06.gz"))
        let site = LatLon(volume.site)
        var options = ColumnProducts.Options()
        options.freezingLevel = 4280
        options.minus20Level = 7080
        func largest(near report: LatLon) throws -> (mesh: Float, low: Float, high: Float, sampling: HailSampling) {
            let (x, y) = site.planeCoordinates(of: report)
            let grid = GroundGrid(spacing: 1000, x: (x - 10_000)...(x + 10_000), y: (y - 10_000)...(y + 10_000))
            let hail = try #require(try ColumnProducts.compute(volume: volume, grid: grid, options: options).hail)
            let p = try #require(hail.mesh.indices.filter { hail.mesh[$0].isFinite }.max { hail.mesh[$0] < hail.mesh[$1] })
            return (hail.mesh[p], Float(SevereHail.mesh(shi: Double(hail.shiLow[p]))),
                    hail.shiHigh[p].isInfinite ? .infinity : Float(SevereHail.mesh(shi: Double(hail.shiHigh[p]))),
                    HailSampling(rawValue: hail.sampling[p]))
        }
        let bigheart = try largest(near: LatLon(latitude: 36.98, longitude: -96.23))
        let moore = try largest(near: LatLon(latitude: 35.38, longitude: -97.50))
        for (name, m) in [("Bigheart", bigheart), ("Moore", moore)] {
            print(String(format: "[hail] KTLX 20:08 near %@: MESH %.0f mm (%.0f–%.0f), %@", name, m.mesh, m.low, m.high,
                         m.sampling.phrases.joined(separator: "; ")))
        }
        // 206 km: severe-hail MESH, below the 108 mm report, the 0 to −20 °C layer not resolved by the beam.
        #expect(bigheart.mesh >= 40 && bigheart.mesh < 108)
        #expect(bigheart.sampling.contains(.layerUnresolved))
        // 21 km, in the cone of silence: hail flux in the 19.5° tilt, a lower bound.
        #expect(moore.mesh >= 30 && moore.high == .infinity && moore.sampling.contains(.openTop))
    }
}
