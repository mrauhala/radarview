import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarData

private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi)) ?? .distantPast
}

private func compact(_ date: Date) -> String {
    let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(format: "%04d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
}

/// A settable clock for the source's notion of "now".
private final class TestClock: Sendable {
    private let state: Mutex<Date>
    init(_ date: Date) { state = Mutex(date) }
    var now: Date { state.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { state.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// A day listing in SMHI's format for the given volume times.
private func dayListing(area: String, host: String, times: [Date]) -> String {
    let files = times.map { time -> String in
        let key = "radar_\(area)_qcvol_\(compact(time))"
        let link = "https://\(host)/api/version/1.0/area/\(area)/product/qcvol/\(UTC.dayPath(time))/\(key).h5"
        return """
        {"key":"\(key)","valid":"\(UTC.iso8601(time).prefix(16).replacingOccurrences(of: "T", with: " "))",\
        "updated":"\(UTC.iso8601(time.addingTimeInterval(285)))","formats":[{"key":"h5","updated":"\(UTC.iso8601(time))",\
        "link":"\(link)"}]}
        """
    }
    return """
    {"key":"xx","updated":null,"timeZone":"UTC","downloads":null,"files":[\(files.joined(separator: ","))]}
    """
}

/// The area a mock request asks for, from `.../area/<area>/product/...`.
private func requestedArea(_ request: URLRequest) -> String {
    let parts = request.url?.pathComponents ?? []
    guard let index = parts.firstIndex(of: "area"), index + 1 < parts.count else { return "" }
    return parts[index + 1]
}

/// The UTC day a mock request asks for, from `.../YYYY/MM/DD.json`.
private func requestedDay(_ request: URLRequest) -> Date? {
    guard let path = request.url?.path, path.hasSuffix(".json") else { return nil }
    let parts = path.dropLast(5).split(separator: "/").suffix(3).compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return UTC.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
}

private let hemse = SMHISource.siteTable.first { $0.id == "sehem" }
    ?? RadarSite(id: "sehem", name: "", latitude: 0, longitude: 0, height: 0)

@Suite struct SMHIParsingTests {
    /// The 1.0 day listing for Hemse on 2026-12-08, trimmed to its first two and last files (239 in all).
    static let sample = """
    {"key":"08","updated":"2026-12-08T19:54:41Z","timeZone":"UTC","downloads":[{"key":"h5",\
    "updated":"2026-12-08T19:54:41Z",\
    "link":"https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/08.zip?format=h5"}],\
    "files":[{"key":"radar_hemse_qcvol_202612080000","valid":"2026-12-08 00:00","updated":"2026-12-08T00:04:46Z",\
    "formats":[{"key":"h5","updated":"2026-12-08T00:04:46Z",\
    "link":"https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/08/radar_hemse_qcvol_202612080000.h5"}]},\
    {"key":"radar_hemse_qcvol_202612080005","valid":"2026-12-08 00:05","updated":"2026-12-08T00:09:43Z",\
    "formats":[{"key":"h5","updated":"2026-12-08T00:09:43Z",\
    "link":"https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/08/radar_hemse_qcvol_202612080005.h5"}]},\
    {"key":"radar_hemse_qcvol_202612081950","valid":"2026-12-08 19:50","updated":"2026-12-08T19:54:41Z",\
    "formats":[{"key":"h5","updated":"2026-12-08T19:54:41Z",\
    "link":"https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/08/radar_hemse_qcvol_202612081950.h5"}]}]}
    """

    @Test func parsesTrimmedRealExample() throws {
        let references = try SMHISource.parseDay(Data(Self.sample.utf8), area: "hemse")
        #expect(references.map(\.nominalTime) == [utc(2026, 12, 8, 0, 0), utc(2026, 12, 8, 0, 5), utc(2026, 12, 8, 19, 50)])
        let first = try #require(references.first)
        #expect(first.sourceID == "smhi")
        #expect(first.siteID == "sehem")
        #expect(first.url.absoluteString ==
                "https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/08/radar_hemse_qcvol_202612080000.h5")
        #expect(first.id == first.url.absoluteString)
        #expect(first.byteCount == nil)
        #expect(references.allSatisfy { $0.label.isEmpty })
    }

    @Test func emptyDayIsNotAnError() throws {
        // Verbatim answer for a day outside the 24-hour archive.
        let json = #"{"key":"01","updated":null,"timeZone":"UTC","downloads":null,"files":[]}"#
        #expect(try SMHISource.parseDay(Data(json.utf8), area: "hemse").isEmpty)
        #expect(try SMHISource.parseDay(Data(#"{"files":null}"#.utf8), area: "hemse").isEmpty)
    }

    @Test func timesComeFromTheKeyNotTheLocalValidTime() throws {
        // With ?timeZone=CET SMHI shifts `valid` (and mislabels `updated` with Z) but keys and links stay UTC.
        let json = """
        {"key":"08","updated":"2026-12-08T20:54:41Z","timeZone":"CET","downloads":null,"files":[\
        {"key":"radar_hemse_qcvol_202612072300","valid":"2026-12-08 00:00","updated":"2026-12-08T00:04:44Z",\
        "formats":[{"key":"h5","updated":"2026-12-08T00:04:44Z",\
        "link":"https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/12/07/radar_hemse_qcvol_202612072300.h5"}]}]}
        """
        let references = try SMHISource.parseDay(Data(json.utf8), area: "hemse")
        #expect(references.map(\.nominalTime) == [utc(2026, 12, 7, 23, 0)])
    }

    @Test func skipsUnusableEntriesButKeepsTheRest() throws {
        let base = "https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol"
        let json = """
        {"timeZone":"UTC","files":[
          {"key":"radar_hemse_qcvol_202612081900","formats":[{"key":"h5","link":"\(base)/2026/12/08/radar_hemse_qcvol_202612081900.h5"}]},
          {"key":"radar_kiruna_qcvol_202612081905","formats":[{"key":"h5","link":"\(base)/2026/12/08/radar_kiruna_qcvol_202612081905.h5"}]},
          {"key":"radar_hemse_comp_202612081910","formats":[{"key":"h5","link":"\(base)/2026/12/08/radar_hemse_comp_202612081910.h5"}]},
          {"key":"radar_hemse_qcvol_202612081915","formats":[{"key":"h5","link":"http://insecure.example/radar_hemse_qcvol_202612081915.h5"}]},
          {"key":"radar_hemse_qcvol_202612081920","formats":[{"key":"h5","link":"\(base)/latest.h5"}]},
          {"key":"radar_hemse_qcvol_202612081925","formats":[{"key":"tif","link":"\(base)/2026/12/08/radar_hemse_qcvol_202612081925.tif"}]},
          {"key":"radar_hemse_qcvol_202612081930"},
          {"key":"radar_hemse_qcvol_202612083000","formats":[{"key":"h5","link":"\(base)/2026/12/08/radar_hemse_qcvol_202612083000.h5"}]},
          {"key":42,"formats":[]},
          {"valid":"2026-12-08 19:40"},
          {"key":"radar_hemse_qcvol_202612081945","formats":[{"key":"png","link":"x"},{"key":"H5","link":"\(base)/2026/12/08/radar_hemse_qcvol_202612081945.h5"}]}
        ]}
        """
        let references = try SMHISource.parseDay(Data(json.utf8), area: "hemse")
        #expect(references.map(\.nominalTime) == [utc(2026, 12, 8, 19, 0), utc(2026, 12, 8, 19, 45)])
    }

    @Test func rejectsNonListings() {
        // The product document has firstFiles/lastFiles/years but no files.
        let product = """
        {"key":"qcvol","updated":"2026-12-08T19:44:46Z","timeZone":"UTC","firstFiles":[],"lastFiles":[],"years":[]}
        """
        for body in ["[]", "<html>", "", product, #"{"files":"none"}"#] {
            #expect(throws: RadarDataError.self) { try SMHISource.parseDay(Data(body.utf8), area: "hemse") }
        }
        #expect(throws: RadarDataError.self) { try SMHISource.parseDay(Data(Self.sample.utf8), area: "nowhere") }
    }

    @Test(arguments: [
        ("radar_hemse_qcvol_202612081950", true),
        ("radar_ornskoldsvik_qcvol_202612080000", true),
        ("radar_hemse_qcvol_20261208195", false),
        ("radar_hemse_qcvol_202612081950.h5", false),
        ("radar_hemse_qcvol", false),
        ("Radar_hemse_qcvol_202612081950", false),
        ("radar_Hemse_qcvol_202612081950", false),
        ("radar__qcvol_202612081950", false),
        ("radar_hemse_qcvol_202602301200", false),
        ("radar_hemse_qcvol_202612081950_x", false),
    ])
    func fileKeys(_ key: String, valid: Bool) {
        #expect((SMHISource.parseFileKey(key) != nil) == valid)
    }

    @Test func siteTableAndAreas() async throws {
        let sites = try await SMHISource().sites()
        #expect(sites.count == 12)
        #expect(Set(sites.map(\.id)).count == 12)
        #expect(Set(sites.map(\.id)) == Set(SMHISource.areaKeys.keys))
        // The API's area list (api/version/1.0.json, without the `sweden` composite).
        #expect(Set(SMHISource.areaKeys.values) == ["angelholm", "atvidaberg", "balsta", "hemse", "hudiksvall",
                                                    "karlskrona", "kiruna", "leksand", "lulea", "ornskoldsvik",
                                                    "ostersund", "vara"])
        let angelholm = try #require(sites.first { $0.id == "seang" })
        #expect(angelholm.name == "Ängelholm")
        #expect(abs(angelholm.latitude - 56.3675) < 1e-9 && abs(angelholm.longitude - 12.8517) < 1e-9)
        #expect(angelholm.height == 209)
        #expect(sites.allSatisfy { (55...69).contains($0.latitude) && (10...25).contains($0.longitude) })
        #expect(try SMHISource.areaKey(for: "sella") == "lulea")
        #expect(throws: RadarDataError.self) { try SMHISource.areaKey(for: "fivih") }
        #expect(SMHISource().attribution == "Contains data from SMHI (Swedish Meteorological and Hydrological Institute), CC BY 4.0")
        #expect(SMHISource().id == "smhi")
    }

    @Test func dayURL() throws {
        let url = try SMHISource().dayURL(utc(2026, 1, 2, 23, 59), area: "hemse")
        #expect(url.absoluteString ==
                "https://opendata-download-radar.smhi.se/api/version/1.0/area/hemse/product/qcvol/2026/01/02.json")
    }
}

@Suite struct SMHISourceTests {
    /// Every 5 minutes of `day` (UTC) up to and including `last`.
    private static func times(on day: Date, through last: Date? = nil) -> [Date] {
        (0..<288).map { day.addingTimeInterval(Double($0) * 300) }.filter { time in last.map { time <= $0 } ?? true }
    }

    @Test func volumesListOnlyDaysInsideTheArchive() async throws {
        let now = utc(2026, 12, 8, 19, 52)
        let (host, log) = MockURLProtocol.register { request in
            guard let day = requestedDay(request), request.url?.path.contains("/area/hemse/product/qcvol/") == true
            else { return .text("bad", status: 400) }
            // The archive starts 24 hours back; today ends at the newest volume.
            let times = Self.times(on: day).filter { $0 >= utc(2026, 12, 7, 19, 55) && $0 <= utc(2026, 12, 8, 19, 45) }
            return .text(dayListing(area: "hemse", host: request.url?.host ?? "", times: times))
        }
        let source = SMHISource(session: MockURLProtocol.session(), baseURL: "https://\(host)/api/version/1.0",
                                minimumPollInterval: 0, now: { now })
        // A week-long window only costs the two day listings the archive can contain.
        let week = try await source.volumes(site: hemse, in: DateInterval(start: utc(2026, 12, 1), end: utc(2026, 12, 9)))
        #expect(week.count == 49 + 238)
        #expect(week.first?.nominalTime == utc(2026, 12, 7, 19, 55))
        #expect(week.last?.nominalTime == utc(2026, 12, 8, 19, 45))
        #expect(zip(week, week.dropFirst()).allSatisfy { $0.nominalTime < $1.nominalTime })
        #expect(Set(log.requests.compactMap { $0.url?.path }) == [
            "/api/version/1.0/area/hemse/product/qcvol/2026/12/07.json",
            "/api/version/1.0/area/hemse/product/qcvol/2026/12/08.json",
        ])
        #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "RadarView/\(RadarViewVersion.current)" })

        // A window across midnight is filtered to the interval, inclusive at both ends.
        let night = try await source.volumes(site: hemse, in: DateInterval(start: utc(2026, 12, 7, 23, 50),
                                                                           end: utc(2026, 12, 8, 0, 10)))
        #expect(night.map(\.nominalTime) == stride(from: 0.0, through: 1200, by: 300).map {
            utc(2026, 12, 7, 23, 50).addingTimeInterval($0)
        })
        #expect(night.allSatisfy { $0.siteID == "sehem" && $0.sourceID == "smhi" })

        // Older than the archive: no request at all.
        let before = log.count
        let old = try await source.volumes(site: hemse, in: DateInterval(start: utc(2026, 11, 1), end: utc(2026, 11, 30)))
        #expect(old.isEmpty)
        #expect(log.count == before)
    }

    @Test func latestFallsBackToYesterday() async throws {
        let now = utc(2026, 12, 8, 0, 12)
        let (host, log) = MockURLProtocol.register { request in
            guard let day = requestedDay(request) else { return .text("bad", status: 400) }
            return .text(dayListing(area: "hemse", host: request.url?.host ?? "",
                                    times: Self.times(on: day, through: utc(2026, 12, 8, 0, 5))))
        }
        let source = SMHISource(session: MockURLProtocol.session(), baseURL: "https://\(host)/api/version/1.0/",
                                minimumPollInterval: 0, now: { now })
        let latest = try await source.latestVolumes(site: hemse, count: 5)
        #expect(latest.map(\.nominalTime) == [utc(2026, 12, 7, 23, 45), utc(2026, 12, 7, 23, 50), utc(2026, 12, 7, 23, 55),
                                              utc(2026, 12, 8, 0, 0), utc(2026, 12, 8, 0, 5)])
        #expect(log.requests.compactMap { $0.url?.lastPathComponent } == ["08.json", "07.json"])

        // Enough volumes today: only today's listing.
        let two = try await source.latestVolumes(site: hemse, count: 2)
        #expect(two.map(\.nominalTime) == [utc(2026, 12, 8, 0, 0), utc(2026, 12, 8, 0, 5)])
        #expect(log.count == 3)
        #expect(try await source.latestVolumes(site: hemse, count: 0).isEmpty)
        #expect(log.count == 3)
    }

    @Test func listingsAreThrottledToThePollInterval() async throws {
        let clock = TestClock(utc(2026, 12, 8, 19, 52))
        let (host, log) = MockURLProtocol.register { request in
            guard let day = requestedDay(request) else { return .text("bad", status: 400) }
            return .text(dayListing(area: requestedArea(request), host: request.url?.host ?? "",
                                    times: Self.times(on: day, through: utc(2026, 12, 8, 19, 45))))
        }
        let source = SMHISource(session: MockURLProtocol.session(), baseURL: "https://\(host)/api/version/1.0/",
                                minimumPollInterval: 300, now: { clock.now })
        let latest = try await source.latestVolumes(site: hemse, count: 4)
        #expect(latest.last?.nominalTime == utc(2026, 12, 8, 19, 45))
        #expect(log.count == 1)
        // Within the fair-use interval every listing comes from memory, whatever the entry point or count.
        clock.advance(299)
        #expect(try await source.latestVolumes(site: hemse, count: 2) == Array(latest.suffix(2)))
        _ = try await source.volumes(site: hemse, in: DateInterval(start: utc(2026, 12, 8, 18), end: utc(2026, 12, 8, 19)))
        #expect(log.count == 1)
        // Asking for more than today holds needs yesterday's listing once.
        let many = try await source.latestVolumes(site: hemse, count: 300)
        #expect(many.count == 300)
        _ = try await source.latestVolumes(site: hemse, count: 1000)
        #expect(log.count == 2)
        // After the interval the listing is fetched again.
        clock.advance(2)
        _ = try await source.latestVolumes(site: hemse, count: 2)
        #expect(log.count == 3)
        // Another site has its own listings.
        let kiruna = try #require(SMHISource.siteTable.first { $0.id == "sekrn" })
        let newest = try await source.latestVolumes(site: kiruna, count: 1)
        #expect(newest.map(\.siteID) == ["sekrn"])
        #expect(newest.first?.url.lastPathComponent == "radar_kiruna_qcvol_202612081945.h5")
        #expect(log.count == 4)
    }

    @Test func httpErrorsSurface() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text("Area 'hemse' is not available.", status: 404) }
        let source = SMHISource(session: MockURLProtocol.session(), baseURL: "https://\(host)/",
                                minimumPollInterval: 0, now: { utc(2026, 12, 8, 12) })
        await #expect {
            _ = try await source.latestVolumes(site: hemse, count: 3)
        } throws: { error in
            guard case let RadarDataError.httpStatus(code, _, detail) = error else { return false }
            return code == 404 && detail == "Area 'hemse' is not available."
        }
    }

    @Test func garbageBodyIsAMalformedListing() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text("<html><body>Service window</body></html>") }
        let source = SMHISource(session: MockURLProtocol.session(), baseURL: "https://\(host)/",
                                minimumPollInterval: 0, now: { utc(2026, 12, 8, 12) })
        await #expect {
            _ = try await source.volumes(site: hemse, in: DateInterval(start: utc(2026, 12, 8, 10), end: utc(2026, 12, 8, 11)))
        } throws: { error in
            guard case RadarDataError.malformedListing(let name, _) = error else { return false }
            return name == "SMHI"
        }
    }

    @Test func unknownSiteThrows() async {
        let source = SMHISource()
        let site = RadarSite(id: "dkbor", name: "Bornholm", latitude: 55, longitude: 15, height: 0)
        await #expect(throws: RadarDataError.unknownSite(source: "SMHI", siteID: "dkbor")) {
            _ = try await source.latestVolumes(site: site, count: 1)
        }
        await #expect(throws: RadarDataError.self) {
            _ = try await source.volumes(site: site, in: DateInterval(start: Date(), duration: 3600))
        }
    }
}

/// Against the real SMHI service. Off by default; run with `RADARVIEW_LIVE_TESTS=1 swift test --filter Live`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct SMHILiveTests {
    @Test func smhiListingAndDownload() async throws {
        let source = SMHISource()
        let site = try #require(try await source.sites().first { $0.id == "sehem" })
        let latest = try await source.latestVolumes(site: site, count: 3)
        #expect(latest.count == 3)
        #expect(zip(latest, latest.dropFirst()).allSatisfy { $0.nominalTime < $1.nominalTime })
        let newest = try #require(latest.last)
        let age = Date().timeIntervalSince(newest.nominalTime)
        #expect(age < 3600, "newest SMHI volume is \(Int(age / 60)) min old")

        // Served from the same day listing(s), so no further request within the poll interval.
        let now = Date()
        let window = try await source.volumes(site: site, in: DateInterval(start: now.addingTimeInterval(-3 * 3600), end: now))
        #expect(zip(window, window.dropFirst()).allSatisfy { $0.nominalTime < $1.nominalTime })
        #expect(window.count >= 30)
        let day = try await source.volumes(site: site, in: DateInterval(start: now.addingTimeInterval(-30 * 3600), end: now))
        #expect(day.count >= 200)

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VolumeStore(cacheDirectory: directory)
        let start = ContinuousClock.now
        let url = try await store.localURL(for: newest)
        let seconds = (ContinuousClock.now - start).seconds
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        #expect(Array(data.prefix(8)) == LiveTests.hdf5Signature, "not an HDF5 file")
        #expect(url.lastPathComponent == newest.url.lastPathComponent)
        let oldest = try #require(day.first)
        print("LIVE SMHI: \(window.count) volumes in 3 h, \(day.count) in the archive (oldest \(oldest.url.lastPathComponent)); "
              + "newest \(newest.url.lastPathComponent) age \(Int(age / 60)) min, "
              + "\(data.count) bytes in \(String(format: "%.1f", seconds)) s")
    }
}
