import Foundation
import Testing
@testable import RadarData

/// Against the real FMI and DMI services. Off by default; run with `RADARVIEW_LIVE_TESTS=1 swift test --filter Live`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct LiveTests {
    static let hdf5Signature: [UInt8] = [0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a]

    private func checkSorted(_ volumes: [VolumeReference]) {
        #expect(zip(volumes, volumes.dropFirst()).allSatisfy { $0.nominalTime < $1.nominalTime })
    }

    private func download(_ reference: VolumeReference) async throws -> (url: URL, bytes: Int, seconds: Double) {
        let directory = try temporaryDirectory()
        let store = VolumeStore(cacheDirectory: directory)
        let start = ContinuousClock.now
        let url = try await store.localURL(for: reference)
        let elapsed = (ContinuousClock.now - start).seconds
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        #expect(Array(data.prefix(8)) == Self.hdf5Signature, "not an HDF5 file")
        #expect(await store.isCached(reference))
        return (url, data.count, elapsed)
    }

    @Test func fmiListingAndDownload() async throws {
        let source = FMISource()
        let site = try #require(try await source.sites().first { $0.id == "fivih" })
        let latest = try await source.latestVolumes(site: site, count: 3)
        #expect(latest.count == 3)
        checkSorted(latest)
        let newest = try #require(latest.last)
        let age = Date().timeIntervalSince(newest.nominalTime)
        #expect(age < 3600, "newest FMI volume is \(Int(age / 60)) min old")

        let now = Date()
        let window = try await source.volumes(site: site, in: DateInterval(start: now.addingTimeInterval(-3 * 3600), end: now))
        checkSorted(window)
        #expect(window.count >= 30)

        let result = try await download(newest)
        if let expected = newest.byteCount { #expect(result.bytes == expected) }
        print("LIVE FMI: \(window.count) volumes in 3 h; newest \(newest.url.lastPathComponent) age \(Int(age / 60)) min, "
              + "\(result.bytes) bytes in \(String(format: "%.1f", result.seconds)) s")
        try? FileManager.default.removeItem(at: result.url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    }

    @Test func dmiListingAndDownload() async throws {
        let source = DMISource()
        let site = try #require(try await source.sites().first { $0.id == "dkbor" })
        let latest = try await source.latestVolumes(site: site, count: 4)
        #expect(latest.count == 4)
        checkSorted(latest)
        #expect(Set(latest.map(\.label)) == ["fullRange", "doppler"])
        let newest = try #require(latest.last)
        let age = Date().timeIntervalSince(newest.nominalTime)
        #expect(age < 3600, "newest DMI volume is \(Int(age / 60)) min old")

        let now = Date()
        let window = try await source.volumes(site: site, in: DateInterval(start: now.addingTimeInterval(-2 * 3600), end: now))
        checkSorted(window)
        #expect(window.count >= 18)

        let result = try await download(newest)
        print("LIVE DMI: \(window.count) volumes in 2 h; newest \(newest.url.lastPathComponent) (\(newest.label)) "
              + "age \(Int(age / 60)) min, \(result.bytes) bytes in \(String(format: "%.1f", result.seconds)) s")
        try? FileManager.default.removeItem(at: result.url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    }
}
