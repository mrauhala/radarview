import AppKit
import Foundation
import RadarModel
import RadarRender

/// Part of the resize self-test: zooms one map over the Turku archipelago from 400 km to 8 km and back in steps (the
/// detail levels change and tiles load in the background while frames keep coming), then checks that the finest
/// level was reached once its tiles were in, and that a wide view drops back to the coarse map. Returns the number of
/// steps, or a failure message.
@MainActor
enum BasemapSelfTest {
    static func run(_ controller: ViewerWindowController) async -> (steps: Int, failure: String?) {
        let model = controller.model, renderer = controller.renderer
        guard renderer.hasBasemapDetail, model.current != nil else { return (0, nil) }
        controller.perform(.layoutPreset(1))
        try? await Task.sleep(for: .milliseconds(200))
        let rect = model.rect(0)
        let side = Double(max(rect.width, rect.height))
        let turku = GeoPoint(latitude: 60.3, longitude: 21.9)
        func show(_ km: Double) { model.setCamera(Camera(centre: turku, metresPerPixel: km * 1000 / side), viewport: 0) }
        var steps = 0
        // 400 km → 8 km → 400 km, 4 % a step (one frame each at least).
        let widths = (0...100).map { 400 * pow(8.0 / 400, Double($0) / 100) }
        for km in widths + widths.reversed() {
            show(km)
            steps += 1
            try? await Task.sleep(for: .milliseconds(16))
        }
        // Down at the harbour scale the finest level must arrive once its tiles are in. They load in the background,
        // and on a busy machine (a parallel build) that can take seconds: wait for the loads themselves, up to 60 s,
        // and fail early only when nothing is loading any more and the level still has not changed.
        show(8)
        steps += 1
        var level: Int?
        let clock = ContinuousClock()
        let start = clock.now
        var idleSince: ContinuousClock.Instant?
        while clock.now - start < .seconds(60) {
            try? await Task.sleep(for: .milliseconds(50))
            controller.metalView.requestRedraw()
            level = renderer.basemapDetailLevels[0]
            if level == 2 { break }
            if renderer.basemapDetailLoadsPending > 0 {
                idleSince = nil
            } else if let idle = idleSince {
                if clock.now - idle > .seconds(5) { break }   // all loaded, frames kept coming, and still not shown
            } else {
                idleSince = clock.now
            }
        }
        guard level == 2 else {
            let v = model.viewports.first
            let frames = renderer.statistics.framesCompleted
            return (steps, "detail level 2 never shown at 8 km after \(clock.now - start) (level \(String(describing: level)); "
                    + "viewport 0: \(v.map { "\($0.content.kind)" } ?? "none"), \(model.rect(0)), \(frames) frames, "
                    + "\(renderer.basemapDetailStatistics.loads) tile loads, \(renderer.basemapDetailLoadsPending) pending)")
        }
        let stats = renderer.basemapDetailStatistics
        // Wide again: the coarse map at once.
        show(600)
        steps += 1
        try? await Task.sleep(for: .milliseconds(200))
        guard renderer.basemapDetailLevels[0] == nil else { return (steps, "detail still drawn at 600 km") }
        Log.app.info("basemap self-test: \(stats.tiles) tiles resident, \(stats.vertices) vertices, \(stats.loads) loads")
        print("basemap self-test: \(stats.loads) tile loads, \(stats.tiles) resident (\(stats.vertices) vertices)")
        return (steps, nil)
    }
}
