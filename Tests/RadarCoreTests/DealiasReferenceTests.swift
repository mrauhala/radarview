import Foundation
import Testing
@testable import RadarCore

/// The coincident dual-PRF reference of a low-NI sweep, and the large-fold cross-check, on synthetic volumes: a known
/// wind folded at NI 7.6 (0.3°, 0.7°; 500 m × 200 gates = 100 km), and a 0.4° dual-PRF sweep (1200/900 Hz, NI 47.7;
/// 125 m) whose coverage ends part-way (60 km), with residual unfolding errors (±2·Vl = 23.85 m/s) injected.
@Suite("Products: dealiasing references")
struct DealiasReferenceTests {
    static let extended = 47.7
    static let twoVl = 23.85
    /// Below the reference's NI everywhere; folds 1–2 intervals at NI 7.6.
    static func wind(_ x: Double, _ y: Double, _ h: Double) -> WindVector { WindVector(speed: 24 + 3 * h / 1000, directionFrom: 240) }
    /// Folds 3 intervals at NI 7.6 over a wide sector (40–47 m/s radial), still inside the reference's NI.
    static func strongWind(_ x: Double, _ y: Double, _ h: Double) -> WindVector { WindVector(speed: 43 + 2 * h / 1000, directionFrom: 240) }

    /// The 0.4° dual-PRF reference of `wind`: `bins` gates of 125 m, small noise, `spike(ray, bin)` added (m/s).
    static func referenceSweep(_ wind: @escaping (Double, Double, Double) -> WindVector, bins: Int = 480,
                               spike: @escaping (Int, Int) -> Double = { _, _ in 0 }) -> Sweep {
        let truth = Synthetic.radial(wind)
        var random = Synthetic.Random(seed: 7)
        var noise = [Double](repeating: 0, count: 360 * bins)
        for i in noise.indices { noise[i] = random.normal() * 0.7 }
        let v = Synthetic.moment(.vradh, rays: 360, bins: bins, rangeStep: 125, elevation: 0.4) { a, r, e in
            let ray = Int(a), bin = Int(r / 125)
            guard let t = truth(a, r, e) else { return nil }
            return Synthetic.fold(t + noise[ray * bins + bin] + spike(ray, bin), nyquist: extended)
        }
        return Synthetic.sweep(elevation: 0.4, bins: bins, rangeStep: 125, nyquist: extended, highPRF: 1200, lowPRF: 900,
                               moments: [.vradh: v])
    }

    /// 0.3° (low NI), 0.4° (dual-PRF reference) and, with `upper`, 0.7° (low NI); the truth of the low sweeps.
    static func volume(_ wind: @escaping (Double, Double, Double) -> WindVector, upper: Bool = false,
                       spike: @escaping (Int, Int) -> Double = { _, _ in 0 }) -> (RadarVolume, Synthetic.Field) {
        let (low, truth) = DealiasingTests.aliasedSweep(wind, elevation: 0.3, bins: 200, seed: 3)
        var sweeps = [low, referenceSweep(wind, spike: spike)]
        if upper { sweeps.append(DealiasingTests.aliasedSweep(wind, elevation: 0.7, bins: 200, seed: 5).0) }
        return (Synthetic.volume(sweeps), truth)
    }

    static var options: VelocityDealiaser.Options {
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        return options
    }

    /// Ground distance (m) of the 0.4° reference's last gate.
    static let coverage = BeamGeometry.standard.groundDistance(range: 480 * 125, elevation: 0.4)

    /// `reference(from:)` with the median fill: residual spikes the validation passed (isolated gates and 2-gate blocks
    /// off by −2·Vl) reach the low sweep through the nearest gate alone, not through the median; nothing beyond the
    /// reference's last gate; no value where fewer than 3 usable gates cover the gate; only for dual-PRF references.
    @Test func dualPRFReferenceSamplingRejectsSpikes() throws {
        let (volume, truth) = Self.volume(Self.wind)
        let (all, _) = VelocityDealiaser.works(volume: volume.withDerivedNyquistVelocities(), options: Self.options, previous: nil)
        let low = all[0]
        var reference = all[1]
        #expect(reference.statistics.dualPRFApplied)
        #expect(Double(reference.nyquist) >= Self.options.referenceNyquist)
        let bins = reference.geometry.bins
        // Spikes after the dual-PRF correction, passed by the validation (mask) and confident: residual errors.
        var spiked = 0
        for ray in stride(from: 5, to: 355, by: 10) where !(295...325).contains(ray) {
            for start in stride(from: 24, to: 460, by: 16) {
                // Every position within a low gate's 4 reference gates, so some low gates have a spike as nearest.
                let bin = start + (start / 16 + ray / 10) % 4
                let block = (ray / 10) % 2 == 0 ? [bin] : [bin, bin + 1]
                for b in block {
                    let g = ray * bins + b
                    guard reference.gateRegion[g] >= 0 else { continue }
                    reference.values[g] -= Float(Self.twoVl)
                    reference.referenceMask[g] = true
                    reference.confidence[g] = 100
                    spiked += 1
                }
            }
        }
        #expect(spiked > 800)
        // A patch where only every 3rd ray and every 6th gate is usable: at most 2 samples cover a low gate.
        for ray in 100...112 {
            for b in 200...280 where !(ray % 3 == 0 && b % 6 == 0) { reference.referenceMask[ray * bins + b] = false }
        }
        let median = low.reference(from: reference, beam: Self.options.beam, median: true)
        let nearest = low.reference(from: reference, beam: Self.options.beam, median: false)
        let lowBins = low.geometry.bins
        var covered = 0, nearestOff = 0, medianOff = 0, beyond = 0, beyondValues = 0, sparse = 0, sparseValues = 0
        for ray in 0..<low.geometry.rays {
            let azimuth = low.geometry.azimuthCenter[ray]
            for b in 0..<lowBins {
                let g = ray * lowBins + b
                guard low.gateRegion[g] >= 0 else { continue }
                let range = low.geometry.rangeCenter(bin: b)
                let ground = BeamGeometry.standard.groundDistance(range: range, elevation: 0.3)
                if ground > Self.coverage + 300 {
                    beyond += 1
                    if !median[g].isNaN || !nearest[g].isNaN { beyondValues += 1 }
                    continue
                }
                if (101...111).contains(ray), (26_000...34_000).contains(range) {
                    sparse += 1
                    if !median[g].isNaN { sparseValues += 1 }
                    continue
                }
                guard let t = truth(azimuth, range, 0.3), !nearest[g].isNaN else { continue }
                covered += 1
                if abs(Double(nearest[g]) - t) > 12 { nearestOff += 1 }
                if median[g].isNaN || abs(Double(median[g]) - t) > 12 { medianOff += 1 }
            }
        }
        #expect(covered > 15_000)
        #expect(nearestOff > 300, "the nearest gate passes the spikes: \(nearestOff) of \(covered)")
        #expect(medianOff == 0, "the median passes \(medianOff) of \(covered)")
        #expect(beyond > 10_000 && beyondValues == 0, "\(beyondValues) of \(beyond) gates beyond the reference got a value")
        #expect(sparse > 50 && sparseValues == 0, "\(sparseValues) of \(sparse) sparsely covered gates got a median")
        // A single-PRF reference is sampled gate by gate even with `median`.
        reference.statistics.dualPRFApplied = false
        let single = low.reference(from: reference, beam: Self.options.beam, median: true)
        #expect(zip(single, nearest).allSatisfy { $0.isNaN ? $1.isNaN : $0 == $1 })
    }

    /// End to end: spike blocks in the raw reference (2×2 gates off by ±2·Vl every 4°/2 km), the reference ends at 60 km
    /// of 100. The low sweep is refined against it, unfolds correctly inside and beyond its coverage, and nothing is
    /// left out as a large fold.
    @Test func lowSweepRefinedAgainstSpikyReferenceEndingPartWay() throws {
        let spike: (Int, Int) -> Double = { ray, bin in
            guard ray % 4 < 2, bin % 16 < 2 else { return 0 }
            return (ray / 4 + bin / 16) % 2 == 0 ? Self.twoVl : -Self.twoVl
        }
        let (volume, truth) = Self.volume(Self.wind, spike: spike)
        let result = VelocityDealiaser.dealias(volume: volume, options: Self.options)
        let sweep = try #require(result.sweeps[0])
        let s = sweep.statistics
        #expect(s.refinementStatus == .refined, "\(s.refinementStatus) \(s.refinementNote ?? "")")
        #expect(s.coincidentReferenceSweep == 1)
        #expect(s.continuityReferenceSweep == 1)
        #expect(s.maskedLargeFoldGates == 0 && s.contradictedLargeFoldGates == 0)
        let values = sweep.velocity.physicalValues()
        let geometry = SweepGeometry(volume.sweeps[0])
        var inside = (0, 0), outside = (0, 0)
        for ray in 0..<geometry.rays {
            for b in 0..<geometry.bins {
                let v = values[ray * geometry.bins + b]
                let range = geometry.rangeCenter(bin: b)
                guard !v.isNaN, let t = truth(geometry.azimuthCenter[ray], range, 0.3) else { continue }
                let ok = abs(Double(v) - t) <= 3.5 ? 1 : 0
                if BeamGeometry.standard.groundDistance(range: range, elevation: 0.3) < Self.coverage {
                    inside.0 += ok; inside.1 += 1
                } else {
                    outside.0 += ok; outside.1 += 1
                }
            }
        }
        #expect(inside.1 > 30_000 && outside.1 > 20_000)
        #expect(Double(inside.0) > 0.995 * Double(inside.1), "inside the reference: \(inside)")
        #expect(Double(outside.0) > 0.99 * Double(outside.1), "beyond the reference: \(outside)")
    }

    /// The large-fold cross-check (`Options.crossCheckLargeFolds`): a region pushed 3 intervals too far beyond the
    /// coincident reference is contradicted by the 0.7° sweep and left out (confidence below the large-fold limit,
    /// counted with its reason); true 3-interval folds, which the other sweeps confirm, are kept.
    @Test func largeFoldCrossCheckBlanksContradictedFoldsOnly() throws {
        // Honest large folds: strong wind, everything confirmed.
        let (strong, strongTruth) = Self.volume(Self.strongWind, upper: true)
        let result = VelocityDealiaser.dealias(volume: strong, options: Self.options)
        let sweep = try #require(result.sweeps[0])
        let folds = sweep.foldNumbers.filter { abs(Int($0)) >= 3 }.count
        #expect(folds > 5_000, "\(folds) gates at ≥ 3 folds")
        #expect(sweep.statistics.contradictedLargeFoldGates == 0)
        #expect(sweep.statistics.maskedLargeFoldGates < folds / 100)
        #expect(sweep.statistics.crossCheckSweeps.sorted() == [1, 2])
        let (fraction, _) = Synthetic.agreement(sweep.velocity, truth: strongTruth, elevation: 0.3, rangeStep: 500, tolerance: 3.5)
        #expect(fraction > 0.99, "\(fraction)")

        // A wrong +3 region beyond the 0.4° reference (as Paula 14:05 0.3° had east at 60–68 km).
        let (volume, _) = Self.volume(Self.wind, upper: true)
        var options = Self.options
        var (all, _) = VelocityDealiaser.works(volume: volume.withDerivedNyquistVelocities(), options: options, previous: nil)
        let bins = all[0].geometry.bins
        var size = [Int](repeating: 0, count: all[0].regionParent.count)
        var far = size
        for g in all[0].gateRegion.indices where all[0].gateRegion[g] >= 0 {
            let r = Int(all[0].gateRegion[g])
            size[r] += 1
            if all[0].geometry.rangeCenter(bin: g % bins) > 64_000 { far[r] += 1 }
        }
        let target = try #require(size.indices.filter { far[$0] == size[$0] && size[$0] >= 20 && all[0].fold(region: $0) >= 0 }
            .max { size[$0] < size[$1] })
        all[0].regionFold[target] += 3
        options.crossCheckLargeFolds = true
        let usable = all.map { $0.statistics.inputQuality.usableAsReference }
        VelocityDealiaser.crossCheckLargeFolds(&all, k: 0, usable: usable, profile: nil, options: options)
        all[0].computeConfidence(options: options)
        let s = all[0].statistics
        #expect(s.contradictedLargeFoldGates > size[target] / 2, "\(s.contradictedLargeFoldGates) of \(size[target])")
        #expect(s.crossCheckSweeps.sorted() == [1, 2])
        var blanked = 0, kept = 0
        for g in all[0].gateRegion.indices where Int(all[0].gateRegion[g]) == target {
            if Double(all[0].confidence[g]) < 100 * options.largeFoldMinimumConfidence { blanked += 1 } else { kept += 1 }
        }
        #expect(blanked == s.contradictedLargeFoldGates)
        // Nothing else is touched.
        let elsewhere = all[0].gateRegion.indices.filter {
            all[0].gateRegion[$0] >= 0 && Int(all[0].gateRegion[$0]) != target
                && Double(all[0].confidence[$0]) < 100 * options.largeFoldMinimumConfidence
                && abs(all[0].fold(region: Int(all[0].gateRegion[$0]))) >= 3
        }
        #expect(elsewhere.isEmpty)
        // Without the cross-check the wrong region keeps its confidence.
        all[0].contradicted = []
        all[0].computeConfidence(options: options)
        let shown = all[0].gateRegion.indices.filter {
            Int(all[0].gateRegion[$0]) == target && Double(all[0].confidence[$0]) >= 100 * options.largeFoldMinimumConfidence
        }.count
        #expect(shown > blanked / 2, "without the cross-check \(shown) of \(size[target]) stay")
    }
}

/// Paula, fiuta 2021-06-22 14:05 chained from 14:00: the references the low sweeps were dealiased against.
@Suite("Products: dealiasing references (Paula)",
       .enabled(if: ProductFixtures.exists("fmi-convective", "202106221405_fiuta_PVOL.h5"), ProductFixtures.missing))
struct PaulaDealiasReferenceTests {
    static let run: (RadarVolume, VelocityDealiaser.VolumeResult)? = {
        guard let first = try? ODIMReader.read(url: ProductFixtures.url("fmi-convective", "202106221400_fiuta_PVOL.h5")),
              let second = try? ODIMReader.read(url: ProductFixtures.url("fmi-convective", "202106221405_fiuta_PVOL.h5"))
        else { return nil }
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        let previous = VelocityDealiaser.dealias(volume: first, options: options)
            .applied(to: first, includeFoldNumbers: true, includeConfidence: true)
        return (second, VelocityDealiaser.dealias(volume: second, options: options, previous: previous))
    }()

    static func sweep(_ volume: RadarVolume, _ elevation: Double) throws -> Int {
        try #require(volume.sweeps.indices.first { abs(volume.sweeps[$0].elevation - elevation) < 0.05 })
    }

    /// The 0.3° sweep's +3 specks 60–68 km east, where the 0.4° reference's echo thins out and its validation leaves
    /// the gates out: they kept the fold of the region they merged into, at 50–98 % confidence, while 0.5° and 0.7°
    /// read +2. The cross-check leaves them out (47 shown before, 3 now: those have no validated gate in any other
    /// sweep).
    @Test func lowSweepLargeFoldsBeyondReferenceEchoLeftOut() throws {
        let (volume, result) = try #require(Self.run)
        let k = try Self.sweep(volume, 0.3)
        let sweep = try #require(result.sweeps[k])
        let geometry = SweepGeometry(volume.sweeps[k])
        let raw = try #require(volume.sweeps[k].moments[.vradh]).physicalValues()
        let values = sweep.velocity.physicalValues()
        var shown = 0, leftOut = 0
        for ray in 0..<geometry.rays where (60...100).contains(geometry.azimuthCenter[ray]) {
            for bin in 0..<geometry.bins where (55_000...70_000).contains(geometry.rangeCenter(bin: bin)) {
                let g = ray * geometry.bins + bin
                guard !raw[g].isNaN, abs(Int(sweep.foldNumbers[g])) >= 3 else { continue }
                if values[g].isNaN { leftOut += 1 } else { shown += 1 }
            }
        }
        #expect(shown <= 5, "\(shown) gates at ≥ 3 folds shown, \(leftOut) left out")
        #expect(leftOut >= 30)
        let s = sweep.statistics
        #expect(s.contradictedLargeFoldGates >= leftOut)
        #expect(s.maskedLargeFoldGates >= s.contradictedLargeFoldGates)
        #expect(Set(s.crossCheckSweeps).isSuperset(of: [try Self.sweep(volume, 0.5), try Self.sweep(volume, 0.7)]))
    }

    /// 0.7° (NI 7.6) is refined against the coincident 0.4° sweep (NI 48, 0.3° away); its components are anchored to
    /// 0.5° (NI 7.6, 0.2° away), the nearest elevation already dealiased. Anchoring to 0.4° instead changed 3 sweeps
    /// of the fixtures by at most 0.05 points of confidence: the refinement decides.
    @Test func upperLowSweepRefinedAgainstHighNyquistSweep() throws {
        let (volume, result) = try #require(Self.run)
        let s = try #require(result.sweeps[try Self.sweep(volume, 0.7)]).statistics
        #expect(s.refinementStatus == .refined)
        #expect(s.coincidentReferenceSweep == (try Self.sweep(volume, 0.4)))
        #expect(s.continuityReferenceSweep == (try Self.sweep(volume, 0.5)))
        let reference = try #require(s.coincidentReferenceSweep.map { volume.sweeps[$0] })
        #expect((reference.nyquistVelocity ?? 0) > 40)
    }
}
