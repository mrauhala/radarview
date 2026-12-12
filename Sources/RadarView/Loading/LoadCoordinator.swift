import Foundation
import RadarData
import RadarModel
import RadarRender

/// Runs volume loads for a viewer: files and source references → `VolumeLoader` → `ViewerModel`.
/// Downloads run in parallel (bounded by the URL session); decoding is limited to two at a time.
/// Each file is read once, in full: a full FMI volume reads in about 15 ms (release) and the planes are
/// wrapped for the GPU without a copy, so M1's quick partial read before the full one no longer pays.
/// Multi-part volumes (DWD sweeps × moments, MeteoGate sweeps) go through `VolumeStore.volume(for:)`:
/// at most 6 parts at a time, aggregate progress, parts the server no longer has reported as missing.
final class LoadCoordinator {
    struct Activity {
        var label: String
        /// 0…1 while downloading, nil while decoding.
        var progress: Double?
        /// Parts of a multi-part volume (nil for single files).
        var partCount: Int?
    }

    /// How a load ended, for the browser's rows.
    enum Outcome {
        case loaded(PartsSummary?)
        case failed(String)
        case cancelled
    }

    let model: ViewerModel
    /// Loads in flight, by reference id.
    private(set) var activities: [String: Activity] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private(set) var lastTimings: LoadTimings?
    /// The latest outcome per reference id (multi-part summaries, errors).
    private(set) var outcomes: [String: Outcome] = [:]
    /// Called when `activities` or `lastTimings` change.
    var onActivityChange: (() -> Void)?
    /// Called when a load ends.
    var onOutcome: ((String, Outcome) -> Void)?

    private let decodeLimiter = AsyncLimiter(2)

    init(model: ViewerModel) {
        self.model = model
    }

    var isBusy: Bool { !activities.isEmpty }

    // MARK: Requests

    func open(files: [URL]) {
        // Argument and drag order is arbitrary; file names carry the time (FMI 202612081810_fivih_PVOL.h5,
        // DMI dkrom_202612081810.vol.h5), so order by the 12-digit stamp to load and show the newest first.
        func stamp(_ url: URL) -> String {
            let name = url.lastPathComponent
            return name.firstMatch(of: /\d{12}/).map { String($0.output) + name } ?? name
        }
        // IRIS RAW files of one volume (same stamp, site and task family: `<family>_A`, `<family>_B`, …) load as one
        // multi-part volume (`IRISFileName`); every other file on its own.
        let references = VolumeReference.localVolumes(files.sorted { stamp($0) < stamp($1) }.map(\.standardizedFileURL))
        load(references, attribution: nil, selectLast: true)
    }

    /// Loads `references` (ascending by time). The newest is loaded first and, if `selectLast`, shown.
    /// `attribution` is the fallback; each reference gets its provider's line (MeteoGate: per radar).
    func load(_ references: [VolumeReference], attribution: String?, selectLast: Bool) {
        guard let newest = references.last else { return }
        start(newest, attribution: attribution, select: selectLast)
        for reference in references.dropLast().reversed() {
            start(reference, attribution: attribution, select: false)
        }
    }

    /// Lists the newest `count` volumes of `site` at `source` and loads them.
    func loadLatest(source: any RadarSource, site: RadarSite, count: Int) {
        let key = "list:\(source.id):\(site.id)"
        guard tasks[key] == nil else { return }
        activities[key] = Activity(label: "Listing \(site.name)", progress: nil)
        onActivityChange?()
        tasks[key] = Task { [weak self] in
            defer { self?.finish(key) }
            do {
                let references = try await source.latestVolumes(site: site, count: count)
                guard let self, !Task.isCancelled else { return }
                if references.isEmpty {
                    self.model.note("No recent volumes from \(site.name) (\(source.name))", isError: true)
                    return
                }
                self.load(references, attribution: source.attribution, selectLast: true)
            } catch is CancellationError {
            } catch {
                self?.model.note("Listing \(site.name) failed: \(Self.describe(error))", isError: true)
            }
        }
    }

    /// Resolves an event (place and UTC range), lists its volumes and loads them; notes say what was
    /// resolved, thinned or left out.
    func loadEvent(_ request: EventRequest) {
        let key = "event:\(request.commandLineForm)"
        guard tasks[key] == nil else { return }
        activities[key] = Activity(label: "Event \(request.place)", progress: nil)
        onActivityChange?()
        tasks[key] = Task { [weak self] in
            defer { self?.finish(key) }
            do {
                let plan = try await EventPlanner.plan(request)
                let listing = try await EventPlanner.references(for: plan)
                guard let self, !Task.isCancelled else { return }
                // A storm motion set by hand for another event does not carry over to this one.
                self.model.stormMotionForEvent(EventScope(sites: [plan.site.id], start: plan.interval.start, end: plan.interval.end))
                let span = "\(Presentation.utcDateTime(plan.interval.start))–\(Presentation.utcTime(plan.interval.end))"
                var message = "Event: \(plan.resolution), \(SourceCatalog.shortName(plan.source.id)), \(span): "
                    + "\(listing.references.count) volume\(listing.references.count == 1 ? "" : "s")"
                if !listing.notes.isEmpty { message += " · " + listing.notes.joined(separator: " · ") }
                Log.load.info("\(message, privacy: .public)")
                self.model.note(message, duration: 8)
                self.load(listing.references, attribution: plan.source.attribution, selectLast: true)
            } catch is CancellationError {
            } catch {
                self?.model.note(Self.describe(error), isError: true)
            }
        }
    }

    /// Stops one load (a row's cancel button).
    func cancel(key: String) {
        tasks[key]?.cancel()
    }

    /// Stops every load in flight; returns how many there were.
    @discardableResult
    func cancelAll() -> Int {
        let count = tasks.count
        for task in tasks.values { task.cancel() }
        return count
    }

    // MARK: One volume

    private func start(_ reference: VolumeReference, attribution fallback: String?, select: Bool) {
        let key = reference.id
        guard tasks[key] == nil else { return }
        if model.volumes.contains(where: { $0.key == key }) {
            if select { model.showVolume(key: key) }
            return
        }
        let label = Self.label(for: reference)
        let attribution = SourceAttribution.text(for: reference) ?? fallback
        let multiPart = reference.isMultiPart
        activities[key] = Activity(label: label, progress: reference.url.isFileURL && !multiPart ? nil : 0,
                                   partCount: multiPart ? reference.allParts.count : nil)
        outcomes[key] = nil
        onActivityChange?()
        let context = model.context
        let limiter = decodeLimiter
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.setProgress(key, fraction) }
        }
        let name = reference.url.lastPathComponent
        let retry: @Sendable (Int, any Error) -> Void = { [weak self] attempt, error in
            Log.load.notice("retrying \(name, privacy: .public) (\(attempt)): \(String(describing: error), privacy: .public)")
            Task { @MainActor in self?.model.note("\(name): download cut short, retrying (\(attempt) of 2)…") }
        }
        tasks[key] = Task { [weak self] in
            defer { self?.finish(key) }
            do {
                let loaded: LoadedVolume
                if multiPart {
                    let assembled = try await VolumeLoader.assemble(reference, context: context, progress: report)
                    loaded = LoadedVolume(key: key, reference: reference, gpu: assembled.volume, timings: assembled.timings,
                                          attribution: attribution, parts: assembled.parts)
                } else {
                    let fetched = try await VolumeLoader.fetch(reference, progress: report, onRetry: retry)
                    self?.setProgress(key, nil)
                    var timings = LoadTimings(download: fetched.milliseconds)

                    await limiter.acquire()
                    defer { Task { await limiter.release() } }
                    try Task.checkCancellation()

                    let full = try await VolumeLoader.decode(url: fetched.url, quantities: nil, context: context,
                                                             siteID: VolumeLoader.sourceSiteID(reference))
                    timings.read = full.readMilliseconds
                    timings.upload = full.uploadMilliseconds
                    loaded = LoadedVolume(key: key, reference: reference, gpu: full.volume, timings: timings,
                                          attribution: attribution)
                }
                guard let self else { return }
                try Task.checkCancellation()
                self.model.add(loaded, select: select)
                if select || self.lastTimings == nil { self.lastTimings = loaded.timings }
                self.report(key, .loaded(loaded.parts))
                if let parts = loaded.parts, !parts.isWhole {
                    var text = "\(label): \(parts.shortText)"
                    if !parts.missing.isEmpty { text += "; missing \(parts.missingText)" }
                    if !parts.issues.isEmpty { text += "; \(parts.issues.count) merge issue\(parts.issues.count == 1 ? "" : "s")" }
                    self.model.note(text, isError: !parts.missing.isEmpty, duration: 8)
                    Log.load.notice("\(parts.detailText, privacy: .public)")
                }
                let t = loaded.timings
                let download = t.download.map { String(format: "download %.0f ms", $0) } ?? "cached"
                Log.load.info("""
                    loaded \(label, privacy: .public): \(download, privacy: .public), \
                    read \(t.read, format: .fixed(precision: 0)) ms, upload \(t.upload, format: .fixed(precision: 0)) ms
                    """)
            } catch let error where Self.isCancellation(error) {
                self?.report(key, .cancelled)
            } catch {
                let text = Self.describe(error)
                Log.load.error("load failed \(label, privacy: .public): \(text, privacy: .public)")
                self?.report(key, .failed(text))
                self?.model.note("Could not load \(label): \(text)", isError: true)
            }
        }
    }

    private func report(_ key: String, _ outcome: Outcome) {
        outcomes[key] = outcome
        onOutcome?(key, outcome)
    }

    private func setProgress(_ key: String, _ fraction: Double?) {
        guard activities[key] != nil else { return }
        activities[key]?.progress = fraction
        onActivityChange?()
    }

    private func finish(_ key: String) {
        tasks[key] = nil
        activities[key] = nil
        onActivityChange?()
    }

    // MARK: Text

    static func label(for reference: VolumeReference) -> String {
        if reference.url.isFileURL, !reference.isMultiPart { return reference.url.lastPathComponent }
        let time = Presentation.utcDateTime(reference.nominalTime)
        return [reference.siteID, time, reference.label].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// One clear line: offline, DNS, timeouts, HTTP status, truncated downloads, event and data errors.
    static func describe(_ error: any Error) -> String {
        RadarErrorText.describe(error)
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        return false
    }

    /// One line for the status bar: what is loading and how far.
    var activitySummary: String? {
        guard !activities.isEmpty else { return nil }
        let downloading = activities.values.compactMap(\.progress)
        if activities.count == 1, let only = activities.values.first {
            let parts = only.partCount.map { " (\($0) parts)" } ?? ""
            if let p = only.progress { return "Downloading \(only.label)\(parts) \(Int(p * 100)) % · ⌘. cancels" }
            return "Loading \(only.label)…"
        }
        if !downloading.isEmpty {
            let mean = downloading.reduce(0, +) / Double(downloading.count)
            return "Loading \(activities.count) volumes, \(downloading.count) downloading (\(Int(mean * 100)) %) · ⌘. cancels"
        }
        return "Loading \(activities.count) volumes…"
    }
}

/// A counting semaphore for async code.
actor AsyncLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) {
        available = count
    }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}
