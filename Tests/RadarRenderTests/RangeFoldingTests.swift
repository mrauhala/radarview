import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// NEXRAD Level II: range-folded gates are a state of their own (drawn purple, never a value at the bottom of
/// the scale), left out of layers and 3D bricks; split cuts and SAILS repeats of one elevation collapse to the
/// preferred sweep; ICAO ids are shown in capitals.
@Suite(.serialized) struct RangeFoldingTests {
    static let folded = MomentEncoding.nexradRangeFoldedCode

    /// Marks every moment of the volume as having the range-folded state.
    static func withFoldedState(_ volume: RadarVolume) -> RadarVolume {
        var v = volume
        for s in v.sweeps.indices {
            for q in Array(v.sweeps[s].moments.keys) { v.sweeps[s].moments[q]?.encoding.rangeFoldedCode = folded }
        }
        return v
    }

    /// The value whose code is the range-folded code under VolumeSynthetic's default encoding.
    static let foldedValue = -327.68 + 0.01

    // MARK: PPI

    @Test func ppiShowsRangeFoldedGatesAsTheirOwnState() throws {
        // Rays 40–79 beyond 20 km are range folded; no other gate uses the code.
        let plane = Synthetic.plane(rays: 360, bins: 400) { r, b in
            (40..<80).contains(r) && b >= 80 ? Self.folded : max(2, Synthetic.code(ray: r, bin: b))
        }
        var moment = Synthetic.moment(.dbzh, plane: plane)
        moment.encoding.rangeFoldedCode = Self.folded
        let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 400, rangeStep: 250, moments: [.dbzh: moment])])
        let r = try PPIRenderTests.compare(volume, camera: PPIRenderTests.cameraOnRadar(volume, metresPerPixel: 250),
                                           width: 480, height: 480, tolerance: 1)
        #expect(r.mismatches.isEmpty, "\(r)")
        #expect((r.statesSeen[.rangeFolded] ?? 0) > 5_000, "\(r.statesSeen)")
        #expect((r.statesSeen[.value] ?? 0) > 50_000)

        // The probe says so; the value is never read.
        let gpu = try GPUVolume.upload(volume, context: try #require(PPIRenderTests.context))
        let point = Sphere.destination(from: GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude),
                                       bearing: 60, distance: 40_000)
        let sample = try #require(PolarSampler.sample(volume: volume, sweepIndex: 0, lut: gpu.sweeps[0].lut, at: point, primary: .dbzh))
        #expect(sample.state == .rangeFolded)
        #expect(sample.values.first?.value == nil)
    }

    // MARK: Volume views

    /// FMI-like layouts with a range-folded wedge (azimuth 40–80°, beyond 30 km) in the lower sweeps.
    static let foldedFixture: (volume: RadarVolume, gpu: GPUVolume, sampler: VolumeSampler)? = {
        let raw = VolumeSynthetic.volume(field: { g in
            if g.azimuth >= 40, g.azimuth < 80, g.groundDistance > 30_000, g.elevation < 2 { return foldedValue }
            return g.height < 8_000 ? 30 - g.height / 1_000 : nil
        })
        let volume = withFoldedState(raw)
        guard let gpu = try? VolumeSynthetic.gpu(volume), let sampler = try? VolumeSynthetic.sampler(gpu) else { return nil }
        return (volume, gpu, sampler)
    }()

    @Test func sectionsShowRangeFoldedGatesLikeTheReference() throws {
        let f = try #require(Self.foldedFixture)
        #expect(f.sampler.table.rangeFoldedCode == Self.folded)
        let renderer = try VolumeSynthetic.renderer()
        let site = VolumeSynthetic.sitePoint
        let section = try #require(VolumeSection(path: [site, Sphere.destination(from: site, bearing: 60.25, distance: 150_000)]))
        let width = 400, height = 200
        let view = SectionView(section: section, rect: CGRect(x: 0, y: 0, width: width, height: height), altitudeRange: 0...8_000)
        for mode in [VolumeSamplingMode.nearest, .interpolated] {
            let options = SectionOptions(mode: mode)
            let pixels = try renderer.debugSection(view, options: options, sampler: f.sampler, width: width, height: height)
            var result = VolumeComparison()
            for y in 0..<height {
                for x in 0..<width {
                    let (cpu, skip) = VolumeGPUTests.cpuSection(view, options: options, reference: f.sampler.reference, x: x, y: y)
                    if skip { result.skipped += 1; continue }
                    result.compare(gpu: pixels[y * width + x], cpu: cpu, tolerance: 0.01, label: "(\(x),\(y)) \(mode)")
                }
            }
            #expect(result.mismatches.isEmpty, "\(result)")
            #expect((result.states[.rangeFolded] ?? 0) > 1_000, "\(mode): \(result.states)")
            // A folded gate is never a value at the bottom of the scale.
            #expect(!pixels.contains { $0.y.rounded() == 1 && $0.x < -300 })
        }
    }

    @Test func layersAndBricksLeaveRangeFoldedGatesOut() throws {
        let f = try #require(Self.foldedFixture)
        // CPU: a layer accumulator turns the state into nodata.
        var accumulator = Accumulator(op: .max)
        accumulator.add(state: .rangeFolded, value: nil, entry: 0)
        #expect(accumulator.result(table: f.sampler.table).state == .nodata)

        // GPU layer maximum over the wedge: values from the sweeps above, never the folded state, never −327 dBZ.
        let renderer = try VolumeSynthetic.renderer()
        let camera = Camera(centre: Sphere.destination(from: VolumeSynthetic.sitePoint, bearing: 60, distance: 60_000),
                            metresPerPixel: 250)
        let layer = try renderer.debugPlan(.layer(bottom: 0, top: 6_000, operator: .max), sampler: f.sampler, camera: camera,
                                           width: 200, height: 200)
        #expect(!layer.contains { Int($0.y.rounded()) == Int(VolumeSampleState.rangeFolded.rawValue) })
        #expect(!layer.contains { $0.y.rounded() == 1 && $0.x < -300 })
        // The CAPPI at 1 km (inside the folded sweeps) does show it.
        let cappi = try renderer.debugPlan(.cappi(altitude: 1_000, mode: .nearest, pseudoFill: false), sampler: f.sampler,
                                           camera: camera, width: 200, height: 200)
        #expect(cappi.filter { Int($0.y.rounded()) == Int(VolumeSampleState.rangeFolded.rawValue) }.count > 500)

        // 3D brick over the wedge: nodata voxels, no value at the bottom of the coding.
        let r3 = try Volume3DTesting.renderer()
        let centre = SIMD2(60_000 * sin(60.0 * .pi / 180), 60_000 * cos(60.0 * .pi / 180))
        let brick = try Volume3DTesting.brick(f.sampler, gpu: f.gpu, region: VolumeRegion(centre: centre, halfSize: 15_000, bottom: 0, top: 6_000),
                                              dims: SIMD3(64, 64, 32), sampling: .nearest, renderer: r3)
        let codes = try Volume3DTesting.codes(brick, context: r3.context)
        #expect(codes.count { $0 == BrickCode.nodata } > 1_000)
        #expect(!codes.contains(BrickCode.firstValue))
    }

    // MARK: NEXRAD sweeps

    /// KTLX-like: surveillance (460 km) and Doppler (300 km) cuts at 0.5° and 0.9°, then a SAILS repeat of 0.5°.
    static func splitCutVolume() -> RadarVolume {
        func sweep(_ elevation: Double, bins: Int, velocity: Bool, seconds: Double, supplemental: String? = nil) -> Sweep {
            var moments: [Quantity: Moment] = [.dbzh: Synthetic.moment(.dbzh, plane: Synthetic.plane(rays: 360, bins: bins) { _, _ in 3000 })]
            if velocity { moments[.vradh] = Synthetic.moment(.vradh, plane: Synthetic.plane(rays: 360, bins: bins) { _, _ in 3000 }) }
            var s = Synthetic.sweep(rays: 360, bins: bins, rangeStep: 250, elevation: elevation, moments: moments,
                                    nyquist: velocity ? 26.1 : 8.3)
            s.startTime = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
            if let supplemental { s.attributes["supplemental"] = supplemental }
            return s
        }
        var volume = Synthetic.volume([
            sweep(0.4834, bins: 1840, velocity: false, seconds: 0),
            sweep(0.4834, bins: 1200, velocity: true, seconds: 20),
            sweep(0.8789, bins: 1840, velocity: false, seconds: 40),
            sweep(0.8789, bins: 1200, velocity: true, seconds: 60),
            sweep(0.4834, bins: 1840, velocity: false, seconds: 80, supplemental: "SAILS 1"),
            sweep(0.4834, bins: 1200, velocity: true, seconds: 100, supplemental: "SAILS 1"),
        ], site: RadarSite(id: "ktlx", name: "Oklahoma City, OK", latitude: 35.333, longitude: -97.278, height: 384))
        volume.attributes["messageFormat"] = "31"
        return volume
    }

    @Test func nexradDuplicatesCollapseToThePreferredSweep() throws {
        let volume = Self.splitCutVolume()
        #expect(volume.isNEXRAD)
        #expect(volume.shownSiteID == "KTLX")
        // Reflectivity: the surveillance cut, newest repeat; velocity: the Doppler cut, newest repeat.
        #expect(SweepMatching.ppiOrder(volume, quantity: .dbzh) == [4, 2])
        #expect(SweepMatching.ppiOrder(volume, quantity: .vradh) == [5, 3])
        #expect(SweepMatching.allPPISweeps(volume, quantity: .dbzh).count == 6)
        #expect(SweepMatching.match(in: volume, quantity: .dbzh, like: nil) == 4)
        #expect(SweepMatching.match(in: volume, quantity: .vradh, like: volume.sweeps[2]) == 3)
        #expect(SweepMatching.match(in: volume, quantity: .dbzh, like: volume.sweeps[1]) == 4)
        // Volume views: of equal sweeps at one elevation, the newest first.
        let table = VolumeSweepTable(volume: volume, quantity: .dbzh)
        #expect(table.entries.first?.sweepIndex == 4)
        // ODIM volumes keep every duplicate as a step, in file order.
        var odim = volume
        odim.attributes["messageFormat"] = nil
        #expect(SweepMatching.ppiOrder(odim, quantity: .dbzh) == [0, 1, 4, 5, 2, 3])
        #expect(odim.shownSiteID == "ktlx")
    }

    /// The volume views order duplicated elevations like RadarCore's `ElevationGroups` (column products, cells,
    /// QVP): newest first only in a group holding a supplemental (SAILS/MRLE) cut, whoever made the file;
    /// otherwise file order, NEXRAD or not.
    @Test func duplicateElevationsFollowTheProductsRule() {
        let volume = Self.splitCutVolume()
        func order(_ v: RadarVolume, _ q: Quantity = .dbzh) -> [Int] {
            VolumeSweepTable(volume: v, quantity: q).entries.filter { $0.group == 0 }.map(\.sweepIndex)
        }
        // Equal gates: the longer (surveillance) cuts first, the newest of each first.
        #expect(order(volume) == [4, 0, 5, 1])
        #expect(order(volume, .vradh) == [5, 1])
        // A NEXRAD volume without SAILS repeats: equal cuts in file order (no time tie-break).
        var plain = volume
        for i in plain.sweeps.indices { plain.sweeps[i].attributes["supplemental"] = nil }
        #expect(order(plain) == [0, 4, 1, 5])
        // Supplemental cuts without start times: the later file position wins.
        var untimed = volume
        for i in untimed.sweeps.indices { untimed.sweeps[i].startTime = nil }
        #expect(order(untimed) == [4, 0, 5, 1])
        // Not NEXRAD (no message format) but marked supplemental: the same rule.
        var odim = volume
        odim.attributes["messageFormat"] = nil
        #expect(order(odim) == [4, 0, 5, 1])
    }
}
