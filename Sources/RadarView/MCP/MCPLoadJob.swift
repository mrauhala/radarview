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
    /// VCONF, ASHR, SRV…) add to a volume: measured on this load's analysed volumes, else 1.4 (Vihti, 24 Aug 2023:
    /// 308 → 425 MB for 4 volumes).
    var baseBytes: [String: Int] = [:]
    var analysisGrowth = 1.4

    init(id: String, start: Date, end: Date, sites: [String]) {
        self.id = id
        self.start = start
        self.end = end
        self.sites = sites
    }

    var done: Int { loaded + failed }
    var isRunning: Bool { state == .running }

    /// Plane memory once every planned volume is in and analysed (bytes): the mean of those loaded so far, with the
    /// analysis planes, times the total.
    var memoryEstimate: Int? {
        guard loaded > 0 else { return nil }
        return bytesBefore + Int(Double(loadedBytes) / Double(loaded) * analysisGrowth * Double(total))
    }

    /// Said when the estimate exceeds the session cap: where the load will stop and what to do.
    var memoryWarning: String? {
        guard let estimate = memoryEstimate, estimate > MCPToolbox.maximumSessionBytes, loaded > 0 else { return nil }
        let fits = max(0, (MCPToolbox.maximumSessionBytes - bytesBefore) / max(1, Int(Double(loadedBytes) / Double(loaded) * analysisGrowth)))
        return String(format: "about %.0f MB of planes for all %d volumes, over the %d MB cap: loading stops after about %d; "
                      + "narrow the range or set max_volumes_per_radar", Double(estimate) / 1_048_576, total,
                      MCPToolbox.maximumSessionBytes >> 20, fits)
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
