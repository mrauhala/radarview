import AppKit
import RadarCore
import RadarRender
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launchFiles: [URL]
    private var viewer: ViewerWindowController?
    private var pendingOpen: [URL] = []
    private let script: LaunchScript
    private let latest: Int?
    private let layout: Int?
    // MARK: Live (M4)
    /// `--open-event source,site,start,end`, opened in the first window after launch.
    var openEvent: String?
    /// `--open-saved NAME`: a saved event opened in the first window after launch.
    var openSaved: String?

    static let volumeContentTypes: [UTType] = ["h5", "hdf5", "hdf", "he5"].compactMap { UTType(filenameExtension: $0) }

    /// Whether the Open dialog offers `url`: ODIM HDF5 by extension; NEXRAD Level II by name (KTLX20130520_200356_V06,
    /// with or without .gz), by extension (.ar2v, .gz, .bz2 chunks) or, without an extension, by its first bytes.
    /// IRIS RAW files by their first bytes when named `.raw` (any case, also IRIS's `.RAWxxxx`) or without an
    /// extension. Folders stay enabled so the dialog can enter them.
    nonisolated static func isVolumeFile(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return true }
        let ext = url.pathExtension.lowercased()
        if ["h5", "hdf5", "hdf", "he5", "ar2v", "gz", "bz2"].contains(ext) { return true }
        if ext.hasPrefix("raw") { return IRISReader.isIRIS(url: url) }
        let name = url.lastPathComponent
        if name.range(of: #"^[A-Z0-9]{4}\d{8}_\d{6}"#, options: .regularExpression) != nil { return true }
        if ext.isEmpty, IRISReader.isIRIS(url: url) { return true }
        return ext.isEmpty || ext.hasPrefix("v0") ? NEXRADReader.isLevelII(url: url) : false
    }

    init(launchFiles: [URL], latest: Int?, layout: Int?, script: LaunchScript = LaunchScript()) {
        self.launchFiles = launchFiles
        self.latest = latest
        self.script = script
        self.layout = layout
        // Command-line paths are opened by us, not again by AppKit as documents.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let context = try RenderContext()
            let scale = Double(NSScreen.main?.backingScaleFactor ?? 2)
            let renderer = try Renderer(context: context, uiScale: scale)
            let controller = ViewerWindowController(renderer: renderer)
            viewer = controller
            MCPAppIntegration.install(viewer: controller)  // MARK: MCP (M7)
            controller.showWindow(nil)
            loadBasemap(into: renderer, controller: controller)
            if let layout { controller.model.applyProtocol(layout) }
            let files = launchFiles + pendingOpen
            launchFiles = []
            pendingOpen = []
            if !files.isEmpty { controller.open(files) }
            if let latest { controller.loadLatest(count: latest) }
            if let openEvent { controller.openEvent(text: openEvent) }  // MARK: Live (M4)
            if let openSaved { controller.openSavedEvent(named: openSaved) }
            if !script.isEmpty {
                controller.runLaunchScript(script, waitsForData: !files.isEmpty || latest != nil || openEvent != nil || openSaved != nil)
            }
            if ProcessInfo.processInfo.environment["RADARVIEW_RESIZE_TEST"] != nil { runResizeSelfTest(controller) }
            Log.app.info("launched with \(files.count) file(s), GPU \(context.device.name, privacy: .public)")
        } catch {
            Log.app.error("Metal setup failed: \(String(describing: error), privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "RadarView cannot start"
            alert.informativeText = "Metal setup failed: \(error)"
            alert.runModal()
            NSApp.terminate(nil)
        }
        NSApp.activate()
    }

    /// Verification aid (`RADARVIEW_RESIZE_TEST=1`): animated resizes (the live-resize path, as when
    /// dragging the window edge) while cycling through every layout and stepping elevation, quantity and
    /// time, then a zoom, then quit. Every frame must come from the display link.
    private func runResizeSelfTest(_ controller: ViewerWindowController) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard let window = controller.window else { return }
            // Before any resize: the viewports must already cover the drawable the window opened with.
            guard controller.model.drawableSize == controller.metalView.drawablePixelSize else {
                print("resize self-test FAILED: model lays out \(controller.model.drawableSize), drawable is \(controller.metalView.drawablePixelSize)")
                exit(1)
            }
            let origin = window.frame.origin
            let sizes = [NSSize(width: 900, height: 600), NSSize(width: 1500, height: 1000), NSSize(width: 700, height: 500),
                         NSSize(width: 1280, height: 860)]
            var step = 0
            for preset in 1...HangingProtocol.all.count {
                controller.perform(.layoutPreset(preset))
                for size in sizes {
                    window.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
                    let commands: [ViewerCommand] = [.elevationUp, .quantity(step % 2 == 0 ? "v" : "z"), .nextTime,
                                                     .elevationDown, .previousTime, .focusNext]
                    controller.perform(commands[step % commands.count])
                    step += 1
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            for layout in ViewportLayout.allCases {
                controller.model.setLayout(layout)
                window.setFrame(NSRect(origin: origin, size: sizes[step % sizes.count]), display: true, animate: true)
                step += 1
                try? await Task.sleep(for: .milliseconds(200))
            }
            // The volume views through the pointer and key paths (needs a loaded volume).
            let volumeViews = await VolumeSelfTest.run(controller)
            if let failure = volumeViews.failure {
                print("resize self-test FAILED (volume views): \(failure)")
                exit(1)
            }
            step += volumeViews.steps
            // The analysis tools: derived moments, cells, the caliper and the panels.
            let analysis = await AnalysisSelfTest.run(controller)
            if let failure = analysis.failure {
                print("resize self-test FAILED (analysis): \(failure)")
                exit(1)
            }
            step += analysis.steps
            // The detail basemap: levels and background tile loads while zooming.
            let basemap = await BasemapSelfTest.run(controller)
            if let failure = basemap.failure {
                print("resize self-test FAILED (basemap): \(failure)")
                exit(1)
            }
            step += basemap.steps
            controller.perform(.layoutPreset(1))
            window.zoom(nil)
            try? await Task.sleep(for: .seconds(1))
            window.zoom(nil)
            try? await Task.sleep(for: .seconds(1))
            let frames = controller.metalView.framesPresented
            Log.app.info("resize self-test finished, \(frames) frames presented")
            print("resize self-test finished: \(HangingProtocol.all.count) presets, \(ViewportLayout.allCases.count) layouts, "
                  + "\(volumeViews.steps) volume-view steps, \(analysis.steps) analysis steps, \(step) steps, \(frames) frames presented")
            // Every step changes what is on screen, so each must have presented at least one frame.
            guard frames >= UInt64(step) else {
                print("resize self-test FAILED: \(frames) frames for \(step) steps (display link stalled?)")
                exit(1)
            }
            NSApp.terminate(nil)
        }
    }

    /// Reads the basemap off the main thread, then hands it to the renderer; the fine tier of place names (villages
    /// named only zoomed in) follows once the first frame is on its way.
    private func loadBasemap(into renderer: Renderer, controller: ViewerWindowController) {
        Task {
            do {
                let basemap = try await Task.detached(priority: .userInitiated) {
                    try BasemapBridge.load(includingFinePlaces: false)
                }.value
                try renderer.setBasemap(polylines: basemap.polylines, labels: basemap.labels)
                // Detail tiles load in the background; each one that arrives asks for a frame.
                let view = controller.metalView
                renderer.setBasemapDetail(basemap.detail) {
                    Task { @MainActor in view.requestRedraw() }
                }
                if basemap.detail == nil { Log.app.notice("basemap-detail.bin not found: coarse basemap only") }
                controller.metalView.requestRedraw()
                let all = await Task.detached(priority: .utility) { BasemapBridge.allLabels() }.value
                try renderer.setBasemapLabels(all)
                LaunchTiming.finePlaceNames = LaunchTiming.now
                controller.metalView.requestRedraw()
            } catch {
                controller.model.note("Basemap not available: \(error)", isError: true)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let viewer else {
            pendingOpen += urls
            return
        }
        viewer.open(urls)
        viewer.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
