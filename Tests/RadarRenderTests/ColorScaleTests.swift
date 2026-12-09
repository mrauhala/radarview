import Foundation
import RadarModel
import Testing
@testable import RadarRender

@Suite struct ColorScaleTests {
    static func lightnessProfile(_ scale: ColorScale, samples: Int = 101) -> [Double] {
        (0..<samples).map { ColorMath.lightness(scale.colorAt(position: Double($0) / Double(samples - 1))) }
    }

    @Test(arguments: [
        ("WRADH", ColorScales.spectrumWidth),
        ("RHOHV", ColorScales.correlation),
        ("SNR", ColorScales.signalToNoise),
        ("SQI", ColorScales.signalQuality),
        ("LDR", ColorScales.linearDepolarisation),
        ("fallback", ColorScales.fallback(range: 0...10)),
    ])
    func sequentialMapsHaveMonotonicLightness(name: String, scale: ColorScale) {
        let l = Self.lightnessProfile(scale)
        // Allow tiny 8-bit rounding wiggles.
        let violations = zip(l, l.dropFirst()).filter { $1 < $0 - 0.6 }
        #expect(violations.isEmpty, "\(name): lightness decreases \(violations.prefix(3))")
        // The dark ends are cropped for contrast on the dark theme (PaletteContrastTests), so the span is a little
        // smaller than the published maps' (batlow cropped at 28 %: about 48).
        #expect((l.last ?? 0) - (l.first ?? 0) > 40, "\(name): lightness span too small")
    }

    @Test func kdpPositiveBranchIsMonotonic() {
        let scale = ColorScales.specificPhase
        let values = stride(from: 0.0, through: 6.0, by: 0.05).map { ColorMath.lightness(scale.color(for: $0)) }
        #expect(zip(values, values.dropFirst()).allSatisfy { $1 >= $0 - 0.6 })
    }

    @Test func velocityMapIsDivergingWithHueChangeAtZero() {
        let scale = ColorScales.velocity(nyquist: 16, set: .cvdSafe)
        #expect(scale.range == -16...16)
        #expect(!scale.allowsSmoothing)
        let l = Self.lightnessProfile(scale)
        let peak = l.indices.max { l[$0] < l[$1] }!
        #expect(abs(peak - 50) <= 3, "lightness peak should be at zero velocity, got sample \(peak)")
        let towards = scale.color(for: -8), away = scale.color(for: 8)
        #expect(towards.b > towards.r, "negative (towards) should be blue")
        #expect(away.r > away.b, "positive (away) should be red")
        // The two ends are opposite hues (aliasing jumps out) and stand off the dark background.
        let lo = scale.colorAt(position: 0), hi = scale.colorAt(position: 1)
        #expect(lo.b > lo.r && hi.r > hi.b)
        #expect(Int(lo.b) - Int(hi.b) > 40 && Int(hi.r) - Int(lo.r) > 40)
        #expect(ColorMath.lightness(lo) > 18 && ColorMath.lightness(hi) > 18)
    }

    @Test func publishedEndpointsAreReproduced() {
        // First and last control colours of cmocean balance (balance-rgb.txt, rounded to 8 bits).
        let balance = PublishedColorMaps.balance
        #expect(balance.colors.count == 256)
        #expect(balance.sample(0) == RGBA8(24, 28, 67))
        #expect(PublishedColorMaps.chaseSpectral.colors.count == 180)
        #expect(PublishedColorMaps.plasmidis.colors.count == 100)
        for map in PublishedColorMaps.all {
            #expect(map.colors.count >= 100, "\(map.name)")
        }
    }

    @Test func zdrBreaksAtZero() {
        let scale = ColorScales.differentialReflectivity
        let below = scale.color(for: -0.01), above = scale.color(for: 0.01)
        #expect(ColorMath.lightness(below) - ColorMath.lightness(above) > 40, "lightness break at 0 dB")
        #expect(below.b > below.r, "just below 0 dB is in the blue family")
    }

    @Test func extendColoursAndCyclicWrap() {
        let z = ColorScales.reflectivity
        #expect(z.color(for: -40) == z.below)
        #expect(z.color(for: 90) == z.above)
        #expect(z.color(for: -15) != z.below)
        let phi = ColorScales.differentialPhase
        #expect(phi.color(for: 10) == phi.color(for: 370))
        #expect(phi.color(for: -90) == phi.color(for: 270))
    }

    @Test func steppedReflectivityBands() {
        let z = ColorScales.reflectivityStepped
        #expect(z.color(for: 7) == RGBA8(hex: 0x04e9e7))
        #expect(z.color(for: 52) == RGBA8(hex: 0xfd0000))
        #expect(z.color(for: 49.99) == RGBA8(hex: 0xfd9500))
    }

    @Test func hydroClassIsCategorical() {
        let h = ColorScales.hydroClass
        #expect(h.isCategorical && !h.allowsSmoothing)
        let rain = ColorScales.hydroClassCategories.first { $0.label == "Rain" }!.color
        #expect(h.color(for: 2) == rain)
        #expect(h.color(for: Double(2 | (3 << 3))) == rain, "higher classifier bits are ignored")
        #expect(h.color(for: 6) == ColorScales.hydroClassCategories.first { $0.label == "Hail" }!.color)
    }

    @Test func rhohvTransformSpreadsHighValues() {
        let rho = ColorScales.correlation
        #expect(rho.position(of: 0.85) < 0.3)
        #expect(rho.position(of: 0.99) > 0.6)
        #expect(abs(rho.position(of: 1.0) - 1) < 1e-9)
        #expect(rho.position(of: 0.2) == 0)
    }

    @Test func defaultsPerQuantity() {
        #expect(ColorScales.scale(for: .dbzh).name == "ChaseSpectral (low end cropped 20 %)")
        #expect(ColorScales.scale(for: .th).units == "dBZ")
        #expect(ColorScales.scale(for: .dbzh, set: .conventional).interpolation == .stepped)
        #expect(ColorScales.scale(for: .vradh, nyquist: 48).range == -48...48)
        #expect(ColorScales.scale(for: Quantity("VRADV")).range == -32...32)
        #expect(ColorScales.scale(for: .phidp).isCyclic)
        #expect(ColorScales.scale(for: Quantity("XYZ"), dataRange: 2...5).range == 2...5)
        #expect(ColorScales.scale(for: .zdr).range == -2...6)
        #expect(ColorScales.scale(for: .kdp).range == -1...6)
        #expect(ColorScales.scale(for: .wradh).range == 0...10)
    }

    @Test func rangeIsAdjustableWithoutChangingTheLUT() {
        let z = ColorScales.reflectivity.withRange(0...50)
        #expect(z.lutKey == ColorScales.reflectivity.lutKey)
        #expect(z.color(for: 50) == z.lut.last)
        #expect(z.ticks.first == 0 && z.ticks.last == 50)
    }

    @Test func niceTicks() {
        #expect(ColorScale.niceTicks(0...10) == [0, 2, 4, 6, 8, 10] || ColorScale.niceTicks(0...10).count >= 5)
        let t = ColorScale.niceTicks(-27.5...27.5, target: 6)
        #expect(t.contains(0))
        #expect(t.allSatisfy { $0 >= -27.5 && $0 <= 27.5 })
    }
}
