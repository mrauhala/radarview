import Foundation
import RadarCore
import Testing

/// Rotation tracks (`RotationTrack`): the layer maximum of LLSD azimuthal shear per volume and its maximum over volumes,
/// on synthetic Rankine vortices.
@Suite("Rotation tracks")
struct RotationTrackTests {
    static let elevations = [0.5, 1.5, 6.0, 8.0]
    static let grid = GroundGrid(spacing: 1000, halfExtent: 60_000)
    static let z = MomentEncoding(gain: 0.5, offset: -32)

    /// A volume at `time` of sweeps (1° rays, 500 m gates to `reach`) at `elevations` with the radial velocity of `wind`
    /// (x, y, height MSL) where `dbz(x, y)` has echo (undetect where it is nil), and DBZH from `dbz`. `velocityReach`:
    /// velocity is nodata beyond it. Raw VRADH is folded into ±`nyquist`.
    static func volume(time: Date = Synthetic.time, elevations: [Double] = elevations, reach: Double = 60_000,
                       velocityReach: Double = .infinity, velocity: Quantity = .dealiasedVelocity, nyquist: Double = 48,
                       wind: @escaping (Double, Double, Double) -> WindVector, dbz: @escaping (Double, Double) -> Double? = { _, _ in 40 },
                       reflectivity: Bool = true) -> RadarVolume {
        let bins = Int(reach / 500)
        let sweeps = elevations.map { e -> Sweep in
            let radial = Synthetic.radial(wind)
            var moments: [Quantity: Moment] = [:]
            moments[velocity] = Synthetic.moment(velocity, rays: 360, bins: bins, rangeStep: 500, elevation: e) { a, r, el in
                guard r <= velocityReach else { return nil }
                let p = Synthetic.xy(a, r, el)
                guard dbz(p.x, p.y) != nil, let v = radial(a, r, el) else { return -.infinity }
                return velocity == .vradh ? Synthetic.fold(v, nyquist: nyquist) : v
            }
            if reflectivity {
                moments[.dbzh] = Synthetic.moment(.dbzh, rays: 360, bins: bins, rangeStep: 500, elevation: e, encoding: z) { a, r, el in
                    let p = Synthetic.xy(a, r, el)
                    return dbz(p.x, p.y) ?? -.infinity
                }
            }
            return Synthetic.sweep(elevation: e, bins: bins, rangeStep: 500, nyquist: nyquist, moments: moments)
        }
        return Synthetic.volume(sweeps, time: time)
    }

    static let background = WindVector(u: 5, v: 3)

    /// A Rankine vortex (core radius 2 km, so the true peak ASHR is `vmax` / 2 m/s/km) at (cx, cy), only above `base` m MSL.
    static func vortex(_ cx: Double, _ cy: Double, vmax: Double = 20, base: Double = -.infinity) -> (Double, Double, Double) -> WindVector {
        let w = Synthetic.rankine(cx: cx, cy: cy, radius: 2000, vmax: vmax, background: background)
        return { x, y, h in h >= base ? w(x, y, h) : background }
    }

    /// The grid point nearest plane coordinates (x, y).
    static func point(_ x: Double, _ y: Double) -> Int { grid.index(x: x, y: y)! }

    // MARK: A moving vortex

    /// Six volumes 5 min apart of a vortex moving 3 km per volume (10 m/s) from 27 to 37 km: one continuous swath with
    /// the vortex's peak, from the first time to the last, as long as the path; each centre took its maximum at its time.
    @Test func movingVortexMakesOneSwath() throws {
        let start = (x: 25_000.0, y: -10_000.0), step = (x: 2400.0, y: 1800.0)
        let centres = (0..<6).map { k in (x: start.x + Double(k) * step.x, y: start.y + Double(k) * step.y) }
        let times = (0..<6).map { Synthetic.time.addingTimeInterval(300 * Double($0)) }
        let frames = zip(centres, times).map { c, t in
            RotationTrack.compute(volume: Self.volume(time: t, wind: Self.vortex(c.x, c.y)), grid: Self.grid)
        }
        #expect(frames.allSatisfy { $0.dealiased && $0.notes.isEmpty }, "\(frames.map(\.notes))")
        let track = try #require(RotationTrack.Accumulation.accumulate(frames, layer: .low))
        #expect(track.times == times)
        let peak = try #require(track.peak(.cyclonic))
        print(String(format: "[rotation] moving vortex: peak %.2f m/s/km (true 10)", peak.value))
        #expect(peak.value > 7.5 && peak.value < 11, "\(peak.value)")
        let swaths = track.swaths(.cyclonic, threshold: 5)
        #expect(swaths.count == 1, "one connected track at 5 m/s/km: \(swaths.map(\.points))")
        let swath = try #require(swaths.first)
        #expect(swath.first.time == times[0] && swath.last.time == times[5])
        let length = 5 * (step.x * step.x + step.y * step.y).squareRoot()
        #expect(abs(swath.length - length) < 3000, "swath \(swath.length) m, path \(length) m")
        // Continuous: every point along the path within 2 km of the line has at least half the true peak.
        for f in stride(from: 0.0, through: 1.0, by: 0.02) {
            let p = Self.point(centres[0].x + f * (centres[5].x - centres[0].x), centres[0].y + f * (centres[5].y - centres[0].y))
            #expect(track.cyclonic[p] >= 5, "at \(f) of the path: \(track.cyclonic[p])")
        }
        // Each centre took its maximum when the vortex was there.
        for k in 0..<6 {
            let p = Self.point(centres[k].x, centres[k].y)
            #expect(track.time(.cyclonic, at: p) == times[k], "centre \(k)")
            #expect(track.coverage(at: p) == .shear && track.sampledFrames[p] == 6)
        }
        // Far from the path the shear of the uniform flow is about zero.
        let quiet = Self.point(-30_000, 20_000)
        #expect(track.coverage(at: quiet) == .shear && abs(track.cyclonic[quiet]) < 0.5)
    }

    // MARK: Sense

    /// An anticyclonic vortex has its peak in the anticyclonic (most negative) field, and a cyclonic one in the cyclonic.
    @Test(arguments: [20.0, -20.0])
    func senseFollowsTheRotation(_ vmax: Double) throws {
        let frame = RotationTrack.compute(volume: Self.volume(wind: Self.vortex(30_000, -15_000, vmax: vmax)), grid: Self.grid)
        let track = try #require(RotationTrack.Accumulation.accumulate([frame], layer: .low))
        let up = try #require(track.peak(.cyclonic)), down = try #require(track.peak(.anticyclonic))
        print(String(format: "[rotation] vmax %+.0f: cyclonic peak %+.2f, anticyclonic peak %+.2f", vmax, up.value, down.value))
        // The potential flow around a Rankine core has shear of the other sign, up to Vmax/R at the core's edge: the
        // other field's extreme is weaker, not zero.
        if vmax > 0 {
            #expect(up.value > 7.5 && abs(down.value) < 0.8 * up.value)
            #expect(track.swaths(.cyclonic, threshold: 7.5).count == 1 && track.swaths(.anticyclonic, threshold: 7.5).isEmpty)
        } else {
            #expect(down.value < -7.5 && up.value < 0.8 * abs(down.value))
            // The anticyclonic swath is found by magnitude.
            #expect(track.swaths(.anticyclonic, threshold: 7.5).count == 1 && track.swaths(.cyclonic, threshold: 7.5).isEmpty)
        }
    }

    // MARK: Layers

    /// A vortex only above 3 km: in the mid layer (3–6 km), not in the low layer (0–2 km).
    @Test func vortexAloftIsNotInTheLowLayer() throws {
        let frame = RotationTrack.compute(volume: Self.volume(wind: Self.vortex(30_000, -15_000, base: 3100)), grid: Self.grid)
        let low = try #require(RotationTrack.Accumulation.accumulate([frame], layer: .low)?.peak(.cyclonic))
        let mid = try #require(RotationTrack.Accumulation.accumulate([frame], layer: .mid)?.peak(.cyclonic))
        print(String(format: "[rotation] vortex aloft: low peak %.2f, mid peak %.2f", low.value, mid.value))
        #expect(low.value < 1, "low layer \(low.value)")
        #expect(mid.value > 7.5, "mid layer \(mid.value)")
        let p = Self.point(30_000, -15_000)
        #expect(frame.layer(.mid)!.cyclonic[p] > 7.5)
    }

    // MARK: Coverage

    /// Not sampled (no beam centre in the layer, no velocity measured) is not "sampled, no shear": echo to 40 km,
    /// velocity measured (undetect) to 50 km, nodata beyond, sweeps to 60 km.
    @Test func notSampledIsNotZero() throws {
        let volume = Self.volume(velocityReach: 50_000, wind: { _, _, _ in Self.background },
                                 dbz: { x, y in (x * x + y * y).squareRoot() < 40_000 ? 30 : nil })
        let frame = RotationTrack.compute(volume: volume, grid: Self.grid)
        let low = try #require(frame.layer(.low)), mid = try #require(frame.layer(.mid))
        let echo = Self.point(20_000, 0), clear = Self.point(0, -45_000), noVelocity = Self.point(-55_000, 0)
        let beyond = Self.point(58_000, 58_000), radar = Self.point(0, 12_000), centre = Self.point(0, 5000)
        #expect(low.coverage(at: echo) == .shear && abs(low.cyclonic[echo]) < 0.5)
        #expect(low.coverage(at: clear) == .sampled && low.cyclonic[clear].isNaN)
        #expect(low.coverage(at: noVelocity) == .notSampled && low.cyclonic[noVelocity].isNaN)
        #expect(low.coverage(at: beyond) == .notSampled)
        // Cone of silence: at 12 km the 8° beam is 1.7 km up. Within 10 km nothing is sampled (`minimumRange`).
        #expect(mid.coverage(at: radar) == .notSampled && low.coverage(at: radar) == .shear)
        #expect(low.coverage(at: centre) == .notSampled)
        // The 8° beam is 4.3 km up at 30 km.
        #expect(mid.coverage(at: Self.point(30_000, 0)) == .shear)
        // The accumulation keeps the distinction.
        let track = try #require(RotationTrack.Accumulation.accumulate([frame, frame], layer: .low))
        #expect(track.coverage(at: clear) == .sampled && track.coverage(at: noVelocity) == .notSampled)
        #expect(track.sampledFrames[clear] == 2 && track.sampledFrames[noVelocity] == 0)
    }

    // MARK: Mask

    /// A vortex in weak echo (10 dBZ): the 20 dBZ mask leaves its shear out (sampled, no value); without the mask, or
    /// with a lower one, it is there.
    @Test func reflectivityMaskLeavesWeakEchoOut() throws {
        let volume = Self.volume(wind: Self.vortex(30_000, -15_000), dbz: { _, _ in 10 })
        let p = Self.point(30_000, -15_000)
        let masked = RotationTrack.compute(volume: volume, grid: Self.grid)
        #expect(masked.reflectivityMask == 20)
        #expect(masked.layer(.low)!.coverage(at: p) == .sampled && masked.layer(.low)!.cyclonic[p].isNaN)
        for mask in [nil, 5.0] {
            var o = RotationTrack.Options()
            o.reflectivityMask = mask
            let open = RotationTrack.compute(volume: volume, grid: Self.grid, options: o)
            #expect(open.layer(.low)!.cyclonic[p] > 7.5, "mask \(String(describing: mask))")
        }
    }

    /// A velocity sweep without reflectivity reads the mask from the sweep at its elevation that has it (a split cut).
    @Test func maskReadsThePartnerSweep() throws {
        for (dbz, expected) in [(10.0, RotationTrack.Coverage.sampled), (40, .shear)] {
            let doppler = Self.volume(elevations: [0.5], wind: Self.vortex(30_000, -15_000), dbz: { _, _ in dbz }, reflectivity: false)
            let surveillance = Self.volume(elevations: [0.5], wind: Self.vortex(30_000, -15_000), dbz: { _, _ in dbz })
            var sweep = surveillance.sweeps[0]
            sweep.moments[.dealiasedVelocity] = nil
            let volume = Synthetic.volume([doppler.sweeps[0], sweep])
            let frame = RotationTrack.compute(volume: volume, grid: Self.grid)
            #expect(frame.sweeps.count == 1 && frame.sweeps[0].maskSweep == 1, "\(frame.sweeps)")
            #expect(frame.layer(.low)!.coverage(at: Self.point(30_000, -15_000)) == expected)
            #expect(frame.notes.isEmpty)
        }
        // No reflectivity anywhere: no mask on that sweep, and the frame says so.
        let bare = RotationTrack.compute(volume: Self.volume(elevations: [0.5], wind: Self.vortex(30_000, -15_000), reflectivity: false),
                                         grid: Self.grid)
        #expect(bare.sweeps[0].maskSweep == nil && bare.notes.contains { $0.contains("mask not applied") })
        #expect(bare.layer(.low)!.cyclonic[Self.point(30_000, -15_000)] > 7.5)
    }

    /// One elevation scanned twice: within the reach of the scan with the higher Nyquist velocity (40 km) the other
    /// one (here twice as strong a vortex at 34 km) is not used; beyond it, it is (a vortex at 49 km). With equal
    /// Nyquist velocities both count.
    @Test func higherNyquistScanReplacesItsTwin() throws {
        let doppler = Self.volume(elevations: [0.5], reach: 40_000, nyquist: 48, wind: Self.vortex(30_000, -15_000))
        let strong = Self.vortex(30_000, -15_000, vmax: 40), far = Self.vortex(45_000, -20_000)
        for nyquist in [8.0, 48] {
            let long = Self.volume(elevations: [0.5], reach: 60_000, nyquist: nyquist,
                                   wind: { x, y, h in (x * x + y * y).squareRoot() < 40_000 ? strong(x, y, h) : far(x, y, h) })
            let frame = RotationTrack.compute(volume: Synthetic.volume([doppler.sweeps[0], long.sweeps[0]]), grid: Self.grid)
            let low = try #require(frame.layer(.low))
            let near = low.cyclonic[Self.point(30_000, -15_000)], beyond = low.cyclonic[Self.point(45_000, -20_000)]
            print(String(format: "[rotation] twin scans NI 48 and %.0f: %.2f at 34 km, %.2f at 49 km", nyquist, near, beyond))
            #expect(beyond > 7.5, "the long-range scan counts beyond the Doppler scan's reach")
            if nyquist < 48 {
                #expect(frame.sweeps.map(\.supersededBy) == [nil, 0], "\(frame.sweeps)")
                #expect(near > 7.5 && near < 12.5, "the Doppler scan's value, not the other's")
            } else {
                #expect(frame.sweeps.allSatisfy { $0.supersededBy == nil })
                #expect(near > 15, "equal Nyquist velocities: both count")
            }
        }
    }

    // MARK: Input

    /// Raw aliased velocity is used only with a note; ASHR the volume carries counts as dealiased when the caller says so.
    @Test func rawVelocityIsNamed() throws {
        let raw = Self.volume(velocity: .vradh, nyquist: 10, wind: Self.vortex(30_000, -15_000))
        let frame = RotationTrack.compute(volume: raw, grid: Self.grid)
        #expect(!frame.dealiased && frame.sweeps.allSatisfy { $0.dealiased == false && $0.computed })
        #expect(frame.notes.contains { $0.contains("not dealiased on 4 of 4 sweeps") }, "\(frame.notes)")
        var track = RotationTrack.Accumulation(grid: Self.grid, site: raw.site, layer: .low)
        track.add(frame)
        #expect(track.notDealiasedFrames == 1)

        // ASHR carried by the volume (as the app's analysis adds it), with the caller's word that it is dealiased.
        var carried = Self.volume(wind: Self.vortex(30_000, -15_000))
        for i in carried.sweeps.indices {
            carried.sweeps[i].moments[.azimuthalShear] = try LLSDShear.compute(sweep: carried.sweeps[i]).azimuthalShear
        }
        var o = RotationTrack.Options()
        o.shear = nil
        let known = Dictionary(uniqueKeysWithValues: carried.sweeps.indices.map { ($0, true) })
        let given = RotationTrack.compute(volume: carried, grid: Self.grid, options: o, dealiased: known)
        #expect(given.dealiased && given.notes.isEmpty && given.sweeps.allSatisfy { !$0.computed })
        #expect(given.layer(.low)!.cyclonic[Self.point(30_000, -15_000)] > 7.5)
        // Without velocity at all the layers are not sampled, and the frame says why.
        var none = carried
        for i in none.sweeps.indices { none.sweeps[i].moments = [.dbzh: none.sweeps[i].moments[.dbzh]!] }
        let empty = RotationTrack.compute(volume: none, grid: Self.grid)
        #expect(empty.sweeps.isEmpty && empty.notes == ["no sweep carries velocity: the layers are not sampled"])
        #expect(empty.layers.allSatisfy { $0.coverage.allSatisfy { $0 == 0 } })
    }

    // MARK: Accumulation

    /// Of equal values the earlier time stays; frames on concentric grids of another size are added at their offset;
    /// a misaligned grid or another radar is left out and named.
    @Test func accumulationRules() throws {
        let site = Synthetic.site
        func frame(_ grid: GroundGrid, value: Float, minute: Double, site: RadarSite = Synthetic.site) -> RotationTrack.Frame {
            let n = grid.count
            let layer = RotationTrack.LayerGrid(layer: .low, cyclonic: [Float](repeating: value, count: n),
                                                anticyclonic: [Float](repeating: -value, count: n), coverage: [UInt8](repeating: 2, count: n))
            return RotationTrack.Frame(grid: grid, site: site, time: Synthetic.time.addingTimeInterval(60 * minute), layers: [layer],
                                       sweeps: [], reflectivityMask: 20, notes: [])
        }
        let big = GroundGrid(spacing: 1000, halfExtent: 10_000), small = GroundGrid(spacing: 1000, halfExtent: 5000)
        var track = RotationTrack.Accumulation(grid: big, site: site, layer: .low)
        let added = [track.add(frame(big, value: 4, minute: 0)), track.add(frame(big, value: 4, minute: 5))]
        #expect(added == [true, true])
        #expect(track.time(.cyclonic, at: 0) == Synthetic.time, "a tie keeps the earlier time")
        let smaller = track.add(frame(small, value: 6, minute: 10))
        #expect(smaller)
        let centre = big.index(x: 500, y: 500)!, corner = 0
        #expect(track.cyclonic[centre] == 6 && track.time(.cyclonic, at: centre) == Synthetic.time.addingTimeInterval(600))
        #expect(track.cyclonic[corner] == 4 && track.sampledFrames[corner] == 2 && track.sampledFrames[centre] == 3)
        #expect(track.anticyclonic[centre] == -6)
        let shifted = GroundGrid(spacing: 1000, nx: 4, ny: 4, originX: 250, originY: 0)
        var far = site
        far.latitude += 0.05
        let refused = [track.add(frame(shifted, value: 9, minute: 15)), track.add(frame(big, value: 9, minute: 20, site: far))]
        #expect(refused == [false, false])
        #expect(track.leftOut.map(\.reason) == ["a grid not aligned", "the radar 5.6 km away"])
        #expect(track.times.count == 3 && track.peak(.cyclonic)?.value == 6)
        // The order of adding does not matter: the same values and times backwards.
        var backwards = RotationTrack.Accumulation(grid: big, site: site, layer: .low)
        for f in [frame(small, value: 6, minute: 10), frame(big, value: 4, minute: 5), frame(big, value: 4, minute: 0)] { backwards.add(f) }
        #expect(backwards.cyclonic == track.cyclonic && backwards.sampledFrames == track.sampledFrames)
        #expect((0..<big.count).allSatisfy { backwards.time(.cyclonic, at: $0) == track.time(.cyclonic, at: $0) })
        #expect(backwards.covers(frame(small, value: 1, minute: 0)) && !RotationTrack.Accumulation(grid: small, site: site, layer: .low)
            .covers(frame(big, value: 1, minute: 0)))
    }
}
