import Foundation
import RadarCore
import RadarModel
import Testing
@testable import RadarData

/// Replays events, then either waits or fails.
private struct ScriptedFeed: VolumeFeed {
    let sourceID: String
    let events: [FeedEvent]
    var failure: (any Error & Sendable)?

    func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let events = self.events, failure = self.failure
        return .feed { continuation in
            for event in events { continuation.yield(event) }
            if let failure { throw failure }
            try await Task.sleep(for: .seconds(3600))
        }
    }
}

/// Hands out `inner`'s events one per request (`next()`) of the consumer, so a test sees the consumer asking:
/// `pulls` counts its requests (`cancelledPulls` those made by a cancelled consumer), `ended` the end of the stream
/// (nil or an error) as the consumer reads it; the request for event `holdBefore` waits until `go` is incremented.
private struct PulledFeed: VolumeFeed {
    let inner: any VolumeFeed
    var holdBefore: Int?
    var go: AsyncCounter?
    var pulls: AsyncCounter?
    var cancelledPulls: Box<Int>?
    var ended: AsyncCounter?

    init(_ inner: any VolumeFeed, holdBefore: Int? = nil, go: AsyncCounter? = nil, pulls: AsyncCounter? = nil,
         cancelledPulls: Box<Int>? = nil, ended: AsyncCounter? = nil) {
        self.inner = inner
        self.holdBefore = holdBefore
        self.go = go
        self.pulls = pulls
        self.cancelledPulls = cancelledPulls
        self.ended = ended
    }

    var sourceID: String { inner.sourceID }

    func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let source = IteratorBox(inner.updates(for: site).makeAsyncIterator())
        let index = Box(0)
        let holdBefore = self.holdBefore, go = self.go, pulls = self.pulls, cancelledPulls = self.cancelledPulls
        let ended = self.ended
        return AsyncThrowingStream(unfolding: {
            if Task.isCancelled { cancelledPulls?.update { $0 += 1 } }
            let i = index.update { i -> Int in
                defer { i += 1 }
                return i
            }
            if i == holdBefore { await go?.wait(for: 1) }
            pulls?.increment()
            do {
                let event = try await source.next()
                if event == nil { ended?.increment() }
                return event
            } catch {
                ended?.increment()
                throw error
            }
        })
    }
}

/// An iterator shared with the stream's request closure (one consumer, so one request at a time).
private final class IteratorBox: @unchecked Sendable {
    var iterator: AsyncThrowingStream<FeedEvent, any Error>.AsyncIterator
    init(_ iterator: AsyncThrowingStream<FeedEvent, any Error>.AsyncIterator) { self.iterator = iterator }
    func next() async throws -> FeedEvent? { try await iterator.next() }
}

private let vihti = RadarSite(id: "fivih", name: "Vihti", latitude: 60.556, longitude: 24.496, height: 181)
private let isen = RadarSite(id: "deisn", name: "Isen", latitude: 48.17, longitude: 12.10, height: 678)

private func reference(_ source: String, _ time: Date, site: String = "fivih", label: String = "", complete: Bool = true) -> VolumeReference {
    var parts = [VolumePart(url: URL(string: "https://example.test/\(source)/\(site)/\(time.timeIntervalSince1970)\(label).h5")!)]
    if !complete { parts.append(VolumePart(url: URL(string: "https://example.test/\(source)/second.h5")!)) }
    return VolumeReference(sourceID: source, siteID: site, nominalTime: time, parts: parts,
                           expectedPartCount: complete ? parts.count : parts.count + 5, label: label)
}

@Suite struct LiveTimelineLedgerTests {
    let t0 = utcDate(2026, 12, 9, 12, 0)

    @Test func fullerSourceReplacesSparserOneForTheSameTime() {
        var ledger = LiveTimelineLedger(siteID: "fivih", capacity: 12)
        let key = LiveTimelineLedger.key(siteID: "fivih", nominalTime: t0)
        #expect(ledger.offer(reference("meteogate", t0, label: "pvol")) == .append(key: key))
        #expect(ledger.offer(reference("fmi", t0)) == .replace(key: key), "FMI's 17-quantity volume wins")
        #expect(ledger.offer(reference("meteogate", t0, label: "pvol")) == .ignore, "never downgraded")
        #expect(ledger.offer(reference("fmi", t0)) == .ignore, "duplicate")
        #expect(ledger.entries.count == 1 && ledger.entries[0].sourceID == "fmi")
    }

    @Test func partsPrecipScansIncompleteAndOtherRadarsStayOut() {
        var ledger = LiveTimelineLedger(siteID: "deisn", capacity: 12)
        #expect(ledger.offer(reference("dwd", t0, site: "deisn", label: "precip")) == .ignore)
        #expect(ledger.offer(reference("meteogate", t0, site: "deisn", label: "part")) == .ignore)
        #expect(ledger.offer(reference("dwd", t0, site: "deisn", label: "volume", complete: false)) == .ignore)
        #expect(ledger.offer(reference("dwd", t0, site: "deoft", label: "volume")) == .ignore)
        #expect(ledger.offer(reference("dwd", t0, site: "deisn", label: "volume")) != .ignore)
    }

    @Test func capacityTrimsOldestButNotProtected() {
        var ledger = LiveTimelineLedger(siteID: "fivih", capacity: 3)
        let times = (0..<5).map { t0.addingTimeInterval(Double($0) * 300) }
        for t in times { _ = ledger.offer(reference("fmi", t)) }
        let protected = LiveTimelineLedger.key(siteID: "fivih", nominalTime: times[0])
        let dropped = ledger.trim(protecting: [protected])
        #expect(dropped == [times[1], times[2]].map { LiveTimelineLedger.key(siteID: "fivih", nominalTime: $0) })
        #expect(ledger.entries.map(\.nominalTime) == [times[0], times[3], times[4]])
        // Full and older than everything kept: not loaded at all.
        var full = LiveTimelineLedger(siteID: "fivih", capacity: 2)
        _ = full.offer(reference("fmi", times[3])); _ = full.offer(reference("fmi", times[4]))
        #expect(full.offer(reference("fmi", times[1])) == .ignore)
        // A failed load can be offered again.
        full.remove(key: LiveTimelineLedger.key(siteID: "fivih", nominalTime: times[4]))
        #expect(full.offer(reference("fmi", times[4])) != .ignore)
    }

    @Test func virtualKeySortsAfterCompletedVolumes() {
        let completed = LiveTimelineLedger.key(siteID: "fivih", nominalTime: t0)
        #expect(LiveTimelineLedger.virtualKey(siteID: "fivih") > completed)
    }
}

@Suite struct TappedFeedTests {
    @Test func forwardsAndShowsEveryEvent() async throws {
        let seen = Box<[String]>([])
        let complete = reference("fmi", utcDate(2026, 12, 9, 12))
        let inner = ScriptedFeed(sourceID: "fmi", events: [.status(.connected("s3")), .volumeComplete(complete)])
        let tapped = TappedFeed(inner) { event in
            seen.update { $0.append(String(describing: event).prefix(14).description) }
        }
        #expect(tapped.sourceID == "fmi")
        let events = try await collect(tapped.updates(for: vihti)) { $0.count == 2 }
        #expect(events.count == 2 && seen.value.count == 2)
    }

    @Test func aFailingFeedBecomesAnInterruptionAndEnds() async throws {
        let statuses = Box<[FeedStatus]>([])
        let inner = ScriptedFeed(sourceID: "meteogate", events: [], failure: RadarDataError.unknownSite(source: "meteogate", siteID: "xx"))
        let tapped = TappedFeed(inner) { event in
            if case .status(let status) = event { statuses.update { $0.append(status) } }
        }
        var received: [FeedEvent] = []
        for try await event in tapped.updates(for: vihti) { received.append(event) }   // ends without throwing
        #expect(received.count == 1)
        #expect(statuses.value.count == 1 && statuses.value[0].isInterrupted)
        #expect(statuses.value[0].text.contains("stopped"))
    }

    /// Event-based (before: a 200 ms sleep and `!runner.isCancelled`, true whatever the run did): the failing feed has
    /// ended in the run, and after that the run still asks the healthy feed for its next event, uncancelled.
    @Test(.timeLimit(.minutes(2))) func oneFailingFeedDoesNotStopTheVirtualVolume() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let virtual = VirtualVolume(site: vihti, store: VolumeStore(cacheDirectory: directory))
        let statuses = Box<[FeedStatus]>([])
        let failingEnded = AsyncCounter()
        let failing = PulledFeed(TappedFeed(ScriptedFeed(sourceID: "meteogate", events: [], failure: URLError(.cannotFindHost))) { event in
            if case .status(let status) = event { statuses.update { $0.append(status) } }
        }, ended: failingEnded)
        let go = AsyncCounter(), healthyPulls = AsyncCounter(), cancelledPulls = Box(0)
        let healthy = PulledFeed(ScriptedFeed(sourceID: "fmi", events: [.status(.waiting(until: utcDate(2026, 12, 9, 12, 6))),
                                                                         .status(.connected("s3"))]),
                                 holdBefore: 1, go: go, pulls: healthyPulls, cancelledPulls: cancelledPulls)
        let runner = Task { try await virtual.run([failing, healthy]) }
        defer { runner.cancel() }
        await failingEnded.wait(for: 1)   // the run has read the failing feed to its end
        #expect(statuses.value.count == 1 && statuses.value.first?.isInterrupted == true)
        go.increment()
        // Pull 1: the first event; 2: the second, held until now; 3: the run asks for more after handling it.
        await healthyPulls.wait(for: 3)
        #expect(cancelledPulls.value == 0, "the run was cancelled when the failing feed ended")
        // The run is still going: cancelling ends it with a cancellation (or nothing), not the DNS error.
        runner.cancel()
        let result = await runner.result
        if case .failure(let error) = result { #expect(error is CancellationError, "\(error)") }
    }
}

@Suite struct LiveFeedPlanTests {
    @Test func feedsPerSource() throws {
        let fmi = try LiveFeedPlan.make(sourceID: "fmi", site: vihti)
        #expect(fmi.entries.map(\.id) == ["meteogate-mqtt", "fmi-s3"] && fmi.dualPolExpected)
        let viaMeteoGate = try LiveFeedPlan.make(sourceID: "meteogate", site: vihti)
        #expect(viaMeteoGate.entries.map(\.id) == ["meteogate-mqtt", "fmi-s3"], "FMI radars get the full volume too")
        let dwd = try LiveFeedPlan.make(sourceID: "dwd", site: isen)
        #expect(dwd.entries.map(\.id) == ["dwd-volume", "dwd-precip"] && dwd.dualPolExpected)
        let dwdBasic = try LiveFeedPlan.make(sourceID: "dwd", site: isen,
                                             dwdConfiguration: DWDSource.Configuration(products: [.volume], moments: DWDSource.Configuration.basic))
        #expect(dwdBasic.entries.map(\.id) == ["dwd-volume"] && !dwdBasic.dualPolExpected)
        let smhi = try LiveFeedPlan.make(sourceID: "smhi", site: RadarSite(id: "sekrn", name: "Kiruna", latitude: 67.7, longitude: 20.6, height: 0))
        #expect(smhi.entries.map(\.id) == ["smhi"])
        let dmi = try LiveFeedPlan.make(sourceID: "dmi", site: RadarSite(id: "dkrom", name: "Rømø", latitude: 55.2, longitude: 8.6, height: 0))
        #expect(dmi.entries.map(\.id) == ["dmi"])
        let norway = try LiveFeedPlan.make(sourceID: "meteogate", site: RadarSite(id: "nohur", name: "Hurum", latitude: 59.6, longitude: 10.6, height: 0))
        #expect(norway.entries.map(\.id) == ["meteogate-mqtt"] && !norway.dualPolExpected)
        #expect(throws: RadarDataError.self) { try LiveFeedPlan.make(sourceID: "dwd", site: vihti) }
    }
}

@Suite struct LiveSweepRowTests {
    private func sweep(_ elevation: Double, step: Double = 500) -> Sweep {
        Sweep(sourceIndex: 0, elevation: elevation, rayCount: 360, binCount: 500, rangeStart: 0, rangeStep: step,
              azimuthStart: [], azimuthStop: [], hasMeasuredAzimuths: false)
    }

    private func info(_ slot: Int, _ elevation: Double, step: Double = 500, time: Date, source: String, _ quantities: [Quantity]) -> VirtualVolume.SweepInfo {
        VirtualVolume.SweepInfo(slotID: slot, elevation: elevation, gateLength: step, isTerrainFollowing: false, sweepTime: time,
                                receivedAt: time.addingTimeInterval(60), sourceID: source, quantities: quantities)
    }

    @Test func rowsShowAgeStalenessAndPendingDualPol() {
        let now = utcDate(2026, 12, 9, 12, 20)
        let sweeps = [sweep(0.3), sweep(0.7), sweep(0.7, step: 250), sweep(1.5)]
        let infos = [
            info(0, 0.3, time: utcDate(2026, 12, 9, 12, 15), source: "meteogate", [.dbzh, .th, .vradh]),
            info(1, 0.7, time: utcDate(2026, 12, 9, 12, 10), source: "fmi", [.dbzh, .zdr, .rhohv]),
            info(2, 0.7, step: 250, time: utcDate(2026, 12, 9, 12, 16), source: "meteogate", [.dbzh, .vradh]),
            info(3, 1.5, time: utcDate(2026, 12, 9, 11, 50), source: "fmi", [.dbzh, .zdr]),
        ]
        let snapshot = VirtualVolume.Snapshot(
            volume: RadarVolume(site: vihti, nominalTime: utcDate(2026, 12, 9, 12, 16), sweeps: sweeps),
            sweeps: infos, changedSweeps: [2], generation: 5, updatedAt: now, feedStatus: [:])
        let rows = snapshot.rows(now: now, staleAfter: 15 * 60, dualPolExpected: false)
        #expect(rows.map(\.id) == [0, 1, 2, 3])
        #expect(rows.map(\.age) == [300, 600, 240, 1800])
        #expect(rows.map(\.isStale) == [false, false, false, true])
        #expect(rows.map(\.awaitingDualPol) == [true, false, true, false], "dual-pol elsewhere in the volume: pending here")
        #expect(rows.map(\.isChanged) == [false, false, true, false])
        #expect(rows[2].gateLength == 250 && rows[2].maxRange == 125_000)
        #expect(snapshot.ageRange(now: now) == 240...1800)
        // Single-pol radar (no dual-pol anywhere, none expected): nothing pending.
        var singlePol = snapshot
        singlePol.sweeps = infos.map { var i = $0; i.quantities = [.dbzh]; return i }
        #expect(singlePol.rows(now: now, staleAfter: 900, dualPolExpected: false).allSatisfy { !$0.awaitingDualPol })
        #expect(singlePol.rows(now: now, staleAfter: 900, dualPolExpected: true).allSatisfy { $0.awaitingDualPol })
    }

    @Test func statusText() {
        #expect(FeedStatus.connected("broker").text == "connected (broker)")
        #expect(FeedStatus.waiting(until: utcDate(2026, 12, 9, 12, 34, 56)).text == "waiting until 12:34:56Z")
        #expect(FeedStatus.interrupted("x").text == "interrupted: x" && FeedStatus.interrupted("x").isInterrupted)
    }
}

@Suite struct PartsSummaryTests {
    @Test func countsAndGroupsMissingParts() {
        let base = URL(string: "https://example.test/")!
        let missing = [
            VolumePart(url: base.appendingPathComponent("tv_00.h5"), quantities: [Quantity("TV")], elevations: [5.5]),
            VolumePart(url: base.appendingPathComponent("tv_01.h5"), quantities: [Quantity("TV")], elevations: [4.5]),
            VolumePart(url: base.appendingPathComponent("kdp_09.h5"), quantities: [.kdp], elevations: [25]),
            VolumePart(url: base.appendingPathComponent("odd.h5")),
        ]
        let summary = PartsSummary(listed: 80, expected: 80, fetched: 76, missing: missing, issues: [
            .duplicateMoment(file: "x.h5", quantity: .dbzh, elevation: 0.5, startTime: nil),
        ], listedComplete: true)
        #expect(summary.shortText == "76 of 80 parts" && !summary.isWhole)
        #expect(summary.missingText == "KDP: 25°; TV: 4.5°, 5.5°; odd.h5")
        #expect(summary.issueLines.count == 1)
        #expect(summary.detailText.contains("Merge issues"))
        let inProgress = PartsSummary(listed: 34, expected: 80, fetched: 34, missing: [], issues: [], listedComplete: false)
        #expect(inProgress.shortText == "34 of 80 parts (still being published)")
        let stale = PartsSummary(listed: 2, expected: 3, fetched: 2, missing: [], issues: [], listedComplete: false, isRecent: false)
        #expect(stale.shortText == "2 of 3 parts (incomplete on the server)")
        let whole = PartsSummary(listed: 20, expected: 20, fetched: 20, missing: [], issues: [], listedComplete: true)
        #expect(whole.isWhole && whole.shortText == "20 parts")
    }
}

@Suite struct RadarErrorTextTests {
    private func failure(_ response: MockResponse) async -> String {
        let (host, _) = MockURLProtocol.register { _ in response }
        let store = VolumeStore(cacheDirectory: (try? temporaryDirectory()) ?? FileManager.default.temporaryDirectory,
                                session: MockURLProtocol.session())
        let reference = VolumeReference(sourceID: "fmi", siteID: "fivih", nominalTime: utcDate(2026, 12, 9),
                                        url: URL(string: "https://\(host)/2026/12/09/fivih/202612090000_fivih_PVOL.h5")!)
        do {
            _ = try await store.localURL(for: reference)
            return "no error"
        } catch {
            return RadarErrorText.describe(error)
        }
    }

    @Test func offlineDNSNotFoundAndTruncated() async {
        #expect(await failure(.failure(.notConnectedToInternet)) == "Offline: no network connection")
        #expect(await failure(.failure(.cannotFindHost)).hasPrefix("Cannot find mock-"))
        #expect(await failure(.failure(.cannotFindHost)).hasSuffix("(DNS lookup failed)"))
        #expect(await failure(.text("nope", status: 404)).hasPrefix("Not on the server (HTTP 404): 202612090000_fivih_PVOL.h5"))
        var truncated = MockResponse.body(testBytes(10_000), chunks: 4)
        truncated.headers["Content-Length"] = "20000"
        let text = await failure(truncated)
        #expect(text.contains("cut short") || text.contains("lost"), "\(text)")
        #expect(RadarErrorText.describe(CancellationError()) == "Cancelled")
    }
}

@Suite struct DWDSharedListingTests {
    @Test func publicInstancesShareTheListingCache() {
        let a = DWDSource(configuration: DWDSource.Configuration(moments: DWDSource.Configuration.basic))
        let b = DWDSource()
        #expect(a.listings === b.listings)
        let isolated = DWDSource(configuration: .default, session: nil, baseURL: "https://example.test/", minimumListingInterval: 0)
        #expect(isolated.listings !== a.listings)
    }
}
