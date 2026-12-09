import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarData

private func site(_ id: String) -> RadarSite { RadarSite(id: id, name: id, latitude: 0, longitude: 0, height: 0) }

@Suite struct ORDKeyTests {
    @Test func parsesKeys() throws {
        let key = try #require(ORDKey(key: "2026/12/08/NO/nohur/PVOL/nohur@20261208T1816@2.6_5.2_8.6_13.0_18.6_25.8_35.0_90.0@VRADH.h5"))
        #expect(key.country == "NO" && key.site == "nohur" && key.kind == "PVOL")
        #expect(key.time == utcDate(2026, 12, 8, 18, 16))
        #expect(key.elevations == [2.6, 5.2, 8.6, 13.0, 18.6, 25.8, 35.0, 90.0])
        #expect(key.quantities == ["VRADH"])
        let scan = try #require(ORDKey(key: "2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH_TH_VRADH.h5"))
        #expect(scan.kind == "SCAN" && scan.quantities == ["DBZH", "TH", "VRADH"] && scan.elevations == [0.3])
        let negative = try #require(ORDKey(key: "2026/12/08/CH/chalb/SCAN/chalb@20261208T0001@-0.2@DBZH_TH_VRADH.h5"))
        #expect(negative.elevations == [-0.2])
        #expect(ORDKey.stamp(utcDate(2026, 12, 8, 18, 5)) == "20261208T1805")
    }

    @Test(arguments: [
        "",
        "2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h4",
        "2026/12/08/FI/fivih/SCAN/fikor@20261208T1810@0.3@DBZH.h5",        // node differs from the folder
        "2026/12/09/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5",        // day differs from the folder
        "2026/12/08/FI/fivih/COMP/fivih@20261208T1810@0.3@DBZH.h5",
        "2026/12/08/fi/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5",
        "2026/12/08/FI/fivih/SCAN/fivih@20261208T1860@0.3@DBZH.h5",
        "2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@abc@DBZH.h5",
        "2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@.h5",
        "2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH@x.h5",
        "2026/12/08/OPERA/COMP/DBZH/x.h5",
        "../../etc/passwd",
    ])
    func rejectsMalformedKeys(_ key: String) {
        #expect(ORDKey(key: key) == nil)
    }
}

@Suite struct ORDGroupingTests {
    private func volumes(_ site: String) throws -> [VolumeReference] {
        ORDGrouping.volumes(try DataFixtures.ordObjects(site), siteID: site)
    }

    /// Prints the grouping of every listing fixture (the table in the report).
    @Test func summary() throws {
        let sites = ((try? FileManager.default.contentsOfDirectory(atPath: DataFixtures.url("ord/listings").path)) ?? [])
            .filter { $0.hasSuffix(".keys") }.map { String($0.dropLast(5)) }.sorted()
        #expect(sites.count >= 21)
        for site in sites {
            let objects = try DataFixtures.ordObjects(site)
            let groups = ORDGrouping.volumes(objects, siteID: site)
            let scans = objects.filter { $0.key.kind == "SCAN" }
            let cycle = ORDGrouping.rule(country: String(site.prefix(2)).uppercased()).cycle ?? ORDGrouping.detectCycle(scans)
            let counts = groups.map { "\($0.label):\($0.allParts.count)\($0.isComplete ? "" : "!")" }
            print("ORDGROUP \(site): \(objects.count) keys -> \(groups.count) volumes, cycle \(cycle.map { Int($0) } ?? -1) s; "
                  + counts.prefix(12).joined(separator: " "))
        }
    }

    @Test func finlandOneVolumePerFiveMinutes() throws {
        let groups = try volumes("fivih")
        #expect(groups.count == 19)
        #expect(groups.allSatisfy { $0.label == "scan" })
        #expect(groups.dropLast().allSatisfy { $0.parts.count == 12 && $0.isComplete })
        let last = try #require(groups.last)
        #expect(last.nominalTime == utcDate(2026, 12, 8, 22, 30))
        #expect(last.parts.count == 11 && !last.isComplete && last.expectedPartCount == 12)
        #expect(groups.first?.id == "meteogate/fivih/scan/2026-12-08T21:00:00Z")
        #expect(ORDGrouping.detectCycle(try DataFixtures.ordObjects("fivih")) == 300)
    }

    @Test func germanyOneFilePerQuantity() throws {
        let groups = try volumes("deisn")
        #expect(groups.count == 18)
        #expect(groups.allSatisfy { $0.parts.count == 30 && $0.isComplete })
        let first = try #require(groups.first)
        #expect(Set(first.parts.flatMap(\.quantities)) == [.dbzh, .th, .vradh])
    }

    @Test func franceSweepTimesFallIntoFiveMinuteWindows() throws {
        let groups = try volumes("frabb")
        #expect(groups.count == 18)
        #expect(groups.allSatisfy { Calendar.current.component(.second, from: $0.nominalTime) == 0 })
        #expect(groups.allSatisfy { UTC.calendar.component(.minute, from: $0.nominalTime) % 5 == 0 })
        // Each window has the low elevations (0.4°, 0.9°, 1.5°) plus a third of the upper ones.
        for group in groups {
            let elevations = Set(group.parts.flatMap(\.elevations))
            #expect(elevations.isSuperset(of: [0.4, 0.9]), "\(group.nominalTime): \(elevations.sorted())")
        }
    }

    @Test func norwayMergesTheDopplerFileOfTheSameScan() throws {
        let groups = try volumes("nohur")
        #expect(groups.allSatisfy { $0.label == "pvol" })
        // DBZH+TH files at :x0/:x5 and a VRADH file a minute later belong together.
        let merged = groups.filter { Set($0.allParts.flatMap(\.quantities)).contains(.vradh) }
        #expect(!merged.isEmpty)
        #expect(merged.allSatisfy { Set($0.allParts.flatMap(\.quantities)).contains(.dbzh) })
    }

    @Test func wholeVolumeFilesStaySingleFileReferences() throws {
        for site in ["nldhl", "hrbil", "dkrom"] {
            let groups = try volumes(site)
            #expect(groups.count == 18, "\(site)")
            #expect(groups.allSatisfy { !$0.isMultiPart && $0.isComplete && $0.label == "pvol" }, "\(site)")
        }
    }

    @Test func perQuantityVolumesAreGrouped() throws {
        for site in ["plbrz", "czska", "skjav", "robuc"] {
            let groups = try volumes(site)
            #expect(groups.count == 18, "\(site)")
            #expect(groups.allSatisfy { $0.allParts.count == 3 && $0.isComplete }, "\(site)")
        }
    }

    @Test func irelandKeepsScanAndVolumeApart() throws {
        let groups = try volumes("iedub")
        #expect(Set(groups.map(\.label)) == ["scan", "pvol"])
        let volumes = groups.filter { $0.label == "pvol" }
        #expect(volumes.count == 6)   // every 15 minutes
        #expect(volumes.allSatisfy { $0.allParts.allSatisfy { $0.url.lastPathComponent.hasSuffix("@VRADH.h5") } })
    }

    @Test func cycleDetection() throws {
        #expect(ORDGrouping.detectCycle([]) == nil)
        #expect(ORDGrouping.detectCycle(try DataFixtures.ordObjects("seang")) == 300)
        #expect(ORDGrouping.windowStart(utcDate(2026, 12, 8, 18, 19, 59), cycle: 300) == utcDate(2026, 12, 8, 18, 15))
        #expect(ORDGrouping.mostCommon([12, 11, 12, 13]) == 12)
        #expect(ORDGrouping.mostCommon([]) == nil)
    }
}

@Suite struct ORDSiteTests {
    @Test func parsesTheEDRLocations() throws {
        let entries = try ORDSiteDirectory.parseLocations(try DataFixtures.data("ord/edr_locations_trimmed.json"))
        #expect(entries.map(\.site.id) == ["deisn", "fivih", "frabb"])   // OPERA composite left out
        let vihti = try #require(entries.first { $0.site.id == "fivih" })
        #expect(vihti.site.name == "Vihti" && vihti.platform == "0-246-0-fivih" && vihti.country == "FI")
        #expect(abs(vihti.site.latitude - 60.556) < 0.01 && abs(vihti.site.longitude - 24.496) < 0.01)
        #expect(throws: RadarDataError.self) { _ = try ORDSiteDirectory.parseLocations(Data("[]".utf8)) }
        let messy = Data((#"{"features":[{"id":"0-246-0-fivih","geometry":{"coordinates":[24.5]},"properties":{}},"#
                          + #"{"id":"x","geometry":{"coordinates":[1,2]},"properties":{}},"#
                          + #"{"id":"0-246-0-fikor","geometry":{"coordinates":[21.6,60.1]},"properties":{"name":"[fikor] Korpo"}}]}"#).utf8)
        #expect(try ORDSiteDirectory.parseLocations(messy).map(\.site.name) == ["Korpo"])
    }

    @Test func bundledSnapshot() throws {
        let entries = ORDSiteDirectory.bundled()
        #expect(entries.count >= 150)
        #expect(Set(entries.map(\.country)).count == 21)
        #expect(!entries.contains { $0.site.id.contains("opera") })
        let isen = try #require(entries.first { $0.site.id == "deisn" })
        #expect(isen.site.height == 678 && isen.platform.hasSuffix("-deisn"))
        let heights = ORDSiteDirectory.withKnownHeights([ORDSiteEntry(site: site("deisn"), platform: "p", country: "DE")], snapshot: entries)
        #expect(heights.first?.site.height == 678)
    }

    @Test func sitesComeFromTheEndpointAndAreCachedOnDisk() async throws {
        let locations = try DataFixtures.data("ord/edr_locations_trimmed.json")
        let (host, log) = MockURLProtocol.register { _ in .body(locations) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("meteogate-sites.json")
        let first = ORDSiteDirectory(session: MockURLProtocol.session(), locationsURL: "https://\(host)/locations", cacheFile: cache)
        #expect(try await first.entries().map(\.site.id) == ["deisn", "fivih", "frabb"])
        #expect(try await first.entries().count == 3)
        #expect(log.count == 1)
        #expect(try await first.entries().first?.site.height == 678)   // height from the snapshot
        let second = ORDSiteDirectory(session: MockURLProtocol.session(), locationsURL: "https://\(host)/locations", cacheFile: cache)
        #expect(try await second.entries().count == 3)
        #expect(log.count == 1)   // from the disk cache
    }

    @Test func fallsBackToTheBundledSnapshot() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text("down", status: 503) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let directoryOfSites = ORDSiteDirectory(session: MockURLProtocol.session(), locationsURL: "https://\(host)/locations",
                                                cacheFile: directory.appendingPathComponent("sites.json"))
        #expect(try await directoryOfSites.entries().count >= 150)
    }

    @Test func attribution() {
        #expect(MeteoGateSource.attribution(forSiteID: "fivih").contains("Finnish Meteorological Institute"))
        #expect(MeteoGateSource.attribution(forSiteID: "xxabc").contains("MeteoGate"))
        #expect(Set(ORDSiteDirectory.bundled().map(\.country)).isSubset(of: Set(MeteoGateSource.providers.keys)))
    }
}

@Suite struct MeteoGateSourceTests {
    /// Serves the fivih listing fixture from a mock bucket, honouring prefix, start-after and paging.
    private func server(primaryStatus: Int = 200, pageSize: Int = 100)
        throws -> (MeteoGateSource, RequestLog, RequestLog, Box<Date>) {
        let rows = try DataFixtures.ordObjects("fivih").map { ($0.key.key, $0.size ?? 0) }
        let available = Box(rows.count)
        @Sendable func handler(_ request: URLRequest) -> MockResponse {
            let prefix = queryItem(request, "prefix") ?? ""
            let visible = rows.prefix(available.value).filter { $0.0.hasPrefix(prefix) }
            var after = queryItem(request, "start-after") ?? ""
            if let token = queryItem(request, "continuation-token") { after = token }
            let remaining = visible.filter { $0.0 > after }
            let page = Array(remaining.prefix(pageSize))
            let token = remaining.count > pageSize ? page.last?.0 : nil
            return .text(s3Listing(page, truncatedWith: token))
        }
        let (primary, primaryLog) = MockURLProtocol.register { request in
            primaryStatus == 200 ? handler(request) : .text("down", status: primaryStatus)
        }
        let (backup, backupLog) = MockURLProtocol.register(handler)
        let now = Box(utcDate(2026, 12, 8, 22, 34))
        let sites = ORDSiteDirectory(session: MockURLProtocol.session(), locationsURL: "https://invalid.test/", cacheFile: nil)
        let source = MeteoGateSource(session: MockURLProtocol.session(),
                                     endpoints: .init(primary: "https://\(primary)/openradar-24h/",
                                                      backup: "https://\(backup)/openradar-24h-backup/",
                                                      archiveHost: "https://\(primary)/"),
                                     minimumListingInterval: 30, siteDirectory: sites, now: { now.value })
        _ = available
        return (source, primaryLog, backupLog, now)
    }

    @Test func listsAndGroupsWithStartAfterAndPaging() async throws {
        let (source, log, _, _) = try server(pageSize: 100)
        let volumes = try await source.volumes(site: site("fivih"), in: DateInterval(start: utcDate(2026, 12, 8, 21, 30), end: utcDate(2026, 12, 8, 22, 34)))
        #expect(volumes.first?.nominalTime == utcDate(2026, 12, 8, 21, 30))
        #expect(volumes.last?.nominalTime == utcDate(2026, 12, 8, 22, 30))
        #expect(volumes.count == 13)
        #expect(volumes.dropLast().allSatisfy { $0.parts.count == 12 })
        let requests = log.requests
        #expect(requests.contains { queryItem($0, "start-after") == "2026/12/08/FI/fivih/SCAN/fivih@20261208T2130" })
        #expect(requests.contains { queryItem($0, "continuation-token") != nil })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == RadarHTTP.userAgent || $0.value(forHTTPHeaderField: "User-Agent") == nil })
        // Within 30 s: answered from memory.
        let count = log.count
        _ = try await source.latestVolumes(site: site("fivih"), count: 3)
        #expect(log.count == count)
    }

    @Test func fallsBackToTheBackupEndpoint() async throws {
        let (source, primary, backup, _) = try server(primaryStatus: 503)
        let latest = try await source.latestVolumes(site: site("fivih"), count: 2)
        #expect(latest.count == 2)
        #expect(primary.count >= 1 && backup.count >= 1)
        #expect(latest.allSatisfy { $0.parts.allSatisfy { $0.url.host()?.contains(".test") == true } })
    }

    @Test func olderDaysComeFromTheMonthlyArchive() async throws {
        let (source, log, _, _) = try server()
        let old = try await source.volumes(site: site("fivih"), in: DateInterval(start: utcDate(2026, 11, 20, 12), end: utcDate(2026, 11, 20, 13)))
        #expect(old.isEmpty)
        #expect(log.requests.allSatisfy { $0.url?.path().hasPrefix("/openradar-archive-202611/") == true })
    }

    @Test func rejectsBadSiteIDs() async {
        let source = MeteoGateSource()
        await #expect(throws: RadarDataError.self) { _ = try await source.latestVolumes(site: site("../x"), count: 1) }
    }
}

/// The day-prefix listing cache against a bucket that plays S3: keys sorted lexicographically, `start-after`
/// returns only keys strictly greater.
@Suite struct ORDListingCacheTests {
    final class FakeBucket: Sendable {
        private let objects = Mutex<[String: (size: Int, etag: String)]>([:])
        let starts = Mutex<[String]>([])
        func put(_ key: String, size: Int = 1, etag: String = "a") { objects.withLock { $0[key] = (size, etag) } }
        func list(after: String) -> [ORDObject] {
            starts.withLock { $0.append(after) }
            return objects.withLock { objects in
                objects.keys.sorted().filter { $0 > after }.compactMap { key in
                    guard let k = ORDKey(key: key), let url = URL(string: "https://x.test/b/" + key), let o = objects[key] else { return nil }
                    return ORDObject(key: k, url: url, size: o.size, etag: o.etag, lastModified: nil)
                }
            }
        }
    }

    /// Regression: the refresh continued after the last key seen, and keys of one minute sort by elevation text
    /// (DWD's 5.5, 4.5, … 0.5, 8.0, 12.0, 17.0, 25.0): sweeps uploaded later but sorting earlier were never listed.
    @Test func lateSweepsThatSortBeforeTheLastKeyAreListed() async throws {
        let bucket = FakeBucket()
        let prefix = "2026/12/08/DE/deess/SCAN/"
        let order = ["5.5", "4.5", "3.5", "2.5", "1.5", "0.5", "8.0", "12.0", "17.0", "25.0"]
        func key(_ e: String, _ minute: String = "1755") -> String { prefix + "deess@20261208T\(minute)@\(e)@DBZH.h5" }
        let cache = ORDListingCache()
        let t0 = Date(timeIntervalSince1970: 1_765_216_500)
        for e in order where e != "5.5" { bucket.put(key(e, "1750")) }
        bucket.put(key(order[0])); bucket.put(key(order[1]))
        let first = try await cache.objects(base: "b", prefix: prefix, startAfter: prefix, now: t0, refreshInterval: 30) { bucket.list(after: $0) }
        #expect(first.count == 11)
        for e in order.dropFirst(2) { bucket.put(key(e)) }
        let second = try await cache.objects(base: "b", prefix: prefix, startAfter: prefix, now: t0.addingTimeInterval(400),
                                             refreshInterval: 30) { bucket.list(after: $0) }
        #expect(second.map(\.key.key) == bucket.list(after: prefix).map(\.key.key))
        #expect(ORDGrouping.volumes(second, siteID: "deess").last?.parts.count == 10)
        // The refresh re-listed one scan cycle before the newest key minute, not the whole day.
        #expect(bucket.starts.withLock { $0.dropLast().last } == prefix + "deess@20261208T1750")
        // FMI: "11.0", "16.0", "25.0" sort before "5.0".
        let fi = "2026/12/08/FI/fivih/SCAN/", fiBucket = FakeBucket(), fiCache = ORDListingCache()
        for e in ["0.3", "0.7", "1.5", "3.0", "5.0"] { fiBucket.put(fi + "fivih@20261208T1810@\(e)@DBZH.h5") }
        _ = try await fiCache.objects(base: "b", prefix: fi, startAfter: fi, now: t0, refreshInterval: 30) { fiBucket.list(after: $0) }
        for e in ["11.0", "16.0", "25.0"] { fiBucket.put(fi + "fivih@20261208T1810@\(e)@DBZH.h5") }
        let refreshed = try await fiCache.objects(base: "b", prefix: fi, startAfter: fi, now: t0.addingTimeInterval(60),
                                                  refreshInterval: 30) { fiBucket.list(after: $0) }
        #expect(refreshed.count == 8)
    }

    /// Regression: a re-uploaded key (new ETag or size) kept the first upload's entry, so its revision never changed.
    @Test func reuploadedKeysReplaceTheirEntry() async throws {
        let bucket = FakeBucket()
        let prefix = "2026/12/08/FI/fivih/SCAN/"
        let k = prefix + "fivih@20261208T1810@0.7@DBZH.h5"
        bucket.put(k, size: 100, etag: "first")
        bucket.put(prefix + "fivih@20261208T1810@0.3@DBZH.h5")
        let cache = ORDListingCache()
        let t0 = Date(timeIntervalSince1970: 1_765_216_500)
        _ = try await cache.objects(base: "b", prefix: prefix, startAfter: prefix, now: t0, refreshInterval: 30) { bucket.list(after: $0) }
        bucket.put(k, size: 100, etag: "second")
        let afterEtag = try await cache.objects(base: "b", prefix: prefix, startAfter: prefix, now: t0.addingTimeInterval(31),
                                                refreshInterval: 30) { bucket.list(after: $0) }
        #expect(afterEtag.first { $0.key.key == k }?.etag == "second")
        bucket.put(k, size: 250, etag: "second")
        let afterSize = try await cache.objects(base: "b", prefix: prefix, startAfter: prefix, now: t0.addingTimeInterval(62),
                                                refreshInterval: 30) { bucket.list(after: $0) }
        #expect(afterSize.first { $0.key.key == k }?.size == 250)
        #expect(ORDGrouping.part(try #require(afterSize.first { $0.key.key == k })).revision == "second")
        #expect(afterSize.count == 2)
    }
}
