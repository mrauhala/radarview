import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// Weak echo must never read as a hole: every colour a detected gate can get must stand off the
/// background, the undetect colour and the nodata hatch of the dark theme.
@Suite struct PaletteContrastTests {
    static let theme = Theme.dark
    static var states: [(String, RGBA8)] {
        [("background", theme.background), ("undetect", theme.undetect), ("nodata hatch", theme.nodataHatch)]
    }

    /// Every default scale, in both palette sets.
    static var defaultScales: [(String, ColorScale)] {
        var result: [(String, ColorScale)] = []
        let quantities = ["DBZH", "TH", "VRADH", "WRADH", "ZDR", "RHOHV", "KDP", "PHIDP", "HCLASS", "SNR", "SQIH", "LDR",
                          // Derived and uncorrected quantities.
                          "SRV", "ASHR", "RSHR", "VFOLD", "THMDBZH", "UZDR", "URHOHV"]
        for set in PaletteSet.allCases {
            for name in quantities {
                result.append(("\(name) \(set)", ColorScales.scale(for: Quantity(name), nyquist: 16, set: set)))
            }
            result.append(("VRADH no NI \(set)", ColorScales.scale(for: .vradh, set: set)))
        }
        result.append(("fallback", ColorScales.scale(for: Quantity("XYZ"), dataRange: 0...10)))
        return result
    }

    static let minimumLightnessContrast = 15.0
    static let minimumCyclicLightnessContrast = 10.0
    static let minimumColourDifference = 15.0

    @Test func lowestInRangeColourStandsOffEveryState() {
        for (name, scale) in Self.defaultScales where !scale.isCategorical {
            let threshold = scale.isCyclic ? Self.minimumCyclicLightnessContrast : Self.minimumLightnessContrast
            var ends = [("lowest", scale.colorAt(position: 0))]
            if ["VRADH", "SRV", "ASHR", "RSHR"].contains(where: { name.hasPrefix($0) }) {   // diverging: both ends are extremes
                ends.append(("highest (diverging)", scale.colorAt(position: 1)))
            }
            for (which, colour) in ends {
                for (stateName, state) in Self.states {
                    let d = abs(ColorMath.lightness(colour) - ColorMath.lightness(state))
                    #expect(d >= threshold, "\(name): \(which) colour \(colour) vs \(stateName): ΔL* \(String(format: "%.1f", d))")
                }
            }
        }
    }

    @Test func everyInRangeColourDiffersFromEveryState() {
        for (name, scale) in Self.defaultScales where !scale.isCategorical {
            for k in 0...200 {
                let colour = scale.colorAt(position: Double(k) / 200)
                for (stateName, state) in Self.states {
                    let d = ColorMath.deltaE(colour, state)
                    #expect(d >= Self.minimumColourDifference,
                            "\(name): position \(k)/200 \(colour) vs \(stateName): ΔE \(String(format: "%.1f", d))")
                }
            }
        }
    }

    @Test func extendColoursStandOffStatesAndTheRange() {
        for (name, scale) in Self.defaultScales where !scale.isCategorical && !scale.isCyclic {
            for (which, colour, end) in [("below", scale.below, scale.colorAt(position: 0)),
                                          ("above", scale.above, scale.colorAt(position: 1))] {
                for (stateName, state) in Self.states {
                    let d = abs(ColorMath.lightness(colour) - ColorMath.lightness(state))
                    #expect(d >= Self.minimumLightnessContrast, "\(name): \(which) \(colour) vs \(stateName): ΔL* \(d)")
                }
                #expect(ColorMath.deltaE(colour, end) >= 10, "\(name): \(which) colour too close to the range end")
            }
        }
    }

    @Test func categoriesStandOffEveryState() {
        for category in ColorScales.hydroClassCategories where category.value != 0 {
            for (stateName, state) in Self.states {
                let d = abs(ColorMath.lightness(category.color) - ColorMath.lightness(state))
                #expect(d >= Self.minimumLightnessContrast, "class \(category.label) vs \(stateName): ΔL* \(d)")
            }
        }
    }

    @Test func adjustedMapsSayItInTheirName() {
        #expect(ColorScales.reflectivity.name.contains("cropped"))
        #expect(ColorScales.velocity(nyquist: 16, set: .cvdSafe).name.contains("cropped"))
        #expect(ColorScales.spectrumWidth.name.contains("cropped"))
        #expect(ColorScales.correlation.name.contains("cropped"))
        #expect(ColorScales.signalToNoise.name.contains("cropped"))
    }

    @Test func colourDifferenceIsCIE76() {
        #expect(abs(ColorMath.lab(RGBA8(255, 255, 255)).x - 100) < 0.01)
        #expect(abs(ColorMath.lab(RGBA8(0, 0, 0)).x) < 0.01)
        // sRGB red: L* 53.24, a* 80.09, b* 67.20.
        let red = ColorMath.lab(RGBA8(255, 0, 0))
        #expect(abs(red.x - 53.24) < 0.05 && abs(red.y - 80.09) < 0.1 && abs(red.z - 67.20) < 0.1)
        #expect(abs(ColorMath.deltaE(RGBA8(0, 0, 0), RGBA8(255, 255, 255)) - 100) < 0.01)
    }
}
