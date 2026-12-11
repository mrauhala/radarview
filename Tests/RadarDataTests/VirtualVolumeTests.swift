import Foundation
import RadarModel
import Testing
@testable import RadarData

/// A feed that replays fixed events, then waits until cancelled.
private struct ReplayFeed: VolumeFeed {
    let sourceID: String
    let events: [FeedEvent]
    func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let events = self.events
        return .feed { continuation in
            for event in events { continuation.yield(event) }
            try await Task.sleep(for: .seconds(3600))
        }
    }
}

private let vihti = RadarSite(id: "fivih", name: "Vihti", latitude: 60.556, longitude: 24.496, height: 181)
private let isen = RadarSite(id: "deisn", name: "Isen", latitude: 48.17, longitude: 12.10, height: 678)

@Suite(.enabled(if: DataFixtures.hasHDF5, "HDF5 fixtures not downloaded"), .serialized)
struct VirtualVolumeTests {
    private func read(_ urls: [URL], store: VolumeStore, nominal: Date? = nil) async throws -> RadarVolume {
        let reference = urls.count == 1 ? VolumeReference.local(urls[0])
            : VolumeReference(sourceID: "local", siteID: "", nominalTime: nominal ?? .distantPast,
                              parts: urls.map { VolumePart(url: $0) })
        return try await store.volume(for: reference).volume
    }

    private func shifted(_ volume: RadarVolume, by seconds: TimeInterval) -> RadarVolume {
        var copy = volume
        copy.nominalTime = copy.nominalTime.addingTimeInterval(seconds)
        copy.sweeps = copy.sweeps.map { sweep in
            var sweep = sweep
            sweep.startTime = sweep.startTime?.addingTimeInterval(seconds)
            sweep.endTime = sweep.endTime?.addingTimeInterval(seconds)
            return sweep
        }
        return copy
    }

    @Test func ordSweepThenFMIVolumeGiveOneMergedVolume() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let ord = try #require(DataFixtures.files("ord", containing: ["fivih@20261208T1810@0.3"]).first)
        let fmi = DataFixtures.url("fmi/202612081810_fivih_PVOL.h5")
        let virtual = VirtualVolume(site: vihti, store: store)
        var stream = await virtual.snapshots().makeAsyncIterator()

        let first = await virtual.ingest(try await read([ord], store: store), sourceID: "meteogate")
        #expect(first == [.added(slotID: 0)])
        let s1 = try #require(await stream.next())
        #expect(s1.volume.sweeps.count == 1 && s1.generation == 1 && s1.changedSweeps == [0])
        #expect(Set(s1.volume.sweeps[0].moments.keys) == [.dbzh, .th, .vradh])

        let fmiVolume = try await read([fmi], store: store)
        let second = await virtual.ingest(fmiVolume, sourceID: "fmi")
        #expect(second.count == 13)
        guard case .merged(slotID: 0, let added) = second.first(where: { if case .merged = $0 { true } else { false } }) else {
            Issue.record("0.3° sweep not merged: \(second)"); return
        }
        #expect(!added.isEmpty && !added.contains(.dbzh))
        #expect(second.filter { if case .added = $0 { true } else { false } }.count == 12)

        let s2 = try #require(await stream.next())
        #expect(s2.volume.sweeps.count == 13)
        #expect(s2.generation == 2 && s2.changedSweeps.count == 13)
        #expect(s2.volume.sweeps.map(\.elevation) == s2.volume.sweeps.map(\.elevation).sorted())
        let lowest = s2.volume.sweeps[0]
        #expect(lowest.moments.count == fmiVolume.sweeps.first { abs($0.elevation - 0.3) < 0.05 }?.moments.count)
        #expect(s2.sweeps[0].sourceID == "meteogate" && s2.sweeps[0].slotID == 0)
        // FMI's moments are credited to FMI in the merged sweep.
        #expect(s2.sweeps[0].source(of: .dbzh) == "meteogate")
        #expect(added.allSatisfy { s2.sweeps[0].source(of: $0) == "fmi" })
        #expect(s2.sweeps[0].allSources == ["meteogate", "fmi"])
        // FMI's two 0.7° sweeps (500 m and 250 m gates) are separate slots.
        let sevenTenths = s2.sweeps.filter { abs($0.elevation - 0.7) < 0.05 }
        #expect(sevenTenths.count == 2 && Set(sevenTenths.map(\.gateLength)).count == 2)
        // Nominal time: the newest sweep's start, floored to the minute.
        let newest = try #require(s2.newestSweepTime)
        #expect(s2.volume.nominalTime <= newest && newest.timeIntervalSince(s2.volume.nominalTime) < 60)
        #expect(s2.volume.attributes["virtualVolume"] == "true")

        // The same FMI volume again changes nothing; the next cycle's 250 m 0.7° sweep replaces only its slot.
        let again = await virtual.ingest(fmiVolume, sourceID: "fmi")
        #expect(again.allSatisfy { if case .duplicate = $0 { true } else { false } })
        var next = shifted(fmiVolume, by: 300)
        next.sweeps = next.sweeps.filter { abs($0.elevation - 0.7) < 0.05 && $0.rangeStep < 400 }
        let replaced = await virtual.ingest(next, sourceID: "meteogate")
        #expect(replaced.count == 1)
        if case .replaced(let slot)? = replaced.first {
            let snapshot = try #require(await virtual.current)
            let info = try #require(snapshot.sweeps.first { $0.slotID == slot })
            #expect(info.gateLength < 400 && info.sourceID == "meteogate")
            #expect(snapshot.changedSweeps.count == 1)
            #expect(snapshot.sweeps.filter { $0.sweepTime > info.sweepTime.addingTimeInterval(-1) }.count == 1)
        } else {
            Issue.record("expected a replacement: \(replaced)")
        }
        // An older copy is ignored.
        let older = await virtual.ingest(shifted(fmiVolume, by: -300), sourceID: "fmi")
        #expect(older.allSatisfy { if case .older = $0 { true } else { false } })
    }

    @Test func dwdSweepsGrowTheVolumeAndReplaceSlots() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let files = DataFixtures.files("dwd", containing: ["vol5minng01", "-isn-"]).filter { !$0.lastPathComponent.contains("stqual") }
        let bySweep = Dictionary(grouping: files) { url -> Int in
            Int(url.lastPathComponent.split(separator: "_")[3].prefix(2)) ?? -1
        }
        #expect(bySweep.keys.sorted() == Array(0..<10))
        let virtual = VirtualVolume(site: isen, store: store)
        var counts: [Int] = []
        var cycle: [RadarVolume] = []
        for sweep in 0..<10 {
            let volume = try await read(bySweep[sweep] ?? [], store: store, nominal: utcDate(2026, 12, 8, 20, 35))
            cycle.append(volume)
            let changes = await virtual.ingest(volume, sourceID: "dwd")
            #expect(changes == [.added(slotID: sweep)])
            counts.append(await virtual.current?.volume.sweeps.count ?? 0)
        }
        #expect(counts == Array(1...10))
        let full = try #require(await virtual.current)
        #expect(full.volume.sweeps.map { ($0.elevation * 10).rounded() / 10 } == [0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 8, 12, 17, 25])
        #expect(full.sweeps.map(\.slotID) == [5, 4, 3, 2, 1, 0, 6, 7, 8, 9])
        #expect(full.volume.sweeps[0].moments.count >= 6)   // dual-pol on the 0.5° sweep

        // The next cycle replaces the slots one by one.
        for (index, volume) in cycle.enumerated() {
            let changes = await virtual.ingest(shifted(volume, by: 300), sourceID: "dwd")
            #expect(changes == [.replaced(slotID: index)])
        }
        let after = try #require(await virtual.current)
        #expect(after.volume.sweeps.count == 10)
        let times = after.sweeps.map(\.sweepTime)
        #expect((times.max() ?? .distantPast).timeIntervalSince(times.min() ?? .distantPast) < 300)
        #expect(after.sweeps.allSatisfy { $0.age(at: utcDate(2026, 12, 8, 20, 50)) > 0 })
    }

    @Test func precipitationScanIsItsOwnSlot() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let volume = DataFixtures.files("dwd", containing: ["vol5minng01_sweeph5onem_dbzh_05", "-isn-"]).filter { !$0.lastPathComponent.contains("stqual") }
        let precip = DataFixtures.files("dwd", containing: ["pcpng01_sweeph5onem_dbzh_00", "-isn-"]).filter { !$0.lastPathComponent.contains("stqual") }
        let virtual = VirtualVolume(site: isen, store: store)
        #expect(await virtual.ingest(try await read(volume, store: store), sourceID: "dwd") == [.added(slotID: 0)])
        #expect(await virtual.ingest(try await read(precip, store: store), sourceID: "dwd") == [.added(slotID: 1)])
        let snapshot = try #require(await virtual.current)
        #expect(snapshot.sweeps.map(\.isTerrainFollowing).sorted { !$0 && $1 } == [false, true])
    }

    @Test func oldSlotsAreDroppedAndOtherRadarsIgnored() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let ord = try #require(DataFixtures.files("ord", containing: ["fivih@20261208T1810@0.3"]).first)
        let sweep = try await read([ord], store: store)
        let virtual = VirtualVolume(site: vihti, store: store, maximumAge: 600)
        await virtual.ingest(sweep, sourceID: "meteogate")
        var high = shifted(sweep, by: 900)
        high.sweeps = high.sweeps.map { var s = $0; s.elevation = 25; return s }
        await virtual.ingest(high, sourceID: "meteogate")
        #expect(await virtual.current?.volume.sweeps.map(\.elevation) == [25])
        let other = try await read(DataFixtures.files("ord", containing: ["seang@"]), store: store)
        #expect(await virtual.ingest(other, sourceID: "meteogate").isEmpty)
    }

    @Test(.timeLimit(.minutes(2))) func runsFeedsAndFetchesOnlyNewParts() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let ord = try #require(DataFixtures.files("ord", containing: ["fivih@20261208T1810@0.3"]).first)
        let fmi = DataFixtures.url("fmi/202612081810_fivih_PVOL.h5")
        let part = FeedPart(sourceID: "meteogate", siteID: "fivih", files: [VolumePart(url: ord, elevations: [0.3])],
                            volumeTime: utcDate(2026, 12, 8, 18, 10))
        let ordFeed = ReplayFeed(sourceID: "meteogate", events: [.status(.connected("broker")), .partAvailable(part)])
        let fmiFeed = ReplayFeed(sourceID: "fmi", events: [
            .volumeComplete(VolumeReference(sourceID: "fmi", siteID: "fivih", nominalTime: utcDate(2026, 12, 8, 18, 10), url: fmi)),
        ])
        let virtual = VirtualVolume(site: vihti, store: store)
        let runner = Task { try await virtual.run([ordFeed, fmiFeed]) }
        defer { runner.cancel() }
        // Both replay feeds are local and certain to arrive: waited for however slow the machine is.
        await until { await virtual.current?.volume.sweeps.count == 13 }
        #expect(await virtual.current?.volume.sweeps.count == 13)
        let snapshot = try #require(await virtual.current)
        #expect(snapshot.feedStatus["meteogate"] == .connected("broker"))
        // A multi-part reference whose only part was already ingested fetches nothing.
        let repeated = VolumeReference(sourceID: "meteogate", siteID: "fivih", nominalTime: .distantPast, parts: part.files)
        #expect(try await virtual.ingest(repeated).isEmpty)
    }
}
