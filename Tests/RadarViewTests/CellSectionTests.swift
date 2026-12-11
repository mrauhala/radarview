import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarData
import RadarRender
import Testing
@testable import RadarView

/// Sections through a cell's core: `section.through.cell` / `radius_km` in the view document, the core rule, the
/// observer start, a track missing at the shown time; and the viewer's "Section Through Selected Cell".
struct CellSectionTests {
    static let site = RadarSite(id: "test", name: "Test", latitude: 61.9, longitude: 25.0, height: 100)
    static let t0 = Date(timeIntervalSince1970: 1_750_000_000)

    /// A tilted storm 45–48 km NNE of the radar: 60 dBZ at (20, 40) km on 0.5° and 1.5°, 54 / 52 dBZ at (23, 42) km
    /// on 3° and 5°, falling 3 dB per km from its centre (none with `cell` false).
    static func storm(time: Date, cell: Bool) -> RadarVolume {
        let rays = 360, bins = 200, step = 500.0
        let layers: [(elevation: Double, peak: Double, x: Double, y: Double)] = [(0.5, 60, 20_000, 40_000), (1.5, 60, 20_000, 40_000),
                                                                                (3, 54, 23_000, 42_000), (5, 52, 23_000, 42_000)]
        let sweeps = layers.map { l in
            var values = [Float](repeating: MomentEncoder.undetect, count: rays * bins)
            if cell {
                for ray in 0..<rays {
                    let a = (Double(ray) + 0.5) * .pi / 180
                    for bin in 0..<bins {
                        let s = BeamGeometry.standard.groundDistance(range: (Double(bin) + 0.5) * step, elevation: l.elevation)
                        let d = hypot(s * sin(a) - l.x, s * cos(a) - l.y)
                        if d < 6000 { values[ray * bins + bin] = Float(l.peak - 3 * d / 1000) }
                    }
                }
            }
            let moment = MomentEncoder.encode(values, rays: rays, bins: bins, quantity: .dbzh, encoding: DerivedEncoding.decibel)
            return Sweep(sourceIndex: 1, elevation: l.elevation, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: step,
                         azimuthStart: (0..<rays).map { Float($0) }, azimuthStop: (0..<rays).map { Float($0 + 1) },
                         hasMeasuredAzimuths: true, moments: [.dbzh: moment])
        }
        return RadarVolume(site: site, nominalTime: time, sweeps: sweeps, beamWidthH: 1, beamWidthV: 1)
    }

    /// A toolbox with the storm at t0 and, with `later`, a volume without it 5 min later (shown).
    static func load(later: Bool = false) throws -> (MCPToolbox, ViewerModel)? {
        guard let (box, model) = try MCPFollowUpTests.makeBox() else { return nil }
        var volumes = [storm(time: t0, cell: true)]
        if later { volumes.append(storm(time: t0.addingTimeInterval(300), cell: false)) }
        for (k, v) in volumes.enumerated() {
            let url = URL(fileURLWithPath: "/synthetic/storm-\(k).h5")
            model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(v, context: model.context),
                                   timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        }
        return (box, model)
    }

    static func point(_ value: JSONValue?) -> GeoPoint? {
        guard let lat = value?["lat"]?.doubleValue, let lon = value?["lon"]?.doubleValue else { return nil }
        return GeoPoint(latitude: lat, longitude: lon)
    }

    static func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    @Test(.requiresMetal)
    func throughTheCoreAlongTheRadial() async throws {
        let (box, model) = try #require(try Self.load())
        let doc = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"cell": 0}}}]}"#)
        let (resolved, notes) = try await box.resolveSectionThrough(doc, context: .detached())
        let section = resolved["viewports"]?[0]?["section"]
        #expect(section?["through"] == nil)
        let start = try #require(Self.point(section?["start"])), end = try #require(Self.point(section?["end"]))
        // From the radar, through the core on the 5° sweep (the highest within 10 dB of 60), on past it.
        let radar = GeoPoint(latitude: Self.site.latitude, longitude: Self.site.longitude)
        #expect(Sphere.distanceAndBearing(from: radar, to: start).distance < 100)
        let toEnd = Sphere.distanceAndBearing(from: radar, to: end)
        let coreBearing = atan2(23.0, 42.0) * 180 / .pi, coreDistance = hypot(23_000.0, 42_000)
        #expect(abs(toEnd.bearing - coreBearing) < 1.5, "\(toEnd.bearing)")
        #expect(abs(toEnd.distance - (coreDistance + max(10_000, coreDistance / 4))) < 1500, "\(toEnd.distance)")
        let note = try #require(notes.first)
        #expect(note.contains("track 0") && note.contains("(5° maximum 5") && note.contains("along the radial from test"), "\(note)")
        #expect(note.contains(String(format: "bearing %.0f°", coreBearing)) || note.contains(String(format: "bearing %.0f°", coreBearing + 1)), "\(note)")
        #expect(note.contains("tallest strong echo"))
        // Applied: the section viewport shows that line.
        _ = try box.applyView(resolved)
        let p = try #require(model.sectionParameters(0))
        #expect(Sphere.distanceAndBearing(from: p.start, to: start).distance < 50 && Sphere.distanceAndBearing(from: p.end, to: end).distance < 50)
    }

    @Test(.requiresMetal)
    func coreNearAPointAndFromAnObserver() async throws {
        let (box, _) = try #require(try Self.load())
        let core = LatLon(latitude: Self.site.latitude, longitude: Self.site.longitude).destination(azimuth: atan2(23.0, 42.0) * 180 / .pi,
                                                                                                   distance: hypot(23_000.0, 42_000))
        let observer = LatLon(latitude: Self.site.latitude, longitude: Self.site.longitude).destination(azimuth: 90, distance: 40_000)
        let doc = try Self.json(String(format: #"{"viewports": [{"index": 0, "content": "section", "section": {"start": {"lat": %.5f, "lon": %.5f}, "#
                                       + #""through": {"lat": %.5f, "lon": %.5f, "radius_km": 8}}}]}"#,
                                       observer.latitude, observer.longitude, core.latitude + 0.03, core.longitude))
        let (resolved, notes) = try await box.resolveSectionThrough(doc, context: .detached())
        let start = try #require(Self.point(resolved["viewports"]?[0]?["section"]?["start"]))
        #expect(Sphere.distanceAndBearing(from: GeoPoint(latitude: observer.latitude, longitude: observer.longitude), to: start).distance < 50)
        let end = try #require(Self.point(resolved["viewports"]?[0]?["section"]?["end"]))
        // The line from the observer passes the core.
        let o = GeoPoint(latitude: observer.latitude, longitude: observer.longitude)
        let toCore = Sphere.distanceAndBearing(from: o, to: GeoPoint(latitude: core.latitude, longitude: core.longitude))
        #expect(abs(Sphere.distanceAndBearing(from: o, to: end).bearing - toCore.bearing) < 1.5)
        #expect(notes.first?.contains("from start (the observer)") == true && notes.first?.contains("core 3.") == true, "\(notes)")
        // No core near a point far away.
        let far = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"lat": 60.0, "lon": 20.0, "radius_km": 5}}}]}"#)
        await #expect(throws: ToolFailure.self) { _ = try await box.resolveSectionThrough(far, context: .detached()) }
    }

    @Test(.requiresMetal)
    func trackMissingAtTheShownTimeIsNoted() async throws {
        let (box, _) = try #require(try Self.load(later: true))
        let doc = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"cell": 0}}}]}"#)
        let (resolved, notes) = try await box.resolveSectionThrough(doc, context: .detached())
        #expect(Self.point(resolved["viewports"]?[0]?["section"]?["end"]) != nil)
        #expect(notes.contains { $0.contains("Track 0 is not present at") && $0.contains("through its core at") }, "\(notes)")
        let missing = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"cell": 7}}}]}"#)
        await #expect(throws: ToolFailure.self) { _ = try await box.resolveSectionThrough(missing, context: .detached()) }
    }

    @Test func schemaTakesTheCellForms() throws {
        for good in [#"{"viewports": [{"index": 1, "section": {"through": {"cell": 3}}}]}"#,
                     #"{"viewports": [{"index": 1, "section": {"start": {"lat": 61, "lon": 24}, "through": {"lat": 61.2, "lon": 24.1, "radius_km": 10}}}]}"#,
                     #"{"viewports": [{"index": 1, "section": {"through": {"lat": 61.2, "lon": 24.1, "bearing_deg": 90}}}]}"#] {
            #expect(SchemaValidator.validate(try Self.json(good), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(good)")
        }
        #expect(!SchemaValidator.validate(try Self.json(#"{"viewports": [{"section": {"through": {"cell": "big"}}}]}"#),
                                          against: MCPToolbox.viewSchema, path: "view").isEmpty)
    }
}

/// render_animation showed "VRADDH · 0.4° · 125 m" for a view asking 0.5°: each frame's time step matched the sweep
/// by "same elevation (±0.1°), highest Nyquist", and FMI's 0.4° 125 m sweep (Nyquist 48 m/s) is within 0.1° of 0.5°.
struct AnimationSweepTests {
    /// Utö-like: 0.5° 500 m (Nyquist 16), 0.7° 500 m, 0.4° 125 m (Nyquist 48), all with DBZH and VRADH.
    static func volume(time: Date) -> RadarVolume {
        let rays = 36, bins = 40
        func sweep(_ elevation: Double, step: Double, nyquist: Double) -> Sweep {
            let z = MomentEncoder.encode([Float](repeating: 30, count: rays * bins), rays: rays, bins: bins, quantity: .dbzh,
                                         encoding: DerivedEncoding.decibel)
            let v = MomentEncoder.encode([Float](repeating: 5, count: rays * bins), rays: rays, bins: bins, quantity: .vradh,
                                         encoding: DerivedEncoding.velocity)
            return Sweep(sourceIndex: 1, elevation: elevation, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: step,
                         azimuthStart: (0..<rays).map { Float($0 * 10) }, azimuthStop: (0..<rays).map { Float($0 * 10 + 10) },
                         hasMeasuredAzimuths: true, nyquistVelocity: nyquist, moments: [.dbzh: z, .vradh: v])
        }
        return RadarVolume(site: CellSectionTests.site, nominalTime: time,
                           sweeps: [sweep(0.5, step: 500, nyquist: 16), sweep(0.7, step: 500, nyquist: 16), sweep(0.4, step: 125, nyquist: 48)],
                           beamWidthH: 1, beamWidthV: 1)
    }

    @Test(.requiresMetal)
    func elevationAskedHoldsAcrossTimeSteps() throws {
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        var keys: [String] = []
        for k in 0..<3 {
            let url = URL(fileURLWithPath: "/synthetic/uto-\(k).h5")
            let volume = Self.volume(time: CellSectionTests.t0.addingTimeInterval(Double(k) * 300))
            model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(volume, context: model.context),
                                   timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
            keys.append(url.path)
        }
        let notes = try box.applyView(CellSectionTests.json(#"{"viewports": [{"index": 0, "quantity": "VRADH", "elevation": 0.5}]}"#))
        #expect(notes.isEmpty, "\(notes)")
        #expect(model.currentSweep(0)?.elevation == 0.5 && model.currentSweep(0)?.rangeStep == 500)
        // The frames of a loop: every time step keeps 0.5° 500 m (it took 0.4° 125 m, the higher Nyquist).
        for key in keys {
            model.showVolume(key: key)
            #expect(model.currentSweep(0)?.elevation == 0.5 && model.currentSweep(0)?.rangeStep == 500, "\(key)")
        }
        // Asked for 0.4°: 0.4° 125 m, and it stays there too.
        _ = try box.applyView(CellSectionTests.json(#"{"viewports": [{"index": 0, "elevation": 0.4}]}"#))
        for key in keys.reversed() {
            model.showVolume(key: key)
            #expect(model.currentSweep(0)?.rangeStep == 125, "\(key)")
        }
    }
}
