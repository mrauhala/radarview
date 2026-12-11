import Foundation
import Synchronization
import Testing
@testable import RadarData

private func reference(_ host: String, _ name: String, site: String = "fivih", byteCount: Int? = nil) -> VolumeReference {
    let url = URL(string: "https://\(host)/2026/12/08/\(site)/\(name)") ?? URL(fileURLWithPath: "/")
    return VolumeReference(sourceID: "fmi", siteID: site, nominalTime: Date(timeIntervalSince1970: 0), url: url,
                           byteCount: byteCount)
}

/// Files in `directory` (recursively) whose name starts with a dot: in-flight or leftover temporary files.
private func hiddenFiles(in directory: URL) -> [String] {
    let enumerator = FileManager.default.enumerator(atPath: directory.path)
    var names: [String] = []
    while let path = enumerator?.nextObject() as? String {
        if (path as NSString).lastPathComponent.hasPrefix(".") { names.append(path) }
    }
    return names
}

private final class ProgressLog: Sendable {
    private let values = Mutex<[Double]>([])
    func add(_ value: Double) { values.withLock { $0.append(value) } }
    var all: [Double] { values.withLock { $0 } }
}

@Suite struct VolumeStoreTests {
    @Test func localFilesAreReturnedUnchanged() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("202612081810_fivih_PVOL.h5")
        try Data([1, 2, 3]).write(to: file)
        let store = VolumeStore(cacheDirectory: directory.appendingPathComponent("cache"),
                                session: MockURLProtocol.session())
        let local = VolumeReference.local(file)
        #expect(try await store.localURL(for: local) == file)
        #expect(await store.isCached(local))
        #expect(!(await store.isCached(.local(directory.appendingPathComponent("missing.h5")))))
    }

    @Test func downloadsIntoTheCacheLayoutAndHitsAfterwards() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = testBytes(100_000)
        let (host, log) = MockURLProtocol.register { _ in .body(body, chunks: 7) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081810_fivih_PVOL.h5")
        #expect(!(await store.isCached(ref)))

        let progress = ProgressLog()
        let url = try await store.localURL(for: ref) { progress.add($0) }
        #expect(url == directory.appendingPathComponent("fmi/fivih/202612081810_fivih_PVOL.h5"))
        #expect(try Data(contentsOf: url) == body)
        #expect(await store.isCached(ref))
        #expect(progress.all.last == 1)
        #expect(progress.all.count >= 2)
        #expect(zip(progress.all, progress.all.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(progress.all.allSatisfy { (0...1).contains($0) })
        #expect(log.requests.first?.value(forHTTPHeaderField: "User-Agent") == RadarHTTP.userAgent)

        // Second call: no network.
        let again = try await store.localURL(for: ref)
        #expect(again == url)
        #expect(log.count == 1)
        #expect(hiddenFiles(in: directory).isEmpty)
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = testBytes(50_000)
        let (host, log) = MockURLProtocol.register { _ in .body(body, chunks: 5, delay: .milliseconds(40)) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081815_fivih_PVOL.h5")
        let logs = (0..<8).map { _ in ProgressLog() }

        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for progress in logs {
                group.addTask { try await store.localURL(for: ref) { progress.add($0) } }
            }
            return try await group.reduce(into: [URL]()) { $0.append($1) }
        }
        #expect(urls.count == 8)
        #expect(Set(urls).count == 1)
        #expect(log.count == 1)
        #expect(try Data(contentsOf: urls[0]) == body)
        #expect(logs.allSatisfy { $0.all.last == 1 })
    }

    @Test(.timeLimit(.minutes(2))) func partialDownloadsAreNeverVisible() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = testBytes(40_000)
        let gate = Gate()
        let (host, _) = MockURLProtocol.register { _ in
            var response = MockResponse.body(body, chunks: 4)
            response.gate = gate
            response.gateIndex = 2
            return response
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081820_fivih_PVOL.h5")
        let destination = store.cacheURL(for: ref)

        let download = Task { try await store.localURL(for: ref) }
        // Two of the four chunks sent and the transfer held: nothing more can arrive, so the store's temporary file
        // settles at half the bytes. Only that hidden file exists meanwhile.
        let halfWritten: @Sendable () -> Bool = {
            let hidden = hiddenFiles(in: directory)
            guard hidden.count == 1 else { return false }
            let size = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(hidden[0]).path)[.size]) as? Int
            return size == 20_000
        }
        await gate.held.wait(for: 1)
        await until(halfWritten)
        #expect(halfWritten())
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!(await store.isCached(ref)))

        gate.release()
        let url = try await download.value
        #expect(url == destination)
        #expect(try Data(contentsOf: url) == body)
        #expect(hiddenFiles(in: directory).isEmpty)
    }

    @Test(.timeLimit(.minutes(2))) func failedTransferLeavesNothingBehind() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (host, _) = MockURLProtocol.register { _ in
            var response = MockResponse.body(testBytes(30_000), chunks: 3)
            response.failAfterChunks = 1
            return response
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081825_fivih_PVOL.h5")
        await #expect(throws: (any Error).self) { _ = try await store.localURL(for: ref) }
        #expect(!FileManager.default.fileExists(atPath: store.cacheURL(for: ref).path))
        // The temporary file goes once the transfer has failed: certain, so waited for however slow the machine is.
        await until { hiddenFiles(in: directory).isEmpty }
        #expect(hiddenFiles(in: directory).isEmpty)
    }

    @Test(.timeLimit(.minutes(2))) func notFoundIsADescriptiveError() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (host, _) = MockURLProtocol.register { _ in
            .text("<Error><Code>NoSuchKey</Code><Message>The specified key does not exist.</Message></Error>",
                  status: 404)
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "209912310000_fivih_PVOL.h5")
        do {
            _ = try await store.localURL(for: ref)
            Issue.record("expected a 404 error")
        } catch let error as RadarDataError {
            guard case let .httpStatus(code, url, detail) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(code == 404)
            #expect(url == ref.url)
            #expect(detail.contains("NoSuchKey"))
            #expect(error.localizedDescription.contains("404"))
        }
        #expect(!(await store.isCached(ref)))
        await until { hiddenFiles(in: directory).isEmpty }
        #expect(hiddenFiles(in: directory).isEmpty)
    }

    @Test(.timeLimit(.minutes(2))) func cancellationStopsTheDownload() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()   // never released: the transfer stalls after the first chunk
        let (host, log) = MockURLProtocol.register { _ in
            var response = MockResponse.body(testBytes(100_000), chunks: 10)
            response.gate = gate
            response.gateIndex = 1
            return response
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081830_fivih_PVOL.h5")

        let task = Task { try await store.localURL(for: ref) }
        await gate.held.wait(for: 1)   // the transfer is under way, held after its first chunk
        await until { !hiddenFiles(in: directory).isEmpty }
        #expect(!hiddenFiles(in: directory).isEmpty)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        // The transfer itself was stopped and its temporary file removed.
        // Both are certain once the task is cancelled, so wait for them however slow the machine is.
        await until { log.stopCount == 1 }
        await until { hiddenFiles(in: directory).isEmpty }
        #expect(log.stopCount == 1)
        #expect(!(await store.isCached(ref)))
        #expect(!gate.isOpen)
    }

    /// Two callers share one transfer; cancelling one leaves it running for the other. Event-based: the transfer is
    /// held after its first chunk until the first caller has been cancelled (before, a 300 ms transfer raced a 5 s poll
    /// for its temporary file and the cancellation could land after it had finished), and the second caller is
    /// certain to wait for it before the first is cancelled (`join`).
    @Test(.timeLimit(.minutes(2))) func oneCancelledWaiterDoesNotStopTheOthers() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = testBytes(20_000)
        let gate = Gate()
        let (host, log) = MockURLProtocol.register { _ in
            var response = MockResponse.body(body, chunks: 10)
            response.gate = gate
            response.gateIndex = 1
            return response
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "202612081835_fivih_PVOL.h5")

        let first = Task { try await store.localURL(for: ref) }
        await gate.held.wait(for: 1)   // the shared transfer is under way, held after its first chunk
        await until { !hiddenFiles(in: directory).isEmpty }
        #expect(!hiddenFiles(in: directory).isEmpty)
        let second = await join(store, ref)
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        gate.release()
        let url = try await second.value
        #expect(try Data(contentsOf: url) == body)
        #expect(log.count == 1)
    }

    @Test func evictsLeastRecentlyUsed() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (host, _) = MockURLProtocol.register { _ in .body(testBytes(1000)) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session(), byteLimit: 2500)
        let a = reference(host, "202612081800_fivih_PVOL.h5")
        let b = reference(host, "202612081805_fivih_PVOL.h5")
        let c = reference(host, "202612081810_fivih_PVOL.h5", site: "fikor")

        let urlA = try await store.localURL(for: a)
        let urlB = try await store.localURL(for: b)
        // Make the ages unambiguous: a is older than b.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: urlA.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -50)], ofItemAtPath: urlB.path)
        // A cache hit on a makes b the least recently used.
        _ = try await store.localURL(for: a)

        let urlC = try await store.localURL(for: c)
        #expect(FileManager.default.fileExists(atPath: urlA.path))
        #expect(!FileManager.default.fileExists(atPath: urlB.path))
        #expect(FileManager.default.fileExists(atPath: urlC.path))
        #expect(await store.isCached(a))
        #expect(!(await store.isCached(b)))
    }

    /// Regression: an eviction freed only down to the limit, so with a full cache every new download pushed it over
    /// again and enumerated the whole cache (60,000 files: seconds per download). It frees down to 90 % now.
    @Test func evictionFreesDownToNinetyPercent() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let site = directory.appendingPathComponent("fmi/fivih", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        for i in 0..<12 {
            let file = site.appendingPathComponent("f\(i).h5")
            try testBytes(100).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i - 100))], ofItemAtPath: file.path)
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session(), byteLimit: 1000)
        await store.trim()
        let left = try FileManager.default.contentsOfDirectory(atPath: site.path).sorted()
        // 1200 bytes → at most 900: the three oldest go (before: two, leaving exactly the limit).
        #expect(left.count == 9)
        #expect(!left.contains("f0.h5") && !left.contains("f2.h5") && left.contains("f3.h5"))
    }

    /// Regression: a cached download that could not be read (damaged earlier) failed every later open the same way,
    /// since the cache served the same bytes. It is deleted on the failed read, so the next open downloads it again.
    @Test(.enabled(if: DataFixtures.exists("dwd/ras07-pcpng01_sweeph5onem_dbzh_00-2026120820353300-isn-10873-hd5.h5")))
    func unreadableCachedFileIsDownloadedAgain() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let good = try DataFixtures.data("dwd/ras07-pcpng01_sweeph5onem_dbzh_00-2026120820353300-isn-10873-hd5.h5")
        let served = Mutex(0)
        let (host, log) = MockURLProtocol.register { _ in
            // First a damaged copy (also of another size than the good one), then the real file.
            served.withLock { $0 += 1; return $0 } == 1 ? .body(testBytes(good.count / 2)) : .body(good)
        }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let ref = reference(host, "sweep.h5", site: "deisn")
        await #expect(throws: (any Error).self) { _ = try await store.volume(for: ref) }
        #expect(!(await store.isCached(ref)))
        let assembled = try await store.volume(for: ref)
        #expect(assembled.volume.sweeps.count == 1)
        #expect(log.count == 2)
        // A file of the user's own is never deleted.
        let own = directory.deletingLastPathComponent().appendingPathComponent("own-\(UUID().uuidString).h5")
        try testBytes(10).write(to: own)
        defer { try? FileManager.default.removeItem(at: own) }
        #expect(!store.discardUnreadable(own) && FileManager.default.fileExists(atPath: own.path))
    }

    @Test func staleTemporaryFilesAreSweptAndFreshOnesKept() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let site = directory.appendingPathComponent("fmi/fivih", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        let stale = site.appendingPathComponent(".x.h5.1234.part")
        let fresh = site.appendingPathComponent(".y.h5.5678.part")
        try Data([0]).write(to: stale)
        try Data([0]).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: stale.path)
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session(), byteLimit: 0)
        await store.trim()
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test func unsafeNamesStayInsideTheCache() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory, session: MockURLProtocol.session())
        let url = URL(string: "https://example.test/a/..") ?? URL(fileURLWithPath: "/")
        let weird = VolumeReference(sourceID: "../..", siteID: "/etc", nominalTime: Date(), url: url)
        let path = store.cacheURL(for: weird).standardizedFileURL.path
        #expect(path.hasPrefix(directory.standardizedFileURL.path + "/"))
        #expect(!store.cacheURL(for: weird).lastPathComponent.hasPrefix("."))
    }
}

/// Starts `store.localURL(for:)` in a task and returns once that call waits for the transfer: the task starts at once
/// on the store's own executor (`Task.immediate`), where the call runs without suspending until it is registered as a
/// waiter, so the caller can rely on it having joined (a plain `Task` might reach the store only later).
private func join(_ store: isolated VolumeStore, _ reference: VolumeReference) -> Task<URL, any Error> {
    Task.immediate { try await store.localURL(for: reference) }
}
