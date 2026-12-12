import Foundation
import RadarModel
import Testing
@testable import RadarData

// Custom sources: templates, the configuration file, grouping, the local-tree source and the registry. Offline.

private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
}

@Suite struct ArchiveTemplateTests {
    @Test func expandsDayAndSite() throws {
        let t = try ArchiveTemplate("/data/radar/{yyyy}/{MM}/{dd}/{site:upper}/", allowsSlash: true)
        #expect(try t.expand(.init(year: 2020, month: 7, day: 1, site: "abc")) == "/data/radar/2020/07/01/ABC/")
        #expect(t.isAbsolute)
        #expect(t.componentTemplates.map(\.text) == ["data", "radar", "{yyyy}", "{MM}", "{dd}", "{site:upper}"])
        let lower = try ArchiveTemplate("{yyyy}{MM}{dd}_{site:lower}_{site}", allowsSlash: false)
        #expect(try lower.expand(.init(year: 2009, month: 6, day: 28, site: "FiKuo")) == "20090628_fikuo_FiKuo")
        // A field a day cannot fill stops the expansion, and the prefix up to it narrows a listing.
        let file = try ArchiveTemplate("{yyyy}{MM}{dd}{HH}{mm}_obs.{site}.h5", allowsSlash: false)
        #expect(throws: ArchiveTemplate.Problem.self) { try file.expand(.init(year: 2020, month: 1, day: 2)) }
        #expect(file.expandedPrefix(.init(year: 2020, month: 1, day: 2)) == "20200102")
    }

    @Test func matchesNamesWithBacktracking() throws {
        let t = try ArchiveTemplate("{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw", allowsSlash: false)
        let c = try #require(t.match("202007010130_ABC.LOW_A.raw"))
        #expect(c.year == 2020 && c.month == 7 && c.day == 1 && c.hour == 1 && c.minute == 30)
        #expect(c.site == "ABC" && c.task == "LOW_A")
        // A task holding dots still leaves ".raw" to the literal.
        #expect(t.match("202007010130_ABC.VOL.B.raw")?.task == "VOL.B")
        #expect(t.match("202007010130_abc.LOW_A.raw") == nil, "upper-case site field")
        #expect(t.match("20200701013_ABC.LOW_A.raw") == nil, "11-digit time")
        #expect(t.match("202007010130_ABC.LOW_A.raw.tmp") == nil, "trailing text")
        #expect(t.match("202007010130_ABC..raw") == nil, "empty task")
        #expect(t.match("../202007010130_ABC.X.raw") == nil)
    }

    @Test func repeatedFieldsMustAgree() throws {
        let t = try ArchiveTemplate("{site}/{yyyy}{MM}{dd}{HH}{mm}_{site:lower}.h5", allowsSlash: true)
        #expect(t.match("ABCDE/202007010130_abcde.h5")?.site == "ABCDE")
        #expect(t.match("ABCDE/202007010130_fghij.h5") == nil)
        let twice = try ArchiveTemplate("{yyyy}/{yyyy}{MM}{dd}{HH}{mm}_{site}.h5", allowsSlash: true)
        #expect(twice.match("2020/202007010130_x.h5") != nil)
        #expect(twice.match("2021/202007010130_x.h5") == nil)
    }

    @Test func refusesBadTemplates() {
        let bad: [(String, Bool)] = [
            ("", false), ("{year}.h5", false), ("{yyyy", false), ("yyyy}", false), ("a b{HH}", false), ("x\"{HH}", false),
            ("*{HH}", false), ("~/{yyyy}", true), ("a/{HH}", false), ("{site}{task}", false), ("{yyyy}//{MM}", true),
            ("{yyyy}/../{MM}", true), ("-rf/{yyyy}", true), ("-{HH}", false), ("a\n{HH}", false), ("{task}{any}", false),
        ]
        for (text, slash) in bad {
            #expect(throws: ArchiveTemplate.Problem.self, "\(text)") { try ArchiveTemplate(text, allowsSlash: slash) }
        }
        // Fixed-width fields may sit side by side; one variable field next to a fixed one too.
        #expect((try? ArchiveTemplate("{yyyy}{MM}{dd}{HH}{mm}{ss}{site}", allowsSlash: false)) != nil)
    }
}

@Suite struct CustomSourceConfigTests {
    static let good = """
    { "version": 1,
      "sources": [
        { "id": "objects", "name": "Object archive", "attribution": "Example Weather Service", "kind": "s3",
          "endpoint": "https://objects.example.org", "bucket": "radar-{yyyy}", "addressing": "path", "credential": "archive-ro",
          "directory": "{yyyy}/{MM}/{dd}/{site}/", "file": "{yyyy}{MM}{dd}{HH}{mm}_{site}_{any}.h5",
          "earliest": "2015-01-01", "cadenceMinutes": 5 },
        { "id": "raw", "name": "Raw archive", "shortName": "RAW", "kind": "sftp", "host": "archive.example.org",
          "user": "radar", "port": 2222, "directory": "/data/radar/{yyyy}/{MM}/{dd}/{site:upper}/",
          "file": "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw", "group": "family",
          "sites": [ { "code": "ABC", "name": "Example", "lat": 60.13, "lon": 21.64, "height": 61 }, { "code": "DEF" } ] },
        { "id": "mounted", "name": "Mounted archive", "kind": "directory", "root": "/Volumes/Archive/radar",
          "directory": "", "file": "{site}_{yyyy}{MM}{dd}T{HH}{mm}{ss}.h5", "group": "time", "keepDays": 30 }
      ] }
    """

    @Test func parsesAGoodFile() throws {
        let c = try CustomSourceConfiguration.parse(Data(Self.good.utf8))
        #expect(c.problems.isEmpty, "\(c.problems)")
        #expect(c.resolved.map(\.id) == ["objects", "raw", "mounted"])
        let s3 = c.resolved[0]
        guard case let .s3(endpoint, bucket, addressing, region, credential, env) = s3.location else { Issue.record("kind"); return }
        #expect(endpoint.absoluteString == "https://objects.example.org" && bucket.text == "radar-{yyyy}")
        #expect(addressing == .path && region == "us-east-1" && credential == "archive-ro" && env == false)
        #expect(s3.earliest == utc(2015, 1, 1) && s3.cadenceMinutes == 5 && s3.siteTable == nil)
        let raw = c.resolved[1]
        guard case let .sftp(host, user, port) = raw.location else { Issue.record("kind"); return }
        #expect(host == "archive.example.org" && user == "radar" && port == 2222)
        #expect(raw.grouping == .family && raw.familySeparator == "_-")
        #expect(raw.siteTable?.map(\.id) == ["abc", "def"] && raw.siteCodes["abc"] == "ABC")
        #expect(raw.siteTable?[0].name == "Example" && raw.siteTable?[1].latitude.isNaN == true)
        guard case .directory(let root) = c.resolved[2].location else { Issue.record("kind"); return }
        #expect(root.path == "/Volumes/Archive/radar" && c.resolved[2].directory == nil && c.resolved[2].keepDays == 30)
    }

    @Test func roundTripsThroughText() throws {
        let c = try CustomSourceConfiguration.parse(Data(Self.good.utf8))
        let text = CustomSourceConfiguration.text(for: c.definitions)
        let again = try CustomSourceConfiguration.parse(Data(text.utf8))
        #expect(again.definitions == c.definitions)
        #expect(again.problems.isEmpty)
        #expect(text.contains("\"id\": \"objects\""))
        // Quotes and control characters stay inside their string.
        var odd = c.definitions[0]
        odd.attribution = "Quote \" back\\slash \u{1}"
        let parsed = try CustomSourceConfiguration.parse(Data(CustomSourceConfiguration.text(for: [odd]).utf8))
        #expect(parsed.definitions.first?.attribution == odd.attribution)
    }

    /// One source with a single change: the problem names the source and the key.
    private func problems(_ change: (inout [String: Any]) -> Void) throws -> [String] {
        var source: [String: Any] = ["id": "raw", "name": "Raw", "kind": "sftp", "host": "archive.example.org",
                                     "directory": "/data/{yyyy}/{MM}/{dd}/{site}/", "file": "{yyyy}{MM}{dd}{HH}{mm}_{site}.{task}.raw"]
        change(&source)
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "sources": [source]])
        return try CustomSourceConfiguration.parse(data).problems
    }

    @Test func reportsBadValues() throws {
        #expect(try problems { _ in }.isEmpty)
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("\"id\"", { $0["id"] = "Raw" }),
            ("taken by a built-in", { $0["id"] = "fmi" }),
            ("taken by a built-in", { $0["id"] = "local" }),
            ("unknown key \"hots\"", { $0["hots"] = "x" }),
            ("\"host\" must be a host name", { $0["host"] = "-oProxyCommand=evil" }),
            ("\"host\" must be a host name", { $0["host"] = "user@archive.example.org" }),
            ("\"host\" must be a host name", { $0["host"] = "archive example.org" }),
            ("\"host\" is required", { $0["host"] = nil }),
            ("\"user\" must be", { $0["user"] = "-l root" }),
            ("\"port\" must be 1–65535", { $0["port"] = 70000 }),
            ("\"port\" must be a whole number", { $0["port"] = "22" }),
            ("\"port\" must be a whole number", { $0["port"] = 22.5 }),
            ("\"endpoint\" does not apply", { $0["endpoint"] = "https://x.example.org" }),
            ("\"directory\" may only use", { $0["directory"] = "/data/{yyyy}/{HH}/" }),
            ("\"directory\" has a \".\" or \"..\"", { $0["directory"] = "/data/../{yyyy}/" }),
            ("\"directory\" contains", { $0["directory"] = "/data/$(id)/{yyyy}/" }),
            ("\"file\" must contain {HH}", { $0["file"] = "{yyyy}{MM}{dd}_{site}.raw" }),
            ("must contain {dd}", { $0["directory"] = "/data/{yyyy}/{MM}/"; $0["file"] = "{HH}{mm}_{site}.raw" }),
            ("must contain the site", { $0["file"] = "{yyyy}{MM}{dd}{HH}{mm}.raw"; $0["directory"] = "/data/{yyyy}/{MM}/{dd}/" }),
            ("\"file\" contains", { $0["file"] = "{yyyy}{MM}{dd}{HH}{mm}_{site}/x.raw" }),
            ("unknown placeholder", { $0["file"] = "{yyyy}{MM}{dd}{HH}{min}_{site}.raw" }),
            ("\"group\" \"family\" needs {task}", { $0["group"] = "family"; $0["file"] = "{yyyy}{MM}{dd}{HH}{mm}_{site}.raw" }),
            ("\"group\" must be one of", { $0["group"] = "families" }),
            ("\"earliest\" must be a UTC date", { $0["earliest"] = "2020-02-30" }),
            ("\"latest\" is before", { $0["earliest"] = "2020-02-01"; $0["latest"] = "2020-01-01" }),
            ("exclude each other", { $0["earliest"] = "2020-02-01"; $0["keepDays"] = 3 }),
            ("\"cadenceMinutes\" must be 1–1440", { $0["cadenceMinutes"] = 0 }),
            ("\"name\" is required", { $0["name"] = nil }),
            ("\"name\" contains control", { $0["name"] = "Raw\u{202e}" }),
            ("\"kind\" must be one of", { $0["kind"] = "ftp" }),
            ("\"sites\" must be a list", { $0["sites"] = "ABC" }),
            ("\"sites[0].code\" must be", { $0["sites"] = [["code": "K OR"]] }),
            ("\"sites[1].code\" \"abc\" appears twice", { $0["sites"] = [["code": "ABC"], ["code": "abc"]] }),
            ("needs both lat and lon", { $0["sites"] = [["code": "ABC", "lat": 60]] }),
            ("\"sites[0].lat\" must be -90…90", { $0["sites"] = [["code": "ABC", "lat": 91, "lon": 0]] }),
            ("\"sites[0]\" has unknown key \"latitude\"", { $0["sites"] = [["code": "ABC", "latitude": 60]] }),
            ("\"familySeparator\" must be", { $0["familySeparator"] = "/" }),
            ("relative to \"root\"", { $0["kind"] = "directory"; $0["host"] = nil; $0["root"] = "/Volumes/Archive" }),
            ("\"environmentCredentials\" does not apply", { $0["environmentCredentials"] = true }),
        ]
        for (expected, change) in cases {
            let found = try problems(change)
            #expect(found.contains { $0.contains(expected) }, "expected \(expected) in \(found)")
            #expect(found.allSatisfy { $0.hasPrefix("sources[0]") })
        }
    }

    @Test func checksS3Fields() throws {
        func s3(_ change: (inout [String: Any]) -> Void) throws -> [String] {
            var source: [String: Any] = ["id": "objects", "name": "Objects", "kind": "s3", "endpoint": "https://objects.example.org",
                                         "bucket": "radar-{yyyy}", "directory": "{yyyy}/{MM}/{dd}/{site}/",
                                         "file": "{yyyy}{MM}{dd}{HH}{mm}_{site}.h5"]
            change(&source)
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "sources": [source]])
            return try CustomSourceConfiguration.parse(data).problems
        }
        #expect(try s3 { _ in }.isEmpty)
        #expect(try s3 { $0["endpoint"] = "http://localhost:9000" }.isEmpty, "plain http only for this machine")
        let cases: [(String, (inout [String: Any]) -> Void)] = [
            ("must use https", { $0["endpoint"] = "http://objects.example.org" }),
            ("must not hold a user name", { $0["endpoint"] = "https://key:secret@objects.example.org" }),
            ("no path or query", { $0["endpoint"] = "https://objects.example.org/bucket" }),
            ("no path or query", { $0["endpoint"] = "https://objects.example.org?x=1" }),
            ("must be an https URL", { $0["endpoint"] = "objects.example.org" }),
            ("\"bucket\" may only use {yyyy}", { $0["bucket"] = "radar-{MM}" }),
            ("must give a bucket name", { $0["bucket"] = "Radar_{yyyy}" }),
            ("\"bucket\" is required", { $0["bucket"] = nil }),
            ("\"region\" must be", { $0["region"] = "EU West" }),
            ("\"credential\" must be", { $0["credential"] = "my key" }),
            ("must not start with /", { $0["directory"] = "/{yyyy}/{MM}/{dd}/{site}/" }),
            ("\"addressing\" must be one of", { $0["addressing"] = "subdomain" }),
            ("\"environmentCredentials\" must be true or false", { $0["environmentCredentials"] = "yes" }),
            ("\"host\" does not apply", { $0["host"] = "objects.example.org" }),
        ]
        for (expected, change) in cases {
            let found = try s3(change)
            #expect(found.contains { $0.contains(expected) }, "expected \(expected) in \(found)")
        }
        // The year may come from the bucket alone.
        #expect(try s3 { $0["directory"] = "{MM}/{dd}/{site}/"; $0["file"] = "{MM}{dd}{HH}{mm}_{site}.h5" }.isEmpty)
    }

    @Test func fileLevelProblemsLoadNothing() {
        let cases = ["not json", "[]", "{\"sources\": []}", "{\"version\": 2, \"sources\": []}", "{\"version\": 1}",
                     "{\"version\": 1, \"sources\": [], \"extra\": 1}", "{\"version\": true, \"sources\": []}"]
        for text in cases {
            #expect(throws: CustomSourceConfigError.self, "\(text)") { try CustomSourceConfiguration.parse(Data(text.utf8)) }
        }
        #expect(throws: CustomSourceConfigError.self) { try CustomSourceConfiguration.parse(Data(repeating: 0x20, count: 2 << 20)) }
    }

    @Test func oneBadSourceLeavesTheOthers() throws {
        let text = """
        {"version": 1, "sources": [
          {"id": "good", "name": "Good", "kind": "directory", "root": "/tmp", "directory": "{yyyy}", "file": "{site}_{MM}{dd}{HH}{mm}.h5"},
          {"id": "bad", "name": "Bad", "kind": "directory", "root": "relative", "directory": "{yyyy}", "file": "{site}_{MM}{dd}{HH}{mm}.h5"},
          {"id": "good", "name": "Again", "kind": "directory", "root": "/tmp", "directory": "{yyyy}", "file": "{site}_{MM}{dd}{HH}{mm}.h5"}
        ]}
        """
        let c = try CustomSourceConfiguration.parse(Data(text.utf8))
        #expect(c.resolved.map(\.id) == ["good"])
        #expect(c.problems.count == 2)
        #expect(c.problems[0].hasPrefix("sources[1] (\"bad\"): \"root\" must be an absolute path"))
        #expect(c.problems[1].contains("used by an earlier source"))
    }

    @Test func defaultFileHonoursTheEnvironment() {
        let url = CustomSourceConfiguration.defaultURL(environment: [CustomSourceConfiguration.environmentKey: "/tmp/x/sources.json"])
        #expect(url.path == "/tmp/x/sources.json")
        let standard = CustomSourceConfiguration.defaultURL(environment: [:])
        #expect(standard.path.hasSuffix("Application Support/RadarView/sources.json"))
    }
}

@Suite struct ArchiveGroupingTests {
    private func file(_ name: String, _ task: String?, minute: Int = 0, site: String = "ABC") -> ArchiveFile {
        ArchiveFile(url: URL(string: "sftp://archive.example.org/data/\(name)")!, name: name, siteCode: site,
                    time: utc(2020, 7, 1, 0, minute), task: task, size: 100)
    }

    @Test func groupsByTaskFamily() {
        let files = ["LOW_B", "LOW_A", "LOW_M", "WIDE"].map { (task: String) in file("202007010000_ABC.\(task).raw", task) }
            + ["MID_A", "MID_J"].map { (task: String) in file("202007010005_ABC.\(task).raw", task, minute: 5) }
            + ["SCAN_A", "SCAN_B", "SCAN_C"].map { (task: String) in file("202007010005_ABC.\(task).raw", task, minute: 5) }
        let volumes = ArchiveGrouping.volumes(files, grouping: .family, sourceID: "raw")
        #expect(volumes.map(\.label) == ["LOW", "WIDE", "MID", "SCAN"])
        #expect(volumes[0].parts.map { $0.url.lastPathComponent } == ["202007010000_ABC.LOW_A.raw", "202007010000_ABC.LOW_B.raw",
                                                                      "202007010000_ABC.LOW_M.raw"])
        #expect(volumes[0].byteCount == 300 && volumes[0].siteID == "abc" && volumes[0].sourceID == "raw")
        #expect(!volumes[1].isMultiPart && volumes[1].url.lastPathComponent == "202007010000_ABC.WIDE.raw")
        #expect(volumes[3].parts.count == 3)
        #expect(Set(volumes.map(\.id)).count == 4)
        #expect(ArchiveGrouping.family(of: "LOW_A", separators: "_") == "LOW")
        // The same rule as IRISFileName: only a one-letter member is split off.
        #expect(ArchiveGrouping.family(of: "SECTOR_NE", separators: "_") == "SECTOR_NE")
        #expect(ArchiveGrouping.family(of: "LOW_1", separators: "_") == "LOW_1")
        #expect(ArchiveGrouping.family(of: "_A", separators: "_") == "_A")
        #expect(ArchiveGrouping.family(of: "vol.a", separators: ".") == "vol")
        for task in ["LOW_A", "LOW_M", "SCAN_B", "SECTOR_NE", "WIDE", "LOW_1"] {
            #expect(ArchiveGrouping.family(of: task, separators: "_") == IRISFileName("202007010000_ABC.\(task).raw")?.family)
        }
    }

    @Test func groupsByTimeOrNotAtAll() {
        let files = [file("a_DBZH.h5", "DBZH"), file("a_VRAD.h5", "VRAD"), file("b_DBZH.h5", "DBZH", minute: 5),
                     file("c_DBZH.h5", "DBZH", site: "XYZ")]
        let byTime = ArchiveGrouping.volumes(files, grouping: .time, sourceID: "x")
        #expect(byTime.count == 3)
        #expect(byTime.first { $0.siteID == "abc" && $0.isMultiPart }?.parts.count == 2)
        let single = ArchiveGrouping.volumes(files, grouping: .none, sourceID: "x")
        #expect(single.count == 4 && single.allSatisfy { !$0.isMultiPart })
        #expect(single.filter { $0.nominalTime == utc(2020, 7, 1) && $0.siteID == "abc" }.map(\.label).sorted() == ["DBZH", "VRAD"])
    }
}

@Suite struct LocalTreeSourceTests {
    private func tree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-local-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        for (dir, names) in [("2020/07/01/ABC", ["202007010000_ABC.LOW_A.raw", "202007010000_ABC.LOW_B.raw",
                                                  "202007010005_ABC.MID_A.raw", "202007012355_ABC.TOP_A.raw", "notes.txt",
                                                  "202007010010_XYZ.LOW_A.raw"]),
                             ("2020/07/01/XYZ", ["202007010010_XYZ.LOW_A.raw"]),
                             ("2020/07/02/ABC", ["202007020000_ABC.LOW_A.raw"]),
                             ("2020/07/01/bad name", ["202007010000_ABC.LOW_A.raw"])] {
            let folder = root.appendingPathComponent(dir, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names { try Data(repeating: 1, count: 10).write(to: folder.appendingPathComponent(name)) }
        }
        return root
    }

    private func source(root: URL, sites: [CustomSourceDefinition.Site]? = nil) throws -> CustomRadarSource {
        var d = CustomSourceDefinition(id: "mounted", name: "Mounted", kind: .directory, directory: "{yyyy}/{MM}/{dd}/{site:upper}",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw")
        d.root = root.path
        d.group = .family
        d.sites = sites
        return CustomRadarSource(try d.resolved(), credentials: InMemoryCredentialStore())
    }

    @Test func listsGroupsAndDiscovers() async throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try source(root: root)
        #expect(try await source.discoverSites(on: utc(2020, 7, 1)) == ["ABC", "XYZ"])
        let abc = RadarSite(id: "abc", name: "ABC", latitude: .nan, longitude: .nan, height: 0)
        let day = try await source.volumes(site: abc, in: DateInterval(start: utc(2020, 7, 1), end: utc(2020, 7, 2, 0, 0)))
        #expect(day.map { UTC.iso8601($0.nominalTime) } == ["2020-07-01T00:00:00Z", "2020-07-01T00:05:00Z", "2020-07-01T23:55:00Z",
                                                             "2020-07-02T00:00:00Z"])
        #expect(day[0].parts.count == 2 && day[0].label == "LOW" && day[0].url.isFileURL)
        #expect(day.allSatisfy { $0.siteID == "abc" && $0.sourceID == "mounted" })
        // The other site's file in ABC's folder is not ABC's.
        #expect(!day.contains { $0.allParts.contains { $0.url.lastPathComponent.contains("XYZ") } })
        // A missing day is empty, not an error.
        #expect(try await source.volumes(site: abc, in: DateInterval(start: utc(2021, 1, 1), end: utc(2021, 1, 1, 12))).isEmpty)
        // The store hands local files back unchanged.
        let store = VolumeStore(cacheDirectory: root.appendingPathComponent(".cache"))
        let fetched = try await store.fetchParts(of: day[0])
        #expect(fetched.files.map(\.url) == day[0].parts.map(\.url))
        let report = try await source.test(day: utc(2020, 7, 1), siteID: "abc")
        #expect(report.sites == ["ABC", "XYZ"] && report.files == 4 && report.volumes.count == 3)
    }

    @Test func usesTheSiteTable() async throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try source(root: root, sites: [.init(code: "ABC", name: "Example", latitude: 60.1, longitude: 21.6)])
        #expect(try await source.sites().map(\.id) == ["abc"])
        await #expect(throws: CustomSourceError.self) {
            _ = try await source.volumes(site: RadarSite(id: "xyz", name: "", latitude: 0, longitude: 0, height: 0),
                                         in: DateInterval(start: utc(2020, 7, 1), duration: 3600))
        }
        let latest = try await source.volumes(site: try #require(try await source.sites().first),
                                              in: DateInterval(start: utc(2020, 7, 1, 23), end: utc(2020, 7, 2, 1)))
        #expect(latest.count == 2)
        #expect(source.assumedSite("XYZ") == nil)
    }

    /// An event naming the source finds a radar of a past archive that recent days do not list, by its code.
    @Test func eventOnANamedSource() async throws {
        let root = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try source(root: root)
        #expect(try await source.sites().isEmpty)
        let request = EventRequest(source: "mounted", place: "ABC", start: utc(2020, 7, 1, 0, 0), end: utc(2020, 7, 1, 0, 10))
        let plan = try await EventPlanner.plan(request, sources: [source], places: [])
        #expect(plan.site.id == "abc" && plan.site.name == "ABC" && plan.source.id == "mounted")
        #expect(source.assumedSite("../x") == nil && source.assumedSite("-o") == nil)
        // Not named: a custom source without a site table is not searched.
        #expect(!SourceCatalog.implicitOrder.contains("mounted"))
    }
}

@Suite(.serialized) struct CustomRegistryTests {
    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private func entry(_ id: String, name: String = "Mounted") -> String {
        """
        {"id": "\(id)", "name": "\(name)", "shortName": "MNT", "kind": "directory", "root": "/Volumes/none", "directory": "{yyyy}",
         "file": "{site}_{MM}{dd}{HH}{mm}.h5", "earliest": "2019-05-01", "cadenceMinutes": 10}
        """
    }

    @Test func loadsAndSurvivesReload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-reg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("sources.json")
        let registry = CustomSourceRegistry(credentials: InMemoryCredentialStore())
        // No file: no sources, no problems.
        #expect(registry.load(from: url).problems.isEmpty && registry.sources.isEmpty)
        try write("{\"version\": 1, \"sources\": [\(entry("mnt-a"))]}", to: url)
        registry.load(from: url)
        #expect(registry.sources.map(\.id) == ["mnt-a"] && registry.problems.isEmpty)
        #expect(registry.source(id: "mnt-a")?.retention.summary == "Archive from 2019-05-01")
        #expect(registry.source(id: "mnt-a")?.retention.publicationDelay == "a volume every 10 min")
        // An edit adds a source; a broken edit keeps what was loaded and says why.
        try write("{\"version\": 1, \"sources\": [\(entry("mnt-a")), \(entry("mnt-b", name: "Second"))]}", to: url)
        registry.load(from: url)
        #expect(registry.sources.map(\.id) == ["mnt-a", "mnt-b"])
        try write("{\"version\": 1, \"sources\": [", to: url)
        registry.load(from: url)
        #expect(registry.sources.map(\.id) == ["mnt-a", "mnt-b"])
        #expect(registry.problems.first?.contains("not valid JSON") == true)
    }

    /// The shared registry feeds `RadarSources`, `SourceCatalog` and attribution (restored afterwards).
    @Test func sharedRegistryReachesTheCatalogue() throws {
        let text = "{\"version\": 1, \"sources\": [\(entry("zz-custom-test"))]}"
        let configuration = try CustomSourceConfiguration.parse(Data(text.utf8))
        CustomSourceRegistry.shared.install(configuration)
        defer { CustomSourceRegistry.shared.install(CustomSourceConfiguration()) }
        #expect(RadarSources.source(id: "zz-custom-test")?.name == "Mounted")
        #expect(RadarSources.all.map(\.id).suffix(1) == ["zz-custom-test"])
        #expect(RadarSources.builtIn.count == RadarSources.all.count - 1)
        #expect(SourceCatalog.preferenceOrder.last == "zz-custom-test")
        #expect(SourceCatalog.shortName("zz-custom-test") == "MNT")
        #expect(SourceCatalog.retention("zz-custom-test")?.summary == "Archive from 2019-05-01")
        #expect(SourceAttribution.text(sourceID: "zz-custom-test", siteID: "x") == "")
        // Events name custom sources by id.
        let request = try EventRequest.parse("zz-custom-test,abc,2020-07-01T00:00Z,01:00")
        #expect(request.source == "zz-custom-test")
        #expect(try EventPlanner.candidateSources(request, sources: RadarSources.all).map(\.id) == ["zz-custom-test"])
    }
}
