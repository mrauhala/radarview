import Foundation
import Testing
@testable import RadarCore

/// True when `value` exists and lies within `tolerance` of `expected`.
func envNear(_ value: Double?, _ expected: Double, _ tolerance: Double) -> Bool {
    guard let value else { return false }
    return abs(value - expected) <= tolerance
}

/// Hand-checkable synthetic profiles for the environment model and diagnostics.
@Suite struct ProductsEnvironmentTests {
    static let time = Date(timeIntervalSince1970: 1_786_885_200)   // 2026-08-16 13Z

    /// A dry column from heights (m MSL) and temperatures (°C): pressures integrated hypsometrically from
    /// `surfacePressure` at the first height. Optional dew points and winds per level.
    static func column(heights: [Double], temperatures: [Double], dewPoints: [Double?]? = nil, winds: [WindVector?]? = nil,
                       surfacePressure: Double = 1000, kind: AtmosphericProfile.Kind = .reanalysis,
                       surface: AtmosphericProfile.Surface? = nil) -> AtmosphericProfile {
        var levels: [AtmosphericProfile.Level] = []
        var p = surfacePressure
        for i in heights.indices {
            if i > 0 {
                let tv = (temperatures[i] + temperatures[i - 1]) / 2 + Thermo.zeroCelsius
                p *= exp(-(heights[i] - heights[i - 1]) * Thermo.g / (Thermo.rd * tv))
            }
            levels.append(.init(pressure: p, height: heights[i], temperature: temperatures[i],
                                dewPoint: dewPoints?[i] ?? nil, wind: winds?[i] ?? nil))
        }
        return AtmosphericProfile(levels: levels, surface: surface, validTime: time, location: LatLon(latitude: 61, longitude: 24),
                                  sourceID: "test", model: "synthetic", kind: kind, horizontalResolution: 31_000, attribution: "test")
    }

    // MARK: Isotherms

    @Test func linearLapseRateIsotherms() throws {
        // T = 20 − 6.5 K/km from the ground at 0 m: 0 °C at 3076.9 m, −10 °C at 4615.4 m, −20 °C at 6153.8 m.
        let heights = stride(from: 0.0, through: 10_000, by: 500).map { $0 }
        let profile = Self.column(heights: heights, temperatures: heights.map { 20 - 6.5 * $0 / 1000 })
        let d = EnvironmentDiagnostics(profile: profile)
        #expect(envNear(d.freezingLevel?.value, 3076.92, 0.1))
        #expect(envNear(d.isotherm10?.value, 4615.38, 0.1))
        #expect(envNear(d.isotherm20?.value, 6153.85, 0.1))
        #expect(d.zeroCrossings.crossings.count == 1)
        #expect(d.freezingLevel?.reliability == .higher)
        #expect(d.freezingLevel?.typicalError == 150)
        #expect(d.wetBulbZero == nil)   // no humidity
        // The crossing's pressure lies between its levels' pressures, ln-p interpolated.
        let crossing = try #require(d.zeroCrossings.crossings.first)
        let p = try #require(crossing.pressure)
        let p3000 = try #require(profile.pressure(atHeight: 3000)), p3500 = try #require(profile.pressure(atHeight: 3500))
        let pAt = try #require(profile.pressure(atHeight: crossing.height))
        #expect(p < p3000 && p > p3500)
        #expect(abs(p - pAt) < 0.01)
    }

    @Test func inversionAndWarmNose() throws {
        // −2 °C at the ground, +3 °C at 500 m (warm nose), −3 °C at 1500 m, then cooling: crossings at 200 m
        // (warming upward) and 1000 m (cooling upward).
        let profile = Self.column(heights: [0, 500, 1500, 4000], temperatures: [-2, 3, -3, -18])
        let d = EnvironmentDiagnostics(profile: profile)
        #expect(d.zeroCrossings.crossings.count == 2)
        #expect(abs(d.zeroCrossings.crossings[0].height - 200) < 1e-6)
        #expect(d.zeroCrossings.crossings[0].coolingUpward == false)
        #expect(abs(d.zeroCrossings.crossings[1].height - 1000) < 1e-6)
        #expect(envNear(d.freezingLevel?.value, 1000, 1e-6))
        #expect(d.zeroCrossings.highest == d.zeroCrossings.lowest)
        // Ambiguous: one step down, and the reason says why.
        #expect(d.freezingLevel?.reliability == .moderate)
        #expect(d.freezingLevel?.reason.contains("warm nose") == true)

        // Two warm layers: lowest and highest differ.
        let twoLayers = Self.column(heights: [0, 1000, 1500, 2000, 2500, 5000], temperatures: [5, -1, 2, -1, 1, -15])
        let c = EnvironmentDiagnostics(profile: twoLayers).zeroCrossings
        #expect(c.crossings.count == 5)
        let lowest: Double = try #require(c.lowest), highest: Double = try #require(c.highest)
        let expectedHighest: Double = 2500 + 2500.0 / 16
        #expect(abs(lowest - 5000.0 / 6) < 1e-6)
        #expect(abs(highest - expectedHighest) < 1e-6)

        // Entirely subfreezing: no freezing level, said so.
        let cold = EnvironmentDiagnostics(profile: Self.column(heights: [0, 1000, 3000], temperatures: [-5, -8, -20]))
        #expect(cold.freezingLevel == nil && cold.zeroCrossings.atOrBelowGround)
        #expect(cold.notes.contains { $0.contains("at or below ground") })
    }

    @Test func screenLevelIsTheBottomOfTheColumn() throws {
        // Surface at 100 m, 2 m temperature 4 °C; the first pressure level at 400 m is −2 °C: 0 °C at 102 + 298·4/6.
        let surface = AtmosphericProfile.Surface(elevation: 100, pressure: 1000, temperature: 4, dewPoint: 1)
        let profile = Self.column(heights: [400, 1500, 3000], temperatures: [-2, -8, -18], surfacePressure: 965, surface: surface)
        let d = EnvironmentDiagnostics(profile: profile)
        #expect(envNear(d.freezingLevel?.value, (102 + 298 * 4.0 / 6), 1e-6))
        #expect(profile.thermodynamicColumn.first?.height == 102)
    }

    // MARK: Thermodynamics

    @Test func thermodynamicIdentities() throws {
        #expect(abs(Thermo.saturationVapourPressure(0) - 6.112) < 1e-9)
        #expect(abs(Thermo.dewPoint(vapourPressure: Thermo.saturationVapourPressure(12.3)) - 12.3) < 1e-9)
        #expect(abs(Thermo.potentialTemperature(15, pressure: 1000) - 288.15) < 1e-9)
        // Saturated air: dew point = temperature = wet bulb, LCL at the origin.
        #expect(abs(Thermo.wetBulb(10, dewPoint: 10, pressure: 900) - 10) < 1e-6)
        #expect(abs(Thermo.lclTemperature(10, dewPoint: 10) - 283.15) < 0.01)
        // Wet bulb lies between dew point and temperature.
        let tw = Thermo.wetBulb(25, dewPoint: 10, pressure: 1000)
        #expect(tw > 10 && tw < 25)
        #expect(abs(tw - 15.85) < 0.3)   // psychrometric tables: 25 °C / 10 °C dew point → ≈ 15.9 °C
        // Pseudo-adiabat round trip.
        let thetaE = Thermo.equivalentPotentialTemperature(12, dewPoint: 12, pressure: 850)
        #expect(abs(Thermo.saturatedTemperature(thetaE: thetaE, pressure: 850) - 12) < 0.01)
        // Humidity conversions agree.
        let q = 0.008, p = 900.0
        let td = try #require(Thermo.dewPoint(specificHumidity: q, pressure: p))
        let r = Thermo.mixingRatio(dewPoint: td, pressure: p)
        #expect(abs(r / (1 + r) - q) < 1e-6)
        #expect(envNear(Thermo.dewPoint(relativeHumidity: 100, temperature: 7), 7, 1e-9))
    }

    @Test func parcelInStableAndUnstableColumns() throws {
        // Isothermal 10 °C column, dry aloft: no CAPE, no LFC.
        let heights = stride(from: 0.0, through: 12_000, by: 250).map { $0 }
        let stable = Self.column(heights: heights, temperatures: heights.map { _ in 10 }, dewPoints: heights.map { $0 == 0 ? 5 : nil })
        let sb = try #require(ParcelResult.lift(.surface, in: stable))
        #expect(sb.cape == 0 && sb.cin == nil && sb.lfcHeight == nil)
        // LCL: Bolton for 10 °C / 5 °C at 1000 hPa ≈ 4.1 °C at ≈ 930 hPa (≈ 125 m per K of spread).
        #expect(abs(sb.lclTemperature - 4.0) < 0.3)
        #expect(abs(sb.lclHeight - 625) < 60)

        // A column 3 K colder than the surface parcel's own path above the LCL, dry: positive buoyancy from the
        // LCL up. CAPE ≈ ∫ g ΔTv/Tv dz; checked against the same integral on a 1 m grid independently.
        let p0 = 1000.0, t0 = 25.0, td0 = 18.0
        let tl = Thermo.lclTemperature(t0, dewPoint: td0)
        let pl = p0 * pow(tl / (t0 + 273.15), 1 / Thermo.kappa)
        let thetaE = Thermo.equivalentPotentialTemperature(t0, dewPoint: td0, pressure: p0)
        let pressures = stride(from: 1000.0, through: 200, by: -10).map { $0 }
        func parcelT(_ p: Double) -> Double {
            p >= pl ? (t0 + 273.15) * pow(p / p0, Thermo.kappa) - 273.15 : Thermo.saturatedTemperature(thetaE: thetaE, pressure: p)
        }
        // Environment = parcel path − 3 K above the LCL; equal to the parcel below it (dry adiabat), humid at the
        // surface only.
        var levels: [AtmosphericProfile.Level] = []
        var z = 0.0
        for (i, p) in pressures.enumerated() {
            let t = parcelT(p) - (p < pl ? 3 : 0)
            if i > 0 {
                let tPrev = levels[i - 1].temperature
                z += Thermo.rd / Thermo.g * ((t + tPrev) / 2 + 273.15) * log(pressures[i - 1] / p)
            }
            levels.append(.init(pressure: p, height: z, temperature: t, dewPoint: i == 0 ? td0 : t - 40))
        }
        let unstable = AtmosphericProfile(levels: levels, validTime: Self.time, location: LatLon(latitude: 35, longitude: -97),
                                          sourceID: "test", model: "synthetic", kind: .sounding, attribution: "test")
        let parcel = try #require(ParcelResult.lift(.surface, in: unstable))
        #expect(abs(parcel.lclPressure - pl) < 0.01)
        #expect(parcel.elAtProfileTop)
        // Reference: the buoyancy integral by an independent loop on 0.5 hPa steps.
        var reference = 0.0
        var p = pl
        while p - 0.5 >= 200 {
            let pm = p - 0.25
            let tp = parcelT(pm) + 273.15, rp = Thermo.mixingRatio(dewPoint: parcelT(pm), pressure: pm)
            let te = tp - 3, re = Thermo.mixingRatio(dewPoint: te - 273.15 - 40, pressure: pm)
            let tvp = Thermo.virtualTemperature(kelvin: tp, mixingRatio: rp), tve = Thermo.virtualTemperature(kelvin: te, mixingRatio: re)
            reference += Thermo.rd * (tvp - tve) * log(p / (p - 0.5))
            p -= 0.5
        }
        #expect(abs(parcel.cape - reference) / reference < 0.03, "CAPE \(parcel.cape) vs reference \(reference)")
        #expect(parcel.cape > 1500)
        // No negative area: the parcel is neutral below the LCL (virtual-temperature excess only).
        #expect((parcel.cin ?? -1) > -15)
    }

    // MARK: Winds

    /// u = 5 m/s per km from 0 to 6 km and above, v = 0.
    static func linearShearProfile() -> AtmosphericProfile {
        let heights = stride(from: 0.0, through: 9000, by: 250).map { $0 }
        return column(heights: heights, temperatures: heights.map { 20 - 6.5 * $0 / 1000 },
                      winds: heights.map { WindVector(u: 5 * $0 / 1000, v: 0) }, kind: .sounding)
    }

    @Test func meanWindShearBunkersAndHelicityOnAStraightHodograph() throws {
        let profile = Self.linearShearProfile()
        let column = profile.windColumn
        let mean = try #require(SoundingWind.meanWind(column, from: 0, to: 6000))
        #expect(abs(mean.wind.u - 15) < 1e-9 && abs(mean.wind.v) < 1e-12)
        let s06 = try #require(SoundingWind.bulkShear(column, to: 6000))
        #expect(abs(s06.speed - 30) < 1e-9 && s06.layer.bottom == 0 && s06.layer.top == 6000)
        // Bunkers: shear 1.25 → 28.75 m/s along +x, so the right mover is 7.5 m/s to the south of the mean wind.
        let b = try #require(SoundingWind.bunkers(column))
        #expect(abs(b.right.u - 15) < 1e-9 && abs(b.right.v + 7.5) < 1e-9)
        #expect(abs(b.left.u - 15) < 1e-9 && abs(b.left.v - 7.5) < 1e-9)
        #expect(abs(b.shear.u - 27.5) < 1e-9)
        // SRH for c = (15, −7.5): −c_v·Δu = 7.5 × 5 per km.
        #expect(envNear(SoundingWind.helicity(column, motion: b.right, to: 1000)?.value, 37.5, 1e-9))
        #expect(envNear(SoundingWind.helicity(column, motion: b.right, to: 3000)?.value, 112.5, 1e-9))
        #expect(envNear(SoundingWind.helicity(column, motion: b.left, to: 3000)?.value, -112.5, 1e-9))
        // Beyond the column: nil, not a guess.
        #expect(SoundingWind.bulkShear(column, to: 12_000) == nil)

        let d = EnvironmentDiagnostics(profile: profile)
        #expect(envNear(d.shear06?.value.speed, 30, 1e-9))
        #expect(envNear(d.shear01?.value.speed, 5, 1e-9))
        #expect(envNear(d.srh01?.value, 37.5, 1e-9))
        #expect(d.shear06?.reliability == .higher)
        #expect(d.bunkers2000 != nil)
    }

    @Test func trueBaseHeightWhenTheLowestWindIsHigh() throws {
        // Winds only from 800 m AGL: the 0–1 km shear starts at 800 m, says so, and loses a step.
        let heights = stride(from: 0.0, through: 7000, by: 200).map { $0 }
        let profile = Self.column(heights: heights, temperatures: heights.map { 15 - 6.5 * $0 / 1000 },
                                  winds: heights.map { $0 < 800 ? nil : WindVector(u: $0 / 1000, v: 1) })
        let d = EnvironmentDiagnostics(profile: profile)
        let s01 = try #require(d.shear01)
        #expect(s01.value.layer.bottom == 800)
        #expect(abs(s01.value.speed - 0.2) < 1e-9)
        #expect(s01.reliability == .low)   // model 0–1 km: moderate, then the high lowest wind
        #expect(s01.reason.contains("lowest wind 800 m"))
    }

    // MARK: Interpolation

    @Test func verticalInterpolationIsLinearInLogPressure() throws {
        let levels: [AtmosphericProfile.Level] = [
            .init(pressure: 1000, height: 100, temperature: 20, dewPoint: 10, wind: WindVector(u: 0, v: 10)),
            .init(pressure: 500, height: 5600, temperature: -20, dewPoint: -30, wind: WindVector(u: 20, v: 0)),
        ]
        let profile = AtmosphericProfile(levels: levels, validTime: Self.time, location: LatLon(latitude: 60, longitude: 25),
                                         sourceID: "t", model: "t", kind: .analysis, attribution: "t")
        let level = try #require(profile.level(atPressure: 750))
        let f = log(750.0 / 1000) / log(500.0 / 1000)   // 0.415
        #expect(abs(level.temperature - (20 - 40 * f)) < 1e-9)
        #expect(abs(level.height - (100 + 5500 * f)) < 1e-9)
        #expect(abs((level.wind?.u ?? 0) - 20 * f) < 1e-9)
        // By height, the pressure is ln-p linear too.
        #expect(envNear(profile.pressure(atHeight: level.height), 750, 1e-9))
        #expect(profile.level(atPressure: 400) == nil)
    }

    @Test func timeInterpolationMatchesLevelsAndMixesUV() throws {
        func profile(_ t: Date, temperature: Double, wind: WindVector) -> AtmosphericProfile {
            let levels = [850.0, 700, 500].enumerated().map { i, p in
                AtmosphericProfile.Level(pressure: p, height: 1500 + 1500 * Double(i), temperature: temperature - 10 * Double(i), wind: wind)
            }
            return AtmosphericProfile(levels: levels, surface: .init(elevation: 100, pressure: 1000, temperature: temperature + 10, wind: wind),
                                      validTime: t, location: LatLon(latitude: 60, longitude: 25), requestedTime: Self.time.addingTimeInterval(1200),
                                      sourceID: "t", model: "ERA5", kind: .reanalysis, attribution: "t",
                                      providerDiagnostics: ["cape": temperature])
        }
        let a = profile(Self.time, temperature: 10, wind: WindVector(u: 10, v: 0))
        let b = profile(Self.time.addingTimeInterval(3600), temperature: 13, wind: WindVector(u: 0, v: 10))
        let mid = try #require(AtmosphericProfile.interpolate(b, a, at: Self.time.addingTimeInterval(1200)))
        #expect(abs(mid.levels[0].temperature - 11) < 1e-9)
        // u/v interpolation, not speed/direction: one third of the way from (10, 0) to (0, 10).
        #expect(abs((mid.levels[0].wind?.u ?? 0) - 20.0 / 3) < 1e-9 && abs((mid.levels[0].wind?.v ?? 0) - 10.0 / 3) < 1e-9)
        #expect(abs((mid.surface?.temperature ?? 0) - 21) < 1e-9)
        #expect(mid.timeInterpolation?.earlier == Self.time && abs((mid.timeInterpolation?.weight ?? 0) - 1.0 / 3) < 1e-9)
        #expect(mid.timeOffset == 0)
        #expect(abs((mid.providerDiagnostics["cape"] ?? 0) - 11) < 1e-9)
        #expect(mid.notes.last?.contains("Interpolated linearly in time") == true)
        #expect(AtmosphericProfile.interpolate(a, b, at: Self.time.addingTimeInterval(7200)) == nil)
    }

    // MARK: Hydrostatic check

    @Test func hydrostaticCheckRepairsATenfoldHeight() throws {
        // FMI EDR MEPS 2026-12-09 15Z at 61.365 N 23.41 E (pressure collection), as served: 600 hPa = 39 167 m.
        let p: [Double] = [1000, 925, 850, 700, 600, 500, 400, 300, 250]
        let z: [Double] = [66.95, 679.008, 1344.03, 2836.96, 39167, 5325.49, 6896.29, 8801.52, 9938.72]
        let t: [Double] = [-3.57752, -4.99416, -6.65807, -14.7166, -19.9709, -27.6597, -38.6092, -55.3069, -64.7015]
        let raw = p.indices.map { AtmosphericProfile.Level(pressure: p[$0], height: z[$0], temperature: t[$0]) }
        let profile = AtmosphericProfile(levels: raw, validTime: Self.time, location: LatLon(latitude: 61.365, longitude: 23.41),
                                         sourceID: "fmi-meps", model: "MEPS", kind: .forecast(leadTime: 3 * 3600), attribution: "t")
        // Sorted by height the bad level sits at the top; the static check works on the raw levels.
        #expect(profile.levels.last?.pressure == 600)
        let checked = AtmosphericProfile.checkHydrostatic(raw, apply: profile)
        #expect(!checked.rejected)
        #expect(checked.issues.count == 1)
        // 39 167 is geopotential (m²/s²): 39 167 / g = 3 994 m, within a few metres of the hypsometric height
        // from 700 and 500 hPa. (Read as "ten times 3 917 m" it would be 75 m too low.)
        let fixed = try #require(checked.profile.levels.first { $0.pressure == 600 })
        #expect(abs(fixed.height - 39167 / Thermo.g) < 0.01)
        #expect(checked.profile.levels.map(\.pressure) == p.map { Optional($0) })
        #expect(checked.profile.notes.contains { $0.contains("600 hPa height 39167 m is geopotential") })
        // A consistent profile passes untouched.
        let clean = checked.profile.checkingHydrostaticConsistency()
        #expect(clean.issues.isEmpty && !clean.rejected)

        // A height that is just wrong is replaced by the hypsometric one.
        var bad = raw
        bad[5].height = 6100
        let replaced = AtmosphericProfile.checkHydrostatic(bad, apply: profile)
        let five = try #require(replaced.profile.levels.first { $0.pressure == 500 })
        #expect(abs(five.height - 5325) < 40)
        #expect(replaced.issues.count == 2)   // 600 (×10) and 500
    }

    // MARK: Soundings

    @Test func soundingHeightsAreIntegratedBetweenReportedOnes() throws {
        // Isothermal 0 °C dry air: scale height Rd·T/g = 7995.3 m. Heights reported at 1000 and 500 hPa only.
        let h = Thermo.rd * 273.15 / Thermo.g
        let records = [1000.0, 900, 800, 700, 600, 500].map { p in
            SoundingRecord(pressure: p, height: p == 1000 ? 100 : (p == 500 ? 100 + h * log(2) + 10 : nil), temperature: 0,
                           windDirection: 270, windSpeed: 10)
        } + [SoundingRecord(height: 3000, windDirection: 180, windSpeed: 20)]   // a wind-only level
        let (levels, notes) = SoundingAssembly.levels(records)
        #expect(levels.count == 6)
        // The 10 m closure error is spread linearly in level index: 800 hPa gets 2/5 of it.
        let z800 = try #require(levels.first { $0.pressure == 800 }?.height)
        #expect(abs(z800 - (100 + h * log(1000.0 / 800) + 4)) < 1e-6)
        #expect(levels.last?.height == 100 + h * log(2) + 10)
        #expect(notes.first?.contains("4 level heights") == true)
        // Winds include the wind-only level at 3000 m.
        let z700 = try #require(levels.first { $0.pressure == 700 })
        #expect(z700.height < 3000 && z700.height > 2900)
        #expect(try #require(z700.wind).v > 0)   // between westerly 10 m/s and southerly 20 m/s
    }

    // MARK: Grid box

    @Test func boxBilinearProfileAndIsothermSurface() throws {
        // 2 × 2 columns at 60/61 N, 24/25 E; temperature warmer by 1 K per column eastward and northward.
        let lats = [60.0, 61.0], lons = [24.0, 25.0], pressures = [1000.0, 850, 700]
        var t: [Float] = [], z: [Float] = [], u: [Float] = [], v: [Float] = []
        for k in 0..<3 {
            for r in 0..<2 {
                for c in 0..<2 {
                    t.append(Float(10 - 8 * Double(k) + Double(r) + Double(c)))
                    z.append(Float([100.0, 1500, 3000][k]))
                    u.append(Float(c * 10))
                    v.append(Float(r * 10))
                }
            }
        }
        let box = AtmosphericBox(latitudes: lats, longitudes: lons, pressures: pressures, temperature: t, height: z, u: u, v: v,
                                 surfaceElevation: [50, 50, 50, 50], surfacePressure: [990, 990, 990, 990],
                                 validTime: Self.time, sourceID: "t", model: "t", kind: .reanalysis, horizontalResolution: 111_000,
                                 attribution: "t")
        #expect(box.isConsistent)
        let profile = try #require(box.profile(at: LatLon(latitude: 60.25, longitude: 24.5)))
        // 1000 hPa is below the 990 hPa surface: dropped.
        #expect(profile.levels.map(\.pressure) == [850, 700])
        #expect(abs(profile.levels[0].temperature - (2 + 0.25 + 0.5)) < 1e-6)
        #expect(abs((profile.levels[0].wind?.u ?? 0) - 5) < 1e-6 && abs((profile.levels[0].wind?.v ?? 0) - 2.5) < 1e-6)
        #expect(box.profile(at: LatLon(latitude: 62, longitude: 24.5)) == nil)
        // 0 °C between 850 hPa (2…4 °C) and 700 hPa (−6…−4 °C): z = 1500 + 1500·T850/(T850 − T700).
        let iso = box.isothermHeights(0)
        #expect(abs(Double(iso[0]) - (1500 + 1500 * 2.0 / 8)) < 0.01)
        #expect(abs(Double(iso[3]) - (1500 + 1500 * 4.0 / 8)) < 0.01)
    }
}
