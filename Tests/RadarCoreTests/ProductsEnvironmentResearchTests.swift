import Foundation
import Testing
@testable import RadarCore

/// The diagnostics against the numbers of docs/research/model-data.md (§4, analysis-output.txt of the research
/// session): ERA5 columns extracted from ARCO-ERA5 on 2026-12-09 and four radiosondes, as trimmed JSON fixtures
/// under `Fixtures/environment/`.
@Suite struct ProductsEnvironmentResearchTests {
    // MARK: Fixture loading

    struct ERA5File: Decodable {
        var label: String
        var time: String
        var lat: Double
        var lon: Double
        var levels_hPa: [Double]
        var pl: [String: [Double?]]
        var sl: [String: Double?]
    }

    struct SoundingFile: Decodable {
        struct Level: Decodable {
            var p: Double?
            var z: Double?
            var t: Double?
            var td: Double?
            var wdir: Double?
            var wspd: Double?
        }
        var source: String
        var station: String
        var lat: Double
        var lon: Double
        var levels: [Level]
    }

    static let directory = Fixtures.root.appendingPathComponent("environment", isDirectory: true)

    /// The research loader's column: pressure levels above the surface pressure and ≥ 100 hPa, the dew point from
    /// q, and the 2 m / 10 m screen level at the model orography.
    static func era5(_ label: String) throws -> AtmosphericProfile {
        let data = try Data(contentsOf: directory.appendingPathComponent("era5/\(label).json"))
        let file = try JSONDecoder().decode(ERA5File.self, from: data)
        let g = Thermo.g
        func pl(_ name: String) throws -> [Double] { try #require(file.pl[name]).map { $0 ?? .nan } }
        func sl(_ name: String) throws -> Double { try #require(file.sl[name] ?? nil) }
        let t = try pl("temperature"), z = try pl("geopotential"), q = try pl("specific_humidity")
        let u = try pl("u_component_of_wind"), v = try pl("v_component_of_wind")
        var levels: [AtmosphericProfile.Level] = []
        for (i, p) in file.levels_hPa.enumerated() where p >= 100 {
            let tc = t[i] - 273.15
            levels.append(.init(pressure: p, height: z[i] / g, temperature: tc,
                                dewPoint: Thermo.dewPoint(specificHumidity: q[i], pressure: p).map { min($0, tc) },
                                specificHumidity: q[i], wind: WindVector(u: u[i], v: v[i])))
        }
        let orography = try sl("geopotential_at_surface") / g
        let surface = AtmosphericProfile.Surface(elevation: orography, pressure: try sl("surface_pressure") / 100,
                                                 temperature: try sl("2m_temperature") - 273.15,
                                                 dewPoint: try sl("2m_dewpoint_temperature") - 273.15,
                                                 wind: WindVector(u: try sl("10m_u_component_of_wind"), v: try sl("10m_v_component_of_wind")))
        let time = try #require(try? Date(file.time, strategy: .iso8601))
        return AtmosphericProfile(levels: levels, surface: surface, validTime: time, location: LatLon(latitude: file.lat, longitude: file.lon),
                                  sourceID: "era5-arco", model: "ERA5", kind: .reanalysis, horizontalResolution: 31_000,
                                  attribution: "ERA5", providerDiagnostics: ["deg0l_msl": try sl("zero_degree_level") + orography,
                                                                             "cape": try sl("convective_available_potential_energy")])
    }

    static func sounding(_ key: String) throws -> AtmosphericProfile {
        let data = try Data(contentsOf: directory.appendingPathComponent("soundings/research_soundings.json"))
        let file = try #require(try JSONDecoder().decode([String: SoundingFile].self, from: data)[key])
        let records = file.levels.map {
            SoundingRecord(pressure: $0.p, height: $0.z, temperature: $0.t, dewPoint: $0.td, windDirection: $0.wdir, windSpeed: $0.wspd)
        }
        let (levels, notes) = SoundingAssembly.levels(records)
        return AtmosphericProfile(levels: levels, validTime: Date(timeIntervalSince1970: 0),
                                  location: LatLon(latitude: file.lat, longitude: file.lon), sourceID: "sounding", model: file.station,
                                  kind: .sounding, attribution: file.source, notes: notes)
    }

    // MARK: Expected values (research analysis-output.txt)

    struct Expected {
        var h0: Double
        var h10: Double
        var h20: Double
        var hw0: Double
        var sbcape: Double
        var shear06: Double
        /// Bunkers right mover, direction from (°) and speed (m/s), research method (0–6 km).
        var rm: (Double, Double)
        var srh01: Double?
        var srh03: Double?
    }

    static let era5Cases: [(String, Expected)] = [
        ("case2026_13z", Expected(h0: 2803, h10: 4398, h20: 5875, hw0: 2284, sbcape: 840, shear06: 8.8, rm: (256, 12), srh01: -3, srh03: 35)),
        ("jok2026_12z", Expected(h0: 2853, h10: 4459, h20: 5933, hw0: 2177, sbcape: 701, shear06: 10.7, rm: (255, 14), srh01: 7, srh03: 42)),
        ("case2009_15z", Expected(h0: 2923, h10: 4557, h20: 6030, hw0: 2773, sbcape: 480, shear06: 9.6, rm: (353, 12), srh01: 1, srh03: 70)),
        ("jyv2009_18z", Expected(h0: 2942, h10: 4699, h20: 6128, hw0: 2674, sbcape: 474, shear06: 11.3, rm: (357, 13), srh01: -7, srh03: 40)),
        ("case2013_20z", Expected(h0: 4268, h10: 5737, h20: 7036, hw0: 3423, sbcape: 4655, shear06: 26.7, rm: (250, 23), srh01: 172, srh03: 307)),
        ("oun2013_18z", Expected(h0: 4195, h10: 5607, h20: 6906, hw0: 3074, sbcape: 3803, shear06: 24.3, rm: (249, 19), srh01: 142, srh03: 171)),
    ]

    static let soundingCases: [(String, Expected)] = [
        ("fmi_edr_jok_2026081612", Expected(h0: 2893, h10: 4504, h20: 5916, hw0: 1953, sbcape: 1196, shear06: 9.6, rm: (249, 13), srh01: 7, srh03: 36)),
        ("igra_jyvaskyla_2009062818", Expected(h0: 2897, h10: 4616, h20: 6079, hw0: 2868, sbcape: 4, shear06: 8.5, rm: (8, 11), srh01: nil, srh03: nil)),
        ("uwyo_oun_2013052018", Expected(h0: 4128, h10: 5519, h20: 6971, hw0: 3420, sbcape: 4830, shear06: 26.5, rm: (252, 19), srh01: 137, srh03: 168)),
        ("fmi_wfs_jok_2009062812", Expected(h0: 3023, h10: 4943, h20: 6424, hw0: 2658, sbcape: 284, shear06: 14.2, rm: (5, 13), srh01: 43, srh03: 16)),
    ]

    static func angle(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d)
    }

    // MARK: Tests

    @Test(arguments: era5Cases.map(\.0)) func era5MatchesResearch(label: String) throws {
        let expected = try #require(Self.era5Cases.first { $0.0 == label }?.1)
        let profile = try Self.era5(label)
        let d = EnvironmentDiagnostics(profile: profile)
        let h0 = try #require(d.freezingLevel?.value), h10 = try #require(d.isotherm10?.value), h20 = try #require(d.isotherm20?.value)
        let hw0 = try #require(d.wetBulbZero?.value)
        let sb = try #require(d.surfaceBased?.value), s06 = try #require(d.shear06?.value), rm = try #require(d.bunkers2000?.right)
        print(String(format: "ERA5 %@: H0 %.0f (%.0f) H−10 %.0f (%.0f) H−20 %.0f (%.0f) Hw0 %.0f (%.0f) SBCAPE %.0f (%.0f) "
                     + "S06 %.1f (%.1f) RM %03.0f/%.1f (%03.0f/%.0f) SRH01 %.0f SRH03 %.0f; deg0l %.0f, ERA5 CAPE %.0f; effective RM %@",
                     label, h0, expected.h0, h10, expected.h10, h20, expected.h20, hw0, expected.hw0, sb.cape, expected.sbcape,
                     s06.speed, expected.shear06, rm.directionFrom, rm.speed, expected.rm.0, expected.rm.1,
                     SoundingWind.helicity(profile.windColumn, motion: rm, to: 1000)?.value ?? .nan,
                     SoundingWind.helicity(profile.windColumn, motion: rm, to: 3000)?.value ?? .nan,
                     profile.providerDiagnostics["deg0l_msl"] ?? .nan, profile.providerDiagnostics["cape"] ?? .nan,
                     d.stormMotion.map { String(format: "%03.0f/%.1f (%@)", $0.value.right.directionFrom, $0.value.right.speed, $0.value.method.rawValue) } ?? "–"))
        // Same levels, same crossing rule: within a few metres.
        #expect(abs(h0 - expected.h0) <= 5)
        #expect(abs(h10 - expected.h10) <= 5)
        #expect(abs(h20 - expected.h20) <= 5)
        #expect(abs(hw0 - expected.hw0) <= 25)
        #expect(abs(sb.cape - expected.sbcape) <= max(60, 0.1 * expected.sbcape))
        // The research put the 10 m wind at 2 m and averaged 100 m samples: shear and motion agree within a few tenths.
        #expect(abs(s06.speed - expected.shear06) <= 0.6)
        #expect(Self.angle(rm.directionFrom, expected.rm.0) <= 4)
        #expect(abs(rm.speed - expected.rm.1) <= 1.0)
        if let e = expected.srh01, let h = SoundingWind.helicity(profile.windColumn, motion: rm, to: 1000)?.value {
            #expect(abs(h - e) <= max(12, 0.15 * abs(e)))
        }
        if let e = expected.srh03, let h = SoundingWind.helicity(profile.windColumn, motion: rm, to: 3000)?.value {
            #expect(abs(h - e) <= max(15, 0.15 * abs(e)))
        }
        // Reliability statements.
        #expect(d.freezingLevel?.reliability == .higher)
        #expect(d.wetBulbZero?.reliability == .low)
        #expect(d.surfaceBased?.reliability == .low)
        #expect(d.shear06?.reliability == .higher)
        // ERA5's own 0 °C level runs high (research: +115 m on average): kept only as a provider value.
        #expect((profile.providerDiagnostics["deg0l_msl"] ?? 0) > h0 - 20)
    }

    @Test(arguments: soundingCases.map(\.0)) func soundingsMatchResearch(key: String) throws {
        let expected = try #require(Self.soundingCases.first { $0.0 == key }?.1)
        let profile = try Self.sounding(key)
        let d = EnvironmentDiagnostics(profile: profile)
        let h0 = try #require(d.freezingLevel?.value), h10 = try #require(d.isotherm10?.value), h20 = try #require(d.isotherm20?.value)
        let hw0 = try #require(d.wetBulbZero?.value)
        let sb = try #require(d.surfaceBased?.value), s06 = try #require(d.shear06?.value), rm = try #require(d.bunkers2000?.right)
        print(String(format: "SOUNDING %@: %d levels H0 %.0f (%.0f) H−10 %.0f (%.0f) H−20 %.0f (%.0f) Hw0 %.0f (%.0f) SBCAPE %.0f (%.0f) "
                     + "MUCAPE %.0f S06 %.1f (%.1f) RM %03.0f/%.1f (%03.0f/%.0f)",
                     key, profile.levels.count, h0, expected.h0, h10, expected.h10, h20, expected.h20, hw0, expected.hw0, sb.cape,
                     expected.sbcape, d.mostUnstable?.value.cape ?? .nan, s06.speed, expected.shear06, rm.directionFrom, rm.speed,
                     expected.rm.0, expected.rm.1))
        // IGRA significant levels get integrated heights (virtual temperature here, plain temperature in the
        // research script): tens of metres apart at most.
        let heightTolerance = key.hasPrefix("igra") ? 40.0 : 5.0
        #expect(abs(h0 - expected.h0) <= heightTolerance)
        #expect(abs(h10 - expected.h10) <= heightTolerance)
        #expect(abs(h20 - expected.h20) <= heightTolerance + 10)
        #expect(abs(hw0 - expected.hw0) <= heightTolerance + 20)
        // The research script summed every positive area (also below the LCL in a superadiabatic surface layer);
        // here CAPE is the net area from the LFC to the EL: small CAPE differs by up to ~100 J/kg.
        #expect(abs(sb.cape - expected.sbcape) <= max(100, 0.1 * expected.sbcape))
        // Winds: the research used only levels with temperature; here wind-only levels count too.
        #expect(abs(s06.speed - expected.shear06) <= (key.hasPrefix("igra") ? 2.5 : 1.0))
        #expect(Self.angle(rm.directionFrom, expected.rm.0) <= 8)
        #expect(abs(rm.speed - expected.rm.1) <= 1.5)
        #expect(d.freezingLevel?.reliability == .higher)
        #expect(d.wetBulbZero?.reliability == .moderate)
        #expect(d.surfaceBased?.reliability == .moderate)
    }

    @Test func mooreTableNumbers() throws {
        // §4.2: Moore 2013-05-20 20Z, ERA5 0–6 km shear 26.7 m/s, Bunkers RM 250°/23 m/s; OUN 18Z sounding
        // SRH 0–1 km 137, 0–3 km 168 (ERA5 there: 142, 171).
        let moore = EnvironmentDiagnostics(profile: try Self.era5("case2013_20z"))
        #expect(envNear(moore.shear06?.value.speed, 26.7, 0.6))
        let rm = try #require(moore.bunkers2000?.right)
        #expect(Self.angle(rm.directionFrom, 250) <= 3 && abs(rm.speed - 23) < 1)
        // The effective-layer motion exists for this high-CAPE profile and is said to be the 2014 method.
        #expect(moore.stormMotion?.value.method == .effectiveLayer)
        #expect(moore.effectiveInflowLayer != nil)
        // CAPE is fragile: flagged low, with the reason.
        #expect(moore.surfaceBased?.reliability == .low)
        #expect(moore.surfaceBased?.reason.contains("biased low") == true)
    }
}
