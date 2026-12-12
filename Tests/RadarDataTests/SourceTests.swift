import Foundation
import RadarModel
import Testing
@testable import RadarData

private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi)) ?? .distantPast
}

private func queryValue(_ request: URLRequest, _ name: String) -> String? {
    guard let url = request.url else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

private func compact(_ date: Date) -> String {
    let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(format: "%04d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
}

/// A ListObjectsV2 document for the given keys.
private func listing(_ keys: [String], truncatedWith token: String? = nil) -> String {
    let contents = keys.map { "<Contents><Key>\($0)</Key><Size>1000</Size></Contents>" }.joined()
    let tokenXML = token.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
    return """
    <?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\
    \(tokenXML)<IsTruncated>\(token != nil)</IsTruncated>\(contents)</ListBucketResult>
    """
}

private let vihti = FMISource.siteTable.first { $0.id == "fivih" } ?? RadarSite(id: "fivih", name: "", latitude: 0, longitude: 0, height: 0)

@Suite struct FMISourceTests {
    @Test func siteTable() async throws {
        let sites = try await FMISource().sites()
        #expect(sites.count == 12)
        #expect(Set(sites.map(\.id)).count == 12)
        let kaunispaa = try #require(sites.first { $0.id == "fikau" })
        #expect(kaunispaa.name == "Kaunispää")
        #expect(abs(kaunispaa.latitude - 68.434) < 1e-9 && abs(kaunispaa.longitude - 27.444) < 1e-9)
        #expect(FMISource().attribution == "Finnish Meteorological Institute open data, CC BY 4.0")
    }

    @Test func followsContinuationTokens() async throws {
        let token = "1WR1+yDZa6j/pmca=="
        let (host, log) = MockURLProtocol.register { request in
            let prefix = queryValue(request, "prefix") ?? ""
            guard queryValue(request, "list-type") == "2" else { return .text("bad", status: 400) }
            if queryValue(request, "continuation-token") == token {
                return .text(listing(["\(prefix)202612081005_fivih_PVOL.h5", "\(prefix)202612081010_fivih_PVOL.h5"]))
            }
            return .text(listing(["\(prefix)202612081000_fivih_PVOL.h5", "\(prefix)202612080955_fivih_PVOL.h5",
                                  "\(prefix)202612081000_fivih_PVOL.h5.partial", "\(prefix)index.html"],
                                 truncatedWith: token))
        }
        let source = FMISource(session: MockURLProtocol.session(), bucketURL: "https://\(host)/")
        let interval = DateInterval(start: utc(2026, 12, 8, 9, 0), end: utc(2026, 12, 8, 12, 0))
        let volumes = try await source.volumes(site: vihti, in: interval)
        #expect(volumes.map(\.nominalTime) == [utc(2026, 12, 8, 9, 55), utc(2026, 12, 8, 10, 0),
                                               utc(2026, 12, 8, 10, 5), utc(2026, 12, 8, 10, 10)])
        #expect(volumes.allSatisfy { $0.siteID == "fivih" && $0.sourceID == "fmi" && $0.byteCount == 1000 })
        #expect(volumes.first?.url.absoluteString == "https://\(host)/2026/12/08/fivih/202612080955_fivih_PVOL.h5")
        #expect(log.count == 2)
        // The token's +, / and = must arrive intact.
        let raw = log.requests.last?.url?.absoluteString ?? ""
        #expect(raw.contains("continuation-token=1WR1%2ByDZa6j%2Fpmca%3D%3D"))
        #expect(queryValue(log.requests[0], "prefix") == "2026/12/08/fivih/")
    }

    @Test func intervalAcrossDaysIsFilteredAndSorted() async throws {
        let (host, log) = MockURLProtocol.register { request in
            let prefix = queryValue(request, "prefix") ?? ""
            let day = prefix.prefix(10).replacingOccurrences(of: "/", with: "")
            return .text(listing(["0000", "0600", "1200", "2355"].map { "\(prefix)\(day)\($0)_fivih_PVOL.h5" }))
        }
        let source = FMISource(session: MockURLProtocol.session(), bucketURL: "https://\(host)")
        let interval = DateInterval(start: utc(2026, 12, 6, 12, 0), end: utc(2026, 12, 8, 6, 0))
        let volumes = try await source.volumes(site: vihti, in: interval)
        #expect(volumes.map(\.nominalTime) == [
            utc(2026, 12, 6, 12), utc(2026, 12, 6, 23, 55),
            utc(2026, 12, 7, 0), utc(2026, 12, 7, 6), utc(2026, 12, 7, 12), utc(2026, 12, 7, 23, 55),
            utc(2026, 12, 8, 0), utc(2026, 12, 8, 6),
        ])
        #expect(Set(log.requests.compactMap { queryValue($0, "prefix") }) ==
                ["2026/12/06/fivih/", "2026/12/07/fivih/", "2026/12/08/fivih/"])
    }

    @Test func latestFallsBackToPreviousDays() async throws {
        let today = UTC.startOfDay(Date())
        let todayPrefix = "\(UTC.dayPath(today))/fivih/"
        let (host, log) = MockURLProtocol.register { request in
            let prefix = queryValue(request, "prefix") ?? ""
            let parts = prefix.split(separator: "/").compactMap { Int($0) }
            guard parts.count == 3, let day = UTC.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            else { return .text("", status: 400) }
            // Today only has two volumes so far; earlier days are complete.
            let count = prefix == todayPrefix ? 2 : 288
            let keys = (0..<count).map { i in
                "\(prefix)\(compact(day.addingTimeInterval(Double(i) * 300)))_fivih_PVOL.h5"
            }
            return .text(listing(keys))
        }
        let source = FMISource(session: MockURLProtocol.session(), bucketURL: "https://\(host)/")
        let latest = try await source.latestVolumes(site: vihti, count: 5)
        #expect(latest.count == 5)
        #expect(latest.last?.nominalTime == today.addingTimeInterval(300))
        #expect(latest.first?.nominalTime == today.addingTimeInterval(-3 * 300))
        #expect(zip(latest, latest.dropFirst()).allSatisfy { $0.nominalTime < $1.nominalTime })
        #expect(log.count == 2)
    }

    @Test func httpErrorsSurface() async throws {
        let (host, _) = MockURLProtocol.register { _ in
            .text("<Error><Code>AccessDenied</Code></Error>", status: 403)
        }
        let source = FMISource(session: MockURLProtocol.session(), bucketURL: "https://\(host)/")
        await #expect {
            _ = try await source.latestVolumes(site: vihti, count: 3)
        } throws: { error in
            guard case let RadarDataError.httpStatus(code, _, detail) = error else { return false }
            return code == 403 && detail.contains("AccessDenied")
        }
    }
}

/// STAC features for the given times, newest first.
private func stacPage(_ times: [Date], station: String = "06194") -> String {
    let features = times.map { time -> String in
        let name = "dkbor_\(compact(time)).vol.h5"
        let minute = UTC.calendar.component(.minute, from: time)
        return """
        {"type":"Feature","id":"\(name)","properties":{"datetime":"\(UTC.iso8601(time))",\
        "scanType":"\(minute % 10 == 0 ? "fullRange" : "doppler")","stationId":"\(station)"},\
        "asset":{"data":{"type":"application/x-hdf5","href":"https://opendataapi.dmi.dk/v1/radardata/download/\(name)"}}}
        """
    }
    return """
    {"type":"FeatureCollection","features":[\(features.joined(separator: ","))],"numberReturned":\(times.count),\
    "links":[{"href":"https://next.example","rel":"next"}]}
    """
}

@Suite struct DMISourceTests {
    private static let bornholm = DMISource.siteTable.first { $0.id == "dkbor" }
        ?? RadarSite(id: "dkbor", name: "", latitude: 0, longitude: 0, height: 0)

    @Test func siteTable() async throws {
        let sites = try await DMISource().sites()
        #expect(sites.map(\.id) == ["dkrom", "dksin", "dkbor", "dkste", "dksam"])
        #expect(DMISource().attribution == "Contains data from DMI (Danish Meteorological Institute), CC BY 4.0")
    }

    @Test func pagesByOffsetUntilShortPage() async throws {
        // 1003 volumes every 5 minutes ending at 18:10, served newest first in pages.
        let end = utc(2026, 12, 8, 18, 10)
        let all = (0..<1003).map { end.addingTimeInterval(Double(-$0) * 300) }
        let (host, log) = MockURLProtocol.register { request in
            let limit = Int(queryValue(request, "limit") ?? "") ?? 0
            let offset = Int(queryValue(request, "offset") ?? "0") ?? 0
            guard queryValue(request, "sortorder") == "datetime,DESC",
                  queryValue(request, "stationId") == "06194" else { return .text("bad", status: 400) }
            return .text(stacPage(Array(all.dropFirst(offset).prefix(limit))))
        }
        let source = DMISource(session: MockURLProtocol.session(), itemsURL: "https://\(host)/items",
                               minimumPollInterval: 0)
        let interval = DateInterval(start: all[all.count - 1], end: end)
        let volumes = try await source.volumes(site: Self.bornholm, in: interval)
        #expect(volumes.count == 1003)
        #expect(volumes.first?.nominalTime == all.last)
        #expect(volumes.last?.nominalTime == end)
        #expect(volumes.last?.label == "fullRange")
        #expect(volumes.allSatisfy { $0.siteID == "dkbor" && $0.sourceID == "dmi" })
        #expect(log.requests.map { queryValue($0, "offset") } == [nil, "1000"])
        // The datetime interval uses Z times, percent-encoded.
        let raw = log.requests.first?.url?.absoluteString ?? ""
        #expect(raw.contains("datetime=2026-12-05T06%3A40%3A00Z%2F2026-12-08T18%3A10%3A00Z"))
        #expect(!raw.contains("+"))
    }

    @Test func latestIsAscendingAndThrottled() async throws {
        let end = utc(2026, 12, 8, 18, 10)
        let (host, log) = MockURLProtocol.register { request in
            let limit = Int(queryValue(request, "limit") ?? "") ?? 0
            return .text(stacPage((0..<limit).map { end.addingTimeInterval(Double(-$0) * 300) }))
        }
        let source = DMISource(session: MockURLProtocol.session(), itemsURL: "https://\(host)/items",
                               minimumPollInterval: 300)
        let latest = try await source.latestVolumes(site: Self.bornholm, count: 4)
        #expect(latest.map(\.nominalTime) == [3, 2, 1, 0].map { end.addingTimeInterval(Double(-$0) * 300) })
        #expect(latest.map(\.label) == ["doppler", "fullRange", "doppler", "fullRange"])
        #expect(log.count == 1)
        // A second poll within the fair-use interval is answered from memory, also for a smaller count.
        let again = try await source.latestVolumes(site: Self.bornholm, count: 2)
        #expect(again == Array(latest.suffix(2)))
        #expect(log.count == 1)
        // Asking for more than was fetched goes to the network.
        _ = try await source.latestVolumes(site: Self.bornholm, count: 6)
        #expect(log.count == 2)
    }

    @Test func unknownSiteThrows() async {
        let source = DMISource()
        let site = RadarSite(id: "fivih", name: "Vihti", latitude: 60, longitude: 24, height: 0)
        await #expect(throws: RadarDataError.self) { _ = try await source.latestVolumes(site: site, count: 1) }
    }
}

@Suite struct RegistryTests {
    @Test func builtInSources() {
        #expect(RadarSources.builtIn.map(\.id) == ["fmi", "dmi", "smhi", "dwd", "meteogate", "nexrad"])
        #expect(RadarSources.source(id: "dmi")?.name.isEmpty == false)
    }
}
