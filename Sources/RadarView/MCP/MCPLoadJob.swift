import Foundation
import RadarMCP
import Synchronization

// MARK: MCP (M7)

/// One `open_event` load: what it plans, how far it got, and its report when done. `session_status` (a concurrent
/// tool, outside the one-at-a-time gate) reads it while the load runs; with `wait: "first"` the load goes on in the
/// background after `open_event` has returned and the job is the only way to follow it.
final class MCPLoadJob {
    enum State: String {
        case running, done, failed, cancelled
    }

    let id: String
    let started = Date()
    /// UTC range and radars asked for.
    let start: Date
    let end: Date
    let sites: [String]
    var state: State = .running
    var total = 0
    var loaded = 0
    var failed = 0
    /// Bytes of the volume files read (downloaded or cached) and of those downloaded now.
    var bytes = 0
    var downloadedBytes = 0
    var current: String?
    var finished: Date?
    /// The full `open_event` report once the load is over.
    var report: JSONValue?
    var error: String?
    var task: Task<Void, Never>?
    /// Download progress of the file being fetched (0…1), written from the network callback.
    let fraction = MCPFraction()
    /// Every volume the load plans, in load order, and the indices of those not yet loaded or failed.
    var planned: [(site: String, time: Date)] = [] {
        didSet { pending = Set(planned.indices) }
    }
    var pending: Set<Int> = []
    /// Plane memory of the session before this load, and of the volumes this load added (bytes).
    var bytesBefore = 0
    var loadedBytes = 0
    /// Plane memory at load of each volume this load added (key → bytes), and how much the analysis planes (VRADDH,
    /// VCONF, ASHR, SRV…) add to a volume: measured on this load's analysed volumes (`measureGrowth`), else
    /// `defaultAnalysisGrowth`.
    var baseBytes: [String: Int] = [:]
    var analysisGrowth = MCPLoadJob.defaultAnalysisGrowth

    /// Plane growth from the analysis before any volume of the load is analysed: the median of five loads measured on
    /// 10 Dec 2026 (planes analysed / planes at load: Kankaanpää 2026 1.46, Utajärvi 2021 1.47, Vihti 2023 1.70,
    /// KTLX 2013 1.81, Kuopio 2009 2.49).
    static let defaultAnalysisGrowth = 1.7
    /// Process memory per byte of planes once analysed: the physical footprint also holds the analysis results,
    /// look-up tables and caches. Footprint growth / planes on the same five loads: 1.10–1.17 (mean 1.13).
    static let residentPerPlaneByte = 1.13

    /// Re-measures `analysisGrowth` on this load's volumes whose analysis is done. The analysis runs behind the load and
    /// on after it (a cached load can finish before any volume is analysed), so this is called again on every report.
    func measureGrowth(_ volumes: [LoadedVolume], analysed: (String) -> Bool) {
        let done = volumes.filter { baseBytes[$0.key] != nil && analysed($0.key) }
        let base = done.reduce(0) { $0 + (baseBytes[$1.key] ?? 0) }
        if base > 0 { analysisGrowth = max(1, Double(done.reduce(0) { $0 + $1.gpu.byteCount }) / Double(base)) }
    }

    init(id: String, start: Date, end: Date, sites: [String]) {
        self.id = id
        self.start = start
        self.end = end
        self.sites = sites
    }

    var done: Int { loaded + failed }
    var isRunning: Bool { state == .running }

    /// Plane memory once every planned volume is in and analysed (bytes), what the session cap counts: the mean of
    /// those loaded so far, with the analysis planes, times the total.
    var planeEstimate: Int? {
        guard loaded > 0 else { return nil }
        return bytesBefore + Int(Double(loadedBytes) / Double(loaded) * analysisGrowth * Double(total))
    }

    /// The process memory those volumes will hold (bytes): `planeEstimate` × `residentPerPlaneByte`. Measured against
    /// the footprint growth of the five loads above: within 4 % once a volume is analysed; from the first volume alone
    /// (default growth) −34 % (Kuopio 2009) to +17 %.
    var memoryEstimate: Int? {
        planeEstimate.map { Int(Double($0) * Self.residentPerPlaneByte) }
    }

    /// The share of the session cap above which `memoryWarning` speaks.
    static let warningFraction = 0.9

    /// Said when the plane estimate passes 90 % of the session cap: what the load needs, where it stops, what one more
    /// radar like these would need, and what to do. At the cap the load stops: the planes are checked before each
    /// volume, the volumes in stay, the later ones are not loaded; nothing is evicted for memory (the model keeps at
    /// most 36 volumes per radar and 144 in all, oldest out).
    var memoryWarning: String? {
        guard let estimate = planeEstimate, loaded > 0 else { return nil }
        let cap = Double(MCPToolbox.maximumSessionBytes), limit = Self.warningFraction * cap
        guard Double(estimate) > limit else { return nil }
        let perVolume = max(1, Double(loadedBytes) / Double(loaded) * analysisGrowth)
        let radars = max(1, sites.count)
        let perRadar = perVolume * Double(total) / Double(radars)
        let before = Double(bytesBefore)
        func mb(_ bytes: Double) -> String { String(format: "%.0f MB", bytes / 1_048_576) }
        // Volumes per radar that keep this load and one more radar like these under 90 % of the cap.
        let withOneMore = max(1, Int((limit - before) / perVolume / Double(radars + 1)))
        if Double(estimate) > cap {
            let fits = max(0, Int((cap - before) / perVolume))
            let alone = max(1, Int((limit - before) / perVolume / Double(radars)))
            return "about \(mb(Double(estimate))) of planes for all \(total) volumes, over the \(Int(cap) >> 20) MB cap: loading stops "
                + "after about \(fits) (the later volumes are not loaded; nothing loaded is evicted); set max_volumes_per_radar to about "
                + "\(alone) (\(withOneMore) to add a radar) or shorten the window"
        }
        let room = cap - Double(estimate)
        return String(format: "about %@ of planes, %.0f %% of the %d MB cap: one more radar like %@ needs about %@ and has %@ left, "
                      + "so its load would stop after about %d volumes; to add one, set max_volumes_per_radar to about %d or "
                      + "shorten the window", mb(Double(estimate)), Double(estimate) / cap * 100, Int(cap) >> 20,
                      radars == 1 ? "this" : "these", mb(perRadar), mb(max(0, room)), max(0, Int(room / perVolume)), withOneMore)
    }

    /// Marks the planned volume of `site` at `time` as done (loaded or failed).
    func finish(site: String, time: Date) {
        if let i = pending.sorted().first(where: { planned[$0].site == site && planned[$0].time == time }) { pending.remove(i) }
    }

    /// Indices of the planned volumes a call needs that are not in yet: those in `range` (nil ends: open), or for
    /// `nearest`, each radar's planned volume nearest that time.
    func outstanding(range: ClosedRange<Date>?, nearest: Date?) -> [Int] {
        if let nearest {
            let sites = Set(planned.map(\.site))
            return sites.compactMap { site in
                planned.indices.filter { planned[$0].site == site }
                    .min { abs(planned[$0].time.timeIntervalSince(nearest)) < abs(planned[$1].time.timeIntervalSince(nearest)) }
            }.filter { pending.contains($0) }.sorted()
        }
        return pending.filter { range?.contains(planned[$0].time) ?? true }.sorted()
    }

    /// Seconds until the planned volumes up to index `last` are in (volumes load in plan order).
    func eta(through last: Int) -> Double? {
        guard isRunning, done > 0 else { return nil }
        let perVolume = Date().timeIntervalSince(started) / (Double(done) + fraction.value)
        return max(0, perVolume * (Double(pending.count { $0 <= last }) - fraction.value))
    }

    /// Seconds left: the mean time per volume so far times the volumes left (nil before the first volume).
    var eta: Double? {
        guard isRunning, done > 0 else { return nil }
        let elapsed = Date().timeIntervalSince(started)
        let perVolume = elapsed / (Double(done) + fraction.value)
        return max(0, perVolume * (Double(total - done) - fraction.value))
    }

    var json: JSONValue {
        var o: [String: JSONValue] = [
            "job_id": .string(id), "state": .string(state.rawValue), "sites": .array(sites.map { .string($0) }),
            "start": MCPToolbox.iso(start), "end": MCPToolbox.iso(end),
            "volumes_total": .int(total), "volumes_loaded": .int(loaded), "volumes_failed": .int(failed),
            "megabytes_read": .rounded(Double(bytes) / 1_048_576, 1),
            "megabytes_downloaded": .rounded(Double(downloadedBytes) / 1_048_576, 1),
            "started": MCPToolbox.iso(started),
            "elapsed_s": .rounded((finished ?? Date()).timeIntervalSince(started), 1),
            "memory_estimate_mb": memoryEstimate.map { .rounded(Double($0) / 1_048_576, 0) } ?? .null,
            "plane_estimate_mb": planeEstimate.map { .rounded(Double($0) / 1_048_576, 0) } ?? .null,
            "memory_cap_mb": .int(MCPToolbox.maximumSessionBytes >> 20),
        ]
        if let memoryWarning { o["memory_warning"] = .string(memoryWarning) }
        if isRunning {
            o["current"] = .string(current)
            o["current_download_fraction"] = .rounded(fraction.value, 2)
            o["eta_s"] = eta.map { .rounded($0, 0) } ?? .null
        } else {
            o["finished"] = MCPToolbox.iso(finished)
        }
        if let error { o["error"] = .string(error) }
        return .object(o)
    }

    /// "12 of 34 volumes (180 MB), about 40 s left".
    var progressText: String {
        var text = "\(done) of \(total) volume\(total == 1 ? "" : "s")"
        if bytes > 0 { text += String(format: " (%.0f MB)", Double(bytes) / 1_048_576) }
        if let eta { text += String(format: ", about %.0f s left", eta) }
        if let memoryWarning { text += "; " + memoryWarning }
        return text
    }
}

/// A fraction shared with a `@Sendable` progress callback.
nonisolated final class MCPFraction: Sendable {
    private let storage = Mutex<Double>(0)
    var value: Double { storage.withLock { $0 } }
    func set(_ v: Double) { storage.withLock { $0 = max(0, min(1, v)) } }
}

/// The last progress of a fetch (text, done of total, when), shared with a `@Sendable` progress callback.
nonisolated final class MCPProgressNote: Sendable {
    private let storage: Mutex<(text: String, completed: Double, total: Double, at: Date)>
    init(_ started: Date) { storage = Mutex(("starting", 0, 1, started)) }
    var value: (text: String, completed: Double, total: Double, at: Date) { storage.withLock { $0 } }
    func set(_ text: String, completed: Double, total: Double) { storage.withLock { $0 = (text, completed, total, Date()) } }
}

extension MCPToolbox {
    /// What data a tool needs from a load that is still running.
    enum LoadNeed {
        /// The volumes of a time range (nil ends: open; `.all` is the whole load): time-range tools (tracks,
        /// couplets, column history, loops) wait only while the load still has volumes there.
        case range(Date?, Date?)
        /// The volume nearest a time (nil: whatever is shown) — only waits when that time is not loaded yet.
        case time(Date?)

        static let all = LoadNeed.range(nil, nil)
    }

    /// Waits (with progress, the one-at-a-time gate handed back so other calls run meanwhile) for a background
    /// `open_event` load when the call needs volumes it has not loaded yet; after `waitLimit` it fails saying what
    /// it waits for, how far the load is and about when to call again.
    func waitForLoad(_ need: LoadNeed, context: ToolContext) async throws {
        guard let job = loadJob, job.isRunning else { return }
        let range: ClosedRange<Date>?
        var nearest: Date?
        switch need {
        case let .range(a, b):
            range = (a == nil && b == nil) ? nil
                : (a ?? .distantPast).addingTimeInterval(-60)...max(a ?? .distantPast, b ?? .distantFuture).addingTimeInterval(60)
        case .time(let t):
            guard let t, t >= job.start.addingTimeInterval(-900), t <= job.end.addingTimeInterval(900) else { return }
            // Loaded already (within 2.5 min)?
            if model.volumes.contains(where: { abs($0.time.timeIntervalSince(t)) <= 150 }) { return }
            range = nil
            nearest = t
        }
        guard !job.outstanding(range: range, nearest: nearest).isEmpty else { return }
        let epoch = sessionEpoch
        let started = Date()
        try await context.whileGateReleased {
            var last = -1
            while job.isRunning, let needed = job.outstanding(range: range, nearest: nearest).last {
                if job.done != last {
                    await context.progress(Double(job.done), of: Double(max(job.total, 1)),
                                           "Waiting for open_event (\(job.id)) to load the volumes this call needs: \(job.progressText)")
                    last = job.done
                }
                if Date().timeIntervalSince(started) >= self.waitLimit {
                    throw loadBusy(job, needed: needed, need: need)
                }
                try context.checkCancellation()
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        try checkSession(epoch)
    }

    /// The failure of a call that waited `waitLimit` for a load: what it waits for, how far the load is, when to call
    /// again and what is loaded meanwhile.
    func loadBusy(_ job: MCPLoadJob, needed: Int, need: LoadNeed) -> ToolFailure {
        let eta = job.eta(through: needed)
        let what: String
        switch need {
        case let .range(a, b) where a != nil || b != nil:
            what = "volumes of \(a.map { ISOTime.string($0) } ?? "the start") – \(b.map { ISOTime.string($0) } ?? "the end")"
        case .time(let t?):
            what = "the volume nearest \(ISOTime.string(t))"
        default:
            what = "every volume of the load"
        }
        let loaded = radarIDs.map { "\($0) " + timeSpan(volumes(of: $0)) }.joined(separator: "; ")
        let message = "Not run: waited \(Int(waitLimit)) s for open_event \(job.id), still loading (\(job.progressText)); this call "
            + "needs \(what). Call again " + (eta.map { String(format: "in about %.0f s", $0) } ?? "when session_status shows it done")
            + ", or ask for what is loaded now: \(loaded.isEmpty ? "nothing" : loaded)."
        return ToolFailure(message, data: [
            "queued_behind": .string("open_event \(job.id)"), "waiting_for": .string(what),
            "eta_s": eta.map { .rounded($0, 0) } ?? .null, "load": job.json, "loaded": .string(loaded),
        ])
    }

    /// Throws when the session was replaced or closed (`sessionEpoch` moved on) while a call waited with the gate
    /// handed back: what it planned on is gone.
    func checkSession(_ epoch: Int) throws {
        guard sessionEpoch == epoch else {
            throw ToolFailure("The session changed (open_event or close_session) while this call waited; call it again.")
        }
    }

    /// Stops a running load (close_session, a new open_event) and waits until it has stopped.
    func cancelLoad() async {
        guard let job = loadJob, job.isRunning else { return }
        job.task?.cancel()
        await job.task?.value
    }
}
