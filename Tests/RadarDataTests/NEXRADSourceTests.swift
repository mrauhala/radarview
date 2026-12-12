import Foundation
import RadarCore
import RadarModel
import Testing
@testable import RadarData

@Suite("NEXRAD source")
struct NEXRADSourceTests {
    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ s: Int = 0) -> Date {
        UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s)) ?? .distantPast
    }

    // MARK: Sites

    @Test func siteTable() async throws {
        let table = NEXRADSource.siteTable
        #expect(table.count >= 200)
        #expect(Set(table.map(\.id)).count == table.count)
        #expect(table.allSatisfy { $0.id == $0.icao.lowercased() && $0.id.count == 4 })
        #expect(table.allSatisfy { (-90...90).contains($0.latitude) && (-180...180).contains($0.longitude) && $0.height > -100 })
        let ktlx = try #require(NEXRADSource.site(id: "KTLX"))
        #expect(ktlx.radarSite.name == "Oklahoma City, OK" && !ktlx.isTDWR)
        #expect(NEXRADSource.site(id: "tdfw")?.isTDWR == true)
        #expect(table.filter(\.isTDWR).count >= 40)
        #expect(NEXRADSource.site(id: "rksg")?.radarSite.name.hasSuffix("South Korea") == true)
        let sites = try await NEXRADSource().sites()
        #expect(sites.count == table.count && sites.contains { $0.id == "ktlx" })
        #expect(sites.allSatisfy { SiteSearch.fold($0.id) == $0.id })   // the event planner matches folded ids
    }

    /// RadarCore's built-in table (for files without a VOL block) and the bundled JSON agree.
    @Test func siteTableAgreesWithTheReader() throws {
        let known = Dictionary(uniqueKeysWithValues: NEXRADReader.knownSites.map { ($0.icao, $0) })
        #expect(known.count == NEXRADSource.siteTable.count)
        for site in NEXRADSource.siteTable {
            let entry = try #require(known[site.icao], "\(site.icao) missing in RadarCore")
            #expect(entry.name == site.displayName)
            #expect(abs(entry.latitude - site.latitude) < 1e-6 && abs(entry.longitude - site.longitude) < 1e-6)
            #expect(abs(entry.height - site.height) < 0.01 && entry.isTDWR == site.isTDWR)
        }
    }

    @Test func registration() throws {
        #expect(RadarSources.source(id: "nexrad") is NEXRADSource)
        #expect(SourceCatalog.shortName("nexrad") == "NEXRAD")
        #expect(SourceCatalog.builtInPreferenceOrder.last == "nexrad")
        let retention = try #require(SourceCatalog.retention("nexrad"))
        #expect(retention.earliest(now: Date()) == Self.date(1991, 6, 5))
        #expect(SourceAttribution.text(sourceID: "nexrad", siteID: "ktlx") == "NOAA National Weather Service (NEXRAD Level II)")
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let plan = try LiveFeedPlan.make(sourceID: "nexrad", site: site)
        #expect(plan.entries.map(\.id) == ["nexrad-chunks"] && plan.entries[0].feed.sourceID == "nexrad")
        #expect(throws: RadarDataError.self) {
            try LiveFeedPlan.make(sourceID: "nexrad", site: RadarSite(id: "fivih", name: "", latitude: 0, longitude: 0, height: 0))
        }
    }

    @Test func eventPlanFindsTheRadarById() async throws {
        let request = try EventRequest.parse("nexrad,KTLX,2013-05-20T19:30,2013-05-20T20:30")
        let plan = try await EventPlanner.plan(request, now: Self.date(2026, 12, 9), places: [])
        #expect(plan.source.id == "nexrad" && plan.site.id == "ktlx")
        #expect(plan.retention == .available)
    }

    // MARK: Archive keys and listing

    @Test func archiveKeys() {
        let modern = NEXRADSource.reference(forKey: "2013/05/20/KTLX/KTLX20130520_200356_V06.gz", size: 8_000_000)
        #expect(modern?.siteID == "ktlx" && modern?.nominalTime == Self.date(2013, 5, 20, 20, 3, 56))
        #expect(modern?.url.absoluteString == "https://unidata-nexrad-level2.s3.amazonaws.com/2013/05/20/KTLX/KTLX20130520_200356_V06.gz")
        #expect(modern?.byteCount == 8_000_000 && modern?.sourceID == "nexrad")
        #expect(NEXRADSource.reference(forKey: "2026/12/09/KMOB/KMOB20261209_005741_V06", size: nil) != nil)
        #expect(NEXRADSource.reference(forKey: "1999/05/03/KTLX/KTLX19990503_233134.gz", size: nil) != nil)
        #expect(NEXRADSource.reference(forKey: "2026/12/08/TDFW/TDFW20261208_000334_V08", size: nil)?.siteID == "tdfw")
        #expect(NEXRADSource.reference(forKey: "2026/12/09/KTLX/KTLX20261209_005741_V06_MDM", size: nil) == nil)
        #expect(NEXRADSource.reference(forKey: "2026/12/09/KTLX/KTLX20261209_005741_V06.001", size: nil) == nil)
        #expect(NEXRADSource.reference(forKey: "2026/12/09/KFWS/KTLX20261209_005741_V06", size: nil) == nil)
        #expect(NEXRADSource.reference(forKey: "2026/12/09/KTLX/", size: nil) == nil)
        #expect(throws: RadarDataError.self) { try NEXRADSource.icao(for: "fivih") }
        #expect((try? NEXRADSource.icao(for: "ktlx")) == "KTLX")
    }

    @Test func dayListing() async throws {
        let (host, log) = MockURLProtocol.register { request in
            guard queryItem(request, "prefix") == "2013/05/20/KTLX/" else { return .text(s3Listing([])) }
            return .text(s3Listing([
                ("2013/05/20/KTLX/KTLX20130520_200811_V06.gz", 8_100_000),
                ("2013/05/20/KTLX/KTLX20130520_200356_V06.gz", 8_000_000),
                ("2013/05/20/KTLX/KTLX20130520_200356_V06", 9_000_000),   // the same volume twice
                ("2013/05/20/KTLX/KTLX20130520_201229_V06_MDM", 20_000),
                ("2013/05/20/KTLX/NOP20130520", 10),
            ]))
        }
        let source = NEXRADSource(session: MockURLProtocol.session(), archiveURL: "https://\(host)/",
                                  chunksURL: "https://\(host)/")
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let volumes = try await source.volumes(site: site, in: DateInterval(start: Self.date(2013, 5, 20, 19, 30),
                                                                         end: Self.date(2013, 5, 20, 20, 30)))
        #expect(volumes.map(\.nominalTime) == [Self.date(2013, 5, 20, 20, 3, 56), Self.date(2013, 5, 20, 20, 8, 11)])
        #expect(volumes[0].url.lastPathComponent == "KTLX20130520_200356_V06")
        #expect(log.requests.allSatisfy { queryItem($0, "list-type") == "2" })
        #expect(log.count == 1)
    }

    // MARK: Chunks

    @Test func volumeDirectoriesAndCandidates() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\
        <Name>unidata-nexrad-level2-chunks</Name><Prefix>KTLX/</Prefix><Delimiter>/</Delimiter><IsTruncated>false</IsTruncated>\
        <CommonPrefixes><Prefix>KTLX/147/</Prefix></CommonPrefixes><CommonPrefixes><Prefix>KTLX/148/</Prefix></CommonPrefixes>\
        </ListBucketResult>
        """
        let page = try S3PrefixListingParser.parse(Data(xml.utf8), source: "test")
        #expect(page.prefixes == ["KTLX/147/", "KTLX/148/"] && !page.isTruncated)

        // KTLX on 2026-12-09: a run 147…572 (newest 572) and stray old directories.
        let numbers = [89, 90, 113, 868, 870, 884, 891, 907] + Array(147...572)
        #expect(NEXRADSource.newestVolumeCandidates(numbers).first == 572)
        // Wrapping past 999, with a stray directory leaving a wider gap: both run ends are candidates, each
        // followed by the directories just before it.
        let wrapped = [300] + Array(900...999) + Array(1...50)
        #expect(NEXRADSource.newestVolumeCandidates(wrapped) == [300, 50, 49, 48])
        #expect(NEXRADSource.newestVolumeCandidates(Array(1...999)).isEmpty)
        #expect(NEXRADSource.newestVolumeCandidates([]).isEmpty)
        #expect(NEXRADLiveFeed.next(999) == 1 && NEXRADLiveFeed.previous(1) == 999)
    }

    /// Regression: a stray directory touching the end of the live run (radar writing 867, stray 868) hid the
    /// newest directory: the candidates were [907, 891, 870, 884, 868].
    @Test func strayDirectoryAfterTheNewestKeepsItACandidate() {
        let numbers = Array(147...868) + [870, 884, 891, 907]
        let candidates = NEXRADSource.newestVolumeCandidates(numbers)
        #expect(candidates.contains(867))
        #expect(candidates.count <= 16)
    }

    /// A chunk `KTLX/<volume>/YYYYMMDD-HHMMSS-NNN-K` of the volume that started at `time`.
    @Sendable private static func chunk(_ volume: Int, _ time: Date, _ sequence: Int, _ kind: Character) -> NEXRADSource.Chunk {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
        let name = String(format: "%04d%02d%02d-%02d%02d%02d-%03d-%@", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0,
                          c.minute ?? 0, c.second ?? 0, sequence, String(kind))
        return NEXRADSource.chunk(forKey: "KTLX/\(volume)/\(name)", size: 100, lastModified: nil, icao: "KTLX", volume: volume,
                                  bucketURL: "https://x.test/")!
    }

    static func stamp(_ time: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
        return String(format: "%04d%02d%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// Regression: a stray chunk of an older volume in the directory (KTLX/868/20261206-043145-096-I on 2026-12-09)
    /// sorted first and gave the reference its time and file.
    @Test func strayChunkInTheDirectoryIsIgnored() throws {
        let t0 = Self.date(2026, 12, 9, 0, 0)
        let list = [Self.chunk(868, t0.addingTimeInterval(-3 * 86400), 96, "I"), Self.chunk(868, t0, 1, "S"), Self.chunk(868, t0, 2, "I")]
        let reference = try #require(NEXRADSource.chunkReference(siteID: "ktlx", chunks: list))
        #expect(reference.nominalTime == t0 && reference.parts.count == 2 && !reference.isComplete)
        #expect(reference.parts.allSatisfy { $0.url.lastPathComponent.hasPrefix(Self.stamp(t0)) })
        // Only stray chunks, or a volume without its start chunk: nothing.
        #expect(NEXRADSource.chunkReference(siteID: "ktlx", chunks: [list[0]]) == nil)
        #expect(NEXRADSource.chunkReference(siteID: "ktlx", chunks: [list[0], list[2]]) == nil)
    }

    /// The same with real chunks: KMOB volume 389 plus a copy of one of its chunks named as a stray from 2026-12-06.
    @Test(.enabled(if: DataFixtures.exists("nexrad/chunks/KMOB/389"))) func strayChunkWithRealChunks() throws {
        let source = DataFixtures.url("nexrad/chunks/KMOB/389")
        let names = try FileManager.default.contentsOfDirectory(atPath: source.path).filter { !$0.hasPrefix(".") }.sorted()
        try #require(names.contains("20261209-005741-040-I"))
        let all = names + ["20261206-043145-096-I"]
        let chunks = all.compactMap { NEXRADSource.chunk(forKey: "KMOB/389/" + $0, size: nil, lastModified: nil, icao: "KMOB", volume: 389) }
        let reference = try #require(NEXRADSource.chunkReference(siteID: "kmob", chunks: chunks))
        #expect(reference.nominalTime == Self.date(2026, 12, 9, 0, 57, 41))
        #expect(reference.isComplete && reference.parts.count == names.count)
        #expect(!reference.parts.contains { $0.url.lastPathComponent == "20261206-043145-096-I" })
    }

    @Test func chunkKeysAndReference() throws {
        let keys = ["KTLX/572/20261209-013312-002-I", "KTLX/572/20261209-013312-001-S", "KTLX/572/20261209-013312-003-E",
                    "KTLX/572/junk", "KTLX/571/20261209-012628-055-E"]
        let chunks = keys.compactMap { NEXRADSource.chunk(forKey: $0, size: 100, lastModified: "2026-12-09T01:33:15.000Z",
                                                          icao: "KTLX", volume: 572) }
            .sorted { $0.name.sequence < $1.name.sequence }
        #expect(chunks.map(\.name.sequence) == [1, 2, 3])
        #expect(chunks[0].lastModified == Self.date(2026, 12, 9, 1, 33, 15))
        let reference = try #require(NEXRADSource.chunkReference(siteID: "ktlx", chunks: chunks))
        #expect(reference.isComplete && reference.isMultiPart && reference.parts.count == 3)
        #expect(reference.nominalTime == Self.date(2026, 12, 9, 1, 33, 12) && reference.label == "chunks")
        let partial = try #require(NEXRADSource.chunkReference(siteID: "ktlx", chunks: Array(chunks.prefix(2))))
        #expect(!partial.isComplete && partial.id == reference.id)
        #expect(NEXRADReader.isChunkSet(reference.parts.map(\.url)) && NEXRADReader.containsEndChunk(reference.parts.map(\.url)))
    }

    // MARK: Live feed

    /// Volume 6 complete at start; volume 7 grows chunk by chunk: a part per newly completed sweep, every
    /// chunk in some part before the volume completes, then volume 8 is polled.
    @Test func liveFeedPublishesSweepsThenTheVolume() async throws {
        let start = Self.date(2026, 12, 9, 1, 0)
        let (clock, _) = instantClock(start: start)
        @Sendable func chunks(_ volume: Int, _ count: Int, end: Bool) -> [NEXRADSource.Chunk] {
            let time = volume == 6 ? "20261209-005400" : "20261209-010012"
            return (1...max(1, count)).compactMap { n in
                let kind = n == 1 ? "S" : (end && n == count ? "E" : "I")
                return NEXRADSource.chunk(forKey: "KTLX/\(volume)/\(time)-\(String(format: "%03d", n))-\(kind)", size: 1000,
                                          lastModified: nil, icao: "KTLX", volume: volume)
            }
        }
        let polls = Box(0)
        let listings = Box<[Int]>([])
        let api = NEXRADLiveFeed.API(
            volumeNumbers: { _ in [5, 6, 7] },
            chunks: { _, volume, max in
                listings.update { $0.append(volume) }
                if max == 1 { return Array(chunks(volume, 1, end: false).prefix(1)) }
                switch volume {
                case 6: return chunks(6, 5, end: true)
                case 7:
                    let n = polls.update { $0 += 1; return $0 }
                    return chunks(7, min(1 + n, 4), end: n >= 3)   // S+I, S+I+I, S+I+I+E
                default: return []
                }
            },
            scan: { reference in
                // Sweep 1 completes in the third chunk, sweep 2 in the end chunk.
                let n = reference.parts.count
                var sweeps: [NEXRADLiveFeed.SweepSummary] = []
                if n >= 3 { sweeps.append(.init(key: "1", elevation: 0.5, quantities: [.dbzh], time: start)) }
                if n >= 4 { sweeps.append(.init(key: "2", elevation: 0.5, quantities: [.vradh], time: start.addingTimeInterval(20))) }
                return sweeps
            })
        let feed = NEXRADLiveFeed(source: NEXRADSource(), interval: 20, clock: clock, api: api)
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let events = try await collect(feed.updates(for: site)) { events in
            events.filter { if case .volumeComplete = $0 { return true } else { return false } }.count == 2
        }
        var parts: [FeedPart] = []
        var volumes: [VolumeReference] = []
        for event in events {
            if case .partAvailable(let part) = event { parts.append(part) }
            if case .volumeComplete(let reference) = event { volumes.append(reference) }
        }
        #expect(volumes.count == 2)
        #expect(volumes[0].nominalTime == Self.date(2026, 12, 9, 0, 54) && volumes[0].parts.count == 5)
        #expect(volumes[1].nominalTime == Self.date(2026, 12, 9, 1, 0, 12) && volumes[1].parts.count == 4)
        #expect(parts.count == 2)
        #expect(parts.map(\.files.count) == [3, 4])
        #expect(parts[0].files.last?.elevations == [0.5] && parts[0].files.last?.quantities == [.dbzh])
        #expect(parts[1].files.last?.quantities == [.vradh])
        #expect(parts.allSatisfy { $0.sourceID == "nexrad" && $0.siteID == "ktlx" })
        // The newest of the candidates' first chunks decides: volume 7.
        #expect(listings.value.contains(7) && !listings.value.contains(4))
        if case .status(.connected(let text))? = events.first { #expect(text.contains("volume 7")) } else { Issue.record("no connected status first") }
    }

    /// Regression: after a finished volume the feed walked into the next directory number, which held a stray
    /// complete volume from days before, and published it as the newest volume (and walked on through strays).
    /// Now it waits until that directory holds a newer, recent volume.
    @Test func liveFeedDoesNotWalkIntoAStrayDirectory() async throws {
        let t0 = Self.date(2026, 12, 9, 0, 0)
        @Sendable func volume(_ dir: Int, time: Date, n: Int) -> [NEXRADSource.Chunk] {
            (1...n).map { i in Self.chunk(dir, time, i, i == 1 ? "S" : (i == n ? "E" : "I")) }
        }
        let polls = Box(0)
        let directories = Box<[Int: [NEXRADSource.Chunk]]>([
            5: volume(5, time: t0, n: 3),
            6: volume(6, time: t0.addingTimeInterval(300), n: 3),
            7: volume(7, time: t0.addingTimeInterval(-3 * 86400), n: 3),   // stray, 3 days old
        ])
        let api = NEXRADLiveFeed.API(
            volumeNumbers: { _ in [5, 6, 7] },
            chunks: { _, v, max in let c = directories.value[v] ?? []; return max.map { Array(c.prefix($0)) } ?? c },
            scan: { ref in [NEXRADLiveFeed.SweepSummary(key: ref.id, elevation: 0.5, quantities: [.dbzh], time: ref.nominalTime)] })
        let (base, now) = instantClock(start: t0.addingTimeInterval(700))
        let clock = FeedClock(now: base.now, sleep: { seconds in
            // The radar writes its next volume into directory 7 after a few polls.
            if polls.update({ $0 += 1; return $0 }) == 4 {
                directories.update { $0[7] = $0[7]! + volume(7, time: now.value, n: 2) }
            }
            try await base.sleep(seconds)
        })
        let feed = NEXRADLiveFeed(source: NEXRADSource(), interval: 20, clock: clock, api: api)
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let events = try await collect(feed.updates(for: site), limit: 200) { events in
            events.contains { if case .partAvailable(let p) = $0 { return p.volumeTime ?? .distantPast > t0.addingTimeInterval(600) } else { return false } }
        }
        let complete = events.compactMap { if case .volumeComplete(let r) = $0 { return r.nominalTime } else { return nil } }
        #expect(complete == [t0, t0.addingTimeInterval(300)], "\(complete)")
        let parts = events.compactMap { if case .partAvailable(let p) = $0 { return p } else { return nil } }
        #expect(parts.allSatisfy { ($0.volumeTime ?? .distantPast) >= t0 })
        let newest = try #require(parts.last)
        let stray = Self.stamp(t0.addingTimeInterval(-3 * 86400))
        #expect(newest.files.count == 2 && newest.files.allSatisfy { !$0.url.lastPathComponent.hasPrefix(stray) })
    }
}

// MARK: - Live (network)

/// Against the real NOAA buckets. Off by default; run with `RADARVIEW_LIVE_TESTS=1 swift test --filter NEXRADLive`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct NEXRADLiveTests {
    @Test func archiveListingAndRead() async throws {
        let source = NEXRADSource()
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let latest = try await source.latestVolumes(site: site, count: 3)
        #expect(latest.count == 3)
        let newest = try #require(latest.last)
        let age = Date().timeIntervalSince(newest.nominalTime)
        #expect(age < 3600, "newest KTLX volume is \(Int(age / 60)) min old")

        let moore = try await source.volumes(site: site, in: DateInterval(start: NEXRADSourceTests.date(2013, 5, 20, 19, 30),
                                                                         end: NEXRADSourceTests.date(2013, 5, 20, 20, 30)))
        #expect(moore.count >= 10 && moore.contains { $0.url.lastPathComponent == "KTLX20130520_200356_V06.gz" })

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let start = ContinuousClock.now
        let assembled = try await store.volume(for: newest)
        let seconds = (ContinuousClock.now - start).seconds
        #expect(assembled.volume.site.id == "ktlx" && assembled.volume.sweeps.count >= 5)
        print("LIVE NEXRAD archive: \(moore.count) Moore volumes 19:30–20:30; newest \(newest.url.lastPathComponent) "
              + "age \(Int(age / 60)) min, \(newest.byteCount ?? 0) bytes, fetched and read in \(String(format: "%.1f", seconds)) s, "
              + "\(assembled.volume.sweeps.count) sweeps")
    }

    @Test func realTimeChunksFeed() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let feed = NEXRADLiveFeed(source: NEXRADSource(), store: store, interval: 20)
        let site = try #require(NEXRADSource.site(id: "ktlx")).radarSite
        let start = Date()
        // The previous volume arrives complete at once; then at least one sweep of the current one.
        let events = try await collect(feed.updates(for: site), limit: 40) { events in
            let complete = events.contains { if case .volumeComplete = $0 { return true } else { return false } }
            let part = events.contains { if case .partAvailable = $0 { return true } else { return false } }
            return (complete && part) || Date().timeIntervalSince(start) > 150
        }
        let reference = try #require(events.lazy.compactMap { event -> VolumeReference? in
            if case .volumeComplete(let reference) = event { return reference } else { return nil }
        }.first)
        let volume = try await store.volume(for: reference).volume
        let part = events.lazy.compactMap { event -> FeedPart? in
            if case .partAvailable(let part) = event { return part } else { return nil }
        }.first
        print("LIVE NEXRAD chunks: previous volume \(reference.nominalTime) \(reference.parts.count) chunks → "
              + "\(volume.sweeps.count) sweeps; first part \(part.map { "\($0.files.count) chunks, sweeps at \($0.files.last?.elevations ?? [])" } ?? "none yet") "
              + "after \(Int(Date().timeIntervalSince(start))) s")
        #expect(reference.isComplete && volume.sweeps.count >= 5)
        if let part {
            let partial = try await store.volume(for: part.reference).volume
            #expect(partial.sweeps.allSatisfy { $0.attributes["incomplete"] == nil })
        }
    }
}
