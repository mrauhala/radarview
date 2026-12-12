import Foundation
import RadarData
import RadarModel
import RadarRender

/// One radar in live mode: a `VirtualVolume` fed by the radar's live feeds (`LiveFeedPlan`), shown in a
/// `ViewerModel` as one volume that is replaced in place as sweeps arrive (camera, layout, cursor and the
/// viewports' sweep slots stay), plus the completed volumes appended to the timeline so the loop grows.
///
/// Network and decoding run off the main actor (the feeds and `VirtualVolume` are actors and tasks; the
/// GPU wrap of each snapshot runs detached); only the swap into the model happens here.
final class LiveSession {
    struct LogLine: Identifiable {
        let id: Int
        let time: Date
        let text: String
        let isError: Bool
    }

    /// One feed of the plan, as the panel shows it.
    struct FeedState: Identifiable {
        var id: String
        var title: String
        var detail: String
        var status: FeedStatus?
        var lastEvent: Date?
        var parts = 0
        var volumes = 0
    }

    enum State: Equatable {
        case starting
        case running
        case stopped
    }

    /// What the headless demo is told after each change reaches the model.
    enum Update {
        case snapshot(VirtualVolume.Snapshot)
        case completed(key: String, reference: VolumeReference, replaced: Bool)
    }

    let site: RadarSite
    let sourceID: String
    let plan: LiveFeedPlan
    /// Key of the live (virtual) volume in the model.
    let virtualKey: String
    let startedAt = Date()
    private let model: ViewerModel
    private let virtual: VirtualVolume
    private(set) var ledger: LiveTimelineLedger
    private(set) var snapshot: VirtualVolume.Snapshot?
    private(set) var feeds: [FeedState]
    private(set) var log: [LogLine] = []
    /// The focused viewport moves to each new live update.
    private(set) var following = true
    private(set) var state: State = .starting
    private(set) var completedLoads = 0
    var staleAfter: TimeInterval
    /// Every change the UI shows (snapshot, feed status, timeline, follow state).
    var onChange: (() -> Void)?
    /// After a snapshot or completed volume is in the model.
    var onUpdate: ((Update) -> Void)?

    private var tasks: [Task<Void, Never>] = []
    private var loadTasks: [String: Task<Void, Never>] = [:]
    private var uploading = false
    private var pending: VirtualVolume.Snapshot?
    private var shownLive = false
    private var displayedSlots: [Int] = []
    private var nextLogID = 0
    /// Per viewport: the slot the user chose, where the last update left it, and a displacement already logged.
    private var intendedSlots: [Int: SweepSlot] = [:]
    private var leftAt: [Int: SweepSlot] = [:]
    private var displacedNoted: [Int: SweepSlot] = [:]
    private var userChosen: Set<Int> = []

    static let maximumLogLines = 400

    init(plan: LiveFeedPlan, model: ViewerModel, capacity: Int = LivePreferences.retainedVolumes,
         staleAfter: TimeInterval = LivePreferences.staleAfter) {
        self.plan = plan
        site = plan.site
        sourceID = plan.sourceID
        self.model = model
        self.staleAfter = staleAfter
        virtualKey = LiveTimelineLedger.virtualKey(siteID: plan.site.id)
        ledger = LiveTimelineLedger(siteID: plan.site.id, capacity: capacity)
        virtual = VirtualVolume(site: plan.site, store: .shared)
        feeds = plan.entries.map { FeedState(id: $0.id, title: $0.title, detail: $0.detail) }
    }

    // MARK: Control

    func start() {
        guard state == .starting, tasks.isEmpty else { return }
        append("Live \(site.id) (\(site.name)) via " + plan.entries.map(\.title).joined(separator: " + "))
        let virtual = self.virtual
        let tapped: [any VolumeFeed] = plan.entries.map { entry in
            let id = entry.id
            return TappedFeed(entry.feed) { [weak self] event in
                Task { @MainActor in self?.tapped(id, event) }
            }
        }
        tasks.append(Task { [weak self] in
            let stream = await virtual.snapshots()
            for await snapshot in stream {
                guard let self, self.state != .stopped else { return }
                self.receive(snapshot)
            }
        })
        tasks.append(Task { [weak self] in
            do {
                try await virtual.run(tapped)
            } catch is CancellationError {
            } catch {
                self?.append("Feeds stopped: \(RadarErrorText.describe(error))", isError: true)
            }
        })
    }

    /// Cancels the feeds, the snapshot loop and pending loads. The live volume stays in the timeline as it
    /// was, marked stopped.
    func stop() {
        guard state != .stopped else { return }
        state = .stopped
        for task in tasks { task.cancel() }
        tasks.removeAll()
        for task in loadTasks.values { task.cancel() }
        loadTasks.removeAll()
        pending = nil
        following = false
        if var loaded = model.volumes.first(where: { $0.key == virtualKey }), loaded.live != nil {
            loaded.live?.isRunning = false
            model.replaceVolume(loaded, follow: false)
        }
        append("Live stopped")
        onChange?()
    }

    /// Back to the newest live state, following it again.
    func returnToLive() {
        guard state != .stopped else { return }
        following = true
        if model.volumes.contains(where: { $0.key == virtualKey }) {
            model.stopPlaying()
            model.showVolume(key: virtualKey)
            shownLive = true
        }
        append("Following the latest sweeps")
        onChange?()
    }

    /// Following ends when the user steps or scrubs away from the live volume (checked before each update
    /// and by the controller's timer).
    func checkFollow() {
        guard shownLive, state != .stopped else { return }
        let onLive = model.viewports[safe: model.focused]?.volumeKey == virtualKey
        if !following {
            // Stepping forward onto the live volume (not a loop passing by) follows again.
            if onLive, !model.isPlaying {
                following = true
                append("Following the latest sweeps again")
                onChange?()
            }
            return
        }
        if !onLive {
            following = false
            append("Follow paused: you stepped away from the live volume (⇧→ returns)")
            onChange?()
        }
    }

    func setCapacity(_ capacity: Int) {
        ledger.capacity = max(1, capacity)
        trim()
        onChange?()
    }

    // MARK: Status

    var rows: [LiveSweepRow] {
        snapshot?.rows(now: Date(), staleAfter: staleAfter, dualPolExpected: plan.dualPolExpected) ?? []
    }

    /// "connected", "interrupted: …", "waiting until 12:34:56Z" for the whole session.
    var connectionSummary: String {
        if state == .stopped { return "stopped" }
        let statuses = feeds.compactMap(\.status)
        if let interrupted = feeds.first(where: { $0.status?.isInterrupted == true }) {
            return "\(interrupted.title) \(interrupted.status?.text ?? "")"
        }
        if statuses.isEmpty { return "connecting…" }
        return feeds.map { "\($0.title) \($0.status?.text ?? "starting")" }.joined(separator: " · ")
    }

    var isInterrupted: Bool { feeds.contains { $0.status?.isInterrupted == true } }

    // MARK: Snapshots

    private func receive(_ snapshot: VirtualVolume.Snapshot) {
        self.snapshot = snapshot
        if state == .starting { state = .running }
        let slots = snapshot.sweeps.map(\.slotID)
        if !snapshot.changedSweeps.isEmpty || slots != displayedSlots {
            displayedSlots = slots
            if uploading { pending = snapshot } else { display(snapshot) }
        }
        onChange?()
    }

    /// Wraps the snapshot's planes for the GPU off the main thread (no copy), then swaps it into the model.
    private func display(_ snapshot: VirtualVolume.Snapshot) {
        uploading = true
        let context = model.context
        let volume = snapshot.volume
        Task { [weak self] in
            let start = ContinuousClock.now
            let result = await Task.detached(priority: .userInitiated) { () -> Result<GPUVolume, any Error> in
                Result { try GPUVolume.upload(volume, context: context) }
            }.value
            let milliseconds = start.duration(to: .now).milliseconds
            guard let self else { return }
            self.uploading = false
            guard self.state != .stopped else { return }
            switch result {
            case .success(let gpu):
                self.place(gpu, snapshot: snapshot, uploadMilliseconds: milliseconds)
            case .failure(let error):
                self.append("Live volume could not be shown: \(RadarErrorText.describe(error))", isError: true)
            }
            if let next = self.pending {
                self.pending = nil
                self.display(next)
            }
        }
    }

    private func place(_ gpu: GPUVolume, snapshot: VirtualVolume.Snapshot, uploadMilliseconds: Double) {
        checkFollow()
        // Every source whose data is in the volume: the sweeps' first sources and the feeds that delivered
        // (FMI's dual-pol moments merge into sweeps that came first via MeteoGate).
        var sources = Set(snapshot.sweeps.map(\.sourceID))
        for (entry, feed) in zip(plan.entries, feeds) where feed.parts + feed.volumes > 0 { sources.insert(entry.feed.sourceID) }
        let attribution = SourceAttribution.combined(sources.sorted().map { ($0, site.id) })
        let reference = VolumeReference(id: virtualKey, sourceID: sourceID, siteID: site.id,
                                        nominalTime: snapshot.volume.nominalTime,
                                        url: URL(string: "live:\(site.id)") ?? URL(fileURLWithPath: "/"), label: "live")
        let live = LiveVolumeInfo(kind: .virtual, sweeps: snapshot.sweeps, staleAfter: staleAfter, generation: snapshot.generation)
        let loaded = LoadedVolume(key: virtualKey, reference: reference, gpu: gpu,
                                  timings: LoadTimings(download: nil, read: 0, upload: uploadMilliseconds),
                                  attribution: attribution, live: live)
        model.replaceVolume(loaded, follow: following, preferred: preferredSlots(for: snapshot.volume))
        recordSlots()
        if following { shownLive = true }
        onUpdate?(.snapshot(snapshot))
    }

    // MARK: Slots per viewport

    /// The slot each live PPI viewport is meant to show: the user's choice, kept while a newer sweep without
    /// the viewport's quantity (an ORD sweep before FMI's dual-pol volume) makes it show a neighbour.
    /// Until the user picks an elevation, that is the lowest constant-elevation sweep (not DWD's
    /// terrain-following scan, even when it happens to arrive first).
    private func preferredSlots(for volume: RadarVolume) -> [Int: SweepSlot] {
        let lowest = volume.sweeps.filter { !$0.isTerrainFollowing && !SweepMatching.isBirdbath($0) }
            .min { ($0.elevation, -$0.rangeStep) < ($1.elevation, -$1.rangeStep) }.map(SweepSlot.init)
        var preferred: [Int: SweepSlot] = [:]
        for i in model.viewports.indices where model.viewports[i].volumeKey == virtualKey && model.viewports[i].content.kind == .ppi {
            // A different slot than the last update left (not just another quantity, as when dealiased
            // velocity arrives): the user moved, and that is the slot to keep from now on.
            if let left = leftAt[i], let sweep = model.currentSweep(i), !left.matches(sweep) {
                userChosen.insert(i)
                intendedSlots[i] = SweepSlot(sweep)
            }
            if !userChosen.contains(i) { intendedSlots[i] = lowest }
            preferred[i] = intendedSlots[i]
        }
        return preferred
    }

    private func recordSlots() {
        for i in model.viewports.indices where model.viewports[i].volumeKey == virtualKey {
            let state = model.viewports[i]
            leftAt[i] = model.currentSweep(i).map(SweepSlot.init)
            guard let intended = intendedSlots[i], let shown = model.currentSweep(i), let q = state.quantity else { continue }
            let displaced = !intended.matches(shown)
            if displaced, displacedNoted[i] != intended {
                displacedNoted[i] = intended
                append("\(viewportLetter(i)): the newest \(intended.text) sweep has no \(q.name) yet"
                       + (plan.dualPolExpected ? " (dual-pol comes with the full volume)" : "")
                       + "; showing \(SweepSlot(shown).text) meanwhile, back when it arrives")
            } else if !displaced, displacedNoted[i] != nil {
                displacedNoted[i] = nil
                append("\(viewportLetter(i)): back at \(intended.text) with \(q.name)")
            }
        }
    }

    // MARK: Feed events

    private func tapped(_ feedID: String, _ event: FeedEvent) {
        guard state != .stopped, let index = feeds.firstIndex(where: { $0.id == feedID }) else { return }
        let title = feeds[index].title
        feeds[index].lastEvent = Date()
        switch event {
        case .status(let status):
            let previous = feeds[index].status
            feeds[index].status = status
            if previous != status {
                // Polling feeds announce their next poll each cycle: log only changes of kind.
                if case .waiting = status, case .waiting? = previous {} else {
                    append("\(title): \(status.text)", isError: status.isInterrupted)
                }
            }
        case .partAvailable(let part):
            feeds[index].parts += 1
            let elevations = Set(part.files.flatMap(\.elevations)).sorted().map { String(format: "%g°", $0) }.joined(separator: " ")
            let names = Set(part.files.flatMap(\.quantities).map(\.name)).sorted().joined(separator: "/")
            let lag = part.dataTime.map { " " + Presentation.age(from: $0, to: Date()) + " after the sweep" } ?? ""
            append("\(title): sweep \(elevations.isEmpty ? "?" : elevations) \(names)\(lag)")
        case .volumeComplete(let reference):
            feeds[index].volumes += 1
            append("\(title): complete \(Presentation.utcDateTime(reference.nominalTime)) \(reference.label) "
                   + "(\(reference.allParts.count) file\(reference.allParts.count == 1 ? "" : "s"))")
            offerCompleted(reference)
        }
        onChange?()
    }

    /// A completed whole volume joins the timeline (loaded from the shared cache, which the virtual volume
    /// has usually just filled), unless the browser already loaded the same time.
    private func offerCompleted(_ reference: VolumeReference) {
        let duplicate = model.volumes.contains {
            !$0.key.hasPrefix("live/") && $0.volume.site.id == reference.siteID && $0.time == reference.nominalTime
        }
        guard !duplicate else { return }
        switch ledger.offer(reference) {
        case .ignore:
            return
        case .append(let key):
            loadCompleted(reference, key: key, replacing: false)
        case .replace(let key):
            loadCompleted(reference, key: key, replacing: true)
        }
    }

    private func loadCompleted(_ reference: VolumeReference, key: String, replacing: Bool) {
        loadTasks[key]?.cancel()
        let context = model.context
        loadTasks[key] = Task { [weak self] in
            do {
                let gpu: GPUVolume
                var parts: PartsSummary?
                var timings = LoadTimings()
                if reference.isMultiPart {
                    let assembled = try await VolumeLoader.assemble(reference, context: context, progress: nil)
                    gpu = assembled.volume
                    parts = assembled.parts
                    timings = assembled.timings
                } else {
                    let fetched = try await VolumeLoader.fetch(reference, progress: nil)
                    let decoded = try await VolumeLoader.decode(url: fetched.url, quantities: nil, context: context,
                                                                siteID: VolumeLoader.sourceSiteID(reference))
                    gpu = decoded.volume
                    timings = LoadTimings(download: fetched.milliseconds, read: decoded.readMilliseconds, upload: decoded.uploadMilliseconds)
                }
                guard let self, self.state != .stopped, !Task.isCancelled else { return }
                self.loadTasks[key] = nil
                let loaded = LoadedVolume(key: key, reference: reference, gpu: gpu, timings: timings,
                                          attribution: SourceAttribution.text(for: reference), parts: parts,
                                          live: LiveVolumeInfo(kind: .completed(sourceID: reference.sourceID)))
                if replacing { self.model.replaceVolume(loaded, follow: false) } else { self.model.add(loaded, select: false) }
                self.completedLoads += 1
                self.append("Timeline: \(Presentation.utcDateTime(reference.nominalTime)) from \(SourceCatalog.shortName(reference.sourceID))"
                            + (replacing ? " replaces the sparser volume" : " added")
                            + " (\(gpu.volume.sweeps.count) sweeps, \(gpu.volume.quantities.count) quantities)")
                self.trim()
                self.onUpdate?(.completed(key: key, reference: reference, replaced: replacing))
                self.onChange?()
            } catch {
                guard let self, self.state != .stopped else { return }
                self.loadTasks[key] = nil
                self.ledger.remove(key: key)
                if !LoadCoordinator.isCancellation(error) {
                    self.append("Completed volume \(Presentation.utcDateTime(reference.nominalTime)) not loaded: "
                                + RadarErrorText.describe(error), isError: true)
                }
                self.onChange?()
            }
        }
    }

    /// Keeps the timeline within the retained-volume cap (never dropping what a viewport shows).
    private func trim() {
        let shown = Set(model.viewports.compactMap(\.volumeKey))
        let dropped = ledger.trim(protecting: shown)
        if !dropped.isEmpty { model.removeVolumes(keys: dropped) }
    }

    // MARK: Log

    func append(_ text: String, isError: Bool = false) {
        log.append(LogLine(id: nextLogID, time: Date(), text: text, isError: isError))
        nextLogID += 1
        if log.count > Self.maximumLogLines { log.removeFirst(log.count - Self.maximumLogLines) }
        if isError { Log.load.notice("live: \(text, privacy: .public)") } else { Log.load.info("live: \(text, privacy: .public)") }
    }
}
