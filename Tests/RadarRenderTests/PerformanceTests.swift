import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

@Suite(.serialized) struct PerformanceTests {
    /// GPU ms/frame of `scene`; when over `budget`, retried after a pause (for up to about 45 s) and the best kept:
    /// other GPU-heavy suites (VolumePerformanceTests saturates the GPU for ~30 s) may run at the same time.
    static func measure(_ renderer: Renderer, _ scene: Scene, width: Int, height: Int, budget: Double) throws -> Double {
        var best = Double.infinity
        for attempt in 0..<15 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 3) }
            best = min(best, try renderer.measureGPUTime(scene, width: width, height: height))
            if best < budget { break }
        }
        return best
    }

    /// Full-screen PPI on the dev display (7680 × 3240) from a 720 × 2000 sweep. Budget 8.3 ms at 120 Hz;
    /// expected about 0.5 ms for the PPI pass.
    @Test func fullScreenFrameTime() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 2)
        let sweep = Synthetic.sweep(rays: 720, bins: 2000, rangeStart: 0, rangeStep: 250, elevation: 0.3)
        let volume = Synthetic.volume([sweep])
        let gpu = try GPUVolume.upload(volume, context: context)
        let width = 7680, height = 3240
        let camera = Camera.fitting(radius: sweep.maxRange, around: GeoPoint(latitude: volume.site.latitude,
                                                                            longitude: volume.site.longitude),
                                    viewportSize: SIMD2(Double(width), Double(height)))
        func scene(smoothing: Bool, overlays: Bool) -> Scene {
            var options = OverlayOptions()
            if !overlays {
                options.basemap = false; options.placeLabels = false; options.rangeRings = false
                options.siteMarker = false; options.colorBar = false; options.titleStrip = false
            }
            let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: ColorScales.reflectivity, smoothing: smoothing)
            return Scene(viewports: [Viewport(rect: CGRect(x: 0, y: 0, width: width, height: height), camera: camera,
                                              layers: [layer], overlays: options,
                                              title: "TEST · DBZH · 0.3° · 250 m", titleDetail: "12:00:00Z")],
                         cursor: SceneCursor(cursor: Cursor4D(point: camera.centre), pinned: true, sourceViewport: 0))
        }
        // Zoomed in so the whole screen is covered by data.
        var zoomed = scene(smoothing: false, overlays: false)
        zoomed.viewports[0].camera.metresPerPixel = 30
        let ppi = try renderer.measureGPUTime(scene(smoothing: false, overlays: false), width: width, height: height)
        let ppiFull = try Self.measure(renderer, zoomed, width: width, height: height, budget: 2.0)
        let smooth = try renderer.measureGPUTime(scene(smoothing: true, overlays: false), width: width, height: height)
        let full = try Self.measure(renderer, scene(smoothing: false, overlays: true), width: width, height: height, budget: 4.0)
        print(String(format: "GPU ms/frame at 7680×3240, 720×2000 sweep: PPI fitted %.3f, PPI filling the screen %.3f, smoothed %.3f, with overlays %.3f",
                     ppi, ppiFull, smooth, full))
        #expect(ppiFull < 2.0, "PPI pass slower than expected: \(ppiFull) ms")
        #expect(full < 4.0)
    }

    /// The 2 × 2 dual-pol layout on the dev display: four 720 × 2000 sweeps (four quantities), linked
    /// cameras, overlays, pinned cursor in every viewport. Target < 4 ms.
    @Test func twoByTwoFrameTime() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 2)
        let quantities: [Quantity] = [.dbzh, .vradh, .zdr, .rhohv]
        var moments: [Quantity: Moment] = [:]
        for q in quantities {
            moments[q] = Synthetic.moment(q, plane: Synthetic.plane(rays: 720, bins: 2000, fill: Synthetic.code))
        }
        let sweep = Synthetic.sweep(rays: 720, bins: 2000, rangeStep: 250, elevation: 0.3, moments: moments, nyquist: 32)
        let volume = Synthetic.volume([sweep])
        let gpu = try GPUVolume.upload(volume, context: context)
        let width = 7680, height = 3240
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let rects = ViewportLayout.twoByTwo.rects(in: bounds, gap: 2)
        let site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let camera = Camera.fitting(radius: sweep.maxRange, around: site,
                                    viewportSize: SIMD2(Double(rects[0].width), Double(rects[0].height)))
        let viewports = zip(rects, quantities).enumerated().map { i, pair in
            let (rect, q) = pair
            let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: q, scale: ColorScales.scale(for: q, nyquist: 32))
            return Viewport(rect: rect, camera: camera, layers: [layer], title: "\(viewportLetter(i))  TEST · \(q.name)",
                            titleDetail: "12:00:00Z", badge: TitleBadge(text: "age 3 min", color: Theme.dark.badgeFresh),
                            isFocused: i == 0)
        }
        let scene = Scene(viewports: viewports,
                          cursor: SceneCursor(cursor: Cursor4D(point: site), pinned: true, sourceViewport: 0),
                          dividers: ViewportLayout.twoByTwo.dividers(in: bounds, gap: 2))
        var zoomed = scene
        for i in zoomed.viewports.indices { zoomed.viewports[i].camera.metresPerPixel = 60 }
        let fitted = try Self.measure(renderer, scene, width: width, height: height, budget: 4.0)
        let filled = try Self.measure(renderer, zoomed, width: width, height: height, budget: 4.0)
        print(String(format: "GPU ms/frame, 2 × 2 at 7680×3240, four 720×2000 planes: fitted %.3f, filling the views %.3f",
                     fitted, filled))
        #expect(fitted < 4.0 && filled < 4.0)
    }
}
