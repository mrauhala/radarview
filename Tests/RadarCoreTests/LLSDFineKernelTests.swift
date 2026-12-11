import Foundation
import RadarCore
import Testing

/// The fine LLSD preset (`LLSDShear.Options.fine`: 1.0 × 0.5 km, no 3×3 median) against the default (2.5 × 0.75 km
/// after the median) on a small couplet, and what it costs in noise.
@Suite("LLSD fine kernel")
struct LLSDFineKernelTests {
    static let range = 45_000.0, azimuth = 100.25

    /// A sweep of `rayWidth`-degree rays and `rangeStep` gates around `range`, from `field`.
    static func sweep(rayWidth: Double, rangeStep: Double, field: @escaping Synthetic.Field) -> Sweep {
        let rays = Int((360 / rayWidth).rounded()), bins = Int((range + 10_000) / rangeStep)
        let v = Synthetic.moment(.dealiasedVelocity, rays: rays, bins: bins, rangeStep: rangeStep, elevation: 0.5,
                                 encoding: DerivedEncoding.velocity, field: field)
        return Synthetic.sweep(elevation: 0.5, rays: rays, bins: bins, rangeStep: rangeStep, nyquist: 48, moments: [.dealiasedVelocity: v])
    }

    /// ASHR values within 6° and 3 km of the vortex position.
    static func ashr(_ sweep: Sweep, options: LLSDShear.Options) throws -> [Double] {
        let result = try LLSDShear.compute(sweep: sweep, options: options)
        let width = 360 / Double(sweep.rayCount)
        var out: [Double] = []
        for ray in 0..<sweep.rayCount where abs((Double(ray) + 0.5) * width - azimuth) < 6 {
            for bin in Int((range - 3000) / sweep.rangeStep)..<Int((range + 3000) / sweep.rangeStep) {
                if let x = result.azimuthalShear.encoding.value(result.azimuthalShear.plane[ray, bin]) { out.append(x) }
            }
        }
        return out
    }

    /// Peak ASHR over a Rankine vortex of core radius `radius` (Vmax 20 m/s, 8 m/s background) at 45 km, as a fraction of
    /// the true peak Vmax / R.
    static func peakFraction(radius: Double, rayWidth: Double, rangeStep: Double, options: LLSDShear.Options) throws -> Double {
        let c = Synthetic.xy(azimuth, range, 0.5)
        let wind = Synthetic.rankine(cx: c.x, cy: c.y, radius: radius, vmax: 20, background: WindVector(speed: 8, heading: 60))
        let peak = try ashr(sweep(rayWidth: rayWidth, rangeStep: rangeStep, field: Synthetic.radial(wind)), options: options).max() ?? 0
        return peak / (20 / (radius / 1000))
    }

    /// A couplet 1.5 km across (core radius 0.75 km, true peak ASHR 26.7 m/s/km) at 45 km.
    @Test(arguments: [(0.5, 250.0, 0.9, 0.55), (1.0, 250, 0.65, 0.5), (1.0, 500, 0.55, 0.45)])
    func fineKernelResolvesASmallCouplet(_ geometry: (rayWidth: Double, rangeStep: Double, fineAtLeast: Double, defaultAtMost: Double)) throws {
        let fine = try Self.peakFraction(radius: 750, rayWidth: geometry.rayWidth, rangeStep: geometry.rangeStep, options: .fine)
        let standard = try Self.peakFraction(radius: 750, rayWidth: geometry.rayWidth, rangeStep: geometry.rangeStep, options: LLSDShear.Options())
        print(String(format: "[llsd] 1.5 km couplet at 45 km, %.1f° rays, %.0f m gates: fine %.0f %%, default %.0f %% of the true peak",
                     geometry.rayWidth, geometry.rangeStep, 100 * fine, 100 * standard))
        #expect(fine >= geometry.fineAtLeast && fine <= 1.1, "fine \(fine)")
        #expect(standard <= geometry.defaultAtMost, "default \(standard)")
        // A vortex twice as wide (core radius 1.5 km) is resolved by both.
        for options in [LLSDShear.Options.fine, LLSDShear.Options()] {
            let wide = try Self.peakFraction(radius: 1500, rayWidth: geometry.rayWidth, rangeStep: geometry.rangeStep, options: options)
            #expect(abs(wide - 1) < 0.06, "wide \(wide)")
        }
    }

    @Test func fineKernelSizes() {
        // 45 km, 0.5° rays, 250 m gates: 7 × 3 gates (2.7 × 0.75 km) by default, 3 × 3 (1.2 × 0.75 km) fine.
        let standard = LLSDShear.kernel(range: 45_000, rayWidth: 0.5, rangeStep: 250)
        let fine = LLSDShear.kernel(range: 45_000, rayWidth: 0.5, rangeStep: 250, options: .fine)
        #expect(standard.rays == 7 && standard.bins == 3 && fine.rays == 3 && fine.bins == 3)
        // 1° rays at 45 km: 3 rays either way (the minimum); 500 m gates: 3 gates either way.
        #expect(LLSDShear.kernel(range: 45_000, rayWidth: 1, rangeStep: 500, options: .fine)
                == LLSDShear.kernel(range: 45_000, rayWidth: 1, rangeStep: 500))
        // 10 km, 1° rays, 125 m gates: 15 × 7 gates by default, 5 × 5 fine.
        let near = LLSDShear.kernel(range: 10_000, rayWidth: 1, rangeStep: 125)
        let nearFine = LLSDShear.kernel(range: 10_000, rayWidth: 1, rangeStep: 125, options: .fine)
        #expect(near.rays == 15 && near.bins == 7 && nearFine.rays == 5 && nearFine.bins == 5, "\(near) \(nearFine)")
        #expect(!LLSDShear.Options.fine.medianPrefilter && LLSDShear.Options().medianPrefilter)
    }

    /// The cost: uniform 10 m/s flow with ±2 m/s uniform noise per gate (no shear at all). The spread of ASHR is larger
    /// with the fine kernel.
    @Test func fineKernelIsNoisier() throws {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        let noise = (0..<(720 * 220)).map { _ -> Double in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53) * 4 - 2
        }
        let flow = Synthetic.radial { _, _, _ in WindVector(speed: 10, heading: 60) }
        let sweep = Self.sweep(rayWidth: 0.5, rangeStep: 250) { a, r, e in
            (flow(a, r, e) ?? 0) + noise[(Int(a * 2) * 220 + Int(r / 250)) % noise.count]
        }
        func spread(_ options: LLSDShear.Options) throws -> Double {
            let x = try Self.ashr(sweep, options: options)
            let mean = x.reduce(0, +) / Double(x.count)
            return (x.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(x.count)).squareRoot()
        }
        let standard = try spread(LLSDShear.Options()), fine = try spread(.fine)
        print(String(format: "[llsd] ±2 m/s noise, 0.5° rays, 250 m gates at 45 km: ASHR spread %.2f (default) vs %.2f m/s/km (fine)", standard, fine))
        #expect(fine > 2 * standard)
    }
}
