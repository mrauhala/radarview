import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarData

/// Live DWD, MeteoGate and MQTT checks. Off by default; run with
/// `RADARVIEW_LIVE_TESTS=1 swift test --filter LiveFeedTests`. Each capture lasts at most 2 minutes and
/// subscribes narrowly; downloads go to a temporary cache that is deleted afterwards.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct LiveFeedTests {
    private func seconds(since start: ContinuousClock.Instant) -> String {
        String(format: "%.1f s", (ContinuousClock.now - start).seconds)
    }

    private func megabytes(_ bytes: Int) -> String { String(format: "%.2f MB", Double(bytes) / 1_000_000) }

    @Test func dwdNewestCompleteVolume() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let source = DWDSource()
        let site = try #require(DWDSource.siteTable.first { $0.id == "deisn" })
        var start = ContinuousClock.now
        let latest = try await source.latestVolumes(site: site, count: 30)
        print("LIVE DWD listing (vol + pcp anchor indexes): \(seconds(since: start)); \(latest.count) volumes")
        for label in ["volume", "precip"] {
            let reference = try #require(latest.last { $0.label == label && $0.isComplete })
            let newest = latest.last { $0.label == label }
            start = ContinuousClock.now
            let fetched = try await store.fetchParts(of: reference, maxConcurrent: 6)
            let fetchTime = seconds(since: start)
            start = ContinuousClock.now
            let assembled = try await store.volume(for: reference)
            var perMoment: [String: Int] = [:]
            for file in fetched.files {
                let size = (try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                perMoment[file.part.quantities.first?.name ?? "?", default: 0] += size
            }
            print("LIVE DWD \(label) \(UTC.iso8601(reference.nominalTime)) (newest listed \(newest.map { UTC.iso8601($0.nominalTime) } ?? "-"), "
                  + "complete \(newest?.isComplete ?? false)): \(reference.parts.count) requests, "
                  + "\(megabytes(fetched.downloadedBytes)) in \(fetchTime); read \(seconds(since: start)); "
                  + "\(assembled.volume.sweeps.count) sweeps, \(assembled.volume.quantities.count) quantities, "
                  + "missing \(fetched.missing.count), issues \(assembled.issues.count)")
            print("LIVE DWD \(label) bytes per moment: " + perMoment.sorted { $0.key < $1.key }.map { "\($0.key) \(megabytes($0.value))" }.joined(separator: ", "))
            #expect(fetched.missing.isEmpty)
            #expect(assembled.volume.sweeps.count == (label == "volume" ? 10 : 1))
        }
    }

    @Test func dwdLiveFeedPredictsSweeps() async throws {
        let site = try #require(DWDSource.siteTable.first { $0.id == "deisn" })
        let feed = DWDLiveFeed(source: DWDSource(), product: .volume)
        let start = ContinuousClock.now
        let lines = Box<[String]>([])
        let task = Task {
            for try await event in feed.updates(for: site) {
                let elapsed = String(format: "%5.1f", (ContinuousClock.now - start).seconds)
                switch event {
                case .partAvailable(let part):
                    let lag = part.dataTime.map { String(format: "%.0f s after sweep end", Date().timeIntervalSince($0)) } ?? ""
                    lines.update { $0.append("\(elapsed) part sweep \(part.files.first?.sweepIndex ?? -1) \(lag)") }
                case .volumeComplete(let reference):
                    lines.update { $0.append("\(elapsed) complete \(UTC.iso8601(reference.nominalTime))") }
                case .status(let status):
                    if case .interrupted(let reason) = status { lines.update { $0.append("\(elapsed) interrupted \(reason)") } }
                }
            }
        }
        try await Task.sleep(for: .seconds(110))
        task.cancel()
        for line in lines.value { print("LIVE DWD feed \(line)") }
        #expect(lines.value.contains { $0.contains("part") })
    }

    @Test func meteoGateSixCountries() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let source = MeteoGateSource()
        var start = ContinuousClock.now
        let sites = try await source.sites()
        print("LIVE MeteoGate sites: \(sites.count) in \(seconds(since: start)), countries \(Set(sites.map { $0.id.prefix(2) }).count)")
        #expect(sites.count >= 140)
        for id in ["fivih", "deisn", "frabb", "nohur", "seang", "plbrz"] {
            let site = try #require(sites.first { $0.id == id })
            start = ContinuousClock.now
            let latest = try await source.latestVolumes(site: site, count: 4)
            let listing = seconds(since: start)
            let summary = latest.map { "\(UTC.iso8601($0.nominalTime).dropFirst(11).prefix(5)) \($0.label)×\($0.allParts.count)\($0.isComplete ? "" : "(incomplete)")" }
            let complete = try #require(latest.last { $0.isComplete })
            start = ContinuousClock.now
            let assembled = try await store.volume(for: complete)
            let age = Date().timeIntervalSince(complete.nominalTime)
            print("LIVE MeteoGate \(id): listed in \(listing): \(summary.joined(separator: ", ")); newest complete "
                  + "\(Int(age / 60)) min old, \(complete.allParts.count) files \(megabytes(complete.byteCount ?? 0)) read in "
                  + "\(seconds(since: start)): \(assembled.volume.sweeps.count) sweeps "
                  + "[\(assembled.volume.sweeps.map { String(format: "%.1f", $0.elevation) }.joined(separator: " "))], "
                  + "\(assembled.volume.quantities.map(\.name).sorted().joined(separator: "/")), issues \(assembled.issues.count)")
            #expect(!assembled.volume.sweeps.isEmpty)
        }
    }

    @Test func mqttCaptureFinland() async throws {
        let client = MQTTClient()
        let stream = client.events(subscribing: ["ORD/fi.fmi/#"])
        let started = Date()
        let collector = Task { () -> [String] in
            var messages = 0, parsed = 0
            var dedupe = RecentKeys(capacity: 10_000)
            var unique = 0
            var hrefs: [URL: Set<String>] = [:]
            var latencies: [Double] = []
            var publishLatencies: [Double] = []
            var perRadar: [String: Int] = [:]
            var events: [String] = []
            for await event in stream {
                switch event {
                case .connected(let endpoint): events.append("connected \(endpoint.host() ?? "") after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
                case .disconnected(let endpoint, let reason): events.append("disconnected \(endpoint.host() ?? ""): \(reason)")
                case .message(let message):
                    messages += 1
                    guard let note = ORDNotification(payload: message.payload, topic: message.topic) else { continue }
                    parsed += 1
                    if dedupe.insert(note.deduplicationKey) {
                        unique += 1
                        perRadar[note.siteID, default: 0] += 1
                        hrefs[note.href, default: []].insert(note.deduplicationKey)
                        if let time = note.dataTime { latencies.append(message.receivedAt.timeIntervalSince(time)) }
                        if let published = note.publishedAt { publishLatencies.append(message.receivedAt.timeIntervalSince(published)) }
                    }
                }
                if Date().timeIntervalSince(started) > 115 { break }
            }
            func stats(_ values: [Double]) -> String {
                let sorted = values.sorted()
                guard !sorted.isEmpty else { return "-" }
                return String(format: "min %.0f / median %.0f / max %.0f s", sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1])
            }
            let rewritten = hrefs.filter { $0.value.count > 1 }.keys.map(\.lastPathComponent).sorted()
            return events + [
                "\(messages) messages (\(parsed) parsed) in \(String(format: "%.0f", Date().timeIntervalSince(started))) s, "
                    + "\(unique) unique announcements of \(hrefs.count) files; \(messages - unique) duplicates dropped",
                "per radar: " + perRadar.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "),
                "latency received − sweep time: \(stats(latencies)); received − pubtime: \(stats(publishLatencies))",
                "files announced with two revisions (0.7° rewrite): \(rewritten.count) \(rewritten.prefix(3).joined(separator: " "))",
            ]
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(118))
            collector.cancel()
        }
        let lines = await collector.value
        watchdog.cancel()
        for line in lines { print("LIVE MQTT \(line)") }
        #expect(lines.contains { $0.hasPrefix("connected") })
    }

    @Test func headlessDemoVirtualVolume() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let site = try #require(FMISource.siteTable.first { $0.id == "fivih" })
        let virtual = VirtualVolume(site: site, store: store)
        let start = ContinuousClock.now
        let snapshots = await virtual.snapshots()
        let observer = Task { () -> [String] in
            var lines: [String] = []
            for await snapshot in snapshots {
                let elapsed = String(format: "%5.1f", (ContinuousClock.now - start).seconds)
                let changed = snapshot.changedSweeps.map { index -> String in
                    let info = snapshot.sweeps[index]
                    return String(format: "%.1f°/%.0fm:%@", info.elevation, info.gateLength, info.sourceID)
                }
                let ages = snapshot.sweeps.map { $0.age() }
                let status = snapshot.feedStatus.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
                lines.append("\(elapsed) s gen \(snapshot.generation): \(snapshot.volume.sweeps.count) sweeps, "
                             + "\(snapshot.volume.quantities.count) quantities, age \(Int((ages.min() ?? 0) / 60))–\(Int((ages.max() ?? 0) / 60)) min; "
                             + "changed \(changed.count): \(changed.prefix(6).joined(separator: " "))\(changed.count > 6 ? " …" : "") | \(status.prefix(160))")
            }
            return lines
        }
        let runner = Task { try await virtual.run([MeteoGateLiveFeed(), PollingFeed.fmi()]) }
        try await Task.sleep(for: .seconds(115))
        runner.cancel()
        try? await Task.sleep(for: .milliseconds(300))
        observer.cancel()
        let final = await virtual.current
        let lines = await observer.value   // AsyncStream iteration ends on cancellation
        for line in lines { print("LIVE DEMO \(line)") }
        if let final {
            print("LIVE DEMO final: \(final.volume.sweeps.count) sweeps: "
                  + final.sweeps.map { String(format: "%.1f/%.0f %@ %ds", $0.elevation, $0.gateLength, $0.sourceID, Int($0.age())) }.joined(separator: ", "))
        }
        #expect(final != nil)
    }
}
