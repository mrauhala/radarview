import Foundation
import RadarModel
import Testing
@testable import RadarData

private let isen = DWDSource.siteTable.first { $0.id == "deisn" } ?? RadarSite(id: "deisn", name: "", latitude: 0, longitude: 0, height: 0)

/// Serves the trimmed real index pages (slots 21:55 and 22:00 complete, 22:05 up to sweep 06) and answers
/// HEAD requests for the names in `present`.
private func dwdServer(present: Set<String> = [], indexStatus: Int = 200) throws -> (DWDSource, RequestLog, String) {
    let volumeIndex = try DataFixtures.data("dwd/index_sweep_vol_z_isn_filter_polarimetric.html")
    let precipIndex = try DataFixtures.data("dwd/index_sweep_pcp_z_isn_filter_polarimetric.html")
    let (host, log) = MockURLProtocol.register { request in
        guard let url = request.url else { return .text("", status: 400) }
        if request.httpMethod == "HEAD" {
            return present.contains(url.lastPathComponent) ? .text("") : .text("", status: 404)
        }
        switch url.path(percentEncoded: false) {
        case "/sites/sweep_vol_z/isn/hdf5/filter_polarimetric/":
            return indexStatus == 200 ? .body(volumeIndex) : .text("busy", status: indexStatus)
        case "/sites/sweep_pcp_z/isn/hdf5/filter_polarimetric/": return .body(precipIndex)
        default: return .text("not found", status: 404)
        }
    }
    let base = "https://\(host)/sites/"
    let source = DWDSource(configuration: .default, session: MockURLProtocol.session(), baseURL: base,
                           minimumListingInterval: 60, now: { utcDate(2026, 12, 8, 22, 9) })
    return (source, log, base)
}

@Suite struct DWDSourceTests {
    @Test func parsesFileNames() throws {
        let file = try #require(DWDFile(name: "ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5"))
        #expect(file.product == .volume && file.moment == .dbzh && file.sweep == 5 && !file.isSimpleFilter)
        #expect(file.endTime == utcDate(2026, 12, 8, 20, 38, 0))
        #expect(file.slot == utcDate(2026, 12, 8, 20, 35))
        #expect(file.code == "isn" && file.wmo == "10873")
        let simple = try #require(DWDFile(name: "ras07-stqual-vol5minng01_sweeph5onem_vradh_09-2026120820390200-isn-10873-hd5"))
        #expect(simple.isSimpleFilter && simple.moment == .vradh && simple.sweep == 9)
        let precip = try #require(DWDFile(name: "ras07-pcpng01_sweeph5onem_kdpcorr_00-2026120820353300-isn-10873-hd5"))
        #expect(precip.product == .precip && precip.moment == .kdp)
        #expect(precip.slot == utcDate(2026, 12, 8, 20, 35))
        for bad in ["", "../", "ras07-vol5minng01_sweeph5onem_dbzh_5-2026120820380000-isn-10873-hd5",
                    "ras07-vol5minng01_sweeph5onem_dbzh_05-2026123220380000-isn-10873-hd5",
                    "ras07-vol5minng01_sweeph5onem_xyz_05-2026120820380000-isn-10873-hd5",
                    "ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5.bz2"] {
            #expect(DWDFile(name: bad) == nil, "\(bad)")
        }
    }

    @Test func derivedNamesAndPaths() throws {
        let anchor = try #require(DWDFile(name: "ras07-vol5minng01_sweeph5onem_dbzh_00-2026120821555700-isn-10873-hd5"))
        #expect(anchor.path(for: .uzdr, filter: .polarimetric)
                == "sweep_vol_zdr/isn/unfiltered/ras07-vol5minng01_sweeph5onem_uzdr_00-2026120821555700-isn-10873-hd5")
        #expect(anchor.path(for: .zdr, filter: .polarimetric)
                == "sweep_vol_zdr/isn/filter_polarimetric/ras07-vol5minng01_sweeph5onem_attcorrzdrcorr_00-2026120821555700-isn-10873-hd5")
        #expect(anchor.path(for: .vradh, filter: .simple)
                == "sweep_vol_v/isn/hdf5/filter_simple/ras07-stqual-vol5minng01_sweeph5onem_vradh_00-2026120821555700-isn-10873-hd5")
        #expect(anchor.path(for: .th, filter: .polarimetric)
                == "sweep_vol_z/isn/unfiltered/ras07-vol5minng01_sweeph5onem_th_00-2026120821555700-isn-10873-hd5")
        let next = anchor.shifted(by: 300)
        #expect(next.name(for: .dbzh, filter: .polarimetric) == "ras07-vol5minng01_sweeph5onem_dbzh_00-2026120822005700-isn-10873-hd5")
        #expect(anchor.shifted(by: 3).stamp == "2026120821560000")
    }

    @Test func parsesTheTrimmedRealIndex() throws {
        let page = try DataFixtures.data("dwd/index_sweep_vol_z_isn_filter_polarimetric.html")
        #expect(page.contains(Data("\r\n".utf8)))   // nginx's CRLF line ends, as served
        let files = DWDSource.parseIndex(page)
        #expect(files.count == 27)
        let lf = Data(String(decoding: page, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").utf8)
        #expect(DWDSource.parseIndex(lf) == files)
        let first = try #require(files.first)
        #expect(first.size == 149_313)
        #expect(first.modified == utcDate(2026, 12, 8, 21, 56))
        // The upload delay seen in the listing: 15–80 s after the sweep ends (minute resolution here).
        #expect(files.allSatisfy { ($0.modified ?? .distantPast).timeIntervalSince($0.endTime) < 120 })
    }

    @Test func groupsSlotsIntoMultiPartVolumes() async throws {
        let (source, log, base) = try dwdServer()
        let volumes = try await source.latestVolumes(site: isen, count: 10)
        let volume = volumes.filter { $0.label == "volume" }
        #expect(volume.map(\.nominalTime) == [utcDate(2026, 12, 8, 21, 55), utcDate(2026, 12, 8, 22, 0), utcDate(2026, 12, 8, 22, 5)])
        #expect(volume.map(\.isComplete) == [true, true, false])
        let moments = DWDSource.Configuration.default.moments.count
        #expect(moments == 8)
        let complete = try #require(volume.first)
        #expect(complete.parts.count == 10 * moments)
        #expect(complete.expectedPartCount == 10 * moments)
        #expect(complete.id == "dwd/deisn/volume/polarimetric:dbzh+vradh+th+attcorrzdrcorr+kdpcorr+uzdr+urhohv+uphidp/2026-12-08T21:55:00Z")
        #expect(complete.parts.first?.url.absoluteString
                == base + "sweep_vol_z/isn/hdf5/filter_polarimetric/ras07-vol5minng01_sweeph5onem_dbzh_00-2026120821555700-isn-10873-hd5")
        #expect(Set(complete.parts.compactMap(\.sweepIndex)) == Set(0..<10))
        #expect(complete.parts.filter { $0.sweepIndex == 6 }.allSatisfy { $0.elevations == [8] })
        #expect(volume.last?.parts.count == 7 * moments)
        let precip = volumes.filter { $0.label == "precip" }
        #expect(precip.map(\.nominalTime) == [utcDate(2026, 12, 8, 21, 55), utcDate(2026, 12, 8, 22, 0),
                                               utcDate(2026, 12, 8, 22, 5), utcDate(2026, 12, 8, 22, 10)])
        #expect(precip.allSatisfy { $0.isComplete && $0.parts.count == moments && $0.expectedPartCount == moments })
        // One listing per product, cached: a second call makes no request.
        let before = log.count
        _ = try await source.volumes(site: isen, in: DateInterval(start: utcDate(2026, 12, 8, 21), end: utcDate(2026, 12, 8, 23)))
        #expect(log.count == before && before == 2)
    }

    @Test func precipitationScanAndConfigurations() async throws {
        let (_, _, base) = try dwdServer()
        let configuration = DWDSource.Configuration(products: [.precip], filter: .polarimetric, moments: [.vradh])
        #expect(configuration.moments == [.dbzh, .vradh])   // the anchor always comes first
        let source = DWDSource(configuration: configuration, session: MockURLProtocol.session(), baseURL: base,
                               minimumListingInterval: 60, now: { utcDate(2026, 12, 8, 22, 9) })
        let volumes = try await source.latestVolumes(site: isen, count: 10)
        #expect(volumes.count == 4 && volumes.allSatisfy { $0.label == "precip" && $0.isComplete && $0.parts.count == 2 })
        #expect(volumes.first?.nominalTime == utcDate(2026, 12, 8, 21, 55))
        #expect(DWDSource.Configuration.basic.count == 2)
    }

    @Test func outOfRangeAndUnknownSites() async throws {
        let (source, log, _) = try dwdServer()
        let old = try await source.volumes(site: isen, in: DateInterval(start: utcDate(2026, 12, 1), end: utcDate(2026, 12, 2)))
        #expect(old.isEmpty && log.count == 0)
        let fivih = RadarSite(id: "fivih", name: "Vihti", latitude: 60, longitude: 24, height: 0)
        await #expect(throws: RadarDataError.self) { _ = try await source.latestVolumes(site: fivih, count: 1) }
        #expect(try await source.sites().count == 17)
    }

    @Test func failedListingIsNotCached() async throws {
        let (source, log, _) = try dwdServer(indexStatus: 503)
        await #expect(throws: RadarDataError.self) { _ = try await source.latestVolumes(site: isen, count: 1) }
        await #expect(throws: RadarDataError.self) { _ = try await source.latestVolumes(site: isen, count: 1) }
        #expect(log.count == 2)
    }

    @Test func predictsTheNextSweepFromThePreviousCycle() throws {
        let files = DWDSource.parseIndex(try DataFixtures.data("dwd/index_sweep_vol_z_isn_filter_polarimetric.html"))
        var latest: [Int: DWDFile] = [:]
        for file in files where (latest[file.sweep]?.endTime ?? .distantPast) < file.endTime { latest[file.sweep] = file }
        let lastEnd = files.map(\.endTime).max() ?? .distantPast
        #expect(lastEnd == utcDate(2026, 12, 8, 22, 8, 22))
        let next = try #require(DWDLiveFeed.predictNext(latestBySweep: latest, after: lastEnd))
        #expect(next.sweep == 7 && next.endTime == utcDate(2026, 12, 8, 22, 8, 35))
        let after = try #require(DWDLiveFeed.predictNext(latestBySweep: latest, after: utcDate(2026, 12, 8, 22, 9, 2)))
        #expect(after.sweep == 0 && after.endTime == utcDate(2026, 12, 8, 22, 10, 57))
    }

    @Test func liveFeedConfirmsPredictedSweepsWithHEAD() async throws {
        let present: Set<String> = [
            "ras07-vol5minng01_sweeph5onem_dbzh_07-2026120822083500-isn-10873-hd5",
            "ras07-vol5minng01_sweeph5onem_dbzh_08-2026120822084900-isn-10873-hd5",   // one second late
            "ras07-vol5minng01_sweeph5onem_dbzh_09-2026120822090200-isn-10873-hd5",
        ]
        let (source, log, _) = try dwdServer(present: present)
        let (clock, _) = instantClock(start: utcDate(2026, 12, 8, 22, 9))
        let feed = DWDLiveFeed(source: source, product: .volume, clock: clock)
        let events = try await collect(feed.updates(for: isen)) { events in
            events.contains { if case .volumeComplete(let r) = $0 { r.nominalTime == utcDate(2026, 12, 8, 22, 5) } else { false } }
        }
        var parts: [FeedPart] = []
        var completes: [VolumeReference] = []
        for event in events {
            switch event {
            case .partAvailable(let part): parts.append(part)
            case .volumeComplete(let reference): completes.append(reference)
            case .status: break
            }
        }
        #expect(completes.map(\.nominalTime) == [utcDate(2026, 12, 8, 22, 0), utcDate(2026, 12, 8, 22, 5)])
        #expect(completes.allSatisfy { $0.isComplete && $0.parts.count == 80 })
        // Bootstrap: the 7 sweeps of 22:05 so far; then 07, 08 (found at +1 s) and 09 by prediction.
        #expect(parts.map { $0.files.first?.sweepIndex ?? -1 } == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        #expect(parts.allSatisfy { $0.files.count == 8 && $0.volumeTime == utcDate(2026, 12, 8, 22, 5) })
        #expect(parts.count == 10 && parts.last?.dataTime == utcDate(2026, 12, 8, 22, 9, 2))
        #expect(parts.dropLast().last?.dataTime == utcDate(2026, 12, 8, 22, 8, 49))
        let heads = log.requests.filter { $0.httpMethod == "HEAD" }.count
        let gets = log.requests.filter { $0.httpMethod != "HEAD" }.count
        #expect(gets == 1)          // one listing
        #expect(heads == 1 + 2 + 1)  // 07 at once, 08 at +0 and +1 s, 09 at once
    }
}
