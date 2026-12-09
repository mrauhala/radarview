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

    init(id: String, start: Date, end: Date, sites: [String]) {
        self.id = id
        self.start = start
        self.end = end
        self.sites = sites
    }

    var done: Int { loaded + failed }
    var isRunning: Bool { state == .running }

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
        ]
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
        return text
    }
}

/// A fraction shared with a `@Sendable` progress callback.
nonisolated final class MCPFraction: Sendable {
    private let storage = Mutex<Double>(0)
    var value: Double { storage.withLock { $0 } }
    func set(_ v: Double) { storage.withLock { $0 = max(0, min(1, v)) } }
}

extension MCPToolbox {
    /// What data a tool needs from a load that is still running.
    enum LoadNeed {
        /// Every volume of the load (time-range tools: tracks, couplets, column history, loops).
        case all
        /// The volume nearest a time (nil: whatever is shown) — only waits when that time is not loaded yet.
        case time(Date?)
    }

    /// Waits (with progress) for a background `open_event` load when the call needs volumes it has not loaded yet.
    func waitForLoad(_ need: LoadNeed, context: ToolContext) async throws {
        guard let job = loadJob, job.isRunning else { return }
        switch need {
        case .all: break
        case .time(let t):
            guard let t, t >= job.start.addingTimeInterval(-900), t <= job.end.addingTimeInterval(900) else { return }
            // Loaded already (within 2.5 min)?
            if model.volumes.contains(where: { abs($0.time.timeIntervalSince(t)) <= 150 }) { return }
        }
        var last = -1
        while job.isRunning {
            if job.done != last {
                await context.progress(Double(job.done), of: Double(max(job.total, 1)),
                                       "Waiting for open_event (\(job.id)) to finish loading: \(job.progressText)")
                last = job.done
            }
            try context.checkCancellation()
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Stops a running load (close_session, a new open_event) and waits until it has stopped.
    func cancelLoad() async {
        guard let job = loadJob, job.isRunning else { return }
        job.task?.cancel()
        await job.task?.value
    }
}
