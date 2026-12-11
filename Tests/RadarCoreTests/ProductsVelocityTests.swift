import Foundation
import RadarCore
import Testing

/// Wind fields for the dealiasing tests: uniform, linearly sheared with height, and a mesocyclone.
private enum Winds {
    static func uniform(_ x: Double, _ y: Double, _ h: Double) -> WindVector { WindVector(speed: 22, directionFrom: 240) }
    static func sheared(_ x: Double, _ y: Double, _ h: Double) -> WindVector {
        WindVector(speed: 8 + 6 * h / 1000, directionFrom: 200 + 10 * h / 1000)
    }
    static func withMesocyclone(range: Double = 40_000, azimuth: Double = 60) -> (Double, Double, Double) -> WindVector {
        let cx = range * sin(azimuth * .pi / 180), cy = range * cos(azimuth * .pi / 180)
        return Synthetic.rankine(cx: cx, cy: cy, radius: 2000, vmax: 25, background: WindVector(speed: 15, directionFrom: 230))
    }
}

@Suite("Products: dealiasing")
struct DealiasingTests {
    /// A low-PRF sweep (NI 7.6) of `wind` with noise and gaps, plus its truth.
    static func aliasedSweep(_ wind: @escaping (Double, Double, Double) -> WindVector, elevation: Double = 0.5,
                             nyquist ni: Double = 7.6, bins: Int = 400, rangeStep: Double = 500, noise: Double = 0.7,
                             seed: UInt64 = 1) -> (Sweep, Synthetic.Field) {
        let truth = Synthetic.radial(wind)
        var random = Synthetic.Random(seed: seed)
        var noiseTable = [Double](repeating: 0, count: 360 * bins)
        for i in noiseTable.indices { noiseTable[i] = random.normal() * noise }
        let v = Synthetic.moment(.vradh, rays: 360, bins: bins, rangeStep: rangeStep, elevation: elevation) { a, r, e in
            let ray = Int(a), bin = Int(r / rangeStep)
            // Gaps: an empty sector and rings without echo, as between showers.
            if (a > 300 && a < 320) || (r > 60_000 && r < 64_000) || (ray * 7 + bin * 3) % 41 == 0 { return nil }
            guard let t = truth(a, r, e) else { return nil }
            return Synthetic.fold(t + noiseTable[ray * bins + bin], nyquist: ni)
        }
        return (Synthetic.sweep(elevation: elevation, bins: bins, rangeStep: rangeStep, nyquist: ni, moments: [.vradh: v]),
                truth)
    }

    @Test(arguments: ["uniform", "sheared", "mesocyclone"])
    func singleSweepRecoversTheTruth(_ name: String) throws {
        let wind = name == "uniform" ? Winds.uniform : name == "sheared" ? Winds.sheared : Winds.withMesocyclone()
        let (sweep, truth) = Self.aliasedSweep(wind)
        let result = try VelocityDealiaser.dealias(sweep: sweep, siteHeight: Synthetic.site.height)
        let (fraction, n) = Synthetic.agreement(result.velocity, truth: truth, elevation: 0.5, rangeStep: 500, tolerance: 3.5)
        #expect(n > 100_000)
        #expect(fraction > 0.99, "\(name): \(fraction)")
        #expect(result.velocity.quantity == .dealiasedVelocity)
        #expect(result.statistics.unfoldedGates > 10_000)
        // Fold numbers reproduce the dealiased field from the raw one.
        let raw = try #require(sweep.moments[.vradh])
        for g in stride(from: 0, to: raw.plane.count, by: 97) {
            guard let r = raw.encoding.value(raw.plane.samples[g]),
                  let d = result.velocity.encoding.value(result.velocity.plane.samples[g]) else { continue }
            #expect(abs(d - (r + 2 * 7.6 * Double(result.foldNumbers[g]))) < 0.05)
        }
    }

    @Test func volumeModeUsesTheHighNyquistSweep() throws {
        let wind = Winds.withMesocyclone(range: 50_000, azimuth: 120)
        let (low, truth) = Self.aliasedSweep(wind, elevation: 0.5)
        let (high, _) = Self.aliasedSweep(wind, elevation: 0.6, nyquist: 48, seed: 2)
        let volume = Synthetic.volume([low, high])
        let result = VelocityDealiaser.dealias(volume: volume)
        let sweep = try #require(result.sweeps[0])
        let (fraction, _) = Synthetic.agreement(sweep.velocity, truth: truth, elevation: 0.5, rangeStep: 500, tolerance: 3.5)
        #expect(fraction > 0.99)
        #expect(sweep.statistics.continuityReferenceSweep == 1)
        #expect(sweep.statistics.refinedAgainstReference)
        let applied = result.applied(to: volume)
        #expect(applied.sweeps[0].moments[.dealiasedVelocity] != nil)
        #expect(VelocityInput.choose(applied.sweeps[0])?.quantity == .dealiasedVelocity)
    }

    @Test func dualPRFOutliersAreCorrected() throws {
        // 1200/900 Hz at 5.3 cm: Vh = 15.9, Vl = 11.9, extended 47.7 m/s. Errors ±2Vh on odd (high-PRF) rays,
        // ±2Vl on even rays, at 4 % of gates.
        let lambda = 5.3
        let vh = lambda / 100 * 1200 / 4, vl = lambda / 100 * 900 / 4
        let vext = vh * vl / (vh - vl)
        let truth = Synthetic.radial(Winds.withMesocyclone())
        var random = Synthetic.Random(seed: 7)
        var errors = 0
        let v = Synthetic.moment(.vradh, rays: 360, bins: 300, rangeStep: 500, elevation: 0.5) { a, r, e in
            guard let t = truth(a, r, e) else { return nil }
            var x = t + 0.5 * random.normal()
            if random.next() < 0.04 {
                let ray = Int(a)
                x += (random.next() < 0.5 ? -2 : 2) * (ray % 2 == 1 ? vh : vl)
                errors += 1
            }
            return Synthetic.fold(x, nyquist: vext)
        }
        let sweep = Synthetic.sweep(elevation: 0.5, bins: 300, rangeStep: 500, nyquist: vext, highPRF: 1200, lowPRF: 900,
                                    moments: [.vradh: v])
        let parameters = try #require(DualPRFCorrection.Parameters.from(sweep: sweep, wavelength: lambda))
        #expect(approx(parameters.highNyquist, vh, 0.01) && approx(parameters.lowNyquist, vl, 0.01))
        let raw = try #require(sweep.moments[.vradh]).physicalValues()
        let result = DualPRFCorrection.correct(values: raw, geometry: SweepGeometry(sweep), parameters: parameters,
                                               nyquist: vext)
        var bad = 0, n = 0
        for ray in 0..<360 {
            for bin in 0..<300 {
                let x = result.values[ray * 300 + bin]
                guard !x.isNaN, let t = truth(Double(ray) + 0.5, (Double(bin) + 0.5) * 500, 0.5) else { continue }
                n += 1
                if abs(Double(x) - t) > 4 { bad += 1 }
            }
        }
        #expect(errors > 3000)
        #expect(Double(bad) / Double(n) < 0.004, "residual outliers \(bad) of \(n)")
        #expect(result.highPRFRayParity == 1)
    }
}

@Suite("Products: LLSD shear")
struct LLSDTests {
    static func shear(_ wind: @escaping (Double, Double, Double) -> WindVector, elevation: Double = 0.5,
                      options: LLSDShear.Options = LLSDShear.Options()) throws -> (LLSDShear.Result, Sweep) {
        let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 500, rangeStep: 250, elevation: elevation,
                                 field: Synthetic.radial(wind))
        var o = options
        o.velocityQuantity = .dealiasedVelocity
        let sweep = Synthetic.sweep(elevation: elevation, bins: 500, rangeStep: 250, nyquist: 48, moments: [.dealiasedVelocity: v])
        return (try LLSDShear.compute(sweep: sweep, options: o), sweep)
    }

    static func value(_ m: Moment, azimuth: Double, range: Double) -> Double? {
        m.encoding.value(m.plane[Int(azimuth), Int(range / 250)])
    }

    @Test(arguments: [20_000.0, 40_000, 70_000])
    func solidBodyRotationIsRangeIndependent(_ range: Double) throws {
        // Solid-body rotation ω = 0.01 s⁻¹ about a point at `range`: at the centre ∂Vr/∂s = ω (10 m/s/km),
        // ∂Vr/∂r = 0.
        let azimuth = 45.5
        let c = Synthetic.xy(azimuth, range, 0.5)
        let omega = 0.01
        let (result, _) = try Self.shear { x, y, _ in WindVector(u: -omega * (y - c.y), v: omega * (x - c.x)) }
        let a = try #require(Self.value(result.azimuthalShear, azimuth: azimuth, range: range))
        let r = try #require(Self.value(result.radialShear, azimuth: azimuth, range: range))
        #expect(abs(a - 10) < 0.3, "ASHR \(a) at \(range)")
        #expect(abs(r) < 0.3)
        #expect(result.dealiased)
    }

    @Test(arguments: [20_000.0, 60_000, 120_000])
    func uniformDivergence(_ range: Double) throws {
        // u = δ/2 (x, y) about the radar: Vr = δ/2 · s, so ∂Vr/∂r = δ/2 = 1 m/s/km everywhere; no azimuthal shear.
        let delta = 0.002
        let (result, _) = try Self.shear { x, y, _ in WindVector(u: delta / 2 * x, v: delta / 2 * y) }
        let r = try #require(Self.value(result.radialShear, azimuth: 200.5, range: range))
        let a = try #require(Self.value(result.azimuthalShear, azimuth: 200.5, range: range))
        #expect(abs(r - 1) < 0.03)
        #expect(abs(a) < 0.03)
    }

    @Test func rankinePeakAtTheVortexAndKernelAdaptsWithRange() throws {
        for range in [30_000.0, 60_000] {
            let azimuth = 100.5
            let c = Synthetic.xy(azimuth, range, 0.5)
            let (result, _) = try Self.shear(Synthetic.rankine(cx: c.x, cy: c.y, radius: 2000, vmax: 25))
            var best = -Double.infinity, bestRay = 0, bestBin = 0
            for ray in 80..<120 {
                for bin in Int(range / 250) - 40..<Int(range / 250) + 40 {
                    if let v = result.azimuthalShear.encoding.value(result.azimuthalShear.plane[ray, bin]), v > best {
                        best = v; bestRay = ray; bestBin = bin
                    }
                }
            }
            // Peak vorticity/2 inside the core is vmax / R = 12.5 m/s/km; the 2.5 km kernel smooths it a little.
            #expect(best > 8 && best < 13.5, "peak \(best) at \(range)")
            let p = Synthetic.xy(Double(bestRay) + 0.5, (Double(bestBin) + 0.5) * 250, 0.5)
            #expect(hypot(p.x - c.x, p.y - c.y) < 1500)
        }
        let (result, _) = try Self.shear(Synthetic.rankine(cx: 0, cy: 50_000, radius: 2000, vmax: 25))
        // 2.5 km across the beam: ≈ 15 rays at 10 km, 3 at 50 km and beyond (minimum).
        #expect(result.kernelRays[40] >= 13 && result.kernelRays[40] <= 17)
        #expect(result.kernelRays[300] == 3)
    }

    @Test func reflectivityMaskAndSentinels() throws {
        let el = 0.5
        let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 100, rangeStep: 250, elevation: el) { a, _, _ in
            a < 10 ? nil : 3 * sin(a * .pi / 180)
        }
        let z = Synthetic.moment(.dbzh, rays: 360, bins: 100, rangeStep: 250, elevation: el,
                                 encoding: DerivedEncoding.decibel) { a, _, _ in a < 180 ? 30 : 5 }
        let sweep = Synthetic.sweep(elevation: el, bins: 100, rangeStep: 250, nyquist: 30,
                                    moments: [.dealiasedVelocity: v, .dbzh: z])
        var o = LLSDShear.Options()
        o.reflectivityMask = 20
        let result = try LLSDShear.compute(sweep: sweep, options: o)
        #expect(result.azimuthalShear.plane[5, 50] == MomentEncoding.nodataCode)
        #expect(result.azimuthalShear.encoding.value(result.azimuthalShear.plane[90, 50]) != nil)
        #expect(result.azimuthalShear.encoding.value(result.azimuthalShear.plane[270, 50]) == nil)
    }
}

@Suite("Products: VAD")
struct VADTests {
    /// A volume with the FMI fivih scan geometry (elevations, gates, Nyquist velocities) filled with `wind`.
    static func volume(_ wind: @escaping (Double, Double, Double) -> WindVector) -> RadarVolume {
        let layout: [(el: Double, bins: Int, step: Double, ni: Double)] = [
            (0.3, 500, 500, 7.6), (0.7, 500, 500, 7.6), (1.5, 500, 500, 7.6), (3, 500, 500, 7.6), (5, 367, 500, 7.6),
            (8, 230, 500, 7.6), (0.7, 748, 250, 32.1), (2, 596, 250, 40.1), (4, 596, 250, 40.1), (6.5, 565, 250, 40.1),
            (11, 335, 250, 56.2), (16, 232, 250, 56.2), (25, 151, 250, 56.2),
        ]
        let truth = Synthetic.radial(wind)
        let sweeps = layout.map { s in
            let v = Synthetic.moment(.vradh, rays: 360, bins: s.bins, rangeStep: s.step, elevation: s.el) { a, r, e in
                truth(a, r, e).map { Synthetic.fold($0, nyquist: s.ni) }
            }
            return Synthetic.sweep(elevation: s.el, bins: s.bins, rangeStep: s.step, nyquist: s.ni, moments: [.vradh: v])
        }
        return Synthetic.volume(sweeps)
    }

    @Test func uniformAndShearedWindsThroughAliasedFMIGeometry() throws {
        for (name, wind) in [("uniform", Winds.uniform), ("sheared", Winds.sheared)] {
            let profile = VADProfiler.profile(volume: Self.volume(wind))
            #expect(profile.dealiasedHere)
            #expect(profile.levels.count > 10, "\(name)")
            for level in profile.levels where level.height > 300 && level.height < 6000 {
                let expected = wind(0, 0, level.height)
                #expect(abs(level.wind.u - expected.u) < 1.0 && abs(level.wind.v - expected.v) < 1.0,
                        "\(name) at \(level.height): \(level.wind) vs \(expected)")
            }
        }
    }

    @Test func robustRejectionIgnoresAContaminatedSector() throws {
        let wind = WindVector(speed: 12, directionFrom: 300)
        let truth = Synthetic.radial { _, _, _ in wind }
        let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 200, rangeStep: 250, elevation: 3) { a, r, e in
            (a > 40 && a < 60) ? 25 : truth(a, r, e)          // a sector of birds / clutter
        }
        let sweep = Synthetic.sweep(elevation: 3, bins: 200, rangeStep: 250, nyquist: 48, moments: [.dealiasedVelocity: v])
        let profile = VADProfiler.profile(volume: Synthetic.volume([sweep]))
        let level = try #require(profile.levels.first)
        #expect(abs(level.wind.speed - 12) < 0.5 && abs(level.wind.directionFrom - 300) < 3)
    }
}

@Suite("Products: couplet caliper")
struct CoupletTests {
    @Test(arguments: [20_000.0, 60_000, 100_000])
    func rankineVortexAtRange(_ range: Double) throws {
        let azimuth = 30.5
        let c = Synthetic.xy(azimuth, range, 0.5)
        let wind = Synthetic.rankine(cx: c.x, cy: c.y, radius: 1500, vmax: 30, background: WindVector(speed: 10, heading: 45))
        let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 500, rangeStep: 250, elevation: 0.5,
                                 field: Synthetic.radial(wind))
        let volume = Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: 500, rangeStep: 250, nyquist: 48,
                                                       moments: [.dealiasedVelocity: v])])
        let centre = LatLon(Synthetic.site).point(x: c.x, y: c.y)
        let m = try #require(CoupletCaliper.find(volume: volume, sweepIndex: 0, centre: centre))
        #expect(m.sense == .cyclonic)
        #expect(m.rotationalVelocity <= 30.5)
        if range <= 20_000 {
            #expect(m.rotationalVelocity > 28)                         // well resolved: Vrot ≈ Vmax
            #expect(abs(m.separation - 3000) < 700)                   // ≈ core diameter
        } else {
            #expect(m.rotationalVelocity > 15)                         // beam-limited: underestimated
        }
        #expect(abs(m.groundRange - range) < 1500)
        #expect(abs(m.beamHeight - Synthetic.height(range, 0.5)) < 200)
        #expect(approx(m.shear, m.deltaV / m.separation, 1e-12))
        // Uniform motion does not change ΔV.
        #expect(abs(m.deltaV - 2 * m.rotationalVelocity) < 1e-9)
        // Manual measurement between the two picked gates gives the same numbers.
        let manual = try #require(CoupletCaliper.measure(volume: volume, sweepIndex: 0, from: m.inbound.position,
                                                         to: m.outbound.position))
        #expect(approx(manual.deltaV, m.deltaV, 1e-6))
    }

    @Test func anticyclonicConvergentAndGateToGate() throws {
        let c = Synthetic.xy(90.5, 30_000, 0.5)
        let anti = Synthetic.rankine(cx: c.x, cy: c.y, radius: 1500, vmax: -20)
        func volume(_ field: @escaping Synthetic.Field) -> RadarVolume {
            Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: 400, rangeStep: 250, nyquist: 48, moments: [
                .dealiasedVelocity: Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 400, rangeStep: 250,
                                                     elevation: 0.5, field: field)])])
        }
        let centre = LatLon(Synthetic.site).point(x: c.x, y: c.y)
        #expect(CoupletCaliper.find(volume: volume(Synthetic.radial(anti)), sweepIndex: 0, centre: centre)?.sense == .anticyclonic)
        // Convergence along the beam: outbound nearer the radar, inbound beyond.
        let converge: Synthetic.Field = { a, r, _ in abs(a - 90.5) < 3 && abs(r - 30_000) < 2000 ? (r < 30_000 ? 15 : -15) : 0 }
        #expect(CoupletCaliper.find(volume: volume(converge), sweepIndex: 0, centre: centre)?.sense == .convergent)
        // A tiny vortex: extremes in neighbouring rays.
        let tiny: Synthetic.Field = { a, r, _ in
            guard abs(r - 30_125) < 400 else { return 0 }
            if abs(a - 90.5) < 0.1 { return -20 }
            if abs(a - 91.5) < 0.1 { return 20 }
            return 0
        }
        var options = CoupletCaliper.Options()
        options.minimumSupportingNeighbours = 0
        let m = try #require(CoupletCaliper.find(volume: volume(tiny), sweepIndex: 0, centre: centre, options: options))
        #expect(m.gateToGate && m.sense == .cyclonic && approx(m.rotationalVelocity, 20, 0.02))
        #expect(m.resolution < 1.5)
    }

    /// A block of 3 rays × 3 gates of +45 m/s beside the outbound side of a Rankine vortex (Vmax 30 m/s) in 40 dBZ echo
    /// (RHOHV 0.98). Without echo there, or in 20 dBZ of RHOHV 0.5, the block is noise: the extreme is the strongest echo
    /// gate and the block is named. In 50 dBZ of RHOHV 0.5 (hail, debris) it is echo and the extreme.
    @Test func noiseGatesAreNotExtremes() throws {
        let azimuth = 30.5, range = 20_000.0
        let c = Synthetic.xy(azimuth, range, 0.5)
        let wind = Synthetic.rankine(cx: c.x, cy: c.y, radius: 1500, vmax: 30, background: WindVector(speed: 10, heading: 45))
        let flow = Synthetic.radial(wind)
        let centre = LatLon(Synthetic.site).point(x: c.x, y: c.y)
        func volume(block: (dbz: Double, rhohv: Double)?) -> RadarVolume {
            let v = Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 500, rangeStep: 250, elevation: 0.5) { a, r, e in
                Self.inBlock(a, r) && block != nil ? 45 : flow(a, r, e)
            }
            let z = Synthetic.moment(.dbzh, rays: 360, bins: 500, rangeStep: 250, elevation: 0.5, encoding: DerivedEncoding.decibel) { a, r, _ in
                guard let block, Self.inBlock(a, r) else { return 40 }
                return block.dbz
            }
            let rho = Synthetic.moment(.rhohv, rays: 360, bins: 500, rangeStep: 250, elevation: 0.5, encoding: DerivedEncoding.fitting(0...1.1)) { a, r, _ in
                guard let block, Self.inBlock(a, r) else { return 0.98 }
                return block.rhohv
            }
            return Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: 500, rangeStep: 250, nyquist: 48,
                                                     moments: [.dealiasedVelocity: v, .dbzh: z, .rhohv: rho])])
        }
        let clean = try #require(CoupletCaliper.find(volume: volume(block: nil), sweepIndex: 0, centre: centre))
        #expect(clean.outboundNoise == nil && clean.inboundNoise == nil)
        for (block, isNoise) in [((-Double.infinity, 0.98), true), ((20, 0.5), true), ((50, 0.5), false)] {
            let noisy = volume(block: block)
            let m = try #require(CoupletCaliper.find(volume: noisy, sweepIndex: 0, centre: centre))
            if isNoise {
                #expect(approx(m.outbound.velocity, clean.outbound.velocity, 0.5), "\(block): \(m.outbound.velocity)")
                let left = try #require(m.outboundNoise, "\(block)")
                #expect(approx(left.gate.velocity, 45, 0.1))
                #expect(left.reason == (block.0.isFinite ? "20.0 dBZ, RHOHV 0.50" : "no echo"), "\(left.reason)")
                // With the test off, the block is the extreme.
                var off = CoupletCaliper.Options()
                off.noiseMinimumDBZ = nil
                let unmasked = try #require(CoupletCaliper.find(volume: noisy, sweepIndex: 0, centre: centre, options: off))
                #expect(approx(unmasked.outbound.velocity, 45, 0.1) && unmasked.outboundNoise == nil)
            } else {
                #expect(approx(m.outbound.velocity, 45, 0.1) && m.outboundNoise == nil, "\(block)")
            }
            #expect(m.inboundNoise == nil && approx(m.inbound.velocity, clean.inbound.velocity, 1e-6))
        }
    }

    /// 3 rays × 3 gates 1.5 km beyond the vortex centre, on its outbound (clockwise) side.
    static func inBlock(_ a: Double, _ r: Double) -> Bool { abs(a - 34.5) < 1.6 && abs(r - 21_000) < 380 }

    /// Kuopio, 28 June 2009 14:50, 2.0° (250 m, NI 47.9 m/s, PRF 1200/900 Hz): a block of four rays × 16 gates one
    /// 2·Vh step (31.9 m/s) above a smooth +5 m/s flow passed the caliper's neighbour support and read as a 33 m/s
    /// "couplet". The peak check sees the step; a real vortex of 15 m/s, and the same block on a single-PRF sweep,
    /// are not called dual-PRF errors.
    @Test func dualPRFErrorBlockIsAmbiguous() throws {
        let elevation = 2.0
        let flow = Synthetic.radial { _, _, _ in WindVector(speed: 5, heading: 90) }
        let vh = 47.88 * 300 / 900
        let block: Synthetic.Field = { a, r, e in
            guard let v = flow(a, r, e) else { return nil }
            return (68...72).contains(a) && (374...389).contains(Int(r / 250)) ? v + 2 * vh : v
        }
        func volume(_ field: @escaping Synthetic.Field, dualPRF: Bool) -> RadarVolume {
            let v = Synthetic.moment(.vradh, rays: 360, bins: 480, rangeStep: 250, elevation: elevation, field: field)
            return Synthetic.volume([Synthetic.sweep(elevation: elevation, bins: 480, rangeStep: 250, nyquist: 47.88,
                                                     highPRF: dualPRF ? 1200 : nil, lowPRF: dualPRF ? 900 : nil, moments: [.vradh: v])])
        }
        let c = Synthetic.xy(70, 95_500, elevation)
        let centre = LatLon(Synthetic.site).point(x: c.x, y: c.y)
        let errors = volume(block, dualPRF: true)
        let m = try #require(CoupletCaliper.find(volume: errors, sweepIndex: 0, centre: centre))
        #expect(m.outbound.velocity > 35, "the block is the outbound extreme")
        let check = try #require(CoupletCaliper.peakCheck(volume: errors, sweepIndex: 0, gate: m.outbound, quantity: .vradh))
        #expect(abs(check.background - 4.7) < 0.5)
        #expect(abs((check.dualPRFStep ?? 0) - 2 * vh) < 0.01)
        // The same block without PRFs: the deviation is there, the dual-PRF step is not claimed.
        let single = volume(block, dualPRF: false)
        let s = try #require(CoupletCaliper.find(volume: single, sweepIndex: 0, centre: centre))
        let singleCheck = try #require(CoupletCaliper.peakCheck(volume: single, sweepIndex: 0, gate: s.outbound, quantity: .vradh))
        #expect(singleCheck.dualPRFStep == nil && singleCheck.deviation > 30)
        // A 15 m/s Rankine vortex on the dual-PRF sweep: both extremes stand off the median by other amounts.
        let vortex = Synthetic.radial(Synthetic.rankine(cx: c.x, cy: c.y, radius: 1500, vmax: 15, background: WindVector(speed: 5, heading: 90)))
        let real = volume(vortex, dualPRF: true)
        let r = try #require(CoupletCaliper.find(volume: real, sweepIndex: 0, centre: centre))
        for gate in [r.outbound, r.inbound] {
            let k = try #require(CoupletCaliper.peakCheck(volume: real, sweepIndex: 0, gate: gate, quantity: .vradh))
            #expect(k.dualPRFStep == nil, "deviation \(k.deviation)")
        }
    }

    /// Regression: a centre beyond the sweep's last gate by more than the search radius gave an empty bin
    /// window (lo > hi) and trapped in the closed range. Now: nil.
    @Test func centreBeyondTheSweepReturnsNil() throws {
        let v = Synthetic.moment(.vradh, rays: 360, bins: 400, rangeStep: 125, elevation: 0.5) { a, _, _ in a < 180 ? 5 : -5 }
        let volume = Synthetic.volume([Synthetic.sweep(elevation: 0.5, bins: 400, rangeStep: 125, nyquist: 48, moments: [.vradh: v])])
        let site = LatLon(Synthetic.site)
        for km in [49.0, 55.0, 60.0, 120.0, 400.0] {          // the sweep ends at 50 km
            _ = CoupletCaliper.find(volume: volume, sweepIndex: 0, centre: site.point(x: 0, y: km * 1000))
        }
        #expect(CoupletCaliper.find(volume: volume, sweepIndex: 0, centre: site.point(x: 0, y: 120_000)) == nil)
    }
}
