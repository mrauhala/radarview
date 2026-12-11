import Foundation
import RadarCore
import RadarMCP
import RadarRender
import Synchronization
import Testing
@testable import RadarView

// MARK: MCP (M7)

/// Argument handling of the MCP tools added for the weak-signal case: colour ranges, annotations, loop frame sizes,
/// the high-Nyquist low-sweep mark and couplet continuity.
/// The limit is only a hang guard: each test takes milliseconds, but the suite waits for the main actor, which a
/// loaded full run keeps busy for 40 s and more (one minute failed every test here at load average ~100).
@Suite(.timeLimit(.minutes(10)))
struct MCPArgumentTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: colour_range

    @Test func colourRangeByQuantityAndGroup() throws {
        let vraddh = Quantity("VRADDH")
        #expect(try MCPToolbox.parseColourRange(json(#"{"quantity": "VRADDH", "min": -8, "max": 8}"#))
            == .set(ScaleGroup(vraddh), vraddh, -8...8))
        // The velocity group is shared by VRADH, VRADDH and SRV: the group name and any member name the same group.
        let byGroup = try MCPToolbox.parseColourRange(json(#"{"group": "velocity", "min": -10, "max": 10}"#))
        guard case .set(let group, _, let range) = byGroup else { Issue.record("not a set: \(byGroup)"); return }
        #expect(group == ScaleGroup(vraddh) && group == ScaleGroup(.vradh) && range == -10...10)
        #expect(try MCPToolbox.parseColourRange(json(#"{"quantity": "reflectivity", "min": 0, "max": 60}"#))
            == .set(ScaleGroup(.dbzh), .dbzh, 0...60))
        #expect(try MCPToolbox.parseColourRange(json(#"{"quantity": "vraddh", "clear": true}"#)) == .clear(ScaleGroup(vraddh)))
    }

    @Test func colourRangeErrorsAreSentences() throws {
        for bad in [#"{"min": -8, "max": 8}"#, #"{"quantity": "VRADDH", "min": 8, "max": -8}"#,
                    #"{"quantity": "VRADDH", "min": -8}"#, #"{"group": "speed", "min": -8, "max": 8}"#] {
            #expect(throws: ToolFailure.self, "\(bad)") { try MCPToolbox.parseColourRange(json(bad)) }
        }
        // Categorical colours (hydrometeor class, fold number) have no range: a note, not an error.
        #expect(try MCPToolbox.parseColourRange(json(#"{"quantity": "VFOLD", "min": 0, "max": 3}"#)) == .categorical(Quantity("VFOLD")))
    }

    /// The view schema takes one range or a list (its items are checked when applied), links, labels and annotations.
    @Test func viewSchemaAcceptsTheNewParts() throws {
        let good = try json("""
            {"colour_range": [{"quantity": "VRADDH", "min": -8, "max": 8}, {"group": "reflectivity", "clear": true}],
             "links": {"elevation": false}, "overlays": {"labels": "dense"},
             "annotations": {"clear": true, "add": [{"type": "rings", "lat": 61.5, "lon": 23.7, "radii_km": [10, 20]}]}}
            """)
        #expect(SchemaValidator.validate(good, against: MCPToolbox.viewSchema, path: "view").isEmpty)
        #expect(SchemaValidator.validate(try json(#"{"colour_range": {"quantity": "VRADDH", "min": -8, "max": 8}}"#),
                                         against: MCPToolbox.viewSchema, path: "view").isEmpty)
        for bad in [#"{"overlays": {"labels": "many"}}"#, #"{"links": {"zoom": false}}"#,
                    #"{"annotations": {"add": [{"type": "rings", "lat": 61.5}]}}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(bad)")
        }
        // The cursor link is always on: get_view_state's links.cursor is read-only, taken back and ignored.
        #expect(SchemaValidator.validate(try json(#"{"links": {"cursor": false}}"#), against: MCPToolbox.viewSchema, path: "view").isEmpty)
        #expect(MCPToolbox.withoutReadOnlyKeys(try json(#"{"links": {"cursor": false}}"#)) == ["links": [:]])
    }

    // MARK: annotations

    @Test func observerAnnotations() throws {
        let rays = try MCPAnnotation.parse(json("""
            {"type": "rays", "id": "sight", "lat": 61.497, "lon": 23.725, "bearings_deg": [215, 229, 248], "length_km": 50, "colour": "Yellow"}
            """), number: 1)
        #expect(rays.kind == .rays && rays.bearings == [215, 229, 248] && rays.length == 50_000 && rays.colour == "yellow")
        // A marker, then per bearing a line and its label; the line ends 50 km away along the bearing.
        let drawn = AnnotationDrawing.mapAnnotations(rays)
        #expect(drawn.count == 1 + 2 * 3)
        let line = try #require(drawn.first { $0.points.count > 2 })
        let end = try #require(line.points.last)
        let (distance, azimuth) = LatLon(latitude: 61.497, longitude: 23.725)
            .distanceAndAzimuth(to: LatLon(latitude: end.latitude, longitude: end.longitude))
        #expect(abs(distance - 50_000) < 100 && abs(azimuth - 215) < 0.2, "\(distance) m at \(azimuth)°")

        let rings = try MCPAnnotation.parse(json(#"{"type": "rings", "lat": 61.497, "lon": 23.725, "radii_km": [10, 20, 30]}"#), number: 2)
        #expect(rings.id == "rings-2" && rings.radii == [10_000, 20_000, 30_000])
        let circles = AnnotationDrawing.mapAnnotations(rings).filter(\.closed)
        #expect(circles.count == 3 && circles.allSatisfy { $0.points.count == 180 })
        #expect(AnnotationDrawing.mapAnnotations(rings).contains { $0.label == ["20 km"] })

        let text = try MCPAnnotation.parse(json(#"{"type": "text", "lat": 61.365, "lon": 23.41, "label": "convergence line"}"#), number: 3)
        #expect(AnnotationDrawing.mapAnnotations(text).first?.label == ["convergence line"])
    }

    @Test func annotationErrors() throws {
        for bad in [#"{"type": "rays", "lat": 61, "lon": 23}"#, #"{"type": "rings", "lat": 61, "lon": 23, "radii_km": [-1]}"#,
                    #"{"type": "text", "lat": 61, "lon": 23}"#, #"{"type": "point", "lat": 95, "lon": 23}"#,
                    #"{"type": "point", "lat": 61, "lon": 23, "colour": "purple"}"#, #"{"type": "arrow", "lat": 61, "lon": 23}"#,
                    #"{"type": "rays", "lat": 61, "lon": 23, "bearings_deg": [400]}"#] {
            #expect(throws: ToolFailure.self, "\(bad)") { try MCPAnnotation.parse(json(bad), number: 1) }
        }
    }

    // MARK: render_animation frame size

    @Test func loopFrameSizes() throws {
        func size(_ args: String, _ layout: ViewportLayout) throws -> (width: Int, height: Int) {
            try MCPToolbox.frameSize(MCPArguments(json(args)), layout: layout)
        }
        // Side by side: 16:9 by default; one viewport: 4:3.
        #expect(try size("{}", .oneByTwo) == (1280, 720))
        #expect(try size("{}", .single) == (960, 720))
        #expect(try size(#"{"aspect": "16:9"}"#, .twoByTwo) == (1280, 720))
        #expect(try size(#"{"aspect": "1:1", "width": 800}"#, .single) == (800, 800))
        #expect(try size(#"{"frame_size": "1281x721"}"#, .single) == (1282, 722), "even sizes for H.264")
        #expect(throws: ToolFailure.self) { try size(#"{"frame_size": "4000x720"}"#, .single) }
        #expect(throws: ToolFailure.self) { try size(#"{"frame_size": "wide"}"#, .single) }
    }

    // MARK: High-Nyquist low sweeps

    @Test func highNyquistLowSweepIsMarked() {
        func sweep(_ elevation: Double, nyquist: Double, _ quantities: [String]) -> Sweep {
            let moments = Dictionary(uniqueKeysWithValues: quantities.map { name in
                (Quantity(name), MomentEncoder.encode([Float](repeating: 1, count: 4), rays: 2, bins: 2, quantity: Quantity(name),
                                                       encoding: DerivedEncoding.velocity))
            })
            return Sweep(sourceIndex: 1, elevation: elevation, rayCount: 2, binCount: 2, rangeStart: 0, rangeStep: 500,
                         azimuthStart: [0, 180], azimuthStop: [180, 360], hasMeasuredAzimuths: true, nyquistVelocity: nyquist,
                         moments: moments)
        }
        // fikan 13:20Z: 0.3° and 0.7° at NI 7.6, the extra dual-PRF 0.7° at NI 31.9, 4° at NI 39.8.
        let volume = RadarVolume(site: RadarSite(id: "fikan", name: "Ikaalinen", latitude: 61.77, longitude: 23.08, height: 153),
                                 nominalTime: Date(timeIntervalSince1970: 0), sweeps: [
                                    sweep(0.3, nyquist: 7.6, ["DBZH", "VRADH"]), sweep(0.7, nyquist: 7.6, ["DBZH", "VRADH"]),
                                    sweep(0.7, nyquist: 31.9, ["DBZH", "VRADH"]), sweep(0.7, nyquist: 31.9, ["DBZH"]),
                                    sweep(4.0, nyquist: 39.8, ["DBZH", "VRADH"]),
                                 ])
        #expect(MCPToolbox.highNyquistLowSweeps(volume) == [2])
    }

    // MARK: Beam geometry (probe, data_quality)

    /// Regression: `beam()` used the placeholder elevation of a terrain-following sweep and the horizontal beam width for
    /// the vertical extent. Now the ray at the point decides the elevation, and bottom/top use the vertical width.
    @Test func beamOnATerrainFollowingSweepUsesTheRayAtThePoint() throws {
        let rays = 360
        let start = (0..<rays).map { Float($0) }, stop = (0..<rays).map { Float(($0 + 1) % 360) }
        let elevations = (0..<rays).map { Float(0.5 + 1.2 * sin(Double($0) * .pi / 360)) }
        let sweep = Sweep(sourceIndex: 1, elevation: 0.8, rayCount: rays, binCount: 400, rangeStart: 0, rangeStep: 500,
                          azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true,
                          rayElevationStart: elevations, rayElevationStop: elevations)
        let site = RadarSite(id: "test", name: "Test", latitude: 50, longitude: 10, height: 100)
        let volume = RadarVolume(site: site, nominalTime: Date(), sweeps: [sweep], beamWidthH: 1.0, beamWidthV: 2.0)
        let beam = MCPToolbox.beam(volume, sweep: sweep, groundRange: 100_000, azimuth: 180.5)
        let e = sweep.rayElevation(180)
        #expect(abs((beam["elevation_deg"]?.doubleValue ?? 0) - e) < 0.01)
        #expect(beam["terrain_following"]?.boolValue == true && beam["declared_elevation_deg"]?.doubleValue == 0.8)
        let g = BeamGeometry.standard
        let slant = try #require(g.slantRange(groundDistance: 100_000, elevation: e))
        #expect(abs((beam["beam_centre_km_msl"]?.doubleValue ?? 0) - (100 + g.heightAboveAntenna(range: slant, elevation: e)) / 1000) < 0.01)
        // Vertical extent from the 2° vertical width, horizontal width from the 1° one.
        let top = (100 + g.heightAboveAntenna(range: slant, elevation: e + 1)) / 1000
        #expect(abs((beam["beam_top_km_msl"]?.doubleValue ?? 0) - top) < 0.01)
        #expect(abs((beam["beam_width_km"]?.doubleValue ?? 0) - slant * .pi / 180 / 1000) < 0.01)
        // An ordinary sweep keeps its elevation and no flag.
        let plain = Sweep(sourceIndex: 1, elevation: 0.8, rayCount: rays, binCount: 400, rangeStart: 0, rangeStep: 500,
                          azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true)
        let flat = MCPToolbox.beam(volume, sweep: plain, groundRange: 100_000, azimuth: 180.5)
        #expect(flat["elevation_deg"]?.doubleValue == 0.8 && flat["terrain_following"] == nil)
    }

    // MARK: Cancellation

    /// Regression: the long tools' searches ran in plain detached tasks, which do not inherit cancellation, so a
    /// cancelled (or revoked) find_couplets / list_cells / cross_section_data ran to the end. `offMain` cancels them.
    @Test func offMainWorkStopsWhenTheCallIsCancelled() async throws {
        // When the work saw the cancellation, timed on its own thread (the test's main actor may be busy with other
        // tests, which would delay only the hand-back of the result).
        nonisolated final class StopTime: Sendable { let instant = Mutex<ContinuousClock.Instant?>(nil) }
        let stopped = StopTime()
        let call = Task.detached { () -> Int in
            try await MCPToolbox.offMain { flag -> Int in
                var spins = 0
                while !flag.isSet, spins < 60_000 {      // at most a minute
                    spins += 1
                    usleep(1000)
                }
                stopped.instant.withLock { $0 = .now }
                return spins
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = ContinuousClock.now
        call.cancel()
        let result = await call.result
        let stop = try #require(stopped.instant.withLock { $0 })
        #expect(cancelled.duration(to: stop) < .seconds(1))
        #expect(throws: CancellationError.self) { try result.get() }
        // The couplet scan checks the flag as it goes: once set, nothing more is searched.
        let flag = CancellationFlag()
        flag.set()
        let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: 360, binCount: 400, rangeStart: 0, rangeStep: 250,
                          azimuthStart: (0..<360).map { Float($0) }, azimuthStop: (0..<360).map { Float(($0 + 1) % 360) },
                          hasMeasuredAzimuths: true)
        let volume = RadarVolume(site: RadarSite(id: "t", name: "T", latitude: 60, longitude: 25, height: 100), nominalTime: Date(),
                                 sweeps: [sweep], beamWidthH: 1, beamWidthV: 1)
        #expect(MCPToolbox.scanCouplets(key: "k", time: Date(), volume: volume, sweeps: [0], centre: LatLon(latitude: 60.3, longitude: 25.1),
                                        radius: 50_000, minimumVrot: 0, cancelled: flag).couplets.isEmpty)
    }

    // MARK: sweep_data

    nonisolated static let terrainFollowingFixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/dwd/ras07-pcpng01_sweeph5onem_dbzh_00-2026120820353300-isn-10873-hd5.h5")

    /// Regression: sweep_data gave a terrain-following sweep's gates the heights of its placeholder elevation (0.80°:
    /// 2.67 km MSL at 100 km, azimuth 137°, for a beam at about 4.28 km). Also checks the write: the CSV is built
    /// under a temporary name and renamed over the target when complete (a failed write no longer leaves a truncated
    /// CSV under the final name), never written through an existing entry (a hard link's other name keeps its
    /// contents), and no temporary file is left behind.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: terrainFollowingFixture.path)))
    func sweepDataReplacesTheEntryAndUsesEachRaysElevation() throws {
        let volume = try ODIMReader.read(url: Self.terrainFollowingFixture)
        let sweep = volume.sweeps[0]
        #expect(sweep.isTerrainFollowing)
        let highest = (0..<sweep.rayCount).max { sweep.rayElevation($0) < sweep.rayElevation($1) } ?? 0
        let centre = LatLon(volume.site).destination(azimuth: Double(sweep.azimuthStart[highest]) + 0.5, distance: 100_000)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-data-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outside = directory.appendingPathComponent("outside.txt"), target = directory.appendingPathComponent("gates.csv")
        try Data("SECRET".utf8).write(to: outside)
        #expect(link(outside.path, target.path) == 0)

        let export = try MCPToolbox.writeSweepCSV(volume: volume, sweepIndex: 0, centre: centre, shape: (nil, nil, 600),
                                                  quantities: [.dbzh], maxGates: 10_000, header: ["# test"], to: target)
        #expect(export.rows > 0)
        #expect(try String(contentsOf: outside, encoding: .utf8) == "SECRET")
        let text = try String(contentsOf: target, encoding: .utf8)
        #expect(text.hasPrefix("# test\n"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["gates.csv", "outside.txt"])
        // lat, lon, ground km, slant km, azimuth, beam-centre height km MSL, ray, bin, DBZH
        let heights = text.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { Double($0.split(separator: ",", omittingEmptySubsequences: false)[5]) }
        #expect(heights.count == export.rows)
        for h in heights { #expect(abs(h - 4.279) < 0.12, "\(h) km") }
    }

    // MARK: --mcp --output-dir

    /// Regression: `--mcp --output-dir DIR` attached to the app window ignored DIR without a word (the app writes to
    /// its own output directory). It says so on stderr now.
    @MainActor @Test func outputDirIgnoredWhenAttachedIsReported() {
        #expect(MCPCommand.attachWarning(outputDir: nil) == nil)
        let warning = MCPCommand.attachWarning(outputDir: "/tmp/elsewhere") ?? ""
        #expect(warning.contains("--output-dir /tmp/elsewhere is ignored") && warning.contains("--headless"))
    }
}
