import CoreGraphics
import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

/// Sections, CAPPI and MAX as viewports: parameter edits, the sampler cache, panel alignment and drawing.
@Suite struct VolumeViewTests {
    static let volume = Synthetic.volume([
        Synthetic.sweep(rays: 360, bins: 400, rangeStep: 500, elevation: 0.5),
        Synthetic.sweep(rays: 360, bins: 400, rangeStep: 500, elevation: 1.5),
        Synthetic.sweep(rays: 360, bins: 400, rangeStep: 500, elevation: 3.0),
    ])
    static var site: GeoPoint { GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude) }

    static func distance(_ a: GeoPoint, _ b: GeoPoint) -> Double { Sphere.distanceAndBearing(from: a, to: b).distance }

    @Test func sectionEdits() {
        let p = VerticalSectionParameters.eastWest(through: Self.site, length: 100_000)
        #expect(abs(p.bearing - 90) < 1.5, "initial bearing of a great circle")
        #expect(Self.distance(p.midpoint, Self.site) < 50)

        // Translating keeps length and bearing and moves the grabbed point to the target.
        let target = Sphere.destination(from: Self.site, bearing: 200, distance: 30_000)
        let moved = p.translated(from: p.midpoint, to: target)
        #expect(abs(moved.length - p.length) < 5)
        #expect(Self.distance(moved.midpoint, target) < 50)

        // Rotating turns about the midpoint.
        let turned = p.rotated(by: 90)
        #expect(Self.distance(turned.midpoint, p.midpoint) < 50)
        #expect(abs(turned.length - p.length) < 5)
        #expect(abs(abs(turned.bearing - p.bearing) - 90) < 1)

        // A radial starts at the radar and runs along the azimuth.
        let radial = VerticalSectionParameters.radial(site: Self.volume.site, azimuth: 140, range: 250_000)
        #expect(Self.distance(radial.start, Self.site) < 1)
        #expect(abs(radial.bearing - 140) < 0.5)
        #expect(abs(radial.length - 250_000) < 10)

        // Slab: off at 0, edges drawn on plan views when on.
        #expect(p.slab == nil)
        var thick = p
        thick.slabHalfWidth = 2_000
        #expect(thick.slab?.halfWidth == 2_000)
        let traces = ViewportContent.verticalSection(thick).localizerTraces(site: nil, elevation: nil)
        #expect(traces.filter { if case .slabEdge = $0 { return true } else { return false } }.count == 2)
    }

    @Test func cappiSteps() {
        #expect(CAPPIParameters.step(1_900, direction: 1) == 2_000)
        #expect(CAPPIParameters.step(2_000, direction: 1) == 2_250)
        #expect(CAPPIParameters.step(2_250, direction: -1) == 2_000)
        #expect(CAPPIParameters.step(2_000, direction: -1) == 1_900)
        #expect(CAPPIParameters.step(200, direction: -1) == 200)
        #expect(CAPPIParameters.step(20_000, direction: 1) == 20_000)
        var h = 1_000.0
        for _ in 0..<10 { h = CAPPIParameters.step(h, direction: 1) }
        #expect(h == 2_000)
    }

    @Test func samplerCacheSharesAndPrunes() throws {
        let context = try #require(PPIRenderTests.context)
        let gpu = try GPUVolume.upload(Self.volume, context: context)
        let cache = VolumeSamplerCache(device: context.device, capacity: 4)
        let a = try #require(cache.sampler(gpu, quantity: .dbzh, selection: .all))
        #expect(cache.sampler(gpu, quantity: .dbzh, selection: .all) === a)
        #expect(cache.sampler(gpu, quantity: Quantity("NOPE"), selection: .all) == nil)
        #expect(cache.count == 2, "misses are cached too")
        cache.keepOnly([])
        #expect(cache.count == 0)
        #expect(cache.sampler(gpu, quantity: .dbzh, selection: .all) !== a)
    }

    /// The MAX side panels share the plan's axes: a point is drawn at the same x in the plan and the W–E panel, and at
    /// the same y in the plan and the S–N panel.
    @Test func maxPanelsAlignWithThePlan() throws {
        let rect = CGRect(x: 100, y: 50, width: 1600, height: 1200)
        let content = ViewportContent.max(MAXParameters(bottom: 0, top: 12_000))
        let v = Viewport(rect: rect, camera: Camera(centre: Self.site, metresPerPixel: 150), content: content)
        let layout = try #require(v.maxLayout)
        #expect(layout.plan.maxY < layout.eastWest.minY && layout.plan.maxX < layout.northSouth.minX)
        #expect(v.mapRect == layout.plan)
        for (bearing, distance) in [(30.0, 40_000.0), (200.0, 70_000.0), (300.0, 15_000.0)] {
            let point = Sphere.destination(from: Self.site, bearing: bearing, distance: distance)
            let marks = v.cursorMarks(for: Cursor4D(point: point, height: 3_000), uiScale: 2)
            #expect(marks.count == 3)
            guard marks.count == 3 else { continue }
            #expect(abs(marks[0].pixel.x - marks[1].pixel.x) < 0.75, "plan and W–E panel x")
            #expect(abs(marks[0].pixel.y - marks[2].pixel.y) < 0.75, "plan and S–N panel y")
            #expect(layout.eastWest.contains(CGPoint(x: marks[1].pixel.x, y: marks[1].pixel.y)))
            #expect(layout.northSouth.contains(CGPoint(x: marks[2].pixel.x, y: marks[2].pixel.y)))
        }
        // A pointer over the plan gives a cursor without height; over a panel, none.
        let centre = v.centrePixel
        #expect(v.cursor(atPixel: centre, uiScale: 2)?.height == nil)
        #expect(v.cursor(atPixel: SIMD2(Double(layout.corner.midX), Double(layout.corner.midY)), uiScale: 2) == nil)
    }

    /// CAPPI, MAX and a section draw data (not the placeholder), at full and at reduced resolution (interaction).
    @Test(arguments: [SceneMotion.idle, .interacting])
    func volumeViewsDrawData(motion: SceneMotion) throws {
        let context = try #require(PPIRenderTests.context)
        let gpu = try GPUVolume.upload(Self.volume, context: context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let layer = VolumeLayer(volume: gpu, quantity: .dbzh, scale: ColorScales.reflectivity)
        let camera = Camera(centre: Self.site, metresPerPixel: 200)
        let section = VerticalSectionParameters.radial(site: Self.volume.site, azimuth: 20, range: 150_000)
        var thick = section
        thick.slabHalfWidth = 3_000
        let contents: [ViewportContent] = [.cappi(CAPPIParameters(height: 1_500)), .max(MAXParameters()),
                                           .verticalSection(section), .verticalSection(thick)]
        let rects = ViewportLayout.twoByTwo.rects(in: CGRect(x: 0, y: 0, width: 1200, height: 900), gap: 2)
        let viewports = zip(rects, contents).map { rect, content in
            Viewport(rect: rect, camera: camera, content: content, volumeLayers: [layer])
        }
        let scene = Scene(viewports: viewports, theme: .dark, motion: motion)
        let image = try renderer.renderImage(scene, width: 1200, height: 900)
        let pixels = try #require(image.dataProvider?.data as Data?)
        if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
            try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("volume-views-\(motion).png"))
        }
        let background = Theme.dark.placeholderBackground
        func colourfulFraction(_ r: CGRect) -> Double {
            var hits = 0, total = 0
            for y in stride(from: Int(r.minY) + 4, to: Int(r.maxY) - 4, by: 3) {
                for x in stride(from: Int(r.minX) + 4, to: Int(r.maxX) - 4, by: 3) {
                    let i = (y * image.bytesPerRow) + x * 4
                    let (a, b, c) = (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
                    // Data colours are saturated (or white above the scale); backgrounds and map lines are dark grey.
                    if max(a, b, c) - min(a, b, c) > 40 || min(a, b, c) > 200 { hits += 1 }
                    total += 1
                }
            }
            _ = background
            return total == 0 ? 0 : Double(hits) / Double(total)
        }
        // Synthetic data covers every gate: the plan views are mostly coloured within the coverage.
        let cappiCentre = viewports[0].mapRect.insetBy(dx: viewports[0].rect.width * 0.3, dy: viewports[0].rect.height * 0.3)
        #expect(colourfulFraction(cappiCentre) > 0.4, "CAPPI draws data")
        let maxPlan = viewports[1].mapRect.insetBy(dx: viewports[1].mapRect.width * 0.3, dy: viewports[1].mapRect.height * 0.3)
        #expect(colourfulFraction(maxPlan) > 0.4, "MAX draws data")
        let maxPanel = try #require(viewports[1].maxLayout).eastWest
        #expect(colourfulFraction(maxPanel) > 0.05, "MAX side panel draws data")
        for v in viewports[2...] {
            let plot = try #require(v.sectionView(uiScale: 1)).rect
            // The lowest kilometres of the first 100 km are inside the beams.
            let low = CGRect(x: plot.minX, y: plot.maxY - plot.height * 0.08, width: plot.width * 0.5, height: plot.height * 0.08)
            #expect(colourfulFraction(low) > 0.2, "section draws data")
        }
    }
}
