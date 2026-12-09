import Foundation
import RadarCore
import RadarMCP
import RadarRender
import Testing
@testable import RadarView

// MARK: MCP (M7)

/// Argument handling of the MCP tools added for the weak-signal case: colour ranges, annotations, loop frame sizes,
/// the high-Nyquist low-sweep mark and couplet continuity.
@Suite(.timeLimit(.minutes(1)))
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
        for bad in [#"{"overlays": {"labels": "many"}}"#, #"{"links": {"cursor": false}}"#,
                    #"{"annotations": {"add": [{"type": "rings", "lat": 61.5}]}}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(bad)")
        }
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
}
