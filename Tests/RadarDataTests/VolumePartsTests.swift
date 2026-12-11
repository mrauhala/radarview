import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarData

@Suite struct VolumePartsTests {
    private func parts(_ host: String, _ names: [String], size: Int? = 1000) -> [VolumePart] {
        names.compactMap { URL(string: "https://\(host)/sweeps/\($0)") }.map { VolumePart(url: $0, byteCount: size) }
    }

    @Test func singleFileReferencesStayCompatible() {
        let url = URL(fileURLWithPath: "/tmp/a.h5")
        let reference = VolumeReference(sourceID: "fmi", siteID: "fivih", nominalTime: Date(timeIntervalSince1970: 0), url: url, byteCount: 7)
        #expect(!reference.isMultiPart && reference.isComplete && reference.parts.isEmpty)
        #expect(reference.allParts == [VolumePart(url: url, byteCount: 7)])
        #expect(reference.id == url.absoluteString)
    }

    @Test func multiPartReferenceSummaries() {
        let host = "example.test"
        let reference = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: utcDate(2026, 12, 8, 20, 35),
                                        parts: parts(host, ["a", "b", "c"]), expectedPartCount: 4, label: "volume")
        #expect(reference.isMultiPart)
        #expect(!reference.isComplete)
        #expect(reference.byteCount == 3000)
        #expect(reference.url.lastPathComponent == "a")
        #expect(reference.id == "dwd/deisn/volume/2026-12-08T20:35:00Z")
        let complete = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: .distantPast,
                                       parts: parts(host, ["a"], size: nil))
        #expect(complete.isComplete && complete.byteCount == nil)
    }

    @Test(.timeLimit(.minutes(2))) func fetchesConcurrentlyWithinTheLimitAndReportsMissingParts() async throws {
        let gate = Gate()
        let (host, log) = MockURLProtocol.register { request in
            let name = request.url?.lastPathComponent ?? ""
            if name.hasPrefix("missing") { return .text("nope", status: 404) }
            var response = MockResponse.body(testBytes(1000), chunks: 4, delay: .milliseconds(5))
            response.gate = gate   // every transfer waits until three are held
            return response
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let names = (0..<10).map { "s\($0)" } + ["missing-1", "missing-2"]
        let reference = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: .distantPast,
                                        parts: parts(host, names), expectedPartCount: 12, label: "volume")
        let progress = Box<[Double]>([])
        let fetch = Task { try await store.fetchParts(of: reference, maxConcurrent: 3) { value in progress.update { $0.append(value) } } }
        await gate.held.wait(for: 3)   // three transfers under way, all held
        #expect(log.count == 3)
        gate.release()
        let fetched = try await fetch.value
        // No more than three at a time over the whole fetch (the mock counts a transfer from its start to just before
        // the client hears it ended), and three were reached.
        #expect(log.mostInFlight == 3)
        #expect(fetched.files.count == 10)
        #expect(fetched.missing.map(\.url.lastPathComponent) == ["missing-1", "missing-2"])
        #expect(fetched.downloadedBytes == 10_000)
        #expect(log.count == 12)
        let values = progress.value
        #expect(values.last == 1)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(await store.isCached(reference) == false)   // missing parts are not cached

        // Second fetch: everything from the cache, no new GET for fetched parts.
        let again = try await store.fetchParts(of: reference)
        #expect(again.downloadedBytes == 0)
        #expect(log.count == 14)   // only the two missing parts are asked again
    }

    @Test func noAvailablePartIsAnError() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text("nope", status: 404) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let reference = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: .distantPast,
                                        parts: parts(host, ["a", "b"]))
        await #expect(throws: RadarDataError.self) { _ = try await store.volume(for: reference) }
    }

    @Test func serverErrorsFailTheFetch() async throws {
        let (host, _) = MockURLProtocol.register { request in
            request.url?.lastPathComponent == "bad" ? .text("busy", status: 503) : .body(testBytes(10))
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let reference = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: .distantPast,
                                        parts: parts(host, ["ok", "bad"]))
        await #expect(throws: RadarDataError.self) { _ = try await store.fetchParts(of: reference) }
    }

    @Test func revisionsGetTheirOwnCacheFiles() throws {
        let store = VolumeStore(cacheDirectory: URL(fileURLWithPath: "/tmp/radarview-test-cache"))
        guard let url = URL(string: "https://s3.example/b/2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.7@DBZH_TH_VRADH.h5") else { return }
        let reference = VolumeReference(sourceID: "meteogate", siteID: "fivih", nominalTime: .distantPast,
                                        parts: [VolumePart(url: url)])
        let first = store.cacheURL(for: VolumePart(url: url, revision: "2026-12-08T18:12:05Z-500m"), of: reference)
        let second = store.cacheURL(for: VolumePart(url: url, revision: "2026-12-08T18:12:40Z-250m"), of: reference)
        let plain = store.cacheURL(for: VolumePart(url: url), of: reference)
        #expect(first != second && first != plain)
        #expect(plain.lastPathComponent == "fivih_20261208T1810_0.7_DBZH_TH_VRADH.h5")
        #expect(first.deletingLastPathComponent().path.hasSuffix("meteogate/fivih"))
    }

    @Test func aggregateProgressIsWeightedAndMonotonic() {
        let seen = Box<[Double]>([])
        let parts = [VolumePart(url: URL(fileURLWithPath: "/a"), byteCount: 300),
                     VolumePart(url: URL(fileURLWithPath: "/b"), byteCount: 100)]
        let tracker = AggregateProgress(parts: parts, handler: { value in seen.update { $0.append(value) } })
        tracker.update(1, 1)       // the small part done: 25 %
        tracker.update(0, 0.5)     // half the big one: 62.5 %
        tracker.update(0, 0.2)     // a retry restarts the part; the total does not go back
        tracker.update(0, 1)
        tracker.finish()
        let values = seen.value
        #expect(abs((values.first ?? 0) - 0.25) < 1e-9)
        #expect(values.contains { abs($0 - 0.625) < 1e-9 })
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(values.last == 1)
    }

    @Test(.enabled(if: DataFixtures.hasHDF5)) func assemblesLocalDWDSweepsIntoOneVolume() async throws {
        let files = DataFixtures.files("dwd", containing: ["vol5minng01", "-isn-"]).filter { !$0.lastPathComponent.contains("stqual") }
        try #require(files.count == 42)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let reference = VolumeReference(sourceID: "dwd", siteID: "deisn", nominalTime: utcDate(2026, 12, 8, 20, 35),
                                        parts: files.map { VolumePart(url: $0) }, label: "volume")
        let assembled = try await store.volume(for: reference)
        #expect(assembled.volume.sweeps.count == 10)
        #expect(assembled.volume.nominalTime == utcDate(2026, 12, 8, 20, 35))
        #expect(assembled.missingParts.isEmpty && assembled.isComplete)
        #expect(assembled.volume.sweeps.map(\.elevation).map { ($0 * 10).rounded() / 10 } == [5.5, 4.5, 3.5, 2.5, 1.5, 0.5, 8, 12, 17, 25])
    }
}
