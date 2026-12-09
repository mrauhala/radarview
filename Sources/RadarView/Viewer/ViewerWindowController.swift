import AppKit
import RadarData
import RadarModel
import RadarRender

/// One viewer window: the Metal view (all viewports in one drawable) with the timeline, status bar and
/// panels, wired to a `ViewerModel` and a `LoadCoordinator`.
final class ViewerWindowController: NSWindowController, NSWindowDelegate {
    let model: ViewerModel
    let loader: LoadCoordinator
    let renderer: Renderer
    let metalView: RadarMetalView
    let timeline = TimelineView()
    private let statusBar = StatusBarView()
    private let probePanel = ProbePanel()
    private let emptyState = EmptyStateView()
    let debugHUD = DebugHUD()
    /// Cells (table, trends), wind profile and QVP panels at the right of the map.
    let analysisPanels = AnalysisPanelStack()
    private var analysisPanelWidth: NSLayoutConstraint?
    private(set) lazy var browserModel: SourceBrowserModel = makeBrowserModel()
    private var browser: SourceBrowserPanelController?
    private var snapshotTimer: Timer?
    /// The status bar's map credit (`ViewerModel.mapCredit`), refreshed as the views move.
    private var shownMapCredit = "Map " + Basemap.attribution
    // MARK: Live (M4)
    private(set) lazy var live = LiveController(viewer: self)
    /// Multi-radar (M6): the radars panel (⌘⌥R).
    private(set) lazy var radarsPanel = RadarsPanelController(viewer: model)

    // Input state (see ViewerWindowController+Input).
    var drag: (viewport: Int, anchor: GeoPoint)?
    /// A drag in a 3D viewport: orbit, or pan with ⇧.
    var drag3D: (viewport: Int, last: SIMD2<Double>, pan: Bool)?
    /// A couplet-caliper drag (⇧R armed) on a velocity PPI.
    var caliperDrag: (viewport: Int, start: GeoPoint, end: GeoPoint)?
    var lastPointerPixel: SIMD2<Double>?
    var keyMonitor: Any?
    var scrollAccumulator = SIMD2<Double>(0, 0)
    var windowLevelByKey = false
    var windowLevelByMouse = false
    var lastWindowLevelTap: CFTimeInterval = 0
    var loupeTimer: Timer?
    var loupeHeld = false
    var loupeCancelled = false

    init(renderer: Renderer) {
        self.renderer = renderer
        model = ViewerModel(context: renderer.context)
        loader = LoadCoordinator(model: model)
        metalView = RadarMetalView(renderer: renderer)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "RadarView"
        window.minSize = NSSize(width: 480, height: 360)
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0x15 / 255, green: 0x17 / 255, blue: 0x1b / 255, alpha: 1)
        super.init(window: window)
        window.delegate = self
        buildLayout(in: window)
        window.center()
        window.setFrameAutosaveName("Viewer")

        metalView.input = self
        metalView.onDrawableSizeChange = { [weak self] size, scale in self?.drawableSizeChanged(size, scale: scale) }
        model.onChange = { [weak self] change in self?.modelChanged(change) }
        loader.onActivityChange = { [weak self] in self?.activityChanged() }
        timeline.onScrub = { [weak self] index in
            self?.model.stopPlaying()
            self?.model.showVolume(at: index)
        }
        debugHUD.source = { [weak self] in self?.debugText() ?? "" }
        emptyState.loadLatestButton.target = self
        emptyState.loadLatestButton.action = #selector(loadLatest(_:))
        emptyState.browseButton.target = self
        emptyState.browseButton.action = #selector(showSourceBrowser(_:))
        emptyState.openButton.target = self
        emptyState.openButton.action = #selector(openDocument(_:))
        emptyState.setSourceDescription("Latest: \(Preferences.siteID) from \(RadarSources.source(id: Preferences.sourceID)?.name ?? "—")")
        installKeyMonitor()
        statusBar.setAccessory(live.statusView)  // MARK: Live (M4)
        modelChanged(.all)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildLayout(in window: NSWindow) {
        let content = NSView()
        window.contentView = content
        for view in [metalView, timeline, statusBar, emptyState, probePanel, debugHUD, analysisPanels] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        probePanel.isHidden = true
        NSLayoutConstraint.activate([
            metalView.topAnchor.constraint(equalTo: content.topAnchor),
            metalView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: analysisPanels.leadingAnchor),
            analysisPanels.topAnchor.constraint(equalTo: content.topAnchor),
            analysisPanels.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            analysisPanels.bottomAnchor.constraint(equalTo: timeline.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: timeline.topAnchor),
            timeline.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            timeline.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            timeline.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            timeline.heightAnchor.constraint(equalToConstant: TimelineView.height),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: StatusBarView.height),
            emptyState.topAnchor.constraint(equalTo: metalView.topAnchor),
            emptyState.leadingAnchor.constraint(equalTo: metalView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: metalView.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: metalView.bottomAnchor),
            // Below the title strip drawn by the renderer.
            probePanel.topAnchor.constraint(equalTo: metalView.topAnchor, constant: titleStripPoints + 10),
            probePanel.leadingAnchor.constraint(equalTo: metalView.leadingAnchor, constant: 10),
            probePanel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            debugHUD.bottomAnchor.constraint(equalTo: metalView.bottomAnchor, constant: -10),
            debugHUD.leadingAnchor.constraint(equalTo: metalView.leadingAnchor, constant: 10),
        ])
        let width = analysisPanels.widthAnchor.constraint(equalToConstant: 0)
        width.isActive = true
        analysisPanelWidth = width
        analysisPanels.cells.onSelect = { [weak self] id in self?.model.selectTrack(id) }
        window.initialFirstResponder = metalView
    }

    /// Shows, hides and refreshes the analysis panels.
    private func updateAnalysisPanels() {
        analysisPanels.update(from: model)
        let width = analysisPanels.anyShown ? AnalysisPanelStack.width : 0
        if analysisPanelWidth?.constant != width {
            analysisPanelWidth?.constant = width
            analysisPanels.isHidden = width == 0
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        window?.makeFirstResponder(metalView)
    }

    func windowDidResignKey(_ notification: Notification) {
        endHeldKeys()
    }

    func windowWillClose(_ notification: Notification) {
        loader.cancelAll()
        model.stopPlaying()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: Model → views

    private func modelChanged(_ change: ViewerModel.Change) {
        if change.contains(.scene) { metalView.scene = model.makeScene() }
        // The map credit follows the views (GeoNames and the Survey's names only where they can be drawn).
        let mapCredit = "Map " + model.mapCredit()
        let creditChanged = mapCredit != shownMapCredit
        shownMapCredit = mapCredit
        if change.contains(.info) { updateInfo() } else if creditChanged { updateStatus() }
        if change.contains(.list) { updateList() }
        if change.contains(.info) || change.contains(.list), radarsPanel.isVisible { radarsPanel.model.update(from: model) }
    }

    func showRadarsPanel() {
        radarsPanel.model.update(from: model)
        radarsPanel.show(relativeTo: window)
    }

    private func updateInfo() {
        let hasData = model.current != nil || !model.volumes.isEmpty
        emptyState.isHidden = hasData
        probePanel.show(hasData ? model.probe() : nil)
        let title = model.derived[safe: model.focused]?.title.trimmingCharacters(in: .whitespaces) ?? ""
        let windowTitle = title.isEmpty ? "RadarView" : title
        if window?.title != windowTitle { window?.title = windowTitle }
        updateTimeline()
        updateStatus()
        updateAnalysisPanels()
        updateEnvironmentPrompt()
    }

    private func updateTimeline() {
        timeline.state = TimelineView.State(times: model.timeline.map(\.time), current: model.currentIndex,
                                            loop: model.loopIndices, isPlaying: model.isPlaying, mode: model.player.mode,
                                            speed: model.player.speed)
    }

    private func updateStatus() {
        var message = model.statusMessage
        if message.isEmpty, let activity = loader.activitySummary { message = activity }
        if message.isEmpty, let index = model.currentIndex, model.timeline.count > 1 {
            message = "Volume \(index + 1) of \(model.timeline.count)" + (model.isMultiRadar ? " (\(model.radarID(model.focused) ?? "")), \(model.radars.count) radars" : "")
                + (model.isPlaying ? " · playing (Space stops)" : " · ←/→ step, Space plays, ⇧Space rocks")
        }
        // The lightning counts of the focused view (or "No lightning coverage here") follow the volume message.
        if let lightning = model.lightningStatusText, model.statusMessage.isEmpty {
            message = message.isEmpty ? lightning : message + " · " + lightning
        }
        let credit = ([attribution()] + model.overlayCredits).filter { !$0.isEmpty }.joined(separator: " · ")
        statusBar.update(message: message, isError: model.statusIsError && !model.statusMessage.isEmpty,
                         busy: loader.isBusy, attribution: credit, mapCredit: shownMapCredit)
    }

    private func updateList() {
        browserModel.loaded = Set(model.volumes.map(\.key))
        updateTimeline()
    }

    private func activityChanged() {
        browserModel.loading = loader.activities.mapValues(\.progress)
        for key in loader.activities.keys where loader.activities[key]?.progress == nil {
            browserModel.markCached(key)
        }
        updateStatus()
    }

    private func attribution() -> String {
        guard let current = model.current else { return "" }
        if let text = current.attribution { return text }
        let id = current.volume.site.id
        if FMISource.siteTable.contains(where: { $0.id == id }) { return FMISource().attribution }
        if DMISource.siteTable.contains(where: { $0.id == id }) { return DMISource().attribution }
        return current.volume.sourceDescription
    }

    private func drawableSizeChanged(_ size: SIMD2<Double>, scale: Double) {
        if scale != renderer.uiScale {
            do { try renderer.setUIScale(scale) } catch { model.note("Text atlas: \(error)", isError: true) }
        }
        model.setDrawable(size: size, scale: scale)
        metalView.scene = model.makeScene()
    }

    // MARK: Opening

    func open(_ urls: [URL]) {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return }
        for url in files {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        }
        loader.open(files: files)
    }

    private func makeBrowserModel() -> SourceBrowserModel {
        let browser = SourceBrowserModel()
        browser.onLoad = { [weak self] references, source in
            self?.loader.load(references, attribution: source.attribution, selectLast: true)
        }
        browser.viewer = self  // MARK: Live (M4)
        return browser
    }

    func showBrowser() {
        if browser == nil { browser = SourceBrowserPanelController(model: browserModel) }
        browser?.show(relativeTo: window)
    }

    func loadLatest(count: Int) {
        Task {
            guard let (source, site) = await Preferences.sourceAndSite() else {
                model.note("No radar source available", isError: true)
                return
            }
            loader.loadLatest(source: source, site: site, count: count)
        }
    }

    // MARK: Debug

    /// Once a volume is loaded and on screen, renders the current scene offscreen at the drawable size and
    /// writes it as PNG (verification aid for `--snapshot`).
    func writeSnapshotWhenLoaded(to url: URL) {
        snapshotTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.current != nil, !self.loader.isBusy, self.metalView.framesPresented > 0,
                      self.renderer.canEncodeFrame else { return }
                self.snapshotTimer?.invalidate()
                self.snapshotTimer = nil
                do {
                    let size = self.model.drawableSize
                    let image = try self.renderer.renderImage(self.metalView.scene, width: Int(size.x), height: Int(size.y))
                    try writePNG(image, to: url)
                    Log.render.info("""
                        snapshot \(url.path, privacy: .public): \(Int(size.x))×\(Int(size.y)), \
                        frames presented \(self.metalView.framesPresented), GPU \(self.renderer.statistics.lastGPUTime, format: .fixed(precision: 2)) ms
                        """)
                } catch {
                    Log.render.error("snapshot failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    private func debugText() -> String {
        let stats = renderer.statistics
        let size = model.drawableSize
        var lines = [
            String(format: "GPU %.2f ms (avg %.2f) · frames %llu presented %llu", stats.lastGPUTime, stats.averageGPUTime,
                   stats.framesCompleted, metalView.framesPresented),
            String(format: "Drawable %.0f×%.0f @%.0fx · %@ · %d viewports", size.x, size.y, renderer.uiScale,
                   model.layout.title, model.viewports.count),
        ]
        let bytes = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
        lines.append(String(format: "Volumes %d loaded · %.0f MB planes (CPU and GPU share them)", model.volumes.count,
                            Double(bytes) / 1_048_576))
        if let t = loader.lastTimings {
            let download = t.download.map { String(format: "download %.0f ms, ", $0) } ?? "cached, "
            lines.append(download + String(format: "read %.0f ms, GPU wrap %.1f ms", t.read, t.upload))
        }
        if let layer = model.derived[safe: model.focused]?.layer, let sweep = layer.sweep {
            lines.append("Sweep \(layer.sweepIndex): \(sweep.rayCount)×\(sweep.binCount) · \(layer.scale.name)")
        }
        if let camera = model.viewports[safe: model.focused]?.camera {
            lines.append(String(format: "%.2f m/px", camera.metresPerPixel))
        }
        if !model.volume3DViewports.isEmpty {
            let s = renderer.volume3DStatistics
            let dims = s.dimensions.map { "\($0.x)×\($0.y)×\($0.z)" } ?? "—"
            lines.append(String(format: "3D bricks %d × %@ · %.0f MB · last build %@ · images %.0f MB", s.bricks, dims,
                                Double(s.brickBytes) / 1_048_576, s.lastBuildMilliseconds.map { String(format: "%.1f ms", $0) } ?? "—",
                                Double(s.imageBytes) / 1_048_576))
        }
        lines.append(String(format: "Volume view memory %.0f MB", Double(renderer.volumeViewBytes) / 1_048_576))
        return lines.joined(separator: "\n")
    }
}
