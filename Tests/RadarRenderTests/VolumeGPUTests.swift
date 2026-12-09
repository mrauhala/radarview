import CoreGraphics
import Foundation
import RadarModel
import simd
import Testing
@testable import RadarRender

/// GPU views vs the double-precision CPU reference, pixel by pixel; pixels within `tolerance` metres of a
/// decision boundary (beam edges, sweep midpoints, gate and ray edges, range bands) are skipped.
@Suite(.serialized) struct VolumeGPUTests {
    static let tolerance = 1.0

    /// Tilted plane in height and east, undetect where weak, nodata in a sector: exercises every state.
    static func tilted(_ g: VolumeSynthetic.GateCentre) -> Double? {
        if g.azimuth > 200 && g.azimuth < 212 { return .nan }
        let v = 8 + 0.08 * g.east / 1000 + 4 * g.height / 1000
        return v < 10 ? nil : v
    }

    static let fixture: (volume: RadarVolume, gpu: GPUVolume, sampler: VolumeSampler)? = {
        let volume = VolumeSynthetic.volume(field: tilted)
        guard let gpu = try? VolumeSynthetic.gpu(volume), let sampler = try? VolumeSynthetic.sampler(gpu) else { return nil }
        return (volume, gpu, sampler)
    }()

    static func path() -> VolumeSection {
        let site = VolumeSynthetic.sitePoint
        return VolumeSection(path: [Sphere.destination(from: site, bearing: 250, distance: 120_000),
                                    Sphere.destination(from: site, bearing: 100, distance: 12_000),
                                    Sphere.destination(from: site, bearing: 150, distance: 215_000)])!
    }

    // MARK: CPU mirrors of the views

    /// The CPU sample of a section pixel and whether it is too close to a boundary to compare. A thick slab is
    /// evaluated at the centre of the pixel's 2×2 block (as the shader resolves it), or at the pixel's own centre
    /// per pixel.
    static func cpuSection(_ view: SectionView, options: SectionOptions, reference: VolumeSamplerReference,
                           x: Int, y: Int) -> (sample: VolumeSample, skip: Bool) {
        let slab = options.slab.flatMap { $0.halfWidth > 0 ? $0 : nil }
        let position = slab == nil || slab?.perPixel == true ? SIMD2(Double(x) + 0.5, Double(y) + 0.5)
            : SIMD2(Double(x & ~1) + 1, Double(y & ~1) + 1)
        let (d, altitude) = view.distanceAndAltitude(atPixel: position)
        let h = altitude - reference.table.antennaHeight
        var skip = false
        func one(_ across: Double) -> VolumeSample {
            let g = view.section.point(atDistance: d, across: across)
            let polar = PolarSampler.polar(of: g, from: reference.volume.site)
            let p = reference.point(groundDistance: polar.groundRange, azimuth: polar.azimuth, heightAboveAntenna: h)
            let m = reference.margins(p)
            let rayEdge = VolumeSynthetic.rayEdgeDistance(azimuth: polar.azimuth, groundDistance: polar.groundRange)
            if min(m.elevation, m.range, rayEdge, abs(p.groundDistance - reference.table.maxGroundReach)) < tolerance
                || p.groundDistance < 50 { skip = true }
            return p.groundDistance > reference.table.maxGroundReach ? .outside : reference.sample(p, mode: options.mode)
        }
        let centre = one(0)
        guard let slab else { return (centre, skip) }
        var accumulator = Accumulator(op: slab.operator)
        accumulator.add(state: centre.state, value: centre.value, entry: centre.entry)
        let n = slab.maxSamples
        for j in 0..<n where !(n % 2 == 1 && j == n / 2) {
            let offset = slab.halfWidth * ((2 * Double(j) + 1) / Double(n) - 1)
            let s = one(offset)
            accumulator.add(state: s.state, value: s.value, entry: s.entry)
        }
        return (accumulator.result(table: reference.table), skip)
    }

    /// Compares a debug pixel with an expectation; returns false on mismatch.
    static func matches(_ gpu: SIMD4<Float>, state: Int, value: Double?, entryCode: Int?, tolerance: Double) -> Bool {
        guard Int(gpu.y.rounded()) == state else { return false }
        if let value, abs(Double(gpu.x) - value) > tolerance { return false }
        if let entryCode, Int(gpu.z.rounded()) != entryCode { return false }
        return true
    }

    static func entryCode(_ s: VolumeSample) -> Int? {
        s.state == .value || s.state == .gap ? s.entry + 64 * (s.upperEntry + 1) : nil
    }

    // MARK: Sections

    @Test(arguments: VolumeSamplingMode.allCases)
    func sectionMatchesReference(mode: VolumeSamplingMode) throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 420, height = 220
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: width, height: height),
                               altitudeRange: 0...14_000)
        let options = SectionOptions(mode: mode)
        let pixels = try renderer.debugSection(view, options: options, sampler: f.sampler, width: width, height: height)
        var result = VolumeComparison()
        for y in 0..<height {
            for x in 0..<width {
                let (cpu, skip) = Self.cpuSection(view, options: options, reference: f.sampler.reference, x: x, y: y)
                if skip { result.skipped += 1; continue }
                result.compare(gpu: pixels[y * width + x], cpu: cpu, tolerance: mode == .interpolated ? 0.01 : 0.001,
                               label: "(\(x),\(y))")
            }
        }
        #expect(result.mismatches.isEmpty, "\(result)")
        #expect(result.checked > 70_000)
        #expect((result.states[.value] ?? 0) > 10_000)
        if mode == .beam { #expect((result.states[.gap] ?? 0) > 1_000) }
        #expect((result.states[.aboveBeams] ?? 0) > 1_000 && (result.states[.undetect] ?? 0) > 100)
    }

    /// Per-sweep gain/offset (DMI-style VRADH encodings) and a velocity field: the GPU decodes each sweep with
    /// its own encoding and never interpolates velocity (no upper entry anywhere), matching the CPU.
    @Test func perSweepEncodingAndVelocity() throws {
        let encodings = [MomentEncoding(gain: 0.5, offset: -32), MomentEncoding(gain: 0.01, offset: -327.68),
                         MomentEncoding(gain: 0.1, offset: -100)]
        let volume = VolumeSynthetic.volume(quantity: .vradh, encoding: { encodings[$0 % 3] }, field: { g in
            12 * sin(g.azimuth * .pi / 180) + g.height / 1000
        })
        let gpu = try VolumeSynthetic.gpu(volume)
        let sampler = try VolumeSynthetic.sampler(gpu, quantity: .vradh)
        #expect(!sampler.table.rules.interpolable)
        let renderer = try VolumeSynthetic.renderer()
        let width = 300, height = 150
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: width, height: height), altitudeRange: 0...9_000)
        let options = SectionOptions(mode: .interpolated)
        let pixels = try renderer.debugSection(view, options: options, sampler: sampler, width: width, height: height)
        var result = VolumeComparison()
        for y in 0..<height {
            for x in 0..<width {
                let (cpu, skip) = Self.cpuSection(view, options: options, reference: sampler.reference, x: x, y: y)
                if skip { result.skipped += 1; continue }
                result.compare(gpu: pixels[y * width + x], cpu: cpu, tolerance: 1e-3, label: "(\(x),\(y))")
            }
        }
        #expect(result.mismatches.isEmpty, "\(result)")
        #expect((result.states[.value] ?? 0) > 20_000, "\(result)")
        #expect(pixels.allSatisfy { $0.z < 64 }, "velocity must never be interpolated")
    }

    @Test(arguments: [(VolumeOperator.max, false), (.min, false), (.mean, false), (.max, true), (.mean, true)])
    func slabMatchesReference(op: VolumeOperator, perPixel: Bool) throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 300, height = 160
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: width, height: height),
                               altitudeRange: 0...10_000)
        let options = SectionOptions(mode: .nearest, slab: SectionSlab(halfWidth: 6_000, operator: op, maxSamples: 5, adaptive: false,
                                                                       perPixel: perPixel))
        let pixels = try renderer.debugSection(view, options: options, sampler: f.sampler, width: width, height: height)
        var result = VolumeComparison()
        for y in 0..<height {
            for x in 0..<width {
                let (cpu, skip) = Self.cpuSection(view, options: options, reference: f.sampler.reference, x: x, y: y)
                if skip { result.skipped += 1; continue }
                result.compare(gpu: pixels[y * width + x], cpu: cpu, tolerance: op == .mean ? 0.01 : 0.001, label: "(\(x),\(y))")
            }
        }
        #expect(result.mismatches.isEmpty, "\(result)")
        #expect(result.checked > 15_000)
    }

    /// A thick-slab maximum is never below the centre line's value (adaptive, 16 samples). The slab is resolved per
    /// 2×2 block, so it is compared with a thin section drawn at half resolution (pixel centres = block centres).
    @Test func slabMaxAtLeastCentreLine() throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 400, height = 200
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: width, height: height))
        var half = view
        half.rect = CGRect(x: 0, y: 0, width: width / 2, height: height / 2)
        for mode in VolumeSamplingMode.allCases {
            let thin = try renderer.debugSection(half, options: SectionOptions(mode: mode), sampler: f.sampler,
                                                 width: width / 2, height: height / 2)
            let thick = try renderer.debugSection(view, options: SectionOptions(mode: mode, slab: SectionSlab(halfWidth: 8_000)),
                                                  sampler: f.sampler, width: width, height: height)
            var compared = 0, larger = 0, violations = 0
            for y in 0..<(height / 2) {
                for x in 0..<(width / 2) where Int(thin[y * width / 2 + x].y) == 1 {
                    let centre = thin[y * width / 2 + x]
                    compared += 1
                    // All four pixels of the block carry the same slab sample.
                    let block = [thick[2 * y * width + 2 * x], thick[2 * y * width + 2 * x + 1],
                                 thick[(2 * y + 1) * width + 2 * x], thick[(2 * y + 1) * width + 2 * x + 1]]
                    #expect(block.allSatisfy { $0 == block[0] })
                    if !(Int(block[0].y) == 1 && block[0].x >= centre.x - 1e-4) { violations += 1 }
                    if block[0].x > centre.x + 0.01 { larger += 1 }
                }
            }
            #expect(compared > 2_500)
            #expect(violations <= compared / 1_000, "\(mode): \(violations) blocks below the centre line of \(compared)")
            #expect(larger > compared / 10, "slab should catch larger values off the line (\(larger) of \(compared))")
        }
    }

    /// Pseudo-RHI in beam mode: each sweep is a band whose edges are the e ± b/2 rays (BeamGeometry), ±1 px.
    /// Uses the 500 m set (0.3, 0.7, 1.5, 3, 5, 8°), whose 3°, 5° and 8° beams do not overlap a neighbour.
    @Test func beamBandsInPseudoRHI() throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let sampler = try VolumeSynthetic.sampler(f.gpu, selection: .coarseGates)
        let width = 500, height = 600
        let section = try #require(VolumeSection.pseudoRHI(site: VolumeSynthetic.site, azimuth: 80.5, maxRange: 200_000))
        let view = SectionView(section: section, rect: CGRect(x: 0, y: 0, width: width, height: height), altitudeRange: 0...12_000)
        let pixels = try renderer.debugSection(view, options: SectionOptions(mode: .beam), sampler: sampler, width: width, height: height)
        let geometry = BeamGeometry.standard
        let table = sampler.table
        #expect(table.entries.map(\.elevation) == [0.3, 0.7, 1.5, 3, 5, 8])
        var checkedBands = 0
        for x in stride(from: 20, to: 500, by: 37) {
            let s = view.distanceAndAltitude(atPixel: SIMD2(Double(x) + 0.5, 0)).distance
            for k in [3, 4, 5] {
                let e = table.entries[k]
                guard let r = geometry.slantRange(groundDistance: s, elevation: e.elevation), e.covers(slantRange: r) else { continue }
                func edge(_ el: Double) -> Double {
                    181 + geometry.heightAboveAntenna(range: geometry.slantRange(groundDistance: s, elevation: el)!, elevation: el)
                }
                let topRow = view.pixel(distance: s, altitude: edge(e.elevation + 0.5)).y
                let bottomRow = view.pixel(distance: s, altitude: edge(e.elevation - 0.5)).y
                guard topRow > 1, bottomRow < Double(height - 1) else { continue }
                let rows = (0..<height).filter { Int(pixels[$0 * width + x].y) == 1 && Int(pixels[$0 * width + x].z) == k }
                guard let first = rows.first, let last = rows.last else {
                    Issue.record("x \(x) entry \(k): band missing")
                    continue
                }
                #expect(rows.count == last - first + 1, "x \(x) entry \(k): band not contiguous")
                #expect(abs(Double(first) - topRow) <= 1.0, "x \(x) entry \(k): top row \(first) vs \(topRow)")
                #expect(abs(Double(last + 1) - bottomRow) <= 1.0, "x \(x) entry \(k): bottom \(last + 1) vs \(bottomRow)")
                // Gaps between the beams: the rows just outside are gap pixels.
                #expect(Int(pixels[(first - 1) * width + x].y) == Int(VolumeSampleState.gap.rawValue) || k == 5)
                #expect(Int(pixels[(last + 1) * width + x].y) == Int(VolumeSampleState.gap.rawValue))
                checkedBands += 1
            }
        }
        #expect(checkedBands >= 20, "checked \(checkedBands) bands")
    }

    // MARK: Plan views

    static func planCamera(_ width: Int) -> Camera {
        Camera(centre: Sphere.destination(from: VolumeSynthetic.sitePoint, bearing: 30, distance: 40_000), metresPerPixel: 1_100)
    }

    /// Ground distance and azimuth of a plan pixel (as the PPI reference maps it).
    static func planPolar(_ camera: Camera, width: Int, height: Int, x: Int, y: Int, site: RadarSite) -> (s: Double, azimuth: Double, point: GeoPoint) {
        let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5),
                                    centrePixel: SIMD2(Double(width) / 2, Double(height) / 2))
        let polar = PolarSampler.polar(of: point, from: site)
        return (polar.groundRange, polar.azimuth, point)
    }

    /// Margins of a column (beam-centre gates): bin edges, coverage limits, ray edges.
    static func columnMargin(_ reference: VolumeSamplerReference, s: Double, azimuth: Double, layer: ClosedRange<Double>? = nil) -> Double {
        var m = VolumeSynthetic.rayEdgeDistance(azimuth: azimuth, groundDistance: s)
        for e in reference.table.entries.indices {
            let entry = reference.table.entries[e]
            guard let r = reference.beamCentreRange(entry: e, groundDistance: s) else { continue }
            let position = (r - entry.rangeStart) / entry.rangeStep
            m = min(m, abs(position - position.rounded()) * entry.rangeStep, abs(r - entry.maxRange))
        }
        if let layer {
            for g in reference.column(groundDistance: s, azimuth: azimuth) {
                let h0 = layer.lowerBound - reference.table.antennaHeight, h1 = layer.upperBound - reference.table.antennaHeight
                m = min(m, abs(g.bottom - h1), abs(g.top - h0))
            }
        }
        return min(m, abs(s - reference.table.maxGroundReach))
    }

    @Test(arguments: [(VolumeSamplingMode.beam, false), (.nearest, false), (.interpolated, false), (.beam, true), (.interpolated, true)])
    func cappiMatchesReference(mode: VolumeSamplingMode, pseudo: Bool) throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let width = 420, height = 420
        let camera = Self.planCamera(width)
        let altitude = 2_500.0
        let pixels = try renderer.debugPlan(.cappi(altitude: altitude, mode: mode, pseudoFill: pseudo), sampler: f.sampler,
                                            camera: camera, width: width, height: height)
        let reference = f.sampler.reference
        var checked = 0, skipped = 0, pseudoCount = 0
        var mismatches: [String] = []
        var states: [Int: Int] = [:]
        for y in 0..<height {
            for x in 0..<width {
                let (s, azimuth, _) = Self.planPolar(camera, width: width, height: height, x: x, y: y, site: f.volume.site)
                let p = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: altitude - 181)
                let m = reference.margins(p)
                if min(m.elevation, m.range, Self.columnMargin(reference, s: s, azimuth: azimuth)) < Self.tolerance { skipped += 1; continue }
                let gpu = pixels[y * width + x]
                checked += 1
                if s > reference.table.maxGroundReach {
                    if Int(gpu.y) != 0 { mismatches.append("(\(x),\(y)) uncovered expected, got \(gpu)") }
                    continue
                }
                let (cpu, filled) = reference.cappi(groundDistance: s, azimuth: azimuth, altitude: altitude, mode: mode, pseudoFill: pseudo)
                let state = Int(cpu.state.rawValue) + (filled ? 8 : 0)
                states[state, default: 0] += 1
                if filled { pseudoCount += 1 }
                if !Self.matches(gpu, state: state, value: cpu.value, entryCode: Self.entryCode(cpu),
                                 tolerance: mode == .interpolated ? 0.01 : 0.001) {
                    if mismatches.count < 10 { mismatches.append("(\(x),\(y)) s \(s) az \(azimuth): gpu \(gpu) cpu \(cpu)") } else { mismatches.append("") }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) mismatches of \(checked) (skipped \(skipped)): \(mismatches.prefix(5))")
        #expect(checked > 150_000)
        #expect((states[1] ?? 0) > 20_000, "\(states)")
        if pseudo { #expect(pseudoCount > 5_000, "\(states)") }
    }

    @Test func columnProductsMatchReference() throws {
        // Convective-ish: 50 dBZ core near 60 km east, decreasing with height; undetect elsewhere.
        let field: VolumeSynthetic.Field = { g in
            let dx = (g.east - 60_000) / 1000, dy = (g.north - 10_000) / 1000
            let v = 55 - 0.15 * (dx * dx + dy * dy) - 3 * g.height / 1000
            return v < 5 ? nil : v
        }
        let volume = VolumeSynthetic.volume(field: field)
        let gpu = try VolumeSynthetic.gpu(volume)
        let sampler = try VolumeSynthetic.sampler(gpu)
        let renderer = try VolumeSynthetic.renderer()
        let reference = sampler.reference
        let width = 300, height = 300
        let camera = Camera(centre: Sphere.destination(from: VolumeSynthetic.sitePoint, bearing: 80, distance: 60_000), metresPerPixel: 300)
        let products: [PlanProduct] = [.layer(bottom: 0, top: 20_000, operator: .max), .layer(bottom: 2_000, top: 5_000, operator: .min),
                                       .layer(bottom: 1_000, top: 8_000, operator: .mean),
                                       .echoTop(threshold: 20.005, output: .height), .vil(cap: 56)]
        for product in products {
            let pixels = try renderer.debugPlan(product, sampler: sampler, camera: camera, width: width, height: height)
            var checked = 0, values = 0
            var mismatches: [String] = []
            for y in 0..<height {
                for x in 0..<width {
                    let (s, azimuth, _) = Self.planPolar(camera, width: width, height: height, x: x, y: y, site: volume.site)
                    var layer: ClosedRange<Double>?
                    if case .layer(let b, let t, _) = product { layer = b...t }
                    if Self.columnMargin(reference, s: s, azimuth: azimuth, layer: layer) < Self.tolerance { continue }
                    let g = pixels[y * width + x]
                    checked += 1
                    var ok = true
                    var expected = ""
                    switch product {
                    case .layer(let b, let t, let op):
                        let cpu = reference.layer(groundDistance: s, azimuth: azimuth, bottom: b, top: t, operator: op)
                        ok = Self.matches(g, state: Int(cpu.state.rawValue), value: cpu.value, entryCode: cpu.state == .value ? cpu.entry : nil,
                                          tolerance: op == .mean ? 0.01 : 0.001)
                        expected = "\(cpu)"
                        if cpu.state == .value { values += 1 }
                    case .echoTop(let threshold, _):
                        let cpu = reference.echoTop(groundDistance: s, azimuth: azimuth, threshold: threshold)
                        let state = Int(cpu.state.rawValue) + (cpu.state == .value && cpu.uncertainty == nil ? 8 : 0)
                        ok = Self.matches(g, state: state, value: cpu.top.map { $0 / 1000 }, entryCode: cpu.entry, tolerance: 0.002)
                        if ok, cpu.state == .value { ok = abs(Double(g.w) - (cpu.uncertainty.map { $0 / 1000 } ?? -1)) < 0.002 }
                        expected = "\(cpu)"
                        if cpu.state == .value { values += 1 }
                    case .vil(let cap):
                        let cpu = reference.vil(groundDistance: s, azimuth: azimuth, cap: cap)
                        ok = Self.matches(g, state: Int(cpu.state.rawValue), value: nil, entryCode: nil, tolerance: 0)
                        if ok, let v = cpu.value { ok = abs(Double(g.x) - v) <= 1e-3 * max(1, v) }
                        expected = "\(cpu)"
                        if cpu.state == .value { values += 1 }
                    case .cappi, .lowest: break
                    }
                    if !ok {
                        if mismatches.count < 8 { mismatches.append("(\(x),\(y)) gpu \(g) cpu \(expected)") } else { mismatches.append("") }
                    }
                }
            }
            #expect(mismatches.isEmpty, "\(product): \(mismatches.count) of \(checked): \(mismatches.prefix(4))")
            #expect(checked > 40_000 && values > 2_000, "\(product): checked \(checked), values \(values)")
        }
    }

    /// Layer MAX equals a brute-force column maximum computed straight from the sweeps (PolarSampler gate
    /// lookup, BeamGeometry beam edges), independent of the sampler's table logic.
    @Test func layerMaxEqualsBruteForce() throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        // Without the duplicate 0.7° (the low-PRF set), so every sweep is in its own group.
        let sampler = try VolumeSynthetic.sampler(f.gpu, selection: .coarseGates)
        let width = 256, height = 256
        let camera = Self.planCamera(width)
        let (bottom, top) = (1_500.0, 6_000.0)
        let pixels = try renderer.debugPlan(.layer(bottom: bottom, top: top, operator: .max), sampler: sampler, camera: camera,
                                            width: width, height: height)
        let geometry = BeamGeometry.standard
        var checked = 0, values = 0, mismatches: [String] = []
        for y in 0..<height {
            for x in 0..<width {
                let (s, azimuth, point) = Self.planPolar(camera, width: width, height: height, x: x, y: y, site: f.volume.site)
                if Self.columnMargin(sampler.reference, s: s, azimuth: azimuth, layer: bottom...top) < Self.tolerance { continue }
                var best: Double?
                var anyUndetect = false
                for index in 0..<6 {
                    let sweep = f.volume.sweeps[index]
                    guard let sample = PolarSampler.sample(volume: f.volume, sweepIndex: index, lut: f.gpu.sweeps[index].lut, at: point,
                                                           primary: .dbzh, beamWidth: 1),
                          sample.state != .outside, let slant = sample.slantRange else { continue }
                    let lo = 181 + geometry.heightAboveAntenna(range: geometry.slantRange(groundDistance: s, elevation: sweep.elevation - 0.5)!,
                                                               elevation: sweep.elevation - 0.5)
                    let hi = 181 + geometry.heightAboveAntenna(range: geometry.slantRange(groundDistance: s, elevation: sweep.elevation + 0.5)!,
                                                               elevation: sweep.elevation + 0.5)
                    _ = slant
                    guard hi >= bottom, lo <= top else { continue }
                    switch sample.state {
                    case .value: if let v = sample.values.first?.value { best = max(best ?? -.infinity, v) }
                    case .undetect: anyUndetect = true
                    default: break
                    }
                }
                let g = pixels[y * width + x]
                checked += 1
                let ok: Bool
                if let best {
                    values += 1
                    ok = Int(g.y) == 1 && abs(Double(g.x) - best) < 1e-3
                } else if anyUndetect {
                    ok = Int(g.y) == 2
                } else {
                    ok = Int(g.y) != 1
                }
                if !ok, mismatches.count < 8 { mismatches.append("(\(x),\(y)) gpu \(g) brute \(String(describing: best)) undetect \(anyUndetect)") }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(checked > 40_000 && values > 10_000, "checked \(checked) values \(values)")
    }

    /// A point target lands on the same pixels in a CAPPI (at the target's beam-centre altitude) as in a PPI of
    /// the same sweep drawn with the same camera.
    @Test func cappiRegistersWithPPI() throws {
        let rays = 360
        let target = (sweep: 2, ray: 57, bin: 161)    // 1.5°, ray 57 (57°–58°), 80.5 km
        let layouts = [VolumeSynthetic.Layout(elevation: 0.5, rangeStep: 500, bins: 400),
                       VolumeSynthetic.Layout(elevation: 1.0, rangeStep: 500, bins: 400),
                       VolumeSynthetic.Layout(elevation: 1.5, rangeStep: 500, bins: 400)]
        let volume = VolumeSynthetic.volume(layouts, rays: rays, field: { g in
            g.sweep == target.sweep && g.ray == target.ray && g.bin == target.bin ? 60 : 10
        })
        let gpu = try VolumeSynthetic.gpu(volume)
        let sampler = try VolumeSynthetic.sampler(gpu)
        let context = try #require(VolumeSynthetic.context)
        let ppiRenderer = try Renderer(context: context, uiScale: 1)
        let renderer = try VolumeSynthetic.renderer()
        let width = 200, height = 200
        let site = VolumeSynthetic.sitePoint
        let centre = Sphere.destination(from: site, bearing: 57.4, distance: 80_000)
        let camera = Camera(centre: centre, metresPerPixel: 37)
        let layer = PPILayer(volume: gpu, sweepIndex: target.sweep, quantity: .dbzh, scale: ColorScales.reflectivity)
        let ppi = try ppiRenderer.renderGateIndices(layer, camera: camera, width: width, height: height)
        let r = (Double(target.bin) + 0.5) * 500
        let altitude = 181 + BeamGeometry.standard.heightAboveAntenna(range: r, elevation: 1.5)
        let cappi = try renderer.debugPlan(.cappi(altitude: altitude, mode: .beam, pseudoFill: false), sampler: sampler,
                                           camera: camera, width: width, height: height)
        let targetCode = UInt32(VolumeSynthetic.code(60, encoding: MomentEncoding(gain: 0.01, offset: -327.68)))
        var ppiSet = Set<Int>(), cappiSet = Set<Int>(), ambiguous = Set<Int>()
        let reference = sampler.reference
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                if ppi[i].x == 1, ppi[i].w == targetCode { ppiSet.insert(i) }
                if Int(cappi[i].y) == 1, abs(cappi[i].x - 60) < 0.01 { cappiSet.insert(i) }
                // Pixels whose centre is within 10 m of the target gate's edges may differ (the CAPPI's gate
                // boundary is the r = const sphere at that altitude, the PPI's is along the beam centre).
                let (s, azimuth, _) = Self.planPolar(camera, width: width, height: height, x: x, y: y, site: volume.site)
                let p = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: altitude - 181)
                let position = p.slantRange / 500
                let ppiRange = BeamGeometry.standard.slantRange(groundDistance: s, elevation: 1.5)! / 500
                if min(abs(position - position.rounded()), abs(ppiRange - ppiRange.rounded())) * 500 < 10
                    || VolumeSynthetic.rayEdgeDistance(azimuth: azimuth, groundDistance: s) < 10 { ambiguous.insert(i) }
            }
        }
        #expect(ppiSet.count > 30, "target covers \(ppiSet.count) PPI pixels")
        #expect(ppiSet.subtracting(ambiguous) == cappiSet.subtracting(ambiguous),
                "PPI \(ppiSet.count) px, CAPPI \(cappiSet.count) px, differing \(ppiSet.symmetricDifference(cappiSet).count)")
        func centroid(_ set: Set<Int>) -> SIMD2<Double> {
            set.reduce(SIMD2<Double>.zero) { $0 + SIMD2(Double($1 % width), Double($1 / width)) } / Double(max(1, set.count))
        }
        #expect(simd_length(centroid(ppiSet) - centroid(cappiSet)) < 0.25)
    }

    /// Height-only field: the GPU CAPPI is flat and the section shows horizontal bands (interpolated).
    @Test func heightOnlyFieldOnGPU() throws {
        let f: (Double) -> Double = { 40 - 4 * $0 / 1000 }
        let volume = VolumeSynthetic.volume(field: { f($0.height) })
        let gpu = try VolumeSynthetic.gpu(volume)
        let sampler = try VolumeSynthetic.sampler(gpu)
        let renderer = try VolumeSynthetic.renderer()
        let width = 300, height = 300
        let cappi = try renderer.debugPlan(.cappi(altitude: 3_000, mode: .interpolated, pseudoFill: false), sampler: sampler,
                                           camera: Self.planCamera(width), width: width, height: height)
        let interpolated = cappi.filter { Int($0.y) == 1 && $0.z >= 64 }
        #expect(interpolated.count > 10_000)
        #expect(interpolated.allSatisfy { abs(Double($0.x) - f(3_000 - 181)) < 0.5 })
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: width, height: 150), altitudeRange: 0...9_000)
        let section = try renderer.debugSection(view, options: SectionOptions(mode: .interpolated), sampler: sampler, width: width, height: 150)
        var rows = 0
        for y in 0..<150 {
            let altitude = view.distanceAndAltitude(atPixel: SIMD2(0, Double(y) + 0.5)).altitude
            let row = (0..<width).map { section[y * width + $0] }.filter { Int($0.y) == 1 && $0.z >= 64 }
            guard row.count > 20 else { continue }
            rows += 1
            #expect(row.allSatisfy { abs(Double($0.x) - f(altitude - 181)) < 0.5 }, "row \(y)")
        }
        #expect(rows > 60)
    }

    /// Side-panel tables vs the CPU reference evaluating the same projection.
    @Test func sidePanelsMatchReference() throws {
        let f = try #require(Self.fixture)
        let renderer = try VolumeSynthetic.renderer()
        let context = try #require(VolumeSynthetic.context)
        let box = MaxProjectionBox(centre: Sphere.destination(from: VolumeSynthetic.sitePoint, bearing: 120, distance: 30_000),
                                   halfWidth: 90_000, halfHeight: 60_000, rotation: 20, altitudeRange: 0...10_000)
        let options = MaxPanelOptions(mode: .nearest, operator: .max, cellsAlong: 96, cellsHeight: 40, steps: 48)
        let cache = MaxPanelCache()
        _ = try renderer.measureComputeTime { commandBuffer in
            renderer.prepareMaxPanels(cache, sampler: f.sampler, box: box, options: options, commandBuffer: commandBuffer)
        }
        let reference = f.sampler.reference
        for axis in MaxPanelAxis.allCases {
            let table = cache.readBack(axis, context: context)
            #expect(table.count == 96 * 40)
            let (halfU, halfV) = axis == .eastWest ? (box.halfWidth, box.halfHeight) : (box.halfHeight, box.halfWidth)
            var checked = 0, values = 0, mismatches: [String] = []
            for j in 0..<40 {
                let altitude = box.altitudeRange.lowerBound + 10_000 * (Double(j) + 0.5) / 40
                for i in 0..<96 {
                    let u = halfU * ((2 * Double(i) + 1) / 96 - 1)
                    var accumulator = Accumulator(op: .max)
                    var skip = false
                    for k in 0..<48 {
                        let v = halfV * ((2 * Double(k) + 1) / 48 - 1)
                        let point = axis == .eastWest ? box.point(east: u, north: v) : box.point(east: v, north: u)
                        let polar = PolarSampler.polar(of: point, from: f.volume.site)
                        if polar.groundRange > reference.table.maxGroundReach { continue }
                        let p = reference.point(groundDistance: polar.groundRange, azimuth: polar.azimuth, heightAboveAntenna: altitude - 181)
                        let m = reference.margins(p)
                        if min(m.elevation, m.range, VolumeSynthetic.rayEdgeDistance(azimuth: polar.azimuth, groundDistance: polar.groundRange)) < Self.tolerance {
                            skip = true
                            break
                        }
                        let sample = reference.sample(p, mode: .nearest)
                        accumulator.add(state: sample.state, value: sample.value, entry: sample.entry)
                    }
                    if skip { continue }
                    let cpu = accumulator.result(table: reference.table)
                    let g = table[j * 96 + i]
                    checked += 1
                    var ok = Int(g.y) == Int(cpu.state.rawValue)
                    if ok, let v = cpu.value { ok = abs(Double(g.x) - v) < 1e-3; values += 1 }
                    if !ok, mismatches.count < 6 { mismatches.append("\(axis) (\(i),\(j)) gpu \(g) cpu \(cpu)") }
                    // The probe's readout under the pointer (anywhere in the cell) is the same, at the extreme.
                    if (i + j) % 7 == 0 {
                        let r = reference.panelReadout(axis, box: box, options: options, along: u + 0.3 * halfU / 96,
                                                       altitude: altitude - 0.3 * 10_000 / 40)
                        let atExtreme = reference.sample(at: box.point(east: r.east, north: r.north), altitude: r.altitude, mode: .nearest)
                        if r.sample.state != cpu.state || r.sample.value != cpu.value || abs(r.altitude - altitude) > 1e-6
                            || (cpu.value != nil && atExtreme.value != cpu.value), mismatches.count < 6 {
                            mismatches.append("\(axis) (\(i),\(j)) readout \(r.sample.state) \(r.sample.value ?? .nan), at extreme \(atExtreme.value ?? .nan), cpu \(cpu)")
                        }
                    }
                }
            }
            #expect(mismatches.isEmpty, "\(mismatches)")
            #expect(checked > 1_500 && values > 500, "\(axis): checked \(checked) values \(values)")
        }
    }
}

extension VolumeSamplerReference {
    /// CAPPI with pseudo fill at ground distance / azimuth (test convenience).
    func cappi(groundDistance s: Double, azimuth: Double, altitude: Double, mode: VolumeSamplingMode, pseudoFill: Bool)
        -> (sample: VolumeSample, pseudo: Bool) {
        cappi(point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: altitude - table.antennaHeight),
              mode: mode, pseudoFill: pseudoFill)
    }
}
