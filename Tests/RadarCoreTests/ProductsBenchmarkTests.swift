import Foundation
import RadarCore
import Testing

/// Wall time of the analysis products on real FMI volumes. Prints, does not assert targets. Release only:
///   swift test -c release --scratch-path .build-prod --filter ProductsBenchmarks
@Suite("ProductsBenchmarks", .serialized, .tags(.benchmark),
       .enabled(if: ProductFixtures.release, "product benchmarks run in release builds only"),
       .enabled(if: ProductFixtures.hasPaula, ProductFixtures.missing))
struct ProductsBenchmarks {
    @Test func velocityProducts() throws {
        for (label, url) in [("fivih 2026 (13 sweeps)", ProductFixtures.fivih), ("Paula fiuta 14:00", ProductFixtures.paula),
                             ("Ahti fiuta 11:40", ProductFixtures.ahti)]
            where FileManager.default.fileExists(atPath: url.path) {
            let volume = try ODIMReader.read(url: url)
            let dealiased = productBenchmark("dealias volume, \(label)", runs: 5) { VelocityDealiaser.dealias(volume: volume) }
            let applied = dealiased.applied(to: volume)
            productBenchmark("VAD incl. dealiasing, \(label)", runs: 5) { VADProfiler.profile(volume: volume) }
            productBenchmark("VAD on dealiased volume, \(label)") { VADProfiler.profile(volume: applied) }
            guard let lowest = applied.sweeps.indices.filter({ applied.sweeps[$0].moments[.dealiasedVelocity] != nil })
                .min(by: { applied.sweeps[$0].elevation < applied.sweeps[$1].elevation }) else { continue }
            let sweep = applied.sweeps[lowest]
            let size = "\(sweep.rayCount)×\(sweep.binCount)"
            try productBenchmark("LLSD shear \(size), \(label)") { try LLSDShear.compute(sweep: sweep) }
            try productBenchmark("SRV \(size), \(label)") {
                try StormRelativeVelocity.compute(sweep: sweep, motion: WindVector(u: 15, v: 8))
            }
            let site = LatLon(volume.site)
            productBenchmark("couplet find (4 km), \(label)") {
                CoupletCaliper.find(volume: applied, sweepIndex: lowest, centre: site.destination(azimuth: 45, distance: 50_000))
            }
        }
    }

    @Test func singleSweep720x2000() throws {
        let truth = Synthetic.radial(Synthetic.rankine(cx: 30_000, cy: 30_000, radius: 2000, vmax: 25,
                                                       background: WindVector(speed: 15, directionFrom: 230)))
        let v = Synthetic.moment(.vradh, rays: 720, bins: 2000, rangeStep: 125, elevation: 0.5) { a, r, e in
            truth(a, r, e).map { Synthetic.fold($0, nyquist: 12) }
        }
        var sweep = Synthetic.sweep(elevation: 0.5, rays: 720, bins: 2000, rangeStep: 125, nyquist: 12, moments: [.vradh: v])
        sweep.azimuthStart = (0..<720).map { Float($0) / 2 }
        sweep.azimuthStop = (0..<720).map { Float($0 + 1) / 2 }
        let result = try productBenchmark("dealias single sweep 720×2000 (synthetic)", runs: 3) {
            try VelocityDealiaser.dealias(sweep: sweep)
        }
        let (fraction, _) = Synthetic.agreement(result.velocity, truth: truth, elevation: 0.5, rangeStep: 125, tolerance: 3)
        #expect(fraction > 0.99)
        try productBenchmark("LLSD shear 720×2000 (synthetic)", runs: 3) {
            try LLSDShear.compute(sweep: sweep, options: { var o = LLSDShear.Options(); o.velocityQuantity = .vradh; return o }())
        }
    }

    @Test func columnAndCells() throws {
        let volume = try ODIMReader.read(url: ProductFixtures.paula)
        let grid = GroundGrid(spacing: 1000, halfExtent: 250_000)
        var options = ColumnProducts.Options()
        options.echoTopThresholds = [18, 30, 45, 50]
        options.freezingLevel = 3000
        let plan = try productBenchmark("column plan 500×500 km at 1 km, 13 sweeps") { try ColumnPlan(volume: volume, grid: grid) }
        productBenchmark("column evaluate 500×500 (4 tops, VIL, VILD, max, POH)") { plan.evaluate(volume: volume, options: options) }
        var cellOptions = CellSegmentation.Options()
        cellOptions.threshold = 40
        cellOptions.freezingLevel = 3000
        let segmentation = try productBenchmark("cell segmentation: prepare, Paula") {
            try CellSegmentation(volume: volume, options: cellOptions)
        }
        let cells = productBenchmark("cell segmentation: segment at 40 dBZ, Paula") { segmentation.segment() }
        if let first = cells.first {
            productBenchmark("cell grow from the largest cell's maximum") { segmentation.grow(seed: first.maxLocation.position) }
        }
        try productBenchmark("TH − DBZH, all sweeps") {
            try volume.sweeps.filter { $0.moments[.th] != nil && $0.moments[.dbzh] != nil }
                .map { try QualityControl.clutterRemoved(sweep: $0) }
        }
        try productBenchmark("Z–ZDR histogram, whole volume") { try QualityControl.histogram(volume: volume) }
        productBenchmark("sun-contaminated rays") { QualityControl.sunContaminatedRays(volume: volume) }
        try productBenchmark("QVP") { try QuasiVerticalProfile.compute(volume: volume) }
    }

    @Test(.enabled(if: !ProductFixtures.all("fmi-ahti-2021").isEmpty, ProductFixtures.missing))
    func trackingThirtySevenVolumes() throws {
        let volumes = try ProductFixtures.all("fmi-ahti-2021").map { try ODIMReader.read(url: $0, quantities: [.dbzh, .zdr, .kdp, .rhohv]) }
        var options = CellSegmentation.Options()
        options.threshold = 40
        let (cells, _) = try productBenchmark("segment + track \(volumes.count) Ahti volumes", runs: 3) {
            try CellTracker.segmentAndTrack(volumes: volumes, segmentation: options)
        }
        productBenchmark("track only, \(volumes.count) frames") { CellTracker.track(frames: cells) }
        productBenchmark("QVP time–height, \(volumes.count) volumes", runs: 3) {
            QuasiVerticalProfile.timeHeight(volumes: volumes)
        }
    }
}
