import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarData
import RadarRender
import Testing
@testable import RadarView

/// Sections through a cell: `section.through.cell` / `radius_km` in the view document and in cross_section_data (one
/// resolver), `aim` max (the maximum, the default) or top (the tallest strong echo), the observer start, a track
/// missing at the shown time; and the viewer's "Section Through Selected Cell".
struct CellSectionTests {
    static let site = RadarSite(id: "test", name: "Test", latitude: 61.9, longitude: 25.0, height: 100)
    static let t0 = Date(timeIntervalSince1970: 1_750_000_000)

    /// One sweep's echo: `peak` dBZ at (x, y) km from the radar (east, north), falling 3 dB per km to 6 km.
    struct Layer {
        var elevation: Double, peak: Double, x: Double, y: Double
        var step = 500.0
    }

    /// A tilted storm 45–48 km NNE of the radar: 60 dBZ at (20, 40) km on 0.5° and 1.5°, 54 / 52 dBZ at (23, 42) km
    /// on 3° and 5°.
    static let tiltedNNE = [Layer(elevation: 0.5, peak: 60, x: 20, y: 40), Layer(elevation: 1.5, peak: 60, x: 20, y: 40),
                            Layer(elevation: 3, peak: 54, x: 23, y: 42), Layer(elevation: 5, peak: 52, x: 23, y: 42)]

    /// Utö-like (18 Jul 2017 10:05, where the 60.5 dBZ maximum lay 50° from the tallest strong echo as the observer saw
    /// them): the maximum, 62 dBZ low down at (14, 40) km on 0.5° and on a 0.4° 125 m sweep; the tallest strong echo
    /// 7 km east, 56 dBZ on 5° at (21, 40) km; and on the 125 m sweep a point target of 80 dBZ (33 dB above the 0.5°
    /// there) at `spike`. From `observer` the maximum is at 343°, the top at 22°, the point target at 8°.
    static let apart = [Layer(elevation: 0.4, peak: 62, x: 14, y: 40, step: 125), Layer(elevation: 0.5, peak: 62, x: 14, y: 40),
                        Layer(elevation: 1.5, peak: 58, x: 16, y: 40), Layer(elevation: 3, peak: 57, x: 19, y: 40),
                        Layer(elevation: 5, peak: 56, x: 21, y: 40)]
    static let spike = (x: 18.0, y: 37.0)
    static let observer = (x: 17.0, y: 30.0)

    /// The storm of `layers` (none with `cell` false); with `spike`, an 80 dBZ gate there on the 125 m sweep.
    static func storm(time: Date, cell: Bool, layers: [Layer] = tiltedNNE, spike: (x: Double, y: Double)? = nil) -> RadarVolume {
        let rays = 360
        let sweeps = layers.map { l in
            let bins = Int(60_000 / l.step)
            var values = [Float](repeating: MomentEncoder.undetect, count: rays * bins)
            var nearest = (d: Double.infinity, gate: 0)
            if cell {
                for ray in 0..<rays {
                    let a = (Double(ray) + 0.5) * .pi / 180
                    for bin in 0..<bins {
                        let s = BeamGeometry.standard.groundDistance(range: (Double(bin) + 0.5) * l.step, elevation: l.elevation)
                        let d = hypot(s * sin(a) - l.x * 1000, s * cos(a) - l.y * 1000)
                        if d < 6000 { values[ray * bins + bin] = Float(l.peak - 3 * d / 1000) }
                        if let spike, l.step < 400 {
                            let ds = hypot(s * sin(a) - spike.x * 1000, s * cos(a) - spike.y * 1000)
                            if ds < nearest.d { nearest = (ds, ray * bins + bin) }
                        }
                    }
                }
                if nearest.d.isFinite { values[nearest.gate] = 80 }
            }
            let moment = MomentEncoder.encode(values, rays: rays, bins: bins, quantity: .dbzh, encoding: DerivedEncoding.decibel)
            return Sweep(sourceIndex: 1, elevation: l.elevation, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: l.step,
                         azimuthStart: (0..<rays).map { Float($0) }, azimuthStop: (0..<rays).map { Float($0 + 1) },
                         hasMeasuredAzimuths: true, moments: [.dbzh: moment])
        }
        return RadarVolume(site: site, nominalTime: time, sweeps: sweeps, beamWidthH: 1, beamWidthV: 1)
    }

    /// A toolbox with the storm at t0 and, with `later`, a volume without it 5 min later (shown).
    static func load(later: Bool = false, layers: [Layer] = tiltedNNE, spike: (x: Double, y: Double)? = nil) throws -> (MCPToolbox, ViewerModel)? {
        guard let (box, model) = try MCPFollowUpTests.makeBox() else { return nil }
        var volumes = [storm(time: t0, cell: true, layers: layers, spike: spike)]
        if later { volumes.append(storm(time: t0.addingTimeInterval(300), cell: false, layers: layers)) }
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

    /// The point (x, y) km east and north of the radar.
    static func geo(_ x: Double, _ y: Double) -> GeoPoint {
        let p = LatLon(latitude: site.latitude, longitude: site.longitude).destination(azimuth: atan2(x, y) * 180 / .pi, distance: hypot(x, y) * 1000)
        return GeoPoint(latitude: p.latitude, longitude: p.longitude)
    }

    /// How far `p` lies off the line from `start` towards `end` (m).
    static func offLine(_ p: GeoPoint, start: GeoPoint, end: GeoPoint) -> Double {
        let line = Sphere.distanceAndBearing(from: start, to: end), to = Sphere.distanceAndBearing(from: start, to: p)
        return abs(to.distance * sin((to.bearing - line.bearing) * .pi / 180))
    }

    static func section(_ text: String, _ box: MCPToolbox) async throws -> (start: GeoPoint, end: GeoPoint, notes: [String]) {
        let (resolved, notes) = try await box.resolveSectionThrough(json(text), context: .detached())
        let s = resolved["viewports"]?[0]?["section"]
        #expect(s?["through"] == nil)
        return (try #require(point(s?["start"])), try #require(point(s?["end"])), notes)
    }

    @Test(.requiresMetal)
    func throughTheMaximumAlongTheRadialOrTheTop() async throws {
        let (box, model) = try #require(try Self.load())
        let radar = GeoPoint(latitude: Self.site.latitude, longitude: Self.site.longitude)
        // Aim max (the default): from the radar through the 60 dBZ maximum at (20, 40) km, on past it.
        let doc = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"cell": 0}}}]}"#)
        let (resolved, notes) = try await box.resolveSectionThrough(doc, context: .detached())
        let section = resolved["viewports"]?[0]?["section"]
        #expect(section?["through"] == nil)
        let start = try #require(Self.point(section?["start"])), end = try #require(Self.point(section?["end"]))
        #expect(Sphere.distanceAndBearing(from: radar, to: start).distance < 100)
        let toEnd = Sphere.distanceAndBearing(from: radar, to: end)
        let maxBearing = atan2(20.0, 40.0) * 180 / .pi, maxDistance = hypot(20_000.0, 40_000)
        #expect(abs(toEnd.bearing - maxBearing) < 1, "\(toEnd.bearing)")
        #expect(abs(toEnd.distance - (maxDistance + max(10_000, maxDistance / 4))) < 1500, "\(toEnd.distance)")
        let note = try #require(notes.first)
        #expect(note.contains("section through track 0 at ") && note.contains(": maximum ") && note.contains("along the radial from test") && note.contains("aim max:"), "\(note)")
        #expect(note.contains(String(format: "bearing %.0f°", maxBearing)) || note.contains(String(format: "bearing %.0f°", maxBearing - 1)), "\(note)")
        // Applied: the section viewport shows that line.
        _ = try box.applyView(resolved)
        let p = try #require(model.sectionParameters(0))
        #expect(Sphere.distanceAndBearing(from: p.start, to: start).distance < 50 && Sphere.distanceAndBearing(from: p.end, to: end).distance < 50)

        // Aim top: through the 5° maximum at (23, 42) km (the highest sweep within 10 dB of 60), 2° clockwise.
        let top = try await Self.section(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"cell": 0, "aim": "top"}}}]}"#, box)
        let topBearing = atan2(23.0, 42.0) * 180 / .pi
        let toTopEnd = Sphere.distanceAndBearing(from: radar, to: top.end)
        #expect(abs(toTopEnd.bearing - topBearing) < 1 && abs(toTopEnd.bearing - toEnd.bearing) > 1.5, "\(toTopEnd.bearing) vs \(toEnd.bearing)")
        let topNote = try #require(top.notes.first)
        #expect(topNote.contains("tallest strong echo 5") && topNote.contains("(5° 500 m, ") && topNote.contains("; cell maximum ")
                && topNote.contains("aim top:"), "\(topNote)")
    }

    @Test(.requiresMetal)
    func cellNearAPointAndFromAnObserver() async throws {
        let (box, _) = try #require(try Self.load())
        let maximum = Self.geo(20, 40), top = Self.geo(23, 42)
        let observer = Self.geo(40, 0)
        // A point 3 km north of the top: radius_km takes the cell whose aimed point is nearest within the radius.
        let doc = String(format: #"{"viewports": [{"index": 0, "content": "section", "section": {"start": {"lat": %.5f, "lon": %.5f}, "#
                         + #""through": {"lat": %.5f, "lon": %.5f, "radius_km": 8%@}}}]}"#,
                         observer.latitude, observer.longitude, top.latitude + 0.03, top.longitude, "")
        let line = try await Self.section(doc, box)
        #expect(Sphere.distanceAndBearing(from: observer, to: line.start).distance < 50)
        // The line from the observer passes the maximum (aim max) and misses the top by more than a gate.
        #expect(Self.offLine(maximum, start: line.start, end: line.end) < 400, "\(Self.offLine(maximum, start: line.start, end: line.end))")
        #expect(Self.offLine(top, start: line.start, end: line.end) > 1000)
        #expect(line.notes.first?.contains("from start (the observer)") == true && line.notes.first?.contains("(maximum ") == true
                && line.notes.first?.contains("km from the point asked") == true, "\(line.notes)")
        // Aim top: the same request through the top instead.
        let topLine = try await Self.section(doc.replacingOccurrences(of: #""radius_km": 8"#, with: #""radius_km": 8, "aim": "top""#), box)
        #expect(Self.offLine(top, start: topLine.start, end: topLine.end) < 400 && Self.offLine(maximum, start: topLine.start, end: topLine.end) > 1000)
        #expect(topLine.notes.first?.contains("(top ") == true, "\(topLine.notes)")
        // No cell near a point far away.
        let far = try Self.json(#"{"viewports": [{"index": 0, "content": "section", "section": {"through": {"lat": 60.0, "lon": 20.0, "radius_km": 5}}}]}"#)
        await #expect(throws: ToolFailure.self) { _ = try await box.resolveSectionThrough(far, context: .detached()) }
        // aim names a cell's point: refused with a line through a point and bearing.
        let stray = try Self.json(#"{"viewports": [{"index": 0, "section": {"through": {"lat": 62, "lon": 25, "bearing_deg": 10, "aim": "top"}}}]}"#)
        await #expect(throws: ToolFailure.self) { _ = try await box.resolveSectionThrough(stray, context: .detached()) }
    }

    /// Utö 18 Jul 2017 10:05: the section "through the core" ran at 339° through the band's western part while the cell's
    /// 60.5 dBZ maximum lay at 29°. Here the maximum and the tallest strong echo lie 7 km apart (38° apart as the
    /// observer sees them), with a point target beside both.
    @Test(.requiresMetal)
    func maximumAndTallestEchoApart() async throws {
        let (box, _) = try #require(try Self.load(layers: Self.apart, spike: Self.spike))
        let observer = Self.geo(Self.observer.x, Self.observer.y)
        let maximum = Self.geo(14, 40), top = Self.geo(21, 40), spike = Self.geo(Self.spike.x, Self.spike.y)
        let doc = String(format: #"{"viewports": [{"index": 0, "content": "section", "section": {"start": {"lat": %.5f, "lon": %.5f}, "#
                         + #""through": {"cell": 0%@}}}]}"#, observer.latitude, observer.longitude, "")
        // Aim max: through the 62 dBZ maximum; not through the 80 dBZ point target, nor the top.
        let line = try await Self.section(doc, box)
        let bearing = Sphere.distanceAndBearing(from: line.start, to: line.end).bearing
        #expect(abs(bearing - Sphere.distanceAndBearing(from: observer, to: maximum).bearing) < 2, "\(bearing)")
        #expect(Self.offLine(maximum, start: line.start, end: line.end) < 400)
        #expect(Self.offLine(top, start: line.start, end: line.end) > 4000 && Self.offLine(spike, start: line.start, end: line.end) > 2000)
        let note = try #require(line.notes.first)
        #expect(note.contains(": maximum 6") && !note.contains("80.") && note.contains("from start (the observer)"), "\(note)")
        // The point target is a member of the cell, left out of its maximum (not simply outside it).
        let cells = try #require(try await box.listCells(MCPArguments([:]), .detached()).structured?["cells"]?.arrayValue)
        #expect(cells.count == 1 && cells[0]["max_dbz_left_out"]?.arrayValue?.first?.stringValue?.contains("point target of 80.0 dBZ") == true,
                "\(String(describing: cells.first?["max_dbz_left_out"]))")
        // Aim top: through the 5° maximum, 7 km east of the maximum.
        let topLine = try await Self.section(doc.replacingOccurrences(of: #""cell": 0"#, with: #""cell": 0, "aim": "top""#), box)
        #expect(Self.offLine(top, start: topLine.start, end: topLine.end) < 400 && Self.offLine(maximum, start: topLine.start, end: topLine.end) > 4000)
        #expect(topLine.notes.first?.contains("tallest strong echo 5") == true && topLine.notes.first?.contains("(5° 500 m") == true, "\(topLine.notes)")
    }

    /// cross_section_data takes the section viewport's cell forms through the same resolver.
    @Test(.requiresMetal)
    func crossSectionDataThroughACell() async throws {
        let (box, _) = try #require(try Self.load(layers: Self.apart, spike: Self.spike))
        let observer = Self.geo(Self.observer.x, Self.observer.y)
        let maximum = Self.geo(14, 40), top = Self.geo(21, 40)
        let from = String(format: #""start": {"lat": %.5f, "lon": %.5f}"#, observer.latitude, observer.longitude)
        func run(_ args: String) async throws -> (data: JSONValue, text: String) {
            let r = try await box.crossSection(MCPArguments(Self.json("{" + args + "}")), .detached())
            return (try #require(r.structured), r.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined())
        }
        let (data, text) = try await run(from + #", "through": {"cell": 0}"#)
        let start = try #require(Self.point(data["start"])), end = try #require(Self.point(data["end"]))
        // The same line as the section viewport's through the same cell.
        let viewport = try await Self.section(#"{"viewports": [{"index": 0, "content": "section", "section": {"#
                                              + from + #", "through": {"cell": 0}}}]}"#, box)
        #expect(Sphere.distanceAndBearing(from: start, to: viewport.start).distance < 50
                && Sphere.distanceAndBearing(from: end, to: viewport.end).distance < 50)
        #expect(Self.offLine(maximum, start: start, end: end) < 400)
        // It names the point used, its value and sweep; the grid's maximum is that core.
        let aimed = try #require(data["through_cell"])
        #expect(aimed["aim"]?.stringValue == "max" && aimed["track_id"]?.intValue == 0 && aimed["from"]?.stringValue == "observer")
        let dbz = try #require(aimed["dbz"]?.doubleValue)
        #expect(dbz > 60 && dbz < 63 && aimed["elevation_deg"]?.doubleValue ?? 9 < 1 && aimed["height_km_msl"]?.doubleValue != nil, "\(aimed)")
        let sampled = try #require(Self.point(data["maximum"])), sampledValue = try #require(data["maximum"]?["value"]?.doubleValue)
        #expect(sampledValue > 55 && Sphere.distanceAndBearing(from: sampled, to: maximum).distance < 1500, "\(String(describing: data["maximum"]))")
        #expect(text.hasPrefix("Through track 0 at ") && text.contains(": maximum 6"), "\(text.prefix(300))")
        // Aim top and the radius form.
        let (topData, _) = try await run(from + #", "through": {"cell": 0, "aim": "top"}"#)
        #expect(topData["through_cell"]?["aim"]?.stringValue == "top" && topData["through_cell"]?["elevation_deg"]?.doubleValue == 5)
        let topStart = try #require(Self.point(topData["start"])), topEnd = try #require(Self.point(topData["end"]))
        #expect(Self.offLine(top, start: topStart, end: topEnd) < 400 && Self.offLine(maximum, start: topStart, end: topEnd) > 4000)
        let (near, _) = try await run(from + String(format: #", "through": {"lat": %.5f, "lon": %.5f, "radius_km": 5}"#, maximum.latitude + 0.01, maximum.longitude))
        #expect(Self.point(near["end"]).map { Sphere.distanceAndBearing(from: $0, to: end).distance < 50 } == true)
        // A line through a point and bearing as before; refusals.
        let (plain, _) = try await run(String(format: #""through": {"lat": %.5f, "lon": %.5f, "bearing_deg": 90, "length_km": 20}"#,
                                              maximum.latitude, maximum.longitude))
        #expect(plain["through_cell"] == nil && abs((plain["length_km"]?.doubleValue ?? 0) - 20) < 0.2)
        for bad in [from + #", "end": {"lat": 62.5, "lon": 25.5}, "through": {"cell": 0}"#, #""through": {"cell": 9}"#,
                    #""through": {"lat": 62.2, "lon": 25.3, "bearing_deg": 10, "aim": "top"}"#] {
            await #expect(throws: ToolFailure.self, "\(bad)") { _ = try await run(bad) }
        }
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
                     #"{"viewports": [{"index": 1, "section": {"through": {"cell": 3, "aim": "top"}}}]}"#,
                     #"{"viewports": [{"index": 1, "section": {"start": {"lat": 61, "lon": 24}, "through": {"lat": 61.2, "lon": 24.1, "radius_km": 10}}}]}"#,
                     #"{"viewports": [{"index": 1, "section": {"through": {"lat": 61.2, "lon": 24.1, "bearing_deg": 90}}}]}"#] {
            #expect(SchemaValidator.validate(try Self.json(good), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(good)")
        }
        for bad in [#"{"viewports": [{"section": {"through": {"cell": "big"}}}]}"#, #"{"viewports": [{"section": {"through": {"cell": 1, "aim": "core"}}}]}"#] {
            #expect(!SchemaValidator.validate(try Self.json(bad), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(bad)")
        }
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
