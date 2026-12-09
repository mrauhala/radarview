import Foundation
import RadarCore
import Testing

/// Robustness of the products against real-data problems: fill rays and reference validation in the dealiaser,
/// dealiasing confidence and temporal continuity, LLSD on imperfect dealiasing, echo-top guards, the
/// freezing level for POH, the adaptive velocity encoding, NEXRAD range folding, SAILS repeats and TDWR's
/// missing Nyquist velocity.
@Suite("Products: robustness")
struct ProductsRobustnessTests {
    // MARK: Dealiaser input validation (FMI 2009 Kuopio)

    static let kuopio1455 = ProductFixtures.url("fmi-supercell-2009", "200906281455_fikuo_PVOL.h5")
    static let hasKuopio1455 = ProductFixtures.exists("fmi-supercell-2009", "200906281455_fikuo_PVOL.h5")

    /// The 2009 Kuopio 125 m sweeps carry ~170 fill rays (duplicate azimuths whose VRADH is raw 255 with
    /// nodata declared as 0, decoding as +NI). Ignored, they are repaired and the sweep is a usable reference;
    /// taken as data, the sweep is rejected as a reference with a reason, and the low-PRF 0.3° sweep says so.
    @Test(.enabled(if: hasKuopio1455, ProductFixtures.missing))
    func fillRaysAreRepairedOrTheReferenceIsRejected() throws {
        let volume = try ODIMReader.read(url: Self.kuopio1455, fillRays: .keep)
        let doppler = try #require(volume.sweeps.indices.first {
            abs(volume.sweeps[$0].elevation - 0.3) < 0.05 && volume.sweeps[$0].rangeStep < 200
        })
        let lowPRF = try #require(volume.sweeps.indices.first {
            abs(volume.sweeps[$0].elevation - 0.3) < 0.05 && (volume.sweeps[$0].nyquistVelocity ?? 99) < 10
        })
        let repaired = VelocityDealiaser.dealias(volume: volume)
        let d = try #require(repaired.sweeps[doppler]?.statistics)
        print("[robustness] Kuopio 14:55 sweep \(doppler): \(d.fillRaysIgnored) fill rays ignored; \(d.inputQuality.summary)")
        #expect(d.fillRaysIgnored > 150)
        #expect(d.inputQuality.usableAsReference)
        #expect(d.inputQuality.limitFraction < 0.005)
        let low = try #require(repaired.sweeps[lowPRF]?.statistics)
        #expect(low.refinedAgainstReference && low.refinementStatus == .refined)

        var options = VelocityDealiaser.Options()
        options.ignoreFillRays = false
        let raw = VelocityDealiaser.dealias(volume: volume, options: options)
        let r = try #require(raw.sweeps[doppler]?.statistics)
        #expect(!r.inputQuality.usableAsReference)
        #expect(r.inputQuality.problems.contains(.fillRays))
        let l = try #require(raw.sweeps[lowPRF]?.statistics)
        print("[robustness] fill rays kept: \(l.refinementNote ?? "-")")
        #expect(!l.refinedAgainstReference)
        #expect(l.refinementStatus == .referenceRejected)
        #expect(l.rejectedReferenceSweep == doppler)
        #expect(l.refinementNote?.contains("rejected as reference") == true)
    }

    // MARK: Confidence and the previous volume

    /// A low-Nyquist (7.6 m/s) sweep under a strong uniform wind, with a 48 m/s sweep above it.
    static func windVolume(time: Date = Synthetic.time) -> RadarVolume {
        let wind = Synthetic.radial { _, _, h in WindVector(u: 18 + h / 500, v: -6) }
        func sweep(_ el: Double, _ ni: Double) -> Sweep {
            let v = Synthetic.moment(.vradh, rays: 360, bins: 400, rangeStep: 250, elevation: el) { a, r, e in
                Synthetic.fold(wind(a, r, e)!, nyquist: ni)
            }
            return Synthetic.sweep(elevation: el, bins: 400, rangeStep: 250, nyquist: ni, highPRF: 570, lowPRF: 570,
                                   moments: [.vradh: v])
        }
        return Synthetic.volume([sweep(0.5, 7.6), sweep(2.0, 48), sweep(4.0, 7.6)], time: time)
    }

    @Test func confidencePlaneAndPreviousVolume() throws {
        let first = Self.windVolume()
        let result = VelocityDealiaser.dealias(volume: first)
        let applied = result.applied(to: first, includeConfidence: true)
        let conf = try #require(applied.sweeps[0].moments[.dealiasingConfidence])
        let values = conf.physicalValues().filter { !$0.isNaN }
        #expect(values.count > 1000 && values.allSatisfy { $0 >= 1 && $0 <= 100 })
        let s = try #require(result.sweeps[0]?.statistics)
        #expect(s.meanConfidence > 0.5)
        // The next volume, 5 minutes later, with this one as `previous`.
        let second = Self.windVolume(time: Synthetic.time.addingTimeInterval(300))
        let next = VelocityDealiaser.dealias(volume: second, previous: applied)
        let n = try #require(next.sweeps[2]?.statistics)
        #expect(n.previousVolumeUsed)
        let truth = Synthetic.radial { _, _, h in WindVector(u: 18 + h / 500, v: -6) }
        let agreement = Synthetic.agreement(try #require(next.sweeps[2]?.velocity), truth: truth, elevation: 4.0,
                                            rangeStep: 250, tolerance: 1)
        #expect(agreement.fraction > 0.97, "\(agreement)")
        // Too old: not used.
        let late = Self.windVolume(time: Synthetic.time.addingTimeInterval(3600))
        #expect(VelocityDealiaser.dealias(volume: late, previous: applied).sweeps[2]?.statistics.previousVolumeUsed == false)
    }

    // MARK: Adaptive velocity encoding

    @Test func adaptiveVelocityEncoding() throws {
        #expect(DerivedEncoding.velocityLimit(maximumMagnitude: 33.2) == 40)
        #expect(DerivedEncoding.velocityLimit(maximumMagnitude: 5) == 32)
        #expect(DerivedEncoding.velocityLimit(maximumMagnitude: 250) == 100)
        #expect(DerivedEncoding.velocityLimit(maximumMagnitude: 70, cap: 64) == 64)
        #expect(DerivedEncoding.velocityLimit(of: DerivedEncoding.velocity) == nil)
        let e = DerivedEncoding.velocity(limit: 64)
        #expect(abs((DerivedEncoding.velocityLimit(of: e) ?? 0) - 64) < 1e-9)
        #expect(abs((e.value(1) ?? 0) + 64) < 1e-9 && abs((e.value(65534) ?? 0) - 64) < 1e-9)

        let volume = Self.windVolume()
        let result = VelocityDealiaser.dealias(volume: volume)
        let vd = try #require(result.sweeps[0]?.velocity)
        let limit = try #require(DerivedEncoding.velocityLimit(of: vd))
        let values = vd.physicalValues().filter { !$0.isNaN }
        let largest = Double(values.map { abs($0) }.max() ?? 0)
        #expect(limit >= largest && limit >= 32 && (limit == 32 || limit - largest <= 8))
        // SRV too; the fixed encoding on request.
        let srv = try StormRelativeVelocity.compute(sweep: result.applied(to: volume).sweeps[0], motion: WindVector(u: 10, v: 0))
        #expect(DerivedEncoding.velocityLimit(of: srv) != nil)
        let fixed = try StormRelativeVelocity.compute(sweep: result.applied(to: volume).sweeps[0], motion: WindVector(u: 10, v: 0),
                                                      encodingCap: nil)
        #expect(fixed.encoding == DerivedEncoding.velocity)
    }

    // MARK: LLSD on imperfect dealiasing

    static func shearSweep(_ wind: @escaping (Double, Double, Double) -> WindVector, nyquist: Double,
                           corrupt: (Int, Int) -> Bool) -> Sweep {
        let field = Synthetic.radial(wind)
        let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 300, rangeStep: 250, elevation: 0.5) { a, r, e in
            let ray = Int(a), bin = Int(r / 250)
            return field(a, r, e)! + (corrupt(ray, bin) ? 2 * nyquist : 0)
        }
        return Synthetic.sweep(elevation: 0.5, bins: 300, rangeStep: 250, nyquist: nyquist, moments: [.dealiasedVelocity: v])
    }

    static func maxAbs(_ m: Moment, rays: ClosedRange<Int>, bins: ClosedRange<Int>) -> Double {
        var best = 0.0
        for ray in rays { for bin in bins { if let v = m.encoding.value(m.plane[ray, bin]) { best = max(best, abs(v)) } } }
        return best
    }

    /// A small block of gates off by 2·NI (a dealiasing error) beside uniform flow: plain LLSD draws a false
    /// shear ring around it; the fold repair removes it. Scattered single-gate errors (no median prefilter):
    /// the robust fit recovers solid-body rotation where least squares does not.
    @Test func llsdRepairAndRobustFit() throws {
        let uniform: (Double, Double, Double) -> WindVector = { _, _, _ in WindVector(u: 5, v: 0) }
        let sweep = Self.shearSweep(uniform, nyquist: 8) { ray, bin in (100...101).contains(ray) && (160...162).contains(bin) }
        var plain = LLSDShear.Options()
        plain.repairFoldErrors = false
        let before = try LLSDShear.compute(sweep: sweep, options: plain)
        let after = try LLSDShear.compute(sweep: sweep)
        let a0 = Self.maxAbs(before.azimuthalShear, rays: 95...106, bins: 150...172)
        let a1 = Self.maxAbs(after.azimuthalShear, rays: 95...106, bins: 150...172)
        print(String(format: "[robustness] LLSD fold-error block: max |ASHR| %.1f plain, %.1f repaired (%d gates)", a0, a1, after.repairedGates))
        #expect(a0 > 2 && a1 < 0.5)
        #expect(after.repairedGates == 6)

        // Solid-body rotation ω = 0.01 s⁻¹ (ASHR 10) about (100.5°, 40 km), 8 % of gates off by 2·NI.
        let c = Synthetic.xy(100.5, 40_000, 0.5)
        let omega = 0.01
        var random = Synthetic.Random(seed: 7)
        var bad = Set<Int>()
        for ray in 80..<120 { for bin in 130..<190 where random.next() < 0.08 { bad.insert(ray * 1000 + bin) } }
        let rotating = Self.shearSweep({ x, y, _ in WindVector(u: -omega * (y - c.y), v: omega * (x - c.x)) }, nyquist: 8) {
            bad.contains($0 * 1000 + $1)
        }
        var ls = LLSDShear.Options()
        ls.medianPrefilter = false
        ls.repairFoldErrors = false
        var robust = ls
        robust.fit = .robust
        let l = try LLSDShear.compute(sweep: rotating, options: ls)
        let r = try LLSDShear.compute(sweep: rotating, options: robust)
        var errL: [Double] = [], errR: [Double] = []
        for ray in 95...105 {
            for bin in 155...165 {
                if let v = l.azimuthalShear.encoding.value(l.azimuthalShear.plane[ray, bin]) { errL.append(abs(v - 10)) }
                if let v = r.azimuthalShear.encoding.value(r.azimuthalShear.plane[ray, bin]) { errR.append(abs(v - 10)) }
            }
        }
        let meanL = errL.reduce(0, +) / Double(errL.count), meanR = errR.reduce(0, +) / Double(errR.count)
        print(String(format: "[robustness] LLSD 8 %% scattered fold errors: mean |ASHR − 10| %.2f least squares, %.2f robust", meanL, meanR))
        #expect(meanR < 1 && meanR < meanL / 2)
    }

    // MARK: Echo-top guards

    /// A widespread 30 dBZ layer, a 57 dBZ one-gate-deep target on the 40° sweep at 85 km slant range (55 km up)
    /// and a two-gate 50 dBZ echo on the 10° sweep: the target sets no top, the real echo does.
    @Test func echoTopIgnoresSingleGateTargetsAndTheCeiling() throws {
        func dbz(_ el: Double, _ field: @escaping Synthetic.Field) -> Sweep {
            let m = Synthetic.moment(.dbzh, rays: 360, bins: 400, rangeStep: 250, elevation: el,
                                     encoding: DerivedEncoding.decibel, field: field)
            return Synthetic.sweep(elevation: el, bins: 400, rangeStep: 250, moments: [.dbzh: m])
        }
        let low = dbz(0.5) { _, _, _ in 30 }
        let mid = dbz(10) { a, r, _ in (40...41).contains(a) && (50_000...50_500).contains(r) ? 50 : -.infinity }
        let high = dbz(40) { a, r, _ in (85..<95).contains(Int(a)) && Int(r / 250) == 340 ? 57 : -.infinity }
        let volume = Synthetic.volume([low, mid, high])
        let grid = GroundGrid(spacing: 100, x: 25_000...70_000, y: -6_000...42_000)
        var options = ColumnProducts.Options()
        options.echoTopThresholds = [18, 45]
        let guarded = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        options.echoTopRequiresSupport = false
        options.echoTopCeiling = nil
        let unguarded = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let topGuarded = guarded.echoTops[0].top.filter { !$0.isNaN }.max() ?? 0
        let topUnguarded = unguarded.echoTops[0].top.filter { !$0.isNaN }.max() ?? 0
        let t45 = guarded.echoTops[1].top.filter { !$0.isNaN }.max() ?? 0
        print(String(format: "[robustness] echo top: %.1f km guarded, %.1f km unguarded; 45 dBZ %.1f km", topGuarded / 1000, topUnguarded / 1000, t45 / 1000))
        #expect(topUnguarded > 40_000)
        #expect(topGuarded < 20_000)
        #expect(t45 > 8_000 && t45 < 11_000)
        // Cells use the same guards.
        var cellOptions = CellSegmentation.Options()
        cellOptions.threshold = 25
        let cells = try CellSegmentation(volume: volume, options: cellOptions).segment()
        #expect(cells.allSatisfy { !(($0.echoTops[18] ?? 0) >= 20_000) })
    }

    /// SMHI Ängelholm 19:45: the one-ray 57 dBZ point target on the 40° sweep used to give a 55–57 km top.
    @Test(.enabled(if: Fixtures.hasSMHI, Fixtures.missing))
    func angelholmPointTargetSetsNoTop() throws {
        let volume = try ODIMReader.read(url: Fixtures.smhi("radar_angelholm_qcvol_202612081945.h5"))
        let grid = GroundGrid(spacing: 2000, halfExtent: 200_000)
        var options = ColumnProducts.Options()
        let guarded = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        options.echoTopRequiresSupport = false
        options.echoTopCeiling = nil
        let unguarded = try ColumnProducts.compute(volume: volume, grid: grid, options: options)
        let g = guarded.echoTops[0].top.filter { !$0.isNaN }.max() ?? 0
        let u = unguarded.echoTops[0].top.filter { !$0.isNaN }.max() ?? 0
        print(String(format: "[robustness] Ängelholm 19:45 highest 18-dBZ top: %.1f km guarded, %.1f km unguarded", g / 1000, u / 1000))
        #expect(u > 40_000)
        #expect(g < 15_000)
        let cells = try CellSegmentation(volume: volume).segment()
        #expect(cells.allSatisfy { !(($0.echoTops[18] ?? 0) >= 20_000) })
    }

    // MARK: Freezing level

    /// A synthetic stratiform profile: rain below 2.0 km, melting layer 2.0–2.6 km (RHOHV 0.90, ZDR +1.5 dB,
    /// Z +10 dB), dry snow above.
    static func brightBandVolume(meltingTop: Double = 2600) -> RadarVolume {
        let bottom = meltingTop - 600
        func profile(_ h: Double) -> (z: Double, zdr: Double, rho: Double) {
            if h < bottom { return (28, 0.6, 0.99) }
            if h > meltingTop { return (24 - (h - meltingTop) / 1000 * 2, 0.15, 0.995) }
            let f = 1 - abs(h - (bottom + 300)) / 300   // 0 at the edges, 1 in the middle
            return (28 + 10 * f, 0.6 + 1.2 * f, 0.99 - 0.09 * f)
        }
        func m(_ q: Quantity, _ encoding: MomentEncoding, _ pick: @escaping ((z: Double, zdr: Double, rho: Double)) -> Double) -> Moment {
            Synthetic.moment(q, rays: 360, bins: 200, rangeStep: 125, elevation: 10, encoding: encoding) { _, r, e in
                pick(profile(Synthetic.height(r, e)))
            }
        }
        let sweep = Synthetic.sweep(elevation: 10, bins: 200, rangeStep: 125, moments: [
            .dbzh: m(.dbzh, DerivedEncoding.decibel) { $0.z },
            .zdr: m(.zdr, DerivedEncoding.decibel) { $0.zdr },
            .rhohv: m(.rhohv, DerivedEncoding.fitting(0...1.1)) { $0.rho },
        ])
        return Synthetic.volume([sweep])
    }

    @Test func freezingLevelFromTheBrightBand() throws {
        let e = FreezingLevel.estimate(volume: Self.brightBandVolume())
        print("[robustness] synthetic bright band: \(e.kind) \(e.height.map { String(format: "%.0f m", $0) } ?? "-") conf \(e.confidence): \(e.reason)")
        #expect(e.kind == .brightBand)
        let h = try #require(e.height)
        #expect(abs(h - 2600) < 250)
        #expect(e.confidence > 0.8)
        #expect(FreezingLevel.level(user: nil, estimate: e) == e.height)
        // A user value wins; nothing found → no freezing level, so POH stays undefined.
        #expect(FreezingLevel.level(user: 3100, estimate: e) == 3100)
        let none = FreezingLevel.Estimate(kind: .notFound, confidence: 0, reason: "")
        #expect(FreezingLevel.level(user: nil, estimate: none) == nil)
        var options = ColumnProducts.Options()
        options.freezingLevel = FreezingLevel.level(user: nil, estimate: none)
        let column = try ColumnProducts.compute(volume: Self.brightBandVolume(),
                                                grid: GroundGrid(spacing: 5000, halfExtent: 20_000), options: options)
        #expect(column.probabilityOfHail == nil)
    }

    @Test(.enabled(if: ProductFixtures.hasPaula && ProductFixtures.hasFivih && ProductFixtures.hasAhti, ProductFixtures.missing))
    func freezingLevelOnRealVolumes() throws {
        // Paula 15:30: stratiform rain behind the line, a clear melting layer at 9°.
        let paula = FreezingLevel.estimate(volume: try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "202106221530_fiuta_PVOL.h5")))
        print("[robustness] Paula 15:30: \(paula.kind) \(paula.height.map { String(format: "%.0f m", $0) } ?? "-") conf \(String(format: "%.2f", paula.confidence)): \(paula.reason)")
        #expect(paula.kind == .brightBand && paula.confidence > 0.8)
        #expect((3200...3900).contains(paula.height ?? 0))
        // December (Vihti) and Ahti 11:40: no widespread precipitation around the radar.
        for url in [ProductFixtures.fivih, ProductFixtures.ahti] {
            let e = FreezingLevel.estimate(volume: try ODIMReader.read(url: url))
            print("[robustness] \(url.lastPathComponent): \(e.kind) conf \(e.confidence): \(e.reason)")
            #expect(e.kind != .brightBand)
            #expect(FreezingLevel.level(user: nil, estimate: e) == nil)
        }
    }

    // MARK: Range folding (NEXRAD's third sentinel)

    @Test func rangeFoldedGatesAreNoDataAndStayFolded() throws {
        let el = 0.5, ni = 10.0
        let truth = Synthetic.radial { _, _, _ in WindVector(u: 14, v: 3) }
        let encoding = MomentEncoding(gain: 0.5, offset: -64.5, rangeFoldedCode: MomentEncoding.nexradRangeFoldedCode)
        var v = Synthetic.moment(.vradh, rays: 360, bins: 300, rangeStep: 250, elevation: el, encoding: encoding) { a, r, e in
            Synthetic.fold(truth(a, r, e)!, nyquist: ni)
        }
        // Range-fold a wedge (as a second-trip echo would).
        let codes = v.plane.samples
        v.plane = PlaneBuffer(rays: 360, bins: 300) { out in
            for i in 0..<out.count { out[i] = (i / 300) % 360 < 30 && i % 300 > 150 ? MomentEncoding.nexradRangeFoldedCode : codes[i] }
        }
        let folded = v.rangeFoldedCount
        #expect(folded == 30 * 149)
        let values = v.physicalValues()
        #expect(values[10 * 300 + 200].isNaN && !values[10 * 300 + 100].isNaN)
        let sweep = Synthetic.sweep(elevation: el, bins: 300, rangeStep: 250, nyquist: ni, moments: [.vradh: v])
        let volume = Synthetic.volume([sweep])
        let result = try #require(VelocityDealiaser.dealias(volume: volume).sweeps[0])
        #expect(result.velocity.rangeFoldedCount == folded)
        #expect(result.velocity.encoding.rangeFoldedCode == MomentEncoding.nexradRangeFoldedCode)
        #expect(result.statistics.inputQuality.limitFraction < 0.01)
        let agreement = Synthetic.agreement(result.velocity, truth: truth, elevation: el, rangeStep: 250, tolerance: 1)
        #expect(agreement.fraction > 0.99)
        // The same as masking first.
        let masked = try #require(VelocityDealiaser.dealias(volume: volume.rangeFoldedAsNodata()).sweeps[0])
        #expect(masked.statistics.unfoldedGates == result.statistics.unfoldedGates)
        // SRV and the fold/confidence planes keep the state; LLSD leaves those gates without a value.
        let applied = VelocityDealiaser.dealias(volume: volume).applied(to: volume)
        let srv = try StormRelativeVelocity.compute(sweep: applied.sweeps[0], motion: WindVector(u: 5, v: 0))
        #expect(srv.rangeFoldedCount == folded)
        #expect(result.foldMoment().rangeFoldedCount == folded && result.confidenceMoment().rangeFoldedCount == folded)
        let shear = try LLSDShear.compute(sweep: applied.sweeps[0])
        #expect(shear.azimuthalShear.encoding.value(shear.azimuthalShear.plane[10, 200]) == nil)

        // Reflectivity: a column whose only echo is range folded has no column maximum.
        let zEncoding = MomentEncoding(gain: 0.5, offset: -32, rangeFoldedCode: MomentEncoding.nexradRangeFoldedCode)
        let z = Moment(quantity: .dbzh, sourceName: "REF", encoding: zEncoding,
                       sourceEncoding: SourceEncoding(dataType: "uint8", gain: 0.5, offset: -32, nodata: 0, undetect: 0),
                       plane: PlaneBuffer(rays: 360, bins: 300) { out in for i in 0..<out.count { out[i] = MomentEncoding.nexradRangeFoldedCode } })
        let zVolume = Synthetic.volume([Synthetic.sweep(elevation: el, bins: 300, rangeStep: 250, moments: [.dbzh: z])])
        let column = try ColumnProducts.compute(volume: zVolume, grid: GroundGrid(spacing: 5000, halfExtent: 50_000))
        #expect(column.columnMax.allSatisfy { $0.isNaN })
        var cellOptions = CellSegmentation.Options()
        cellOptions.threshold = -40
        #expect(try CellSegmentation(volume: zVolume, options: cellOptions).segment().isEmpty)
    }

    // MARK: Nyquist velocity from the PRF; SAILS repeats

    @Test func nyquistVelocityFromPRF() throws {
        let truth = Synthetic.radial { _, _, _ in WindVector(u: 25, v: 0) }
        let ni = 0.0533 * 1190 / 4
        let aliased = Synthetic.moment(.vradh, rays: 360, bins: 200, rangeStep: 250, elevation: 0.5) { a, r, e in
            Synthetic.fold(truth(a, r, e)!, nyquist: ni)
        }
        let unaliased = Synthetic.moment(.vradh, rays: 360, bins: 200, rangeStep: 250, elevation: 0.5) { a, r, e in truth(a, r, e)! }
        let a = Synthetic.sweep(elevation: 0.5, bins: 200, rangeStep: 250, highPRF: 1190, lowPRF: 1190, moments: [.vradh: aliased])
        #expect(abs((a.nyquistVelocity(wavelength: 5.33) ?? 0) - ni) < 1e-9)
        #expect(a.nyquistVelocity(wavelength: nil) == nil)
        let aliasedVolume = Synthetic.volume([a], wavelength: 5.33)
        let result = VelocityDealiaser.dealias(volume: aliasedVolume)
        let s = try #require(result.sweeps[0])
        #expect(abs(s.nyquist - ni) < 1e-6 && result.skippedSweeps.isEmpty)
        #expect(Synthetic.agreement(s.velocity, truth: truth, elevation: 0.5, rangeStep: 250, tolerance: 1).fraction > 0.97)
        #expect(result.applied(to: aliasedVolume).sweeps[0].nyquistVelocity != nil)
        // Velocities beyond λ·PRF/4 (already dealiased by the signal processor): left alone, with a reason.
        let b = Synthetic.sweep(elevation: 0.5, bins: 200, rangeStep: 250, highPRF: 1190, lowPRF: 1190, moments: [.vradh: unaliased])
        #expect(b.nyquistVelocity(wavelength: 5.33) == nil)
        let skipped = VelocityDealiaser.dealias(volume: Synthetic.volume([b], wavelength: 5.33))
        #expect(skipped.sweeps[0] == nil)
        #expect(skipped.skippedSweeps[0]?.contains("exceed") == true)
    }

    @Test func supplementalRepeatsWinTheirElevation() throws {
        let z = Synthetic.moment(.dbzh, rays: 360, bins: 100, rangeStep: 250, elevation: 0.5,
                                 encoding: DerivedEncoding.decibel) { _, _, _ in 30 }
        let base = Synthetic.sweep(elevation: 0.5, bins: 100, rangeStep: 250, startTime: Synthetic.time, moments: [.dbzh: z])
        var repeatSweep = Synthetic.sweep(elevation: 0.5, bins: 100, rangeStep: 250,
                                          startTime: Synthetic.time.addingTimeInterval(120), moments: [.dbzh: z])
        repeatSweep.attributes["supplemental"] = "SAILS 1/1"
        let other = Synthetic.sweep(elevation: 1.5, bins: 100, rangeStep: 250, startTime: Synthetic.time.addingTimeInterval(60),
                                    moments: [.dbzh: z])
        let groups = ElevationGroups(volume: Synthetic.volume([base, other, repeatSweep]), quantity: .dbzh)
        #expect(groups.groups[0].map(\.sweepIndex) == [2, 0])
        // Without the attribute, file order (the renderer's rule).
        repeatSweep.attributes["supplemental"] = nil
        #expect(ElevationGroups(volume: Synthetic.volume([base, other, repeatSweep]), quantity: .dbzh).groups[0].map(\.sweepIndex) == [0, 2])
    }

    @Test(.enabled(if: Fixtures.hasNEXRAD, Fixtures.missing))
    func nexradSAILSAndTDWR() throws {
        let kmob = try NEXRADReader.read(url: Fixtures.nexrad("KMOB20261209_005741_V06"))
        let lowest = try #require(ElevationGroups(volume: kmob, quantity: .dbzh).groups.first)
        let first = try #require(lowest.first)
        #expect(kmob.sweeps[first.sweepIndex].attributes["supplemental"] != nil)
        let tdwr = try NEXRADReader.read(url: Fixtures.nexrad("TDFW20261208_000334_V08"))
        let result = VelocityDealiaser.dealias(volume: tdwr)
        let withVelocity = tdwr.sweeps.indices.filter { tdwr.sweeps[$0].moments[.vradh] != nil }
        print("[robustness] TDWR: \(result.sweeps.compactMap { $0 }.count) dealiased, \(result.skippedSweeps.count) skipped; e.g. \(result.skippedSweeps.sorted { $0.key < $1.key }.first?.value ?? "-")")
        // Either a usable Nyquist velocity was derived for every velocity sweep, or each is skipped with a reason.
        for i in withVelocity {
            #expect((result.sweeps[i] != nil) != (result.skippedSweeps[i] != nil))
        }
    }
}
