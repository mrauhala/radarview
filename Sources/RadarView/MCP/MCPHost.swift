import AppKit
import Foundation
import RadarData
import RadarModel
import RadarRender

// MARK: MCP (M7)

/// What the MCP tools drive: one viewer model, the renderer that draws it, and live mode. Two hosts exist:
/// the headless one of `RadarView --mcp` (its own model and an offscreen renderer) and the app window's
/// (`MCPAppIntegration`), so every tool behaves the same in both.
protocol MCPViewerHost: AnyObject {
    var model: ViewerModel { get }
    var renderer: Renderer { get }
    /// "headless" or "app window".
    var modeName: String { get }
    /// Live mode's session, when one runs.
    var liveSession: LiveSession? { get }
    /// Starts live mode for a radar (stopping any previous one).
    func startLive(_ plan: LiveFeedPlan)
    func stopLive()
    /// Waits until the renderer can take an offscreen frame (the window's display link may hold every slot).
    func prepareRender() async
}

/// The host of `RadarView --mcp`: no window; the model is laid out for a 1600 × 1200 image and rendered
/// offscreen. Nothing here persists preferences.
final class HeadlessMCPHost: MCPViewerHost {
    let context: RenderContext
    let renderer: Renderer
    let model: ViewerModel
    private(set) var liveSession: LiveSession?
    private var liveTimer: Timer?
    var modeName: String { "headless" }

    init() throws {
        context = try RenderContext()
        renderer = try Renderer(context: context, uiScale: 2)
        do {
            let basemap = try BasemapBridge.load()
            try renderer.setBasemap(polylines: basemap.polylines, labels: basemap.labels)
            renderer.setBasemapDetail(basemap.detail)
        } catch {
            MCPLog.write("basemap not loaded: \(error)")
        }
        model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1600, 1200), scale: 2)
        model.applyProtocol(1)
    }

    func startLive(_ plan: LiveFeedPlan) {
        stopLive()
        let session = LiveSession(plan: plan, model: model)
        liveSession = session
        session.start()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.liveSession?.checkFollow() }
        }
    }

    func stopLive() {
        liveTimer?.invalidate()
        liveTimer = nil
        liveSession?.stop()
        liveSession = nil
    }

    func prepareRender() async {}
}

/// The app window's host: the tools act on what the user sees (Claude moving the window's view is the point).
final class WindowMCPHost: MCPViewerHost {
    private weak var viewer: ViewerWindowController?
    private let fallbackModel: ViewerModel
    private let fallbackRenderer: Renderer

    init(viewer: ViewerWindowController) {
        self.viewer = viewer
        fallbackModel = viewer.model
        fallbackRenderer = viewer.renderer
    }

    var model: ViewerModel { viewer?.model ?? fallbackModel }
    var renderer: Renderer { viewer?.renderer ?? fallbackRenderer }
    var modeName: String { "app window" }
    var liveSession: LiveSession? { viewer?.live.session }

    func startLive(_ plan: LiveFeedPlan) {
        viewer?.live.start(sourceID: plan.sourceID, siteID: plan.site.id)
    }

    func stopLive() {
        guard let viewer, viewer.live.isLive else { return }
        viewer.live.stop()
    }

    func prepareRender() async {
        for _ in 0..<200 where !renderer.canEncodeFrame {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Diagnostics go to stderr (stdout carries only protocol messages in `--mcp` mode).
nonisolated enum MCPLog {
    static func write(_ message: String) {
        FileHandle.standardError.write(Data(("radarview-mcp: " + message + "\n").utf8))
    }
}
