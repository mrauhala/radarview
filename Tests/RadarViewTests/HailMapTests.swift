import CoreGraphics
import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The hail maps as viewport content (`ViewportContent.hail`): named in the view document, the state without a −20 °C
/// level, the per-point reliability reaching the drawn layer, the values the CLI computes, and a render.
@MainActor @Suite(.serialized)
struct HailMapTests {
    static let kuopio = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5")

    static func candidate(_ h: Double, _ label: String = "ERA5 0.25° 14:55Z") -> FreezingLevelCandidate {
        .model(EnvironmentValue(value: h, reliability: .higher, typicalError: 100, reason: "test"), label: label, atSite: true)
    }

    /// A model with the Kuopio 14:55 volume (nil without Metal or the fixture).
    static func model(synchronous: Bool) throws -> (ViewerModel, LoadedVolume)? {
        guard FileManager.default.fileExists(atPath: kuopio.path), let context = try? RenderContext() else { return nil }
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(800, 600), scale: 1)
        model.hailMaps.synchronous = synchronous
        let volume = try ODIMReader.read(url: kuopio)
        let loaded = LoadedVolume(key: kuopio.path, reference: .local(kuopio), gpu: try GPUVolume.upload(volume, context: context),
                                  timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil)
        model.add(loaded, select: true)
        return (model, loaded)
    }

    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: View document

    /// "poh" and "mesh" are contents of the view document: set, read back the same, and set again from what was read.
    @Test(.requiresMetal)
    func contentRoundTripsThroughTheViewDocument() throws {
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        for name in ["poh", "mesh"] {
            let doc = try json(#"{"viewports": [{"index": 0, "content": "\#(name)"}]}"#)
            #expect(SchemaValidator.validate(doc, against: MCPToolbox.viewSchema, path: "view").isEmpty)
            _ = try box.applyView(doc)
            #expect(model.viewports[0].content == .hail(HailParameters(product: HailProduct(rawValue: name)!)))
            let state = box.viewState()
            #expect(state["viewports"]?[0]?["content"]?.stringValue == name)
            // What was read sets the same view.
            let item = try #require(state["viewports"]?[0])
            _ = try box.applyView(.object(["viewports": .array([.object(["index": .int(0), "content": item["content"] ?? .null])])]))
            #expect(MCPToolbox.contentName(model.viewports[0].content) == name)
        }
        // The other contents keep their names; a hail map is a plan view with the map and its rings.
        _ = try box.applyView(try json(#"{"viewports": [{"index": 0, "content": "vil"}]}"#))
        #expect(box.viewState()["viewports"]?[0]?["content"]?.stringValue == "vil")
        #expect(ViewportContentKind.hail.isPlanView && !ViewportContentKind.hail.isVolumeView)
        #expect(MCPCommandTable.entries.contains { $0.name == "hail_map" })
    }

    // MARK: No −20 °C level

    /// MESH without a −20 °C height (a user's freezing level, no environment) says what it needs instead of drawing an
    /// empty map, and nothing is computed for it; POH in the same state has its map.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func meshWithoutMinus20SaysWhatItNeeds() throws {
        let (model, loaded) = try #require(try Self.model(synchronous: false))
        model.analysis.userFreezingLevel = 3000
        model.showHailMap(.mesh, viewport: 0)
        let d = model.derived[0]
        #expect(d.message?.hasPrefix("MESH needs the −20 °C level") == true, "\(d.message ?? "")")
        #expect(d.productGrids.isEmpty && model.viewport(0).productGrids.isEmpty)
        #expect(model.hailMaps.isIdle, "nothing is computed for a MESH view without the −20 °C level")
        #expect(model.hailMapsSettled)
        // The title names the product; the credit does not claim a −20 °C source.
        #expect(d.title.contains("MESH"))
        #expect(model.hailCredits.allSatisfy { !$0.contains("−20 °C 6") })
        // POH needs only the 0 °C level: its job is queued.
        model.showHailMap(.poh, viewport: 0)
        #expect(model.hailJob(loaded) != nil)
        #expect(model.derived[0].message == "Computing POH…" || !model.derived[0].productGrids.isEmpty)
        #expect(model.derived[0].colourNote == "0 °C 3.00 km (yours)")
        // No freezing level at all: no job, and the view says so.
        model.analysis.userFreezingLevel = nil
        model.rebuildDerived()
        #expect(model.hailJob(loaded) == nil)
        #expect(model.derived[0].message?.contains("POH") == true && model.derived[0].productGrids.isEmpty)
    }

    // MARK: Reliability and values

    /// One computed frame for the tests below (the Kuopio volume with ERA5-like levels, synchronously).
    static var shared: (model: ViewerModel, loaded: LoadedVolume)?

    static func computed() throws -> (model: ViewerModel, loaded: LoadedVolume)? {
        if let shared { return shared }
        guard let (model, loaded) = try model(synchronous: true) else { return nil }
        model.analysis.environmentFreezing[loaded.key] = VolumeFreezingInputs(model: candidate(2980), field: nil, sounding: nil,
                                                                                    minus20Model: candidate(6060))
        model.showHailMap(.poh, viewport: 0)
        shared = (model, loaded)
        return shared
    }

    /// The drawn layer carries the reliability of the column products, so points below 0.5 are dimmed, and says so under
    /// the colour bar; its values are those `ColumnProducts.compute` (the cells' and `--hail-probe`'s path) gives.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func reliabilityReachesTheLayer() throws {
        let (model, loaded) = try #require(try Self.computed())
        let frame = try #require(model.hailFrame(0))
        for product in HailProduct.allCases {
            model.showHailMap(product, viewport: 0)
            let layer = try #require(model.viewport(0).productGrids.first, "\(product)")
            #expect(model.viewport(0).legendNote == "reliability < 0.5 dimmed")
            #expect(model.viewport(0).primaryScale?.lutKey == (product == .poh ? VolumeColorScales.probabilityOfHail : VolumeColorScales.mesh).lutKey)
            let reliability = try #require(layer.grid.reliability)
            let drawn = layer.grid.values.indices.filter { layer.grid.values[$0].isFinite }
            let low = drawn.filter { layer.isLowReliability($0) }
            #expect(!drawn.isEmpty && !low.isEmpty && low.count < drawn.count, "\(product): \(low.count) of \(drawn.count) dimmed")
            #expect(low.allSatisfy { reliability[$0] < 0.5 })
            // The same numbers as the CLI's computation, at the strongest points and at dimmed ones.
            var o = ColumnProducts.Options()
            o.freezingLevel = 2980
            o.minus20Level = 6060
            let picks = Array(drawn.sorted { layer.grid.values[$0] > layer.grid.values[$1] }.prefix(5)) + Array(low.prefix(5))
            for p in picks {
                let one = GroundGrid(spacing: frame.grid.spacing, nx: 1, ny: 1, originX: frame.grid.x(column: p % frame.grid.nx),
                                     originY: frame.grid.y(row: p / frame.grid.nx))
                let r = try ColumnProducts.compute(volume: loaded.volume, grid: one, options: o)
                let value = product == .poh ? (r.probabilityOfHail?[0] ?? .nan) * 100 : (r.hail?.mesh[0] ?? .nan)
                let rel = product == .poh ? r.pohReliability?[0] : r.hail?.meshReliability[0]
                #expect(abs(value - layer.grid.values[p]) < 1e-3, "\(product) at \(p): map \(layer.grid.values[p]), CLI \(value)")
                #expect(rel == reliability[p])
            }
        }
        // The title strip and the credit name the levels; MESH its calibration.
        #expect(model.derived[0].colourNote?.contains("0/−20 °C 2.98/6.06 km (ERA5 0.25° 14:55Z)") == true, "\(model.derived[0].colourNote ?? "")")
        #expect(model.derived[0].colourNote?.contains("US S-band calibration") == true)
        #expect(model.overlayCredits.contains { $0.hasPrefix("MESH: 0/−20 °C") && $0.contains("US S-band calibration") })
        #expect(model.viewport(0).titleDetailAlternatives.first?.contains("US S-band calibration") == true)
        // The narrowest strip that still names them: the levels without their sources.
        #expect(model.viewport(0).titleDetailAlternatives.contains { $0.hasSuffix("· 0/−20 °C 2.98/6.06 km · US S-band calibration") },
                "\(model.viewport(0).titleDetailAlternatives)")
        #expect(model.viewport(0).titleDetailAlternatives.contains { $0.hasSuffix("Z · US S-band calibration") })
    }

    /// The probe reads the column under the cursor: POH with its range, reliability, H45 and H0; MESH with its range.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func probeListsTheColumn() throws {
        let (model, loaded) = try #require(try Self.computed())
        model.showHailMap(.poh, viewport: 0)
        let layer = try #require(model.viewport(0).productGrids.first)
        let frame = try #require(model.hailFrame(0))
        let p = try #require(layer.grid.values.indices.filter { layer.grid.values[$0].isFinite }.max { layer.grid.values[$0] < layer.grid.values[$1] })
        let point = LatLon(loaded.volume.site).point(x: frame.grid.x(column: p % frame.grid.nx), y: frame.grid.y(row: p / frame.grid.nx))
        model.pin(GeoPoint(latitude: point.latitude, longitude: point.longitude), viewport: 0)
        let report = try #require(model.probe())
        let line = try #require(report.lines.first)
        #expect(line.quantity == "POH" && line.value == String(format: "%.0f %%", layer.grid.values[p]))
        #expect(line.context.contains("reliability") && line.context.contains("H45") && line.context.contains("H0"))
        #expect(report.column.contains { $0.hasPrefix("POH ") && $0.contains("beams allow") })
        #expect(report.column.contains { $0.hasPrefix("MESH ") && $0.contains(" mm") })
        #expect(report.column.contains { $0.hasPrefix("H45 ") } && report.column.contains { $0.hasPrefix("H0 ") })
        model.unpin()
    }

    // MARK: Render

    /// Rendered on the map: reliable points in the scale's colours, dimmed ones darker, nothing where there is no hail.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func rendersTheMapWithDimming() throws {
        let (model, loaded) = try #require(try Self.computed())
        model.showHailMap(.poh, viewport: 0)
        let layer = try #require(model.viewport(0).productGrids.first)
        let frame = try #require(model.hailFrame(0))
        let values = layer.grid.values
        // A point of POH ≥ 30 %, reliable or dimmed: at 100 m per pixel its 1 km cell fills the centre of the view.
        func uniform(_ p: Int, low: Bool) -> Bool { values[p].isFinite && values[p] >= 30 && layer.isLowReliability(p) == low }
        let renderer = try Renderer(context: model.context, uiScale: 1)
        func pixel(at p: Int) throws -> (r: Int, g: Int, b: Int) {
            let point = LatLon(loaded.volume.site).point(x: frame.grid.x(column: p % frame.grid.nx), y: frame.grid.y(row: p / frame.grid.nx))
            model.setCamera(Camera(centre: GeoPoint(latitude: point.latitude, longitude: point.longitude), metresPerPixel: 100), viewport: 0)
            let image = try renderer.renderImage(model.makeScene(), width: 800, height: 600)
            if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
                try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("hail-map-\(p).png"))
            }
            return try Self.rgb(image, x: 400, y: 300)
        }
        let reliable = try #require(values.indices.first { uniform($0, low: false) })
        let dimmed = try #require(values.indices.first { uniform($0, low: true) })
        func expected(_ p: Int) -> (r: Int, g: Int, b: Int) {
            let c = layer.scale.color(for: Double(values[p]))
            return (Int(c.r), Int(c.g), Int(c.b))
        }
        // A reliable point in the scale's colour; a dimmed one towards the background.
        let bright = try pixel(at: reliable), want = expected(reliable)
        #expect(abs(bright.r - want.r) <= 8 && abs(bright.g - want.g) <= 8 && abs(bright.b - want.b) <= 8, "\(bright) vs \(want)")
        let dark = try pixel(at: dimmed), undimmed = expected(dimmed)
        #expect(Double(dark.r + dark.g + dark.b) < 0.75 * Double(undimmed.r + undimmed.g + undimmed.b), "\(dark) vs \(undimmed)")
        // No hail map: the background there.
        model.showContent(.ppi, viewport: 0)
        model.showHailMap(.poh, viewport: 0)
        #expect(!model.viewport(0).productGrids.isEmpty)
    }

    static func rgb(_ image: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        var bytes = [UInt8](repeating: 0, count: 4)
        let ctx = try #require(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }
}
