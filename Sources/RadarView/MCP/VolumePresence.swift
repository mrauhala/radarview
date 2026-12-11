import Foundation
import RadarData
import RadarModel
import Synchronization

/// Whether a radar holds volumes around a time, as `find_radars` reports it.
nonisolated enum VolumePresence: Sendable, Equatable {
    /// The archive lists this many volumes in the window.
    case volumes(Int)
    /// The archive lists none (Moore, 20 May 2013 20:15Z: the TDWR tokc and the research radar koun).
    case noVolumes
    /// No answer: the listing failed or took too long (why). Never read as "available".
    case notChecked(String)
}

/// Lists the archive of the nearest few radars (one day prefix, rarely two, per radar) in parallel, each with a
/// time limit, to see which hold volumes around a time. Answers are kept for the session: a past hour's archive does
/// not change; within 2 hours of now an answer is kept 5 minutes. Failures are not kept.
nonisolated final class VolumePresenceChecker: Sendable {
    typealias Lister = @Sendable (any RadarSource, RadarSite, DateInterval) async throws -> [VolumeReference]

    let lister: Lister
    let timeout: Duration
    private let cache = Mutex<[String: (presence: VolumePresence, at: Date)]>([:])

    init(timeout: Duration = .seconds(8),
         lister: @escaping Lister = { source, site, interval in try await source.volumes(site: site, in: interval) }) {
        self.lister = lister
        self.timeout = timeout
    }

    /// The window a time is checked over: ±30 min.
    static func window(around time: Date) -> DateInterval { DateInterval(start: time.addingTimeInterval(-1800), duration: 3600) }

    /// One answer per target, in order.
    func check(_ targets: [(source: any RadarSource, site: RadarSite)], in interval: DateInterval, now: Date = Date()) async -> [VolumePresence] {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) * 1e-18
        return await withTaskGroup(of: (Int, VolumePresence).self) { group in
            for (i, target) in targets.enumerated() {
                if let hit = cache.withLock({ $0[Self.key(target, interval)] }), interval.end < now.addingTimeInterval(-7200) || now.timeIntervalSince(hit.at) < 300 {
                    group.addTask { (i, hit.presence) }
                    continue
                }
                let lister = self.lister, timeout = self.timeout
                group.addTask {
                    let answer = await Self.first(within: timeout, otherwise: .notChecked(String(format: seconds == seconds.rounded() ? "the listing took longer than %.0f s"
                                                                                                     : "the listing took longer than %.1f s", seconds))) {
                        do {
                            let references = try await lister(target.source, target.site, interval)
                            return references.isEmpty ? VolumePresence.noVolumes : .volumes(references.count)
                        } catch {
                            return .notChecked("the listing failed: " + RadarErrorText.describe(error))
                        }
                    }
                    return (i, answer)
                }
            }
            var answers = [VolumePresence](repeating: .notChecked("not listed"), count: targets.count)
            for await (i, answer) in group {
                answers[i] = answer
                if case .notChecked = answer { continue }
                cache.withLock { $0[Self.key(targets[i], interval)] = (answer, now) }
            }
            return answers
        }
    }

    static func key(_ target: (source: any RadarSource, site: RadarSite), _ interval: DateInterval) -> String {
        "\(target.source.id):\(target.site.id.lowercased()):\(Int(interval.start.timeIntervalSince1970)):\(Int(interval.duration))"
    }

    /// `operation`'s answer, or `otherwise` when it takes longer than `timeout` (the operation is then cancelled and not
    /// waited for: a listing that ignores cancellation does not hold the call).
    static func first<T: Sendable>(within timeout: Duration, otherwise: T, _ operation: @escaping @Sendable () async -> T) async -> T {
        let once = Once<T>()
        return await withCheckedContinuation { continuation in
            once.set(continuation)
            let work = Task { once.resume(await operation()) }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                work.cancel()
                once.resume(otherwise)
            }
            Task {
                _ = await work.value
                timer.cancel()
            }
        }
    }

    /// A continuation resumed once, by whichever answer comes first.
    private final class Once<T: Sendable>: Sendable {
        private let slot = Mutex<CheckedContinuation<T, Never>?>(nil)
        func set(_ continuation: CheckedContinuation<T, Never>) { slot.withLock { $0 = continuation } }
        func resume(_ value: T) {
            let continuation = slot.withLock { c -> CheckedContinuation<T, Never>? in
                defer { c = nil }
                return c
            }
            continuation?.resume(returning: value)
        }
    }
}
