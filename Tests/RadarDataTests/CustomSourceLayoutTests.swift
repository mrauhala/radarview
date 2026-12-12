import Foundation
import RadarCore
import RadarModel
import Synchronization
import Testing
@testable import RadarData

private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi)) ?? .distantPast
}

/// A remote archive in memory that counts its listings (one folder per day holding every site's files).
private final class CountingArchive: ArchiveBackend {
    let folders: [String: [ArchiveEntry]]
    let calls = Mutex([String]())
    let delay: Duration

    init(folders: [String: [ArchiveEntry]], delay: Duration = .zero) {
        self.folders = folders
        self.delay = delay
    }

    func list(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry] {
        calls.withLock { $0.append(directory) }
        if delay > .zero { try await Task.sleep(for: delay) }
        return folders[directory] ?? []
    }

    func fileURL(directory: String, name: String, day: Date) -> URL? { URL(string: "sftp://archive.example.org/" + directory + "/" + name) }
    var transport: (any VolumeTransport)? { nil }
    var listingConcurrency: Int { 2 }
    var narrowsByPrefix: Bool { false }
    var isRemote: Bool { true }
    func close() async {}
}

/// Layouts the configuration must carry without code: one flat folder per day for every radar, key=value names, a
/// `-` before the member letter, sub-folders and other files next to the volumes, days that are missing.
@Suite struct CustomSourceLayoutTests {
    static let file = "{yyyy}{MM}{dd}{HH}{mm}_scan.vol_STATION={site}_SCAN={task}.h5"

    private func spec(sites: [CustomSourceDefinition.Site]? = nil) throws -> ResolvedCustomSource {
        var d = CustomSourceDefinition(id: "flat", name: "Flat", kind: .sftp, directory: "/data/radar/{yyyy}/{MM}/{dd}/all", file: Self.file)
        d.host = "archive.example.org"
        d.group = .family
        d.sites = sites
        return try d.resolved()
    }

    private static func entries(_ day: String, sites: [String]) -> [ArchiveEntry] {
        var list: [ArchiveEntry] = []
        for site in sites {
            for minute in ["1200", "1205"] {
                let family = minute == "1200" ? "LOW" : "MID"
                for member in ["A", "B", "C"] {
                    list.append(ArchiveEntry(name: "\(day)\(minute)_scan.vol_STATION=\(site)_SCAN=\(family)-\(member).h5", size: 10,
                                             isDirectory: false))
                }
            }
            list.append(ArchiveEntry(name: site, size: nil, isDirectory: true))
        }
        list.append(ArchiveEntry(name: "index.txt", size: 5, isDirectory: false))
        return list
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func keyValueNamesAndHyphenFamilies() throws {
        let t = try ArchiveTemplate(Self.file, allowsSlash: false)
        let c = try #require(t.match("201607011200_scan.vol_STATION=abcde_SCAN=LOW-A.h5"))
        #expect(c.site == "abcde" && c.task == "LOW-A" && c.hour == 12)
        #expect(ArchiveGrouping.family(of: "LOW-A") == "LOW" && ArchiveGrouping.family(of: "LOW_M") == "LOW")
        #expect(ArchiveGrouping.family(of: "LOW-A", separators: "_") == "LOW-A")
    }

    /// One listing of the day folder serves every site, also when they are asked for at the same time.
    @Test func oneListingPerDayForAllSites() async throws {
        let archive = CountingArchive(folders: ["/data/radar/2016/07/01/all": Self.entries("20160701", sites: ["abcde", "fghij"])],
                                      delay: .milliseconds(50))
        let source = CustomRadarSource(spec: try spec(), backend: archive)
        let interval = DateInterval(start: utc(2016, 7, 1), end: utc(2016, 7, 1, 23, 59))
        async let a = source.volumes(site: RadarSite(id: "abcde", name: "abcde", latitude: .nan, longitude: .nan, height: 0), in: interval)
        async let b = source.volumes(site: RadarSite(id: "fghij", name: "fghij", latitude: .nan, longitude: .nan, height: 0), in: interval)
        let (first, second) = try await (a, b)
        #expect(archive.calls.withLock { $0 } == ["/data/radar/2016/07/01/all"])
        // Three single-sweep files per time make one volume each; the sub-folders and other files are ignored.
        #expect(first.count == 2 && second.count == 2)
        #expect(first.allSatisfy { $0.parts.count == 3 && $0.siteID == "abcde" })
        #expect(first.map(\.label) == ["LOW", "MID"])
        #expect(first[0].parts.map { $0.url.lastPathComponent }.last?.hasSuffix("LOW-C.h5") == true)
        // The names were matched once for both sites; later requests (another range, the sites, a test) reuse it.
        #expect(source.parseCount == 1)
        let hour = try await source.volumes(site: RadarSite(id: "fghij", name: "fghij", latitude: .nan, longitude: .nan, height: 0),
                                            in: DateInterval(start: utc(2016, 7, 1, 12, 5), duration: 60))
        #expect(hour.count == 1 && hour[0].label == "MID")
        #expect(try await source.discoverSites(on: utc(2016, 7, 1)) == ["abcde", "fghij"])
        #expect(try await source.test(day: utc(2016, 7, 1), siteID: "abcde").volumes.count == 2)
        #expect(source.parseCount == 1 && archive.calls.withLock { $0.count } == 1)
    }

    /// A missing day is empty; the sites seen on other days stay known, also to the next session (on disk).
    @Test func missingDaysAndRememberedSites() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ListingDiskCache(directory: folder)
        let archive = CountingArchive(folders: ["/data/radar/2016/07/01/all": Self.entries("20160701", sites: ["abcde", "fghij"])])
        let source = CustomRadarSource(spec: try spec(), backend: archive, diskCache: cache)
        let site = RadarSite(id: "abcde", name: "abcde", latitude: .nan, longitude: .nan, height: 0)
        #expect(try await source.volumes(site: site, in: DateInterval(start: utc(2019, 7, 1), duration: 3600)).isEmpty)
        #expect(try await source.volumes(site: site, in: DateInterval(start: utc(2016, 7, 1, 12), duration: 600)).count == 2)
        // Recent days are missing here: the radars come from the day listed before.
        let known = try await source.sites()
        #expect(known.map(\.id) == ["abcde", "fghij"])

        let later = CountingArchive(folders: [:])
        let next = CustomRadarSource(spec: try spec(), backend: later, diskCache: cache)
        let remembered = try await next.sites()
        #expect(remembered.map(\.name) == ["abcde", "fghij"])
        // The past day comes from disk, not from the server.
        let calls = later.calls.withLock { $0.count }
        #expect(try await next.volumes(site: site, in: DateInterval(start: utc(2016, 7, 1, 12), duration: 600)).count == 2)
        #expect(later.calls.withLock { $0.count } == calls)
        // A changed definition (another host) does not read the old listing.
        var other = CustomSourceDefinition(id: "flat", name: "Flat", kind: .sftp, directory: "/data/radar/{yyyy}/{MM}/{dd}/all", file: Self.file)
        other.host = "other.example.org"
        other.group = .family
        let moved = CustomRadarSource(spec: try other.resolved(), backend: later, diskCache: cache)
        #expect(try await moved.volumes(site: site, in: DateInterval(start: utc(2016, 7, 1, 12), duration: 600)).isEmpty)
    }

    /// Sources on one server share one connection (and control master).
    @Test func sourcesOnOneServerShareTheConnection() throws {
        let a = SFTPConnection.shared(host: "archive.example.org", user: "radar", port: nil)
        let b = SFTPConnection.shared(host: "archive.example.org", user: "radar", port: nil)
        let c = SFTPConnection.shared(host: "archive.example.org", user: "radar", port: 2222)
        #expect(a === b && a !== c)
        var one = CustomSourceDefinition(id: "tree1", name: "Tree 1", kind: .sftp, directory: "/data/a/{yyyy}/{MM}/{dd}/{site}", file: "{HH}{mm}.h5")
        one.host = "archive.example.org"
        var two = one
        two.id = "tree2"
        two.directory = "/data/b/{yyyy}/{MM}/{dd}/{site}"
        let first = CustomRadarSource(try one.resolved(), credentials: InMemoryCredentialStore())
        let second = CustomRadarSource(try two.resolved(), credentials: InMemoryCredentialStore())
        let x = try #require(first.backend as? SFTPArchive), y = try #require(second.backend as? SFTPArchive)
        #expect(x.connection === y.connection)
    }
}

/// The files of a folder (`RADARVIEW_ODIM_PARTS_DIR`: the single-sweep ODIM files of one volume) as one multi-part
/// reference through `VolumeStore`, the path the app loads a custom source's volume by: one volume with one sweep per
/// file, in scan order.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_ODIM_PARTS_DIR"] != nil)) struct MultiPartODIMTests {
    @Test func singleSweepFilesMergeIntoOneVolume() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RADARVIEW_ODIM_PARTS_DIR"]))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "h5" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(files.count > 1)
        let reference = VolumeReference(sourceID: "flat", siteID: "x", nominalTime: Date(timeIntervalSince1970: 0),
                                        parts: files.map { VolumePart(url: $0) }, label: "LOW")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("rv-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        let assembled = try await VolumeStore(cacheDirectory: cache).volume(for: reference)
        let elevations = assembled.volume.sweeps.map(\.elevation)
        print("[merge] \(files.count) files → 1 volume, \(elevations.count) sweeps: \(elevations.map { String(format: "%.1f", $0) })")
        #expect(assembled.issues.isEmpty, "\(assembled.issues)")
        #expect(elevations.count == files.count && Set(elevations).count == files.count)
        // Scan order, as in a single-file volume (`VolumeMerger` orders by start time; a scan may interleave elevations).
        let starts = assembled.volume.sweeps.compactMap(\.startTime)
        #expect(starts.count == files.count && starts == starts.sorted())
    }
}

/// Timings on a real day listing (`RADARVIEW_BENCH_LISTING`: a `ListingDiskCache` file; `RADARVIEW_BENCH_FILE`: the
/// file template; `RADARVIEW_BENCH_DAY`: YYYY-MM-DD; `RADARVIEW_BENCH_SITES`: two codes). Prints, never fails on time.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_BENCH_LISTING"] != nil)) struct ListingBenchmark {
    private struct Stored: Decodable {
        var names: [String]
        var sizes: [Int]
        var directories: [Bool]
    }

    @Test func requestsOfAListedDay() async throws {
        let env = ProcessInfo.processInfo.environment
        let stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: URL(fileURLWithPath: try #require(env["RADARVIEW_BENCH_LISTING"]))))
        let entries = stored.names.indices.map {
            ArchiveEntry(name: stored.names[$0], size: stored.sizes[$0] < 0 ? nil : stored.sizes[$0], isDirectory: stored.directories[$0])
        }
        let file = try #require(env["RADARVIEW_BENCH_FILE"])
        let day = try #require(env["RADARVIEW_BENCH_DAY"].flatMap(CustomSourceDefinition.parseDay))
        let sites = try #require(env["RADARVIEW_BENCH_SITES"]).split(separator: ",").map(String.init)
        var d = CustomSourceDefinition(id: "bench", name: "Bench", kind: .sftp, directory: "/data/{yyyy}/{MM}/{dd}", file: file)
        d.host = "archive.example.org"
        d.group = .family
        let spec = try d.resolved()
        let folder = try #require(try spec.directory?.expand(.init(day: day)))
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> String { String(format: "%.1f ms", Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) * 1e-15) }

        var start = clock.now
        let matched = entries.reduce(0) { $0 + (spec.file.match($1.name) != nil ? 1 : 0) }
        print("[bench] matcher: \(matched) of \(entries.count) names in \(ms(clock.now - start))")

        let source = CustomRadarSource(spec: spec, backend: CountingArchive(folders: [folder: entries]))
        let whole = DateInterval(start: day, duration: 86_399)
        let site = { (code: String) in RadarSite(id: code, name: code, latitude: .nan, longitude: .nan, height: 0) }
        start = clock.now
        let first = try await source.volumes(site: site(sites[0]), in: whole)
        print("[bench] first request (\(sites[0]), day): \(first.count) volumes in \(ms(clock.now - start))")
        start = clock.now
        let second = try await source.volumes(site: site(sites[1]), in: whole)
        print("[bench] second request (\(sites[1]), day): \(second.count) volumes in \(ms(clock.now - start))")
        start = clock.now
        let hour = try await source.volumes(site: site(sites[0]), in: DateInterval(start: day.addingTimeInterval(12 * 3600), duration: 3600))
        print("[bench] third request (\(sites[0]), 1 h): \(hour.count) volumes in \(ms(clock.now - start))")
        start = clock.now
        let report = try await source.test(day: day, siteID: sites[1])
        print("[bench] test(day): \(report.sites.count) sites, \(report.volumes.count) volumes in \(ms(clock.now - start))")
    }
}

/// One radar in two archives that name it differently (a code in raw-file paths, a network id in ODIM names): the
/// `siteID` template gives both the same id, while paths keep using the archive's own code.
@Suite struct SiteIDMappingTests {
    private func entries(_ names: [String], directories: Bool = false) -> [ArchiveEntry] {
        names.map { ArchiveEntry(name: $0, size: directories ? nil : 100, isDirectory: directories) }
    }

    private func raw(siteID: String? = "xy{site:lower}") throws -> ResolvedCustomSource {
        var d = CustomSourceDefinition(id: "raw", name: "Raw", kind: .sftp, directory: "/raw/{yyyy}/{MM}/{dd}/{site}",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site}.{task}.raw")
        d.host = "archive.example.org"
        d.group = .family
        d.siteID = siteID
        d.latest = "2020-07-01"
        return try d.resolved()
    }

    @Test func rawAndODIMSourcesShareTheRadarID() async throws {
        let rawArchive = CountingArchive(folders: [
            "/raw/2020/07/01": entries(["ABC", "DEF"], directories: true),
            "/raw/2020/07/01/ABC": entries(["202007010000_ABC.LOW_A.raw", "202007010000_ABC.LOW_B.raw", "202007010005_ABC.WIDE.raw"]),
        ])
        var o = CustomSourceDefinition(id: "odim", name: "ODIM", kind: .sftp, directory: "/odim/{yyyy}/{MM}/{dd}",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site}_PVOL.h5")
        o.host = "archive.example.org"
        o.latest = "2020-07-01"
        let odimArchive = CountingArchive(folders: ["/odim/2020/07/01": entries(["202007010000_xyabc_PVOL.h5", "202007010000_xydef_PVOL.h5"])])
        let rawSource = CustomRadarSource(spec: try raw(), backend: rawArchive)
        let odimSource = CustomRadarSource(spec: try o.resolved(), backend: odimArchive)

        let rawSites = try await rawSource.sites()
        let odimSites = try await odimSource.sites()
        #expect(rawSites.map(\.id) == ["xyabc", "xydef"] && rawSites.map(\.name) == ["ABC", "DEF"])
        #expect(odimSites.map(\.id) == rawSites.map(\.id))

        // The ODIM source's radar asks the raw source by its id; the raw source lists its own folder for it.
        let day = DateInterval(start: utc(2020, 7, 1), duration: 86_399)
        let fromRaw = try await rawSource.volumes(site: odimSites[0], in: day)
        let fromODIM = try await odimSource.volumes(site: odimSites[0], in: day)
        #expect(rawArchive.calls.withLock { $0 }.contains("/raw/2020/07/01/ABC"))
        #expect(fromRaw.map(\.siteID) == ["xyabc", "xyabc"] && fromODIM.map(\.siteID) == ["xyabc"])
        #expect(fromRaw[0].label == "LOW" && fromRaw[0].parts.count == 2 && fromRaw[1].label == "WIDE")
        #expect(fromRaw[0].parts.allSatisfy { $0.url.path.contains("/raw/2020/07/01/ABC/2020") })
        // Cached under the shared id, and read with it: an IRIS volume takes the reference's id.
        let cache = VolumeStore(cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("rv-unused-\(UUID().uuidString)"))
        #expect(cache.cacheURL(for: fromRaw[1]).path.contains("/raw/xyabc/"))
        #expect(fromRaw[1].sourceSiteID == "xyabc" && VolumeReference.local(URL(fileURLWithPath: "/a.raw"), siteID: "x").sourceSiteID == "")

        // The settings' Test and an event's radar accept the id or the archive's code.
        #expect(try await rawSource.test(day: utc(2020, 7, 1), siteID: "xyabc").volumes.count == 2)
        #expect(try await rawSource.test(day: utc(2020, 7, 1), siteID: "ABC").siteID == "xyabc")
        #expect(rawSource.assumedSite("xyghi")?.id == "xyghi" && rawSource.assumedSite("xyghi")?.name == "ghi")
        #expect(rawSource.assumedSite("GHI")?.id == "xyghi")
        // An id this source cannot make is no radar of it.
        await #expect(throws: CustomSourceError.self) {
            _ = try await rawSource.volumes(site: RadarSite(id: "abc", name: "abc", latitude: .nan, longitude: .nan, height: 0), in: day)
        }
    }

    @Test func siteTableIDsAndTheMapping() throws {
        var d = CustomSourceDefinition(id: "raw", name: "Raw", kind: .sftp, directory: "/raw/{yyyy}/{MM}/{dd}/{site:upper}",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw")
        d.host = "archive.example.org"
        d.siteID = "xy-{site}"
        d.sites = [.init(code: "ABC", name: "Abc", latitude: 60, longitude: 25)]
        let spec = try d.resolved()
        #expect(spec.siteTable?.map(\.id) == ["xy-abc"] && spec.siteCodes == ["xy-abc": "ABC"])
        #expect(spec.siteIDs.code(forID: "XY-ABC") == "abc" && spec.siteIDs.code(forID: "abc") == nil)
        #expect(try raw(siteID: nil).siteIDs.id(forCode: "ABC") == "abc")
        #expect(try raw(siteID: nil).siteIDs.code(forID: "ABC") == "abc")
        #expect(try raw(siteID: "{site:upper}0").siteIDs.id(forCode: "abc") == "abc0")
    }

    @Test func siteIDTemplatesAreChecked() throws {
        for (template, message) in [("{site}-{site}", "once"), ("xy{yyyy}{site}", "not {yyyy}"), ("XY{site}", "lower-case"),
                                    ("xy", "once"), ("x.y{site}", "lower-case"), ("-x{site}", "starts with"),
                                    ("abcdefghijklmnopq{site}", "at most 16")] {
            #expect(throws: CustomSourceConfigError.self, "\(template)") { _ = try raw(siteID: template) }
            do { _ = try raw(siteID: template) } catch let error as CustomSourceConfigError {
                #expect(error.problems.contains { $0.contains("\"siteID\"") && $0.contains(message) }, "\(template): \(error.problems)")
            } catch {}
        }
        // The key is read and written like the others.
        var d = CustomSourceDefinition(id: "raw", name: "Raw", kind: .sftp, directory: "/raw/{yyyy}/{MM}/{dd}", file: "{yyyy}{MM}{dd}{HH}{mm}_{site}.raw")
        d.host = "archive.example.org"
        d.siteID = "xy{site:lower}"
        let parsed = try CustomSourceConfiguration.parse(Data(CustomSourceConfiguration.text(for: [d]).utf8))
        #expect(parsed.definitions.first?.siteID == "xy{site:lower}" && parsed.problems.isEmpty)
    }
}

/// An IRIS RAW file (`RADARVIEW_IRIS_SAMPLE`) read through a custom source and `VolumeStore`: the volume carries the
/// source's site id, the IRIS one is kept aside.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_IRIS_SAMPLE"] != nil)) struct IRISSiteIDTests {
    @Test func aSingleIRISFileTakesTheSourceSiteID() async throws {
        let sample = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RADARVIEW_IRIS_SAMPLE"]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-iris-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("2020/07/01/ABC", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("202007010000_ABC.WIDE.raw"), withDestinationURL: sample)
        var d = CustomSourceDefinition(id: "raw", name: "Raw", kind: .directory, directory: "{yyyy}/{MM}/{dd}/{site}",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site}.{task}.raw")
        d.root = root.path
        d.siteID = "xy{site:lower}"
        d.latest = "2020-07-01"
        let source = CustomRadarSource(spec: try d.resolved(), backend: LocalArchive(root: root))
        let site = try #require(try await source.sites().first)
        let references = try await source.volumes(site: site, in: DateInterval(start: utc(2020, 7, 1), duration: 86_399))
        let reference = try #require(references.first)
        #expect(!reference.isMultiPart && reference.siteID == "xyabc")
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let store = VolumeStore(cacheDirectory: cache, session: nil, byteLimit: 1 << 30,
                                transports: { $0 == source.id ? source.transport : nil })
        let volume = try await store.volume(for: reference).volume
        print("[iris] \(volume.attributes["irisSiteID"] ?? "?") → \(volume.site.id), \(volume.sweeps.count) sweeps")
        #expect(volume.conventions == "IRIS RAW" && volume.site.id == "xyabc" && volume.attributes["irisSiteID"] != nil)
    }
}
