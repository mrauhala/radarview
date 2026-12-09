import Foundation
import RadarCore
import Testing

/// Products on real volumes: the FMI scan strategy, the three convective cases and every provider's PVOL.
@Suite("Products: real volumes")
struct ProductsRealDataTests {
    @Test(.enabled(if: ProductFixtures.hasFivih, ProductFixtures.missing))
    func fmiLowPRFAgreesWithTheDopplerSweep() throws {
        let volume = try ODIMReader.read(url: ProductFixtures.fivih, quantities: [.vradh])
        let result = VelocityDealiaser.dealias(volume: volume)
        // 0.7° low-PRF (NI 7.6, 500 m) against 0.7° Doppler (NI 32, 250 m) at co-located gates.
        let sweeps = volume.sweeps
        let lowIndex = try #require(sweeps.indices.first {
            abs(sweeps[$0].elevation - 0.7) < 0.05 && (sweeps[$0].nyquistVelocity ?? 99) < 10 })
        let highIndex = try #require(sweeps.indices.first {
            abs(sweeps[$0].elevation - 0.7) < 0.05 && (sweeps[$0].nyquistVelocity ?? 0) > 25 })
        let low = try #require(result.sweeps[lowIndex]?.velocity), high = try #require(result.sweeps[highIndex]?.velocity)
        let gl = SweepGeometry(sweeps[lowIndex]), gh = SweepGeometry(sweeps[highIndex])
        var n = 0, ok = 0
        for ray in 0..<gl.rays {
            for bin in 0..<gl.bins {
                guard let a = low.encoding.value(low.plane[ray, bin]),
                      let hr = gh.ray(azimuth: gl.azimuthCenter[ray]), let hb = gh.bin(slantRange: gl.rangeCenter(bin: bin)),
                      let b = high.encoding.value(high.plane[hr, hb]) else { continue }
                n += 1
                if abs(a - b) < 7.6 { ok += 1 }
            }
        }
        #expect(n > 10_000)
        #expect(Double(ok) / Double(n) > 0.97)
        // Every low-PRF sweep found a coincident high-NI reference except the 0.3° one.
        #expect(result.sweeps.compactMap { $0 }.contains { $0.statistics.refinedAgainstReference })
    }

    /// Paula, 22 Jun 2021 14:00 UTC, Utajärvi: the bow echo.
    @Test(.enabled(if: ProductFixtures.hasPaula, ProductFixtures.missing))
    func paulaBowEcho() throws {
        let volume = try ODIMReader.read(url: ProductFixtures.paula)
        var options = CellSegmentation.Options()
        options.threshold = 40
        options.freezingLevel = 3000
        let cells = try CellSegmentation(volume: volume, options: options).segment()
        let line = try #require(cells.first)
        #expect(line.maxReflectivity > 58 && line.volume > 3000)
        #expect((line.echoTops[45] ?? 0) > 8000 && line.vil > 15)
        #expect((line.dualPolarisation?.maxKDP ?? 0) > 5 && (line.dualPolarisation?.minRHOHV ?? 1) < 0.8)
        // The provider's VRADDH (raw + ~1 m/s, never unfolded) must not feed the VAD.
        let lowest = try #require(volume.sweeps.first { $0.moments[.dealiasedVelocity] != nil && ($0.nyquistVelocity ?? 99) < 10 })
        #expect(VelocityInput.choose(lowest)?.rejectedProviderField == true)
        let vad = VADProfiler.profile(volume: volume)
        let level = try #require(vad.levels.min { abs($0.height - 1100) < abs($1.height - 1100) })
        #expect(abs(level.height - 1100) < 300)
        #expect(level.wind.speed > 17 && level.wind.speed < 27, "\(level.wind)")
        #expect(level.wind.directionFrom > 235 && level.wind.directionFrom < 280, "\(level.wind)")
    }

    /// Ahti, 21 Jun 2021, Utajärvi: the hook-echo cell passing Oulu around 11:40 UTC (3–4 cm hail).
    @Test(.enabled(if: ProductFixtures.hasAhti, ProductFixtures.missing))
    func ahtiHookCell() throws {
        let urls = ProductFixtures.all("fmi-ahti-2021").filter {
            let name = $0.lastPathComponent
            return name >= "202106211100" && name < "202106211205"
        }
        let volumes = try urls.map { try ODIMReader.read(url: $0) }
        var options = CellSegmentation.Options()
        options.threshold = 40
        options.freezingLevel = 3000
        let (cells, result) = try CellTracker.segmentAndTrack(volumes: volumes, segmentation: options)
        let oulu = LatLon(latitude: 65.01, longitude: 25.47)
        let track = try #require(result.tracks.filter { t in
            t.points.contains { oulu.distanceAndAzimuth(to: $0.centroid.position).0 < 12_000 }
        }.max { $0.points.count < $1.points.count })
        #expect(track.points.count >= 10)
        let motion = try #require(track.points.last { $0.motion != nil }?.motion)
        #expect(motion.speed > 10 && motion.speed < 25)
        #expect(motion.heading > 20 && motion.heading < 90)
        // Hail signature in the core: large ZDR and KDP, depressed RHOHV, 45 dBZ well above the freezing level.
        let p = try #require(track.points.first { abs($0.time.timeIntervalSince(utc(2021, 6, 21, 11, 40))) < 150 })
        let dp = try #require(p.dualPolarisation)
        #expect(p.maxReflectivity > 58 && (p.probabilityOfHail ?? 0) > 0.9)
        #expect((dp.maxZDR ?? 0) > 4 && (dp.maxKDP ?? 0) > 5 && (dp.minRHOHV ?? 1) < 0.85)
        // Low-level rotation on the hook cell: low-PRF sweep, dealiased against the coincident Doppler sweep.
        let volume = volumes[p.frame]
        let dealiased = VelocityDealiaser.dealias(volume: volume)
        let applied = dealiased.applied(to: volume)
        let cell = cells[p.frame][p.cellIndex]
        let candidates = applied.sweeps.indices.filter {
            applied.sweeps[$0].elevation < 1.6 && applied.sweeps[$0].moments[.dealiasedVelocity] != nil
                && dealiased.sweeps[$0]?.statistics.refinedAgainstReference == true
        }
        #expect(!candidates.isEmpty)
        var caliper = CoupletCaliper.Options()
        caliper.searchRadius = 6000
        let vrot = candidates.compactMap {
            CoupletCaliper.find(volume: applied, sweepIndex: $0, centre: cell.maxLocation.position, options: caliper)
        }.filter { $0.sense == .cyclonic }.map(\.rotationalVelocity).max() ?? 0
        #expect(vrot > 10 && vrot < 30, "Vrot \(vrot)")
    }

    /// 28 Jun 2009 Kuopio supercell: four volume types; compare like with like.
    @Test(.enabled(if: ProductFixtures.hasSupercell, ProductFixtures.missing))
    func kuopioSupercellLikeWithLike() throws {
        let urls = ProductFixtures.all("fmi-supercell-2009").filter {
            let name = $0.lastPathComponent
            return name >= "200906281430" && name < "200906281600"
        }
        let volumes = try urls.map { try ODIMReader.read(url: $0, quantities: [.dbzh]) }
        #expect(Set(volumes.map(\.sweeps.count)).count >= 3)
        var options = CellSegmentation.Options()
        options.freezingLevel = 3000
        let (_, result) = try CellTracker.segmentAndTrack(volumes: volumes, segmentation: options, likeWithLike: true)
        let track = try #require(result.tracks.max { $0.points.count < $1.points.count })
        #expect(track.points.count >= 12)
        #expect(Set(track.points.map(\.scanElevations.count)).count == 1)       // the same five sweeps everywhere
        let motion = try #require(track.motion)
        #expect(motion.speed > 7 && motion.speed < 16 && motion.heading > 140 && motion.heading < 210, "\(motion)")
        // Core collapse: the height of the maximum reflectivity drops between ≈15:05 and 15:25.
        let early = track.points.filter { $0.time < utc(2009, 6, 28, 15, 6) }.map(\.maxLocation.height).max() ?? 0
        let late = track.points.filter { $0.time > utc(2009, 6, 28, 15, 20) && $0.time < utc(2009, 6, 28, 15, 50) }
            .map(\.maxLocation.height).min() ?? .infinity
        #expect(early > 3000 && late < 2000, "max-Z height \(early) → \(late)")
    }

    static let providerVolumes: [URL] = {
        var urls: [URL] = []
        for provider in ["dmi", "smhi", "fmi"] { urls += ProductFixtures.all(provider).prefix(2) }
        urls += ProductFixtures.all("ord").filter { $0.lastPathComponent.contains("_PVOL_") }
        return urls
    }()

    /// The whole chain on every provider's volumes: no crash, finite outputs, sentinels respected.
    @Test(arguments: ProductsRealDataTests.providerVolumes)
    func allProductsOnEveryProvider(_ url: URL) throws {
        let volume = try ODIMReader.read(url: url)
        let name = url.lastPathComponent
        let dealiased = VelocityDealiaser.dealias(volume: volume)
        let applied = dealiased.applied(to: volume)
        for (index, sweep) in dealiased.sweeps.enumerated() {
            guard let sweep else { continue }
            let raw = try #require(VelocityInput.choose(volume.sweeps[index])?.quantity)
            let input = try #require(volume.sweeps[index].moments[raw])
            // Dealiasing never invents or drops gates.
            for g in stride(from: 0, to: input.plane.count, by: 13) {
                #expect((input.encoding.value(input.plane.samples[g]) == nil)
                        == (sweep.velocity.encoding.value(sweep.velocity.plane.samples[g]) == nil), "\(name) sweep \(index)")
            }
        }
        let vad = VADProfiler.profile(volume: applied)
        #expect(vad.levels.allSatisfy { $0.wind.u.isFinite && $0.wind.v.isFinite && $0.wind.speed < 100 }, "\(name)")
        if let velocity = applied.sweeps.firstIndex(where: { VelocityInput.choose($0) != nil }) {
            let shear = try LLSDShear.compute(sweep: applied.sweeps[velocity])
            let srv = try StormRelativeVelocity.compute(sweep: applied.sweeps[velocity], motion: WindVector(u: 5, v: 5))
            #expect(shear.azimuthalShear.plane.count == applied.sweeps[velocity].rayCount * applied.sweeps[velocity].binCount)
            #expect(srv.plane.count == shear.azimuthalShear.plane.count)
        }
        guard ElevationGroups(volume: volume, quantity: .dbzh).groups.count >= 1 else { return }
        let grid = GroundGrid(spacing: 2000, halfExtent: 200_000)
        var columnOptions = ColumnProducts.Options()
        columnOptions.freezingLevel = 2000
        let column = try ColumnProducts.compute(volume: volume, grid: grid, options: columnOptions)
        #expect(column.vil.allSatisfy { $0.isNaN || ($0 >= 0 && $0 < 200) }, "\(name)")
        // SMHI Ängelholm 19:45 has a one-ray, 57 dBZ point target at 85 km slant range on the 40° sweep (55 km
        // altitude): the echo-top guards (±1-gate support, 20 km ceiling) keep it out, as on the GPU.
        #expect(column.echoTops.allSatisfy { $0.top.allSatisfy { $0.isNaN || ($0 > -500 && $0 <= 20_000) } }, "\(name)")
        let cells = try CellSegmentation(volume: volume).segment()
        #expect(cells.allSatisfy { $0.volume > 0 && $0.maxReflectivity >= 35 && $0.gateCount > 0 }, "\(name)")
        _ = QualityControl.sunContaminatedRays(volume: volume)
        if volume.sweeps.contains(where: { $0.moments[.zdr] != nil }) {
            #expect(try QualityControl.histogram(volume: volume).total > 0, "\(name)")
        }
        do {
            let qvp = try QuasiVerticalProfile.compute(volume: volume)
            #expect(qvp.heights.count == qvp.groundRanges.count, "\(name)")
        } catch is ProductError {
            // No sweep with enough valid reflectivity: an expected outcome, not a failure.
        }
    }
}
