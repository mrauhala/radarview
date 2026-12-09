import CoreGraphics
import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

/// A known 3D field observed by three synthetic radars (FMI scan strategy), for the composite tests.
enum CompositeSynthetic {
    static let siteA = VolumeSynthetic.site
    static var pointA: GeoPoint { GeoPoint(latitude: siteA.latitude, longitude: siteA.longitude) }
    static let pointB = Sphere.destination(from: GeoPoint(latitude: VolumeSynthetic.site.latitude, longitude: VolumeSynthetic.site.longitude),
                                           bearing: 95, distance: 140_000)
    static let pointC = Sphere.destination(from: GeoPoint(latitude: VolumeSynthetic.site.latitude, longitude: VolumeSynthetic.site.longitude),
                                           bearing: 40, distance: 120_000)
    static let siteB = RadarSite(id: "testb", name: "Test B", latitude: pointB.latitude, longitude: pointB.longitude, height: 120)
    static let siteC = RadarSite(id: "testc", name: "Test C", latitude: pointC.latitude, longitude: pointC.longitude, height: 260)
    /// The storm: between the radars, 70 km from A.
    static let storm = Sphere.destination(from: GeoPoint(latitude: VolumeSynthetic.site.latitude, longitude: VolumeSynthetic.site.longitude),
                                          bearing: 75, distance: 70_000)

    /// dBZ at a point (altitude m MSL): a broad cell decreasing with height; undetect below 8 dBZ.
    static func truth(_ p: GeoPoint, altitude: Double) -> Double? {
        let d = Sphere.distanceAndBearing(from: storm, to: p).distance / 1000
        let v = 50 - 12 * (d / 30) * (d / 30) - 3 * altitude / 1000
        return v < 8 ? nil : v
    }

    static func volume(_ site: RadarSite) -> RadarVolume {
        let origin = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        return VolumeSynthetic.volume(site: site) { g in
            truth(Sphere.destination(from: origin, bearing: g.azimuth, distance: g.groundDistance), altitude: g.height + site.height)
        }
    }

    struct Fixture {
        var gpus: [GPUVolume]
        var samplers: [VolumeSampler]
        var composite: CompositeSampler
    }

    static let fixture: Fixture? = {
        guard let context = VolumeSynthetic.context else { return nil }
        let gpus = [siteA, siteB, siteC].compactMap { try? GPUVolume.upload(volume($0), context: context) }
        let samplers = gpus.compactMap { VolumeSampler(volume: $0, quantity: .dbzh, device: context.device) }
        guard samplers.count == 3,
              let composite = CompositeSampler(samplers: samplers, memberPositions: [0, 1, 2], device: context.device) else { return nil }
        return Fixture(gpus: gpus, samplers: samplers, composite: composite)
    }()

    static func layer(_ f: Fixture, method: CompositeMethod, diagnostic: CompositeDiagnostic = .value) -> CompositeLayer {
        let members = f.gpus.enumerated().map { i, g in CompositeMember(volume: g, quantity: .dbzh, weight: i == 2 ? 0.7 : 1, index: i,
                                                                        label: g.volume.site.id) }
        return CompositeLayer(members: members, method: method, diagnostic: diagnostic, scale: ColorScales.reflectivity,
                              centre: CompositeLayer.centre(of: [pointA, pointB, pointC]))
    }

    static let camera = Camera(centre: Sphere.destination(from: storm, bearing: 200, distance: 10_000), metresPerPixel: 450)

    /// Smallest distance (m) of a column from any radar's decision boundaries: ray and bin edges, coverage
    /// limits, reach; with `altitude`, the CAPPI point's elevation and range margins too.
    static func margin(_ f: Fixture, point: GeoPoint, altitude: Double? = nil, column: Bool = true,
                       layer: ClosedRange<Double>? = nil) -> Double {
        var m = Double.infinity
        for s in f.samplers {
            let ref = s.reference
            let polar = PolarSampler.polar(of: point, from: ref.volume.site)
            let d = polar.groundRange
            m = min(m, abs(d - ref.table.maxGroundReach))
            guard d <= ref.table.maxGroundReach + 1 else { continue }
            m = min(m, VolumeSynthetic.rayEdgeDistance(azimuth: polar.azimuth, groundDistance: d))
            // Where each sweep's beam centre stops covering this column (the lowest-beam choice).
            for k in ref.table.entries.indices {
                guard let r = ref.beamCentreRange(entry: k, groundDistance: d) else { continue }
                m = min(m, abs(r - ref.table.entries[k].maxRange), abs(r - ref.table.entries[k].rangeStart))
            }
            if column { m = min(m, VolumeGPUTests.columnMargin(ref, s: d, azimuth: polar.azimuth, layer: layer)) }
            if let altitude {
                let p = ref.point(groundDistance: d, azimuth: polar.azimuth, heightAboveAntenna: altitude - ref.table.antennaHeight)
                let g = ref.margins(p)
                m = min(m, g.elevation, g.range)
            }
        }
        return m
    }
}

@Suite(.serialized) struct CompositeTests {
    @Test func layoutsMatchMetal() throws {
        for entry in CompositeShaderLayout.expectedSizes {
            #expect(entry.swift == entry.metal, "\(entry.name): Swift \(entry.swift) bytes, Metal \(entry.metal)")
        }
        let context = try #require(VolumeSynthetic.context)
        func bindings(_ vertex: String, _ fragment: String) throws -> [any MTLBinding] {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = context.library.makeFunction(name: vertex)
            d.fragmentFunction = context.library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            let (_, reflection) = try context.device.makeRenderPipelineState(descriptor: d, options: [.bindingInfo, .bufferTypeInfo])
            return try #require(reflection).fragmentBindings
        }
        func buffer(_ b: [any MTLBinding], _ index: Int) throws -> MTLBufferBinding {
            try #require(b.first { $0.type == .buffer && $0.index == index } as? MTLBufferBinding)
        }
        let plan = try bindings("compositePlanVertex", "compositePlanFragment")
        let pu = try buffer(plan, 0)
        #expect(pu.bufferDataSize == MemoryLayout<CompositePlanUniforms>.stride)
        let offsets = Dictionary(uniqueKeysWithValues: try #require(pu.bufferStructType).members.map { ($0.name, $0.offset) })
        #expect(offsets["params"] == MemoryLayout<CompositePlanUniforms>.offset(of: \.params))
        #expect(offsets["radars"] == MemoryLayout<CompositePlanUniforms>.offset(of: \.radars))
        #expect(try buffer(plan, 1).bufferDataSize == MemoryLayout<CompositeRadarPointersGPU>.stride)
        let section = try bindings("compositeSectionVertex", "compositeSectionFragment")
        let su = try buffer(section, 0)
        #expect(su.bufferDataSize == MemoryLayout<CompositeSectionUniforms>.stride)
        let so = Dictionary(uniqueKeysWithValues: try #require(su.bufferStructType).members.map { ($0.name, $0.offset) })
        #expect(so["radars"] == MemoryLayout<CompositeSectionUniforms>.offset(of: \.radars))
    }

    /// Every method and plan product, pixel by pixel against the CPU reference: state, value and deciding radar.
    @Test(arguments: CompositeMethod.allCases)
    func planMatchesReference(method: CompositeMethod) throws {
        let f = try #require(CompositeSynthetic.fixture)
        let renderer = try CompositeRenderer(context: try #require(VolumeSynthetic.context))
        let volumeRenderer = try VolumeSynthetic.renderer()
        let layer = CompositeSynthetic.layer(f, method: method)
        let reference = f.composite.reference(layer)
        let width = 280, height = 240
        let camera = Camera(centre: CompositeSynthetic.camera.centre, metresPerPixel: 1_000)
        let products: [PlanProduct] = [.cappi(altitude: 2_000, mode: .interpolated, pseudoFill: false), .cappi(altitude: 4_000, mode: .beam, pseudoFill: true),
                                       .lowest, .layer(bottom: 0, top: 20_000, operator: .max), .echoTop(threshold: 20.005, output: .height),
                                       .vil(cap: 56)]
        for product in products {
            let pixels = try renderer.debugPlan(product, composite: f.composite, layer: layer, camera: camera, width: width, height: height,
                                                volumeRenderer: volumeRenderer)
            var checked = 0, values = 0, sources = Set<Int>()
            var mismatches: [String] = []
            for y in stride(from: 0, to: height, by: 2) {
                for x in stride(from: 0, to: width, by: 2) {
                    let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5),
                                                centrePixel: SIMD2(Double(width) / 2, Double(height) / 2))
                    var altitude: Double?
                    var layerRange: ClosedRange<Double>?
                    var column = true
                    if case .cappi(let a, _, let fill) = product { altitude = a; column = fill }
                    if case .layer(let b, let t, _) = product { layerRange = b...t }
                    if CompositeSynthetic.margin(f, point: point, altitude: altitude, column: column, layer: layerRange) < 2 { continue }
                    let gpu = pixels[y * width + x]
                    let cpu = reference.plan(product, at: point)
                    checked += 1
                    if cpu.covered == 0 {
                        if gpu.y != 0 || gpu.x != -1 { mismatches.append("(\(x),\(y)) expected uncovered, got \(gpu)") }
                        continue
                    }
                    let state = Int(cpu.state.rawValue) + (cpu.pseudo ? 8 : 0)
                    var ok = Int(gpu.y.rounded()) == state
                    let tolerance = method == .mean ? 0.02 : (product == .vil(cap: 56) ? 1e-3 * max(1, cpu.value ?? 0) : 0.002)
                    if ok, cpu.state == .value, let v = cpu.value { ok = abs(Double(gpu.x) - v) <= tolerance }
                    if ok { ok = Int(gpu.z.rounded()) == (cpu.source ?? -1) }
                    if ok { ok = Int(gpu.w.rounded()) == cpu.measured }
                    if cpu.state == .value { values += 1 }
                    if let s = cpu.source { sources.insert(s) }
                    if !ok, mismatches.count < 8 {
                        mismatches.append("(\(x),\(y)) gpu \(gpu) cpu \(cpu.state) \(cpu.value.map { String($0) } ?? "-") src \(cpu.source ?? -1) n \(cpu.measured)")
                    } else if !ok {
                        mismatches.append("")
                    }
                }
            }
            #expect(mismatches.isEmpty, "\(method) \(product): \(mismatches.count) of \(checked): \(mismatches.prefix(4))")
            #expect(checked > 7_000, "\(method) \(product): checked \(checked)")
            #expect(values > 600, "\(method) \(product): \(values) values of \(checked)")
            #expect(sources.count >= 2, "\(method) \(product): sources \(sources)")
        }
    }

    /// The diagnostic layers: deciding radar, radars measuring, lowest beam altitude, A − B.
    @Test func diagnosticsMatchReference() throws {
        let f = try #require(CompositeSynthetic.fixture)
        let renderer = try CompositeRenderer(context: try #require(VolumeSynthetic.context))
        let volumeRenderer = try VolumeSynthetic.renderer()
        let width = 240, height = 200
        let camera = Camera(centre: CompositeSynthetic.camera.centre, metresPerPixel: 1_200)
        let product = PlanProduct.cappi(altitude: 2_000, mode: .interpolated, pseudoFill: false)
        for diagnostic in [CompositeDiagnostic.source, .coverage, .beamHeight, .difference(0, 1)] {
            let layer = CompositeSynthetic.layer(f, method: .nearest, diagnostic: diagnostic)
            let reference = f.composite.reference(layer)
            let pixels = try renderer.debugPlan(product, composite: f.composite, layer: layer, camera: camera, width: width, height: height,
                                                volumeRenderer: volumeRenderer)
            var checked = 0, mismatches = 0, values = Set<Int>()
            var examples: [String] = []
            for y in stride(from: 1, to: height, by: 3) {
                for x in stride(from: 1, to: width, by: 3) {
                    let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5),
                                                centrePixel: SIMD2(Double(width) / 2, Double(height) / 2))
                    if CompositeSynthetic.margin(f, point: point, altitude: 2_000, column: false) < 2 { continue }
                    let gpu = pixels[y * width + x]
                    let cpu = reference.plan(product, at: point)
                    guard cpu.covered > 0 else { continue }
                    checked += 1
                    var ok = Int(gpu.y.rounded()) == Int(cpu.state.rawValue)
                    if ok, let v = cpu.value { ok = abs(Double(gpu.x) - v) <= 0.002 }
                    if let v = cpu.value { values.insert(Int((v * 10).rounded())) }
                    if !ok {
                        mismatches += 1
                        if examples.count < 4 { examples.append("(\(x),\(y)) gpu \(gpu) cpu \(cpu.state) \(cpu.value ?? .nan)") }
                    }
                }
            }
            #expect(mismatches == 0, "\(diagnostic): \(mismatches) of \(checked): \(examples)")
            #expect(values.count >= 2, "\(diagnostic): \(values.count) distinct values")
        }
    }

    /// The composite reproduces the known field; where one radar cannot see (cone of silence, overshooting
    /// far out) another fills in.
    @Test func compositeRecoversTheField() throws {
        let f = try #require(CompositeSynthetic.fixture)
        let layer = CompositeSynthetic.layer(f, method: .mean)
        let reference = f.composite.reference(layer)
        // CAPPI 2 km over the storm: the weighted mean is within the sampling error of the truth.
        var errors: [Double] = []
        for i in 0..<400 {
            let p = Sphere.destination(from: CompositeSynthetic.storm, bearing: Double(i) * 37.1, distance: Double(i % 20) * 1_400)
            let r = reference.plan(.cappi(altitude: 2_000, mode: .interpolated, pseudoFill: false), at: p)
            guard r.state == .value, let v = r.value, let t = CompositeSynthetic.truth(p, altitude: 2_000) else { continue }
            errors.append(abs(v - t))
        }
        errors.sort()
        #expect(errors.count > 300)
        #expect(errors[errors.count * 95 / 100] < 2.0, "p95 error \(errors[errors.count * 95 / 100]) dB")

        // Above radar A at 7 km (inside its cone of silence): A alone sees nothing there, the composite does.
        let aOnly = f.samplers[0].reference
        let above = Sphere.destination(from: CompositeSynthetic.pointA, bearing: 75, distance: 6_000)
        let single = aOnly.sample(at: above, altitude: 7_000, mode: .interpolated)
        #expect(single.state == .aboveBeams)
        let combined = reference.point(at: above, altitude: 7_000, mode: .interpolated)
        #expect(combined.measured > 0)
        #expect(combined.source != 0)
    }

    /// No seam beyond the data: with nearest radar the jump across the boundary between two radars equals the
    /// two radars' own disagreement there; the weighted mean has no jumps larger than the field's gradient.
    @Test func seamsStayWithinTheData() throws {
        let f = try #require(CompositeSynthetic.fixture)
        for method in [CompositeMethod.nearest, .mean] {
            let reference = f.composite.reference(CompositeSynthetic.layer(f, method: method))
            let start = Sphere.destination(from: CompositeSynthetic.pointA, bearing: 95, distance: 40_000)
            var previous: CompositeReference.Result?
            var worst = 0.0
            for i in 0..<300 {
                let p = Sphere.destination(from: start, bearing: 95, distance: Double(i) * 200)
                let r = reference.plan(.cappi(altitude: 2_000, mode: .interpolated, pseudoFill: false), at: p)
                defer { previous = r }
                guard let prev = previous, let a = prev.value, let b = r.value else { continue }
                let jump = abs(b - a)
                if method == .nearest, prev.source != r.source {
                    // The jump equals the disagreement between the two radars at the seam (± the field's step).
                    let values = r.contributions.filter { $0.index == prev.source || $0.index == r.source }.compactMap(\.sample.value)
                    let disagreement = values.count == 2 ? abs(values[0] - values[1]) : 0
                    #expect(jump <= disagreement + 0.6, "seam jump \(jump) vs disagreement \(disagreement)")
                } else {
                    worst = max(worst, jump)
                }
            }
            #expect(worst < 1.5, "\(method): largest step \(worst) dB in 200 m")
        }
    }

    /// Composite sections against the CPU reference (nearest radar and mean).
    @Test(arguments: [CompositeMethod.nearest, .mean, .max])
    func sectionMatchesReference(method: CompositeMethod) throws {
        let f = try #require(CompositeSynthetic.fixture)
        let renderer = try CompositeRenderer(context: try #require(VolumeSynthetic.context))
        let volumeRenderer = try VolumeSynthetic.renderer()
        let layer = CompositeSynthetic.layer(f, method: method)
        let reference = f.composite.reference(layer)
        // Along the line of radars A → B (just off the exact bearing, so the line does not run along A's ray edges).
        let end = Sphere.destination(from: CompositeSynthetic.pointA, bearing: 95.4, distance: 170_000)
        let section = try #require(VolumeSection(path: [CompositeSynthetic.pointA, end]))
        let width = 300, height = 120
        let view = SectionView(section: section, rect: CGRect(x: 0, y: 0, width: width, height: height), altitudeRange: 0...12_000)
        let pixels = try renderer.debugSection(view, options: SectionOptions(mode: .interpolated), composite: f.composite, layer: layer,
                                               width: width, height: height, volumeRenderer: volumeRenderer)
        var checked = 0, mismatches: [String] = [], sources = Set<Int>()
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let (point, altitude, _) = view.location(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5))
                if CompositeSynthetic.margin(f, point: point, altitude: altitude, column: false) < 3 { continue }
                let gpu = pixels[y * width + x]
                let cpu = reference.point(at: point, altitude: altitude, mode: .interpolated)
                guard cpu.covered > 0 else { continue }
                checked += 1
                var ok = Int(gpu.y.rounded()) == Int(cpu.state.rawValue)
                if ok, let v = cpu.value { ok = abs(Double(gpu.x) - v) <= (method == .mean ? 0.03 : 0.01) }
                if ok { ok = Int(gpu.z.rounded()) == (cpu.source ?? -1) }
                if let s = cpu.source { sources.insert(s) }
                if !ok, mismatches.count < 6 { mismatches.append("(\(x),\(y)) gpu \(gpu) cpu \(cpu.state) \(cpu.value ?? .nan) \(cpu.source ?? -1)") }
            }
        }
        #expect(mismatches.isEmpty, "\(method): \(mismatches)")
        #expect(checked > 3_000, "checked \(checked)")
        #expect(sources.count >= 2, "\(sources)")
    }

    /// Composite bricks: the build kernel's codes and deciding radars at arbitrary points equal the CPU reference.
    @Test func brickMatchesReference() throws {
        let f = try #require(CompositeSynthetic.fixture)
        let context = try #require(VolumeSynthetic.context)
        let renderer3D = try Volume3DRenderer(context: context)
        let layer = CompositeSynthetic.layer(f, method: .mean)
        let centre = layer.centre
        let stormLocal = Volume3DGeometry.local(CompositeSynthetic.storm, site: centre)
        let region = VolumeRegion(centre: stormLocal, halfSize: 60_000, bottom: 0, top: 14_000)
        let dims = SIMD3(128, 128, 48)
        let key = BrickKey(volume: ObjectIdentifier(f.composite), quantity: .dbzh, region: region, dims: dims, sampling: .interpolated,
                           variant: CompositeSampler.brickVariant(layer))
        let brick = try #require(VolumeBrick(key: key, sampler: f.samplers[0], composite: f.composite.brickInput(layer, mode: .interpolated),
                                             device: context.device))
        var points: [SIMD3<Double>] = []
        for i in 0..<3_000 {
            let a = Double(i) * 2.399, r = 55_000 * (Double(i) / 3_000).squareRoot()
            points.append(SIMD3(stormLocal.x + r * cos(a), stormLocal.y + r * sin(a), 300 + Double(i % 47) * 290))
        }
        let probed = try #require(renderer3D.builder.probeComposite(brick, points: points, context: context))
        let reference = f.composite.reference(layer)
        var mismatches: [String] = [], values = 0, checked = 0
        for (q, gpu) in zip(points, probed) {
            let geo = Volume3DGeometry.geoPoint(SIMD2(q.x, q.y), site: centre)
            if CompositeSynthetic.margin(f, point: geo, altitude: q.z, column: false) < 3 { continue }
            checked += 1
            let cpu = reference.point(at: geo, altitude: q.z, mode: .interpolated)
            let expected: UInt16
            switch cpu.state {
            case .value: expected = brick.coding.code(cpu.value ?? 0); values += 1
            case .undetect: expected = BrickCode.undetect
            case .nodata, .noRay: expected = BrickCode.nodata
            case .gap: expected = BrickCode.gap
            case .aboveBeams: expected = BrickCode.above
            case .belowBeams: expected = BrickCode.below
            default: expected = BrickCode.outside
            }
            let ok = (abs(Int(gpu.code) - Int(expected)) <= (cpu.state == .value ? 2 : 0)) && gpu.source == (cpu.source ?? -1)
            if !ok, mismatches.count < 6 { mismatches.append("\(q): gpu \(gpu) cpu \(cpu.state) \(cpu.value ?? .nan) src \(cpu.source ?? -1)") }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(checked > 2_000, "checked \(checked)")
        #expect(values > 300, "values \(values)")
    }

    @Test func velocityIsNeverAveraged() {
        #expect(CompositeMethod.mean.resolved(for: Quantity("VRADH")) == .nearest)
        #expect(CompositeMethod.max.resolved(for: Quantity("VRADDH")) == .nearest)
        #expect(CompositeMethod.lowestBeam.resolved(for: Quantity("VRADH")) == .lowestBeam)
        #expect(CompositeMethod.mean.resolved(for: .dbzh) == .mean)
    }

    @Test func dualDopplerLobes() {
        let a = CompositeSynthetic.pointA, b = CompositeSynthetic.pointB
        let lines = DualDoppler.lobes(a: a, b: b, reach: 250_000, color: RGBA8(255, 255, 255), label: "A–B")
        let arcs = lines.filter { $0.points.count > 10 }
        #expect(arcs.count >= 4)
        for arc in arcs {
            for p in arc.points.prefix(200) {
                let angle = DualDoppler.crossingAngle(at: p, a: a, b: b)
                #expect(abs(angle - 30) < 1.5 || abs(angle - 150) < 1.5, "angle \(angle)")
            }
        }
        let mid = Sphere.geoPoint(Sphere.unitVector(a) + Sphere.unitVector(b))
        #expect(DualDoppler.crossingAngle(at: mid, a: a, b: b) > 179)
    }
}
