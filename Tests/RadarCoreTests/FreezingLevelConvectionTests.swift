import Foundation
import RadarCore
import Testing

/// The bright-band freezing level in convection: a dip of RHOHV in heavy rain and hail near the radar is not a melting
/// layer, and a volume full of storms does not give the environment's 0 °C level.
@Suite("Bright-band freezing level in convection")
struct FreezingLevelConvectionTests {
    static func hasKTLX(_ name: String) -> Bool { FileManager.default.fileExists(atPath: Fixtures.nexrad(name).path) }

    /// A stratiform profile as in `ProductsRobustnessTests.brightBandVolume` (melting layer 2.0–2.6 km), with convective
    /// cores (52 dBZ, RHOHV 0.96, ZDR 2 dB from the ground to 7 km) in the first `cores` of the 360 rays.
    static func stratiformWithCores(_ cores: Int) -> RadarVolume {
        let meltingTop = 2600.0, bottom = 2000.0
        func profile(_ azimuth: Double, _ h: Double) -> (z: Double, zdr: Double, rho: Double) {
            if Int(azimuth) < cores && h < 7000 { return (52, 2, 0.96) }
            if h < bottom { return (28, 0.6, 0.99) }
            if h > meltingTop { return (24 - (h - meltingTop) / 1000 * 2, 0.15, 0.995) }
            let f = 1 - abs(h - (bottom + 300)) / 300
            return (28 + 10 * f, 0.6 + 1.2 * f, 0.99 - 0.09 * f)
        }
        func m(_ q: Quantity, _ encoding: MomentEncoding, _ pick: @escaping ((z: Double, zdr: Double, rho: Double)) -> Double) -> Moment {
            Synthetic.moment(q, rays: 360, bins: 200, rangeStep: 125, elevation: 10, encoding: encoding) { a, r, e in
                pick(profile(a, Synthetic.height(r, e)))
            }
        }
        return Synthetic.volume([Synthetic.sweep(elevation: 10, bins: 200, rangeStep: 125, moments: [
            .dbzh: m(.dbzh, DerivedEncoding.decibel) { $0.z },
            .zdr: m(.zdr, DerivedEncoding.decibel) { $0.zdr },
            .rhohv: m(.rhohv, DerivedEncoding.fitting(0...1.1)) { $0.rho },
        ])])
    }

    /// The convective rules alone: the same volume with them switched off (bounds out of reach) and on. The cores
    /// themselves also raise the ring's mean Z (linear averaging), which shrinks the bright band's contrast either way.
    @Test func convectiveCoresLowerThenRejectTheBrightBand() throws {
        var off = FreezingLevel.Options()
        off.convectiveFraction = 1...2
        off.convectiveVolumeFraction = 1...2
        func both(_ cores: Int) -> (on: FreezingLevel.Estimate, off: FreezingLevel.Estimate) {
            let volume = Self.stratiformWithCores(cores)
            return (FreezingLevel.estimate(volume: volume), FreezingLevel.estimate(volume: volume, options: off))
        }
        let clean = both(0)
        #expect(clean.on.kind == .brightBand && clean.on.confidence > 0.8 && clean.on.confidence == clean.off.confidence, "\(clean.on.reason)")
        #expect((clean.on.volumeStrongEchoFraction ?? 1) < 0.01)
        // 2 % of the ring: unchanged.
        let few = both(7)
        print("[freezing level] cores 2 %: \(few.on.confidence) (rules off \(few.off.confidence)): \(few.on.reason)")
        #expect(few.on.kind == .brightBand && abs(few.on.confidence - few.off.confidence) < 0.02, "\(few.on.reason)")
        // 8 %: the same layer, less confident, and the reason says why.
        let some = both(29)
        print("[freezing level] cores 8 %: \(some.on.confidence) (rules off \(some.off.confidence)): \(some.on.reason)")
        #expect(some.off.kind == .brightBand && some.on.kind == .brightBand)
        #expect(some.on.confidence < 0.5 * some.off.confidence && some.on.confidence > 0, "\(some.on.confidence) \(some.on.reason)")
        #expect(abs((some.on.height ?? 0) - (some.off.height ?? 0)) < 1)
        #expect(some.on.reason.contains("convective"), "\(some.on.reason)")
        // 20 %: no bright band at all, where the rules off would give one.
        let many = both(72)
        print("[freezing level] cores 20 %: \(many.on.kind) (rules off \(many.off.kind) \(many.off.confidence)): \(many.on.reason)")
        #expect(many.off.kind == .brightBand)
        #expect(many.on.kind == .notFound && many.on.height == nil, "\(many.on.kind) \(many.on.reason)")
        #expect(many.on.reason.hasPrefix("no bright band found") && many.on.reason.contains("convective"), "\(many.on.reason)")
        #expect(FreezingLevel.level(user: nil, estimate: many.on) == nil)
    }

    /// Heavy rain near the radar: RHOHV 0.88 from the lowest level (0.2 km) up to 1.0 km, recovering by 1.3 km, ZDR falling
    /// from 3 dB at the lowest level, Z 44 dBZ below 1.3 km and 30 dBZ falling above. The RHOHV "dip" has no bottom, and
    /// neither Z nor ZDR a peak: it reads as a bright band at 80 % when the maxima at the lowest level count. With rain
    /// of RHOHV 0.99 below 0.5 km (the bottom observed) the same maxima are peaks and it does.
    static func heavyRain(bottomObserved: Bool) -> RadarVolume {
        func profile(_ h: Double) -> (z: Double, zdr: Double, rho: Double) {
            if bottomObserved && h < 500 { return (40, 1.5, 0.99) }
            if h < 1000 { return (44, 3 - 2 * max(0, h - 200) / 800, 0.88) }
            if h < 1300 { return (44, 1, 0.88 + 0.11 * (h - 1000) / 300) }
            return (30 - (h - 1300) / 1000 * 3, 0.3, 0.99)
        }
        func m(_ q: Quantity, _ encoding: MomentEncoding, _ pick: @escaping ((z: Double, zdr: Double, rho: Double)) -> Double) -> Moment {
            Synthetic.moment(q, rays: 360, bins: 240, rangeStep: 125, elevation: 6, encoding: encoding) { _, r, e in
                pick(profile(Synthetic.height(r, e)))
            }
        }
        return Synthetic.volume([Synthetic.sweep(elevation: 6, bins: 240, rangeStep: 125, moments: [
            .dbzh: m(.dbzh, DerivedEncoding.decibel) { $0.z },
            .zdr: m(.zdr, DerivedEncoding.decibel) { $0.zdr },
            .rhohv: m(.rhohv, DerivedEncoding.fitting(0...1.1)) { $0.rho },
        ])])
    }

    @Test func aMaximumAtTheLowestLevelIsNotAPeak() throws {
        let unbounded = FreezingLevel.estimate(volume: Self.heavyRain(bottomObserved: false))
        let bounded = FreezingLevel.estimate(volume: Self.heavyRain(bottomObserved: true))
        for (name, e) in [("no bottom", unbounded), ("bottom", bounded)] {
            print("[freezing level] heavy rain near the radar, \(name): \(e.kind) \(e.height.map { String(format: "%.2f km", $0 / 1000) } ?? "-") "
                  + String(format: "%.2f", e.confidence) + ": \(e.reason)")
        }
        #expect(FreezingLevel.level(user: nil, estimate: unbounded) == nil)
        #expect(unbounded.kind != .brightBand || unbounded.reason.contains("no peak seen"), "\(unbounded.reason)")
        #expect(bounded.kind == .brightBand && bounded.confidence >= 0.5, "\(bounded.reason)")
    }

    /// KTLX 20 May 2013 (Moore). ERA5 at the radar has 0 °C at 4.28 km MSL at 20:08. The 5.1° ring held a "melting layer"
    /// at 0.6–1.7 km at 60 % (used for POH): RHOHV 0.86–0.93 in 40–47 dBZ mean echo from the lowest level up, ZDR falling
    /// from 3.3 dB there, 18 % of rays ≥ 45 dBZ. Now no bright band in any of the three volumes.
    static let moore = ["KTLX20130520_200356_V06.gz", "KTLX20130520_200811_V06.gz", "KTLX20130520_201229_V06.gz"]

    @Test(.enabled(if: moore.allSatisfy(hasKTLX), Fixtures.missing))
    func mooreVolumesHaveNoBrightBand() async throws {
        let results = try await Task.detached(priority: .userInitiated) { () throws -> [(String, FreezingLevel.Estimate, FreezingLevel.Estimate?)] in
            try Self.moore.map { name in
                let volume = try NEXRADReader.read(url: Fixtures.nexrad(name))
                // The 5.1° ring on its own: the low layer is left out for convection.
                var options = QuasiVerticalProfile.Options()
                options.quantities = [.dbzh, .zdr, .rhohv]
                let low = volume.sweeps.firstIndex { abs($0.elevation - 5.1) < 0.1 && $0.moments[.rhohv] != nil }
                let ring = try low.map { try QuasiVerticalProfile.compute(volume: volume, sweepIndex: $0, options: options) }
                    .map { FreezingLevel.estimate(profile: $0, groundHeight: volume.site.height) }
                return (name, FreezingLevel.estimate(volume: volume), ring)
            }
        }.value
        for (name, e, ring) in results {
            print("[freezing level] \(name): \(e.kind) conf \(String(format: "%.2f", e.confidence)): \(e.reason)"
                  + (ring.map { " | 5.1°: \($0.kind) \($0.height.map { String(format: "%.2f km", $0 / 1000) } ?? "-") \($0.reason)" } ?? ""))
            #expect(e.kind == .notFound && e.height == nil, "\(name): \(e.reason)")
            #expect(e.reason.hasPrefix("no bright band found") && e.reason.contains("convective"), "\(e.reason)")
            #expect((e.volumeStrongEchoFraction ?? 0) > 0.15)
            #expect(FreezingLevel.level(user: nil, estimate: e) == nil, "POH does not take a freezing level from it")
            // Each volume has the 5.1° sweep with RHOHV (before, a missing one passed unchecked).
            let ring = try #require(ring, "\(name): no 5.1° sweep with RHOHV")
            #expect(!(ring.kind == .brightBand && (ring.height ?? 0) < 2000), "\(ring.reason)")
        }
        #expect(results.count == 3)
    }

    /// The manual's QVP numbers (Figure 6.9; Paula, 22 June 2021, Utajärvi 9.0°): 3.46 km at 44 % (14:00), 3.42 km at 50 %
    /// (14:05) and 3.36 km at 53 % (14:10), and 15:30 above 80 % — no convection to lower them.
    @Test(.enabled(if: ProductFixtures.hasPaula, ProductFixtures.missing))
    func theManualsStratiformCasesAreUnchanged() async throws {
        let expected: [(String, Double, Double)] = [("202106221400_fiuta_PVOL.h5", 3.46, 0.44), ("202106221405_fiuta_PVOL.h5", 3.42, 0.50),
                                                    ("202106221410_fiuta_PVOL.h5", 3.36, 0.53), ("202106221530_fiuta_PVOL.h5", 3.55, 1.00)]
        let results = try await Task.detached(priority: .userInitiated) { () throws -> [FreezingLevel.Estimate] in
            try expected.map { FreezingLevel.estimate(volume: try ODIMReader.read(url: ProductFixtures.url("fmi-convective", $0.0))) }
        }.value
        for ((name, height, confidence), e) in zip(expected, results) {
            print("[freezing level] \(name): \(e.kind) \(String(format: "%.2f km %.2f", (e.height ?? .nan) / 1000, e.confidence)): \(e.reason)")
            #expect(e.kind == .brightBand)
            #expect(abs((e.height ?? 0) / 1000 - height) < 0.006, "\(name)")
            #expect(confidence >= 1 ? e.confidence > 0.8 : abs(e.confidence - confidence) < 0.006, "\(name)")
            #expect((e.volumeStrongEchoFraction ?? 1) <= 0.05 && !e.reason.contains("convective"), "\(e.reason)")
        }
    }
}
