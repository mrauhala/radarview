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
        #expect(SourceCatalog.preferenceOrder.last == "nexrad")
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
        // Wrapping past 999, with a stray directory leaving a wider gap: both are candidates.
        let wrapped = [300] + Array(900...999) + Array(1...50)
        #expect(Set(NEXRADSource.newestVolumeCandidates(wrapped)) == [50, 300])
        #expect(NEXRADSource.newestVolumeCandidates(Array(1...999)).isEmpty)
        #expect(NEXRADSource.newestVolumeCandidates([]).isEmpty)
        #expect(NEXRADLiveFeed.next(999) == 1 && NEXRADLiveFeed.previous(1) == 999)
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
