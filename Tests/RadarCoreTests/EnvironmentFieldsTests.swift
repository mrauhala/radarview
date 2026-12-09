import Foundation
import RadarCore
import Testing

/// Phase 1b: the freezing-level precedence and the isotherm surfaces of a model box.
struct FreezingLevelPrecedenceTests {
    private static let time = Date(timeIntervalSince1970: 1_246_201_200)   // 2009-06-28 15:00Z

    private static func model(_ h: Double) -> FreezingLevelCandidate {
        .model(EnvironmentValue(value: h, reliability: .higher, typicalError: 150, reason: "ERA5"), label: "ERA5 0.25° 15:00Z", atSite: false)
    }

    private static func sounding(_ h: Double) -> FreezingLevelCandidate {
        FreezingLevelCandidate(origin: .sounding, height: h, label: "Jokioinen 12Z sounding", reliability: .higher, typicalError: 100,
                               caveat: "61 km away, 1.5 h earlier")
    }

    private static func brightBand(_ h: Double, confidence: Double) -> FreezingLevel.Estimate {
        var e = FreezingLevel.Estimate(kind: .brightBand, height: h, confidence: confidence, reason: "melting layer")
        e.time = time
        return e
    }

    @Test func theUsersValueComesFirstWithTheOthersAsCrossChecks() throws {
        let c = try #require(FreezingLevel.choose(user: 2500, model: Self.model(2920), sounding: Self.sounding(2803),
                                                  brightBand: Self.brightBand(2600, confidence: 0.8)))
        #expect(c.used.origin == .user && c.height == 2500)
        #expect(c.text == "freezing level 2.50 km MSL — yours")
        #expect(c.crossChecks.map(\.candidate.origin) == [.model, .sounding, .brightBand])
        #expect(c.crossChecks.map(\.difference) == [420, 303, 100])
    }

    @Test func theModelComesBeforeTheBrightBandAndTheSoundingIsACrossCheck() throws {
        let c = try #require(FreezingLevel.choose(user: nil, model: Self.model(2920), sounding: Self.sounding(2803),
                                                  brightBand: Self.brightBand(2600, confidence: 0.8)))
        #expect(c.used.origin == .model)
        #expect(c.text == "freezing level 2.92 km MSL — ERA5 0.25° 15:00Z, ±0.1 km typical, higher reliability, worse near storms")
        #expect(c.crossChecks.first { $0.candidate.origin == .sounding }?.difference == -117)
        // The user picks the sounding: it is used, the model becomes a cross-check.
        let s = try #require(FreezingLevel.choose(user: nil, model: Self.model(2920), sounding: Self.sounding(2803), preferSounding: true,
                                                  brightBand: nil))
        #expect(s.used.origin == .sounding && s.crossChecks.map(\.difference) == [117])
    }

    @Test func theBrightBandIsTheLastResortAndASoundingAloneIsNotUsed() throws {
        let b = try #require(FreezingLevel.choose(user: nil, model: nil, sounding: nil, brightBand: Self.brightBand(2600, confidence: 0.8)))
        #expect(b.used.origin == .brightBand && b.used.label == "bright band 15:00" && b.used.reliability == .moderate)
        // Not confident enough: nothing.
        #expect(FreezingLevel.choose(user: nil, model: nil, sounding: nil, brightBand: Self.brightBand(2600, confidence: 0.3)) == nil)
        // A sounding is far away or hours off: a cross-check, never the default unless picked.
        #expect(FreezingLevel.choose(user: nil, model: nil, sounding: Self.sounding(2803), brightBand: nil) == nil)
        let withBand = try #require(FreezingLevel.choose(user: nil, model: nil, sounding: Self.sounding(2803),
                                                         brightBand: Self.brightBand(2600, confidence: 0.6)))
        #expect(withBand.used.origin == .brightBand && withBand.used.reliability == .low)
        #expect(withBand.crossChecks.map(\.candidate.origin) == [.sounding])
    }
}

struct IsothermSurfaceTests {
    private static let time = Date(timeIntervalSince1970: 1_246_201_200)

    /// 2 × 2 columns: 850 hPa at 2 + row + column °C (row 0 = 61 N when `descending`, as some grids store it,
    /// else 60 N), 700 hPa 8 K colder; the 0 °C level at 1500 + 187.5·T850 m.
    private static func box(descending: Bool = true) -> AtmosphericBox {
        let lats = descending ? [61.0, 60.0] : [60.0, 61.0], lons = [24.0, 25.0], pressures = [1000.0, 850, 700]
        var t: [Float] = [], z: [Float] = [], u: [Float] = [], v: [Float] = []
        for k in 0..<3 {
            for r in 0..<2 {
                for c in 0..<2 {
                    t.append(Float(10 - 8 * Double(k) + Double(r) + Double(c)))
                    z.append(Float([100.0, 1500, 3000][k]))
                    u.append(5)
                    v.append(0)
                }
            }
        }
        return AtmosphericBox(latitudes: lats, longitudes: lons, pressures: pressures, temperature: t, height: z, u: u, v: v,
                              surfaceElevation: [50, 50, 50, 50], surfacePressure: [990, 990, 990, 990],
                              validTime: time, sourceID: "t", model: "t", kind: .reanalysis, horizontalResolution: 31_000, attribution: "t")
    }

    @Test func axesAreMadeAscendingAndHeightsInterpolate() throws {
        let s = try #require(IsothermSurface(box: Self.box(), temperature: 0))
        #expect(s.latitudes == [60, 61] && s.longitudes == [24, 25])
        func at(_ lat: Double, _ lon: Double) -> Double? { s.height(at: LatLon(latitude: lat, longitude: lon)) }
        // Box row 0 is 61 N: T850 2 °C at (61, 24), 3 at (61, 25) and (60, 24), 4 at (60, 25).
        #expect(abs((at(61, 24) ?? 0) - 1875) < 0.01)
        #expect(abs((at(60, 25) ?? 0) - 2250) < 0.01)
        #expect(abs((at(60.5, 24.5) ?? 0) - 2062.5) < 0.01)
        #expect(at(62, 24.5) == nil)
        #expect(s.range == 1875...2250)
        let x = try #require(s.extremes())
        #expect(x.low.point == LatLon(latitude: 61, longitude: 24) && x.high.point == LatLon(latitude: 60, longitude: 25))
        // Within 20 km of (60 N, 25 E) only that grid point counts.
        let near = try #require(s.extremes(around: LatLon(latitude: 60, longitude: 25), radius: 20_000))
        #expect(near.low.height == 2250 && near.high.height == 2250)
        // Time interpolation between two steps.
        var later = s
        later.heights = s.heights.map { $0 + 100 }
        #expect(abs((s.mixed(with: later, fraction: 0.25)?.height(at: LatLon(latitude: 61, longitude: 24)) ?? 0) - 1900) < 0.01)
    }

    @Test func theSetTakesTheSurfaceWhereItHasOneAndTheProfileElsewhere() throws {
        // Profiles need ascending latitudes: here row 0 = 60 N, so T850 is 2 °C at (60, 24) and 4 at (61, 25).
        let box = Self.box(descending: false)
        let profile = try #require(box.profile(at: LatLon(latitude: 60.5, longitude: 24.5)))
        let set = IsothermSet(profile: profile, box: box)
        // The profile's own crossing (its interpolation may differ slightly from the box's linear one).
        #expect(abs((set.flat[0] ?? 0) - 2062.5) < 50)
        #expect(abs((set.height(0, at: LatLon(latitude: 60, longitude: 24)) ?? 0) - 1875) < 0.01)
        // Outside the grid: the flat value of the profile.
        #expect(abs((set.height(0, at: LatLon(latitude: 65, longitude: 30)) ?? 0) - (set.flat[0] ?? 0)) < 1e-9)
        // 700 hPa is −6…−4 °C: no −10 °C crossing anywhere.
        #expect(set.surfaces[-10] == nil && set.flat[-10] == nil && set.surfaces[0] != nil)
    }
}
