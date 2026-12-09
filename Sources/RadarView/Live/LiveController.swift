import AppKit
import Observation
import RadarData
import RadarModel

/// Live mode of one viewer window: starting and stopping a `LiveSession`, follow-latest, the live panel
/// and the status-bar item. Live mode stops when the window closes.
final class LiveController {
    private weak var viewer: ViewerWindowController?
    private let model: ViewerModel
    private(set) var session: LiveSession?
    let panelModel = LivePanelModel()
    let statusView = LiveStatusView()
    private var panel: LivePanelController?
    private var timer: Timer?
    private var startTask: Task<Void, Never>?
    private var closeObserver: (any NSObjectProtocol)?

    init(viewer: ViewerWindowController) {
        self.viewer = viewer
        model = viewer.model
        panelModel.controller = self
        statusView.onClick = { [weak self] in self?.showPanel() }
        if let window = viewer.window {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowWillClose() }
            }
        }
        refresh()
    }

    var isLive: Bool { session != nil || startTask != nil }
    var isFollowing: Bool { session?.following ?? false }

    // MARK: Commands

    func toggle() {
        if isLive { stop() } else { start() }
    }

    /// Starts live mode for the given radar, else the radar on screen, else the browser's selection.
    func start(sourceID: String? = nil, siteID: String? = nil) {
        stop(quietly: true)
        let target = self.target(sourceID: sourceID, siteID: siteID)
        model.note("Live: starting \(target.siteID) (\(SourceCatalog.shortName(target.sourceID)))…")
        startTask = Task { [weak self] in
            do {
                guard let source = RadarSources.source(id: target.sourceID) else {
                    throw EventError.unknownSource(target.sourceID)
                }
                let sites = try await source.sites()
                guard let site = sites.first(where: { $0.id == target.siteID }) else {
                    throw RadarDataError.unknownSite(source: source.id, siteID: target.siteID)
                }
                let plan = try LiveFeedPlan.make(sourceID: source.id, site: site,
                                                 dwdConfiguration: LivePreferences.dwdConfiguration())
                guard let self, !Task.isCancelled else { return }
                self.startTask = nil
                self.begin(plan)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.startTask = nil
                self.model.note("Live: \(RadarErrorText.describe(error))", isError: true)
                self.refresh()
            }
        }
        refresh()
    }

    func stop() {
        stop(quietly: false)
    }

    private func stop(quietly: Bool) {
        startTask?.cancel()
        startTask = nil
        timer?.invalidate()
        timer = nil
        if let session {
            session.stop()
            self.session = nil
            if !quietly { model.note("Live mode off: \(session.site.id) stopped, no more downloads") }
        }
        refresh()
    }

    /// ⇧→: back to the newest live state, following it.
    func returnToLive() {
        guard let session else {
            model.note("Live mode is off (⌥⌘L starts it)")
            return
        }
        session.returnToLive()
    }

    func showPanel() {
        if panel == nil { panel = LivePanelController(model: panelModel) }
        panel?.show(relativeTo: viewer?.window)
        refresh()
    }

    func setRetained(_ count: Int) {
        LivePreferences.retainedVolumes = count
        session?.setCapacity(LivePreferences.retainedVolumes)
        refresh()
    }

    func setStaleMinutes(_ minutes: Int) {
        LivePreferences.staleAfter = TimeInterval(max(1, minutes) * 60)
        session?.staleAfter = LivePreferences.staleAfter
        refresh()
    }

    // MARK: Internals

    private func begin(_ plan: LiveFeedPlan) {
        let session = LiveSession(plan: plan, model: model)
        session.onChange = { [weak self] in self?.refresh() }
        self.session = session
        session.start()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        refresh()
    }

    private func tick() {
        session?.checkFollow()
        refresh()
    }

    private func windowWillClose() {
        stop(quietly: true)
        panel?.close()
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
    }

    /// The radar to go live with.
    private func target(sourceID: String?, siteID: String?) -> (sourceID: String, siteID: String) {
        if let sourceID, let siteID { return (sourceID, siteID) }
        if let current = model.current {
            let site = current.reference.siteID.isEmpty ? current.volume.site.id : current.reference.siteID
            let source = current.reference.sourceID
            if !site.isEmpty {
                if source != "local", RadarSources.source(id: source) != nil { return (source, site) }
                return (Self.sourceID(forSiteID: site), site)
            }
        }
        if let browser = viewer?.browserModel { return (browser.sourceID, browser.siteID) }
        return (Preferences.sourceID, Preferences.siteID)
    }

    /// The national source of a radar id, else MeteoGate.
    static func sourceID(forSiteID id: String) -> String {
        if FMISource.siteTable.contains(where: { $0.id == id }) { return "fmi" }
        if DWDSource.siteTable.contains(where: { $0.id == id }) { return "dwd" }
        if SMHISource.siteTable.contains(where: { $0.id == id }) { return "smhi" }
        if DMISource.siteTable.contains(where: { $0.id == id }) { return "dmi" }
        if NEXRADSource.site(id: id) != nil { return NEXRADSource.sourceID }
        return MeteoGateSource.sourceID
    }

    /// Copies the session's state into the panel and the status bar item.
    func refresh() {
        let p = panelModel
        p.isStarting = startTask != nil
        guard let session else {
            p.isLive = false
            p.following = false
            if p.isStarting {
                p.title = "Live: starting…"
                statusView.update(text: "LIVE starting…", state: .starting, tooltip: "Live mode is starting")
            } else {
                p.title = "Live mode off"
                statusView.update(text: nil, state: .off, tooltip: "")
            }
            p.connection = ""
            return
        }
        let now = Date()
        p.isLive = true
        p.title = "\(session.site.id) (\(session.site.name)) · \(SourceCatalog.shortName(session.sourceID))"
        p.following = session.following
        p.connection = session.connectionSummary
        p.feeds = session.feeds
        p.rows = session.rows
        p.log = session.log
        p.timelineCount = session.ledger.entries.count
        p.retained = session.ledger.capacity
        p.generation = session.snapshot?.generation ?? 0
        p.newestAge = session.snapshot?.newestSweepTime.map { Presentation.age(from: $0, to: now) } ?? "—"
        p.dualPolExpected = session.plan.dualPolExpected
        let follow = session.following ? "following" : "paused (⇧→)"
        let state: LiveStatusView.State = session.isInterrupted ? .interrupted : (session.snapshot == nil ? .starting : .live)
        let short = session.feeds.map { feed -> String in
            switch feed.status {
            case .connected?: "\(feed.title) ✓"
            case .interrupted?: "\(feed.title) interrupted"
            case .waiting(let until)?: "\(feed.title) next \(Presentation.utcTime(until))"
            case nil: "\(feed.title) …"
            }
        }.joined(separator: " · ")
        statusView.update(text: "LIVE \(session.site.id) · \(follow) · \(p.newestAge) · \(short)", state: state,
                          tooltip: session.connectionSummary + "\nClick for the live panel")
    }
}

/// What the live panel shows (copied from the session by `LiveController.refresh`).
@Observable
final class LivePanelModel {
    var isLive = false
    var isStarting = false
    var title = "Live mode off"
    var following = false
    var connection = ""
    var feeds: [LiveSession.FeedState] = []
    var rows: [LiveSweepRow] = []
    var log: [LiveSession.LogLine] = []
    var timelineCount = 0
    var retained = LivePreferences.retainedVolumes
    var staleMinutes = Int(LivePreferences.staleAfter / 60)
    var generation = 0
    var newestAge = "—"
    var dualPolExpected = false
    var dwdMoments = LivePreferences.dwdMoments
    var dwdPrecipitation = LivePreferences.dwdPrecipitation
    @ObservationIgnored weak var controller: LiveController?
}
