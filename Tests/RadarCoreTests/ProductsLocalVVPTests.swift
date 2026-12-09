import Foundation
import RadarCore
import Testing

/// Synthetic volumes for the local VVP tests: 360 rays, 500 m bins, elevations 0.5/1.5/3/5°, dealiased velocity.
private enum VVP {
    static let elevations = [0.5, 1.5, 3.0, 5.0]
    static let origin = LatLon(Synthetic.site)

    static func volume(bins: Int = 300, elevations: [Double] = elevations, field: Synthetic.Field) -> RadarVolume {
        var sweeps: [Sweep] = []
        for el in elevations {
            let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: bins, rangeStep: 500, elevation: el, field: field)
            sweeps.append(Synthetic.sweep(elevation: el, bins: bins, rangeStep: 500, nyquist: 48,
                                          moments: [.dealiasedVelocity: v]))
        }
        return Synthetic.volume(sweeps)
    }

    /// The point `distance` m from the radar at `azimuth`, and its plane coordinates.
    static func centre(distance: Double, azimuth: Double) -> (point: LatLon, x: Double, y: Double) {
        let x = distance * sin(azimuth * .pi / 180), y = distance * cos(azimuth * .pi / 180)
        return (origin.point(x: x, y: y), x, y)
    }

    /// Radial velocity of a wind with constant east/north components in the *geographic* frame (the beam's local
    /// bearing at the gate, which differs from the radar azimuth by the meridian convergence). Nodata farther than
    /// `within` from (x, y), to keep the synthetic volumes cheap.
    static func geographicRadial(_ wind: WindVector, near x: Double, _ y: Double, within: Double) -> Synthetic.Field {
        { azimuth, range, elevation in
            let p = Synthetic.xy(azimuth, range, elevation)
            guard hypot(p.x - x, p.y - y) <= within else { return nil }
            let gate = origin.point(x: p.x, y: p.y)
            let bearing = gate.distanceAndAzimuth(to: origin).azimuth + 180
            return wind.radialComponent(azimuth: bearing, elevation: elevation)
        }
    }

    /// Radial velocity of a wind field given in the radar's plane, nodata farther than `within` from (x, y).
    static func planeRadial(near x: Double, _ y: Double, within: Double,
                            _ wind: @escaping (Double, Double, Double) -> WindVector) -> Synthetic.Field {
        let radial = Synthetic.radial(wind)
        return { azimuth, range, elevation in
            let p = Synthetic.xy(azimuth, range, elevation)
            guard hypot(p.x - x, p.y - y) <= within else { return nil }
            return radial(azimuth, range, elevation)
        }
    }

    static func describe(_ layer: LocalVVP.Layer) -> String {
        String(format: "%.0f–%.0f m %@: u %.3f ± %.3f, v %.3f ± %.3f, radial %.3f, cross %.3f, gates %d (−%d, %d indep.), span %.1f°",
               layer.bottom, layer.top, layer.model.rawValue, layer.wind.u, layer.standardErrorU, layer.wind.v,
               layer.standardErrorV, layer.radial, layer.crossBeam, layer.gates, layer.rejectedGates,
               layer.independentSamples, layer.azimuthSpan)
            + (layer.divergence.map { String(format: ", div %.2e st %.2e sh %.2e", $0, layer.stretchingDeformation!, layer.shearingDeformation!) } ?? "")
    }
}

@Suite("Products: local VVP")
struct LocalVVPTests {
    @Test func uniformWindOnACircleAwayFromTheRadar() throws {
        let wind = WindVector(u: 8, v: -5)
        let c = VVP.centre(distance: 60_000, azimuth: 70)
        let volume = VVP.volume(field: VVP.geographicRadial(wind, near: c.x, c.y, within: 21_000))
        let result = LocalVVP.profile(volume: volume, centre: c.point, radius: 20_000)
        #expect(abs(result.groundRange - 60_000) < 1)
        #expect(abs(result.azimuth - 70) < 0.01)
        // 60 km at 70° from a radar at 61.9° N: grid north is ~1° off true north there.
        #expect(abs(result.meridianConvergence - 0.95) < 0.1, "\(result.meridianConvergence)")
        #expect(result.velocityQuantities == [.dealiasedVelocity])
        #expect(result.layers.count >= 8)
        #expect(result.layers.count + result.rejected.count == 16)
        for layer in result.layers {
            // Up to ~0.1 m/s: a wind with constant east/north components on the sphere has a relative vorticity
            // u tan(latitude) / a (2.4e-6 s⁻¹ here), which the method cannot see (ζd/2 = 0.07 m/s across the beam).
            #expect(abs(layer.wind.u - wind.u) < 0.15 && abs(layer.wind.v - wind.v) < 0.15, "\(VVP.describe(layer))")
            if let divergence = layer.divergence { #expect(abs(divergence) < 1e-5, "\(VVP.describe(layer))") }
            // ±16.6° seen from the radar; less where the layer meets only part of the circle.
            #expect(layer.azimuthSpan >= 15 && layer.azimuthSpan < 40)
            #expect(layer.notes.contains { $0.contains("vorticity") })
        }
        #expect(result.layers.contains { $0.model == .linear })
        for rejected in result.rejected { #expect(!rejected.reason.isEmpty) }
        #expect(result.layers.map(\.bottom) == result.layers.map(\.bottom).sorted())
    }

    @Test func linearIrrotationalFieldIsRecovered() throws {
        // Divergence 2e-4, stretching 1e-4, shearing 1e-4 s⁻¹, no vorticity (u_y = v_x).
        let (ux, vy, uy, vx) = (1.5e-4, 0.5e-4, 0.5e-4, 0.5e-4)
        let centreWind = WindVector(u: 6, v: 4)
        let c = VVP.centre(distance: 17_000, azimuth: 0)
        let field = VVP.planeRadial(near: c.x, c.y, within: 31_000) { x, y, _ in
            let dx = x - c.x, dy = y - c.y
            return WindVector(u: centreWind.u + ux * dx + uy * dy, v: centreWind.v + vx * dx + vy * dy)
        }
        let result = LocalVVP.profile(volume: VVP.volume(field: field), centre: c.point, radius: 30_000)
        let linear = result.layers.filter { $0.model == .linear }
        #expect(linear.count >= 3, "\(result.layers.map(VVP.describe)) \(result.rejected.map(\.reason))")
        for layer in linear {
            let info = VVP.describe(layer)
            #expect(abs(layer.wind.u - centreWind.u) < 0.2 && abs(layer.wind.v - centreWind.v) < 0.2, "\(info)")
            #expect(abs(layer.divergence! - 2e-4) < 1e-5, "\(info)")
            #expect(abs(layer.stretchingDeformation! - 1e-4) < 1e-5, "\(info)")
            #expect(abs(layer.shearingDeformation! - 1e-4) < 1e-5, "\(info)")
            #expect(layer.divergenceError! < 1e-5)
        }
    }

    @Test func tooNarrowASectorIsRejected() throws {
        let c = VVP.centre(distance: 120_000, azimuth: 200)
        let volume = VVP.volume(field: VVP.geographicRadial(WindVector(u: 8, v: -5), near: c.x, c.y, within: 3_000))
        let result = LocalVVP.profile(volume: volume, centre: c.point, radius: 2_000)
        #expect(result.layers.isEmpty)
        let withGates = result.rejected.filter { $0.gates > 0 }
        #expect(!withGates.isEmpty)
        for rejected in withGates {
            #expect(rejected.reason.contains("azimuth span"), "\(rejected.reason)")
            #expect(rejected.azimuthSpan < 3)
        }
        // Layers the beams do not reach say so.
        #expect(result.rejected.contains { $0.reason.contains("below the lowest beam") })
    }

    @Test func noiseAndAliasingOutliersAreRejected() throws {
        // 1 m/s noise and 3 % of ±2 NI unfolding errors on a 25 km circle 40 km out (±39° seen from the radar).
        let wind = WindVector(u: 8, v: -5)
        let c = VVP.centre(distance: 40_000, azimuth: 70)
        let truth = VVP.geographicRadial(wind, near: c.x, c.y, within: 26_000)
        var random = Synthetic.Random(seed: 5)
        let nyquist = 16.0
        var outliers = 0
        let volume = VVP.volume { a, r, e in
            guard let t = truth(a, r, e) else { return nil }
            let noise = random.normal()
            if random.next() < 0.03 {
                outliers += 1
                return t + (random.next() < 0.5 ? 2 : -2) * nyquist
            }
            return t + noise
        }
        #expect(outliers > 500)
        let result = LocalVVP.profile(volume: volume, centre: c.point, radius: 25_000)
        #expect(result.layers.count >= 10)
        var tight = 0
        for layer in result.layers {
            let info = VVP.describe(layer)
            #expect(layer.rejectedGates > 0, "\(info)")
            #expect(layer.rms > 0.8 && layer.rms < 1.2, "\(info)")
            let error = max(layer.standardErrorU, layer.standardErrorV)
            // Within 0.3 m/s where the standard errors say the wind is known that well; within 3 of them anywhere.
            let tolerance = error <= 0.3 ? 0.3 : 3 * error
            if error <= 0.3 { tight += 1 }
            #expect(abs(layer.wind.u - wind.u) < tolerance && abs(layer.wind.v - wind.v) < tolerance, "\(info)")
            if let divergence = layer.divergence, let error = layer.divergenceError {
                #expect(abs(divergence) < max(1e-5, 3 * error), "\(info)")
            }
        }
        #expect(tight >= 6)
        // Demanding more precision than the data hold rejects the layers, naming the standard error.
        var strict = LocalVVP.Options()
        strict.maximumStandardError = 0.02
        let rejected = LocalVVP.profile(volume: volume, centre: c.point, radius: 25_000, options: strict)
        #expect(rejected.layers.isEmpty)
        let accepted = Set(result.layers.map(\.bottom))
        for layer in rejected.rejected where accepted.contains(layer.bottom) {
            #expect(layer.reason.contains("standard error"), "\(layer.reason)")
        }
    }

    @Test(arguments: [true, false])
    func vorticityBiasesOnlyTheCrossBeamComponent(_ fitLinear: Bool) throws {
        // Solid-body rotation about the centre (ζ = 2Ω = 2e-4 s⁻¹) on a background wind: invisible to the radar
        // except as a uniform wind ζd/2 = 6 m/s across the beam.
        let omega = 1e-4, background = WindVector(u: 5, v: 3)
        let azimuth = 225.0, distance = 60_000.0
        let c = VVP.centre(distance: distance, azimuth: azimuth)
        let field = VVP.planeRadial(near: c.x, c.y, within: 21_000) { x, y, _ in
            WindVector(u: background.u - omega * (y - c.y), v: background.v + omega * (x - c.x))
        }
        var options = LocalVVP.Options()
        options.fitLinear = fitLinear
        let result = LocalVVP.profile(volume: VVP.volume(field: field), centre: c.point, radius: 20_000, options: options)
        let a = azimuth * .pi / 180
        let trueRadial = background.u * sin(a) + background.v * cos(a)
        let trueCross = background.u * cos(a) - background.v * sin(a)
        let expectedBias = 2 * omega * distance / 2
        #expect(result.layers.count >= 12)
        // The linear fit is used where it is well conditioned (the upper layers see only part of the circle).
        let linearLayers = result.layers.filter { $0.model == .linear }.count
        #expect(fitLinear ? linearLayers >= 6 : linearLayers == 0)
        for layer in result.layers {
            let info = VVP.describe(layer)
            #expect(abs(layer.radial - trueRadial) < 0.1, "\(info)")
            #expect(abs(layer.crossBeam - trueCross - expectedBias) < 0.2, "\(info)")
            if let divergence = layer.divergence {
                #expect(abs(divergence) < 2e-6 && abs(layer.stretchingDeformation!) < 2e-6
                        && abs(layer.shearingDeformation!) < 2e-6, "\(info)")
            }
            // The note quantifies the bias for |ζ| = 1e-3 s⁻¹: 30 m/s at 60 km.
            #expect(layer.notes.contains { $0.contains("vorticity") && $0.contains("±30.0 m/s") }, "\(layer.notes)")
        }
    }

    @Test func circleAroundTheRadarIsTheVADCase() throws {
        let wind = WindVector(speed: 12, directionFrom: 250)
        let field = VVP.planeRadial(near: 0, 0, within: 26_000) { _, _, _ in wind }
        let result = LocalVVP.profile(volume: VVP.volume(field: field), centre: VVP.origin, radius: 25_000)
        #expect(result.groundRange == 0)
        #expect(result.meridianConvergence == 0)
        #expect(result.layers.count >= 4)
        for layer in result.layers {
            #expect(abs(layer.wind.u - wind.u) < 0.1 && abs(layer.wind.v - wind.v) < 0.1, "\(VVP.describe(layer))")
            #expect(layer.azimuthSpan > 350)
            #expect(layer.notes.contains { $0.contains("does not bias") })
        }
    }

    @Test func echoMaskKeepsOnlyGatesWithEcho() throws {
        let wind = WindVector(u: -4, v: 9)
        let c = VVP.centre(distance: 50_000, azimuth: 300)
        let truth = VVP.geographicRadial(wind, near: c.x, c.y, within: 21_000)
        // Echo on even rays only; the odd rays carry 25 m/s of clutter-like velocity.
        var sweeps: [Sweep] = []
        for el in VVP.elevations {
            let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 300, rangeStep: 500, elevation: el) { a, r, e in
                Int(a) % 2 == 0 ? truth(a, r, e) : 25
            }
            let z = Synthetic.moment(.dbzh, rays: 360, bins: 300, rangeStep: 500, elevation: el,
                                     encoding: DerivedEncoding.decibel) { a, _, _ in Int(a) % 2 == 0 ? 20 : -.infinity }
            sweeps.append(Synthetic.sweep(elevation: el, bins: 300, rangeStep: 500, nyquist: 48,
                                          moments: [.dealiasedVelocity: v, .dbzh: z]))
        }
        let volume = Synthetic.volume(sweeps)
        var options = LocalVVP.Options()
        options.maskQuantity = .dbzh
        options.maskMinimum = 10
        let masked = LocalVVP.profile(volume: volume, centre: c.point, radius: 20_000, options: options)
        #expect(masked.layers.count >= 8)
        for layer in masked.layers {
            #expect(abs(layer.wind.u - wind.u) < 0.1 && abs(layer.wind.v - wind.v) < 0.1, "\(VVP.describe(layer))")
            #expect(layer.rejectedGates == 0)
        }
        let unmasked = LocalVVP.profile(volume: volume, centre: c.point, radius: 20_000)
        let worst = unmasked.layers.map { hypot($0.wind.u - wind.u, $0.wind.v - wind.v) }.max() ?? .infinity
        #expect(worst > 1, "the clutter should spoil the unmasked fit")
    }

    @Test func aliasedSweepsAreSkippedAndSaidSo() throws {
        let c = VVP.centre(distance: 40_000, azimuth: 10)
        let truth = VVP.geographicRadial(WindVector(u: 8, v: -5), near: c.x, c.y, within: 16_000)
        let v = Synthetic.moment(.vradh, rays: 360, bins: 200, rangeStep: 500, elevation: 0.5, field: truth)
        let volume = Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: 200, rangeStep: 500, nyquist: 7.6,
                                                       moments: [.vradh: v])])
        let result = LocalVVP.profile(volume: volume, centre: c.point, radius: 15_000)
        #expect(result.layers.isEmpty)
        #expect(result.notes.contains { $0.contains("aliased") })
        var options = LocalVVP.Options()
        options.requireDealiased = false
        let anyway = LocalVVP.profile(volume: volume, centre: c.point, radius: 15_000, options: options)
        #expect(!anyway.layers.isEmpty)
        #expect(anyway.velocityQuantities == [.vradh])
    }

    @Test func benchmarkTwentyKilometresAtSeventy() throws {
        let elevations = [0.3, 0.7, 1.5, 2, 3, 4, 5, 6.5, 8, 11, 16]
        let wind = WindVector(u: 8, v: -5)
        let field = Synthetic.radial { _, _, _ in wind }
        var sweeps: [Sweep] = []
        for el in elevations {
            let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 500, rangeStep: 500, elevation: el, field: field)
            sweeps.append(Synthetic.sweep(elevation: el, bins: 500, rangeStep: 500, nyquist: 48,
                                          moments: [.dealiasedVelocity: v]))
        }
        let volume = Synthetic.volume(sweeps)
        let c = VVP.centre(distance: 70_000, azimuth: 135)
        let result = productBenchmark("LocalVVP 20 km circle at 70 km, 11 sweeps", runs: 5) {
            LocalVVP.profile(volume: volume, centre: c.point, radius: 20_000)
        }
        #expect(result.layers.count >= 10)
        if ProductFixtures.release {
            let start = ContinuousClock.now
            _ = LocalVVP.profile(volume: volume, centre: c.point, radius: 20_000)
            #expect(ContinuousClock.now - start < .milliseconds(100))
        }
    }
}


