import Foundation
import Synchronization
import RadarCore
import Testing
@testable import RadarData

/// The trombi case (2026-08-16): strokes within 12 km of the Tottijärvi–Narva convergence line.
enum TrombiCase {
    static let point = LatLon(latitude: 61.365, longitude: 23.41)
    static let area = LatLonArea.circle(centre: point, radiusKm: 12)
    static let interval = DateInterval(start: utcDate(2026, 8, 16, 12, 30), end: utcDate(2026, 8, 16, 15, 30))
}

/// A WFS lightning source against a mock host with its own cache directory.
private func mockLightningSource(now: Date = utcDate(2026, 12, 9), directory: URL? = nil,
                                 _ handler: @escaping MockURLProtocol.Handler) throws -> (FMILightningSource, RequestLog, URL) {
    let (host, log) = MockURLProtocol.register(handler)
    let directory = try directory ?? temporaryDirectory()
    let source = FMILightningSource(session: MockURLProtocol.session(), baseURL: "https://\(host)/wfs",
                                    cache: FMILightningSource.makeCache(directory: directory), now: { now },
                                    retryDelays: [.zero, .zero])
    return (source, log, directory)
}

@Suite struct LightningParsingTests {
    @Test func parsesPositionsValuesAndFieldNames() throws {
        let strokes = try FMILightningParser.parse(try DataFixtures.data("lightning/fmi_wfs_small.xml"))
        #expect(strokes.count == 12)
        #expect(strokes.filter(\.isCloudToGround).count == 6)
        let first = try #require(strokes.first)
        #expect(first.time == utcDate(2026, 8, 16, 13, 31, 1))
        #expect(first.latitude == 61.3791 && first.longitude == 23.4425)
        #expect(first.multiplicity == 2 && first.peakCurrent == -2 && first.isCloudToGround && first.locationAccuracyKm == 3.4)
        let ic = try #require(strokes.first { !$0.isCloudToGround })
        #expect(ic.multiplicity == 1)
    }

    @Test func emptyCollectionHasNoStrokes() throws {
        #expect(try FMILightningParser.parse(try DataFixtures.data("lightning/fmi_wfs_empty.xml")).isEmpty)
    }

    @Test func exceptionReportThrowsItsText() throws {
        #expect {
            _ = try FMILightningParser.parse(try DataFixtures.data("lightning/fmi_wfs_exception_168h.xml"))
        } throws: { error in
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            return text.contains("No more than 168") && !text.contains("URI:")
        }
    }

    /// Field order comes from the range type (after the values); NaN reads as missing; bad positions are skipped.
    @Test func honoursFieldOrderAndNaN() throws {
        let xml = """
        <wfs:FeatureCollection xmlns:wfs="http://www.opengis.net/wfs/2.0" xmlns:gml="http://www.opengis.net/gml/3.2"
          xmlns:gmlcov="http://www.opengis.net/gmlcov/1.0" xmlns:swe="http://www.opengis.net/swe/2.0"><wfs:member>
        <gmlcov:SimpleMultiPoint srsDimension="3"><gmlcov:positions>
        60.1 25.0 1786887061
        NaN 25.0 1786887062
        60.2 25.1 1786887063
        </gmlcov:positions></gmlcov:SimpleMultiPoint>
        <gml:doubleOrNilReasonTupleList>
        1 -12.5 NaN
        0 3 1
        0 NaN 2
        </gml:doubleOrNilReasonTupleList>
        <swe:DataRecord><swe:field name="cloud_indicator"/><swe:field name="peak_current"/><swe:field name="multiplicity"/></swe:DataRecord>
        </wfs:member></wfs:FeatureCollection>
        """
        let strokes = try FMILightningParser.parse(Data(xml.utf8))
        #expect(strokes.count == 2)
        #expect(strokes[0].isCloudToGround == false && strokes[0].peakCurrent == -12.5 && strokes[0].multiplicity == nil)
        #expect(strokes[0].locationAccuracyKm == nil)
        #expect(strokes[1].isCloudToGround && strokes[1].peakCurrent == nil && strokes[1].multiplicity == 2)
    }

    /// Regression: a multiplicity of 1e20 from the service trapped in `Int(_:)`; out-of-range values are missing.
    @Test func outOfRangeMultiplicityIsMissing() throws {
        let xml = """
        <wfs:FeatureCollection xmlns:wfs="http://www.opengis.net/wfs/2.0" xmlns:gml="http://www.opengis.net/gml/3.2"
          xmlns:gmlcov="http://www.opengis.net/gmlcov/1.0" xmlns:swe="http://www.opengis.net/swe/2.0"><wfs:member>
        <gmlcov:SimpleMultiPoint srsDimension="3"><gmlcov:positions>60.0 25.0 1765000000 60.1 25.0 1765000001 60.2 25.0 1765000002</gmlcov:positions></gmlcov:SimpleMultiPoint>
        <gml:doubleOrNilReasonTupleList>1e20 -12.0 0 1.0 -3 5 1 1.0 4 7 0 1.0</gml:doubleOrNilReasonTupleList>
        <swe:field name="multiplicity"/><swe:field name="peak_current"/><swe:field name="cloud_indicator"/><swe:field name="ellipse_major"/>
        </wfs:member></wfs:FeatureCollection>
        """
        let strokes = try FMILightningParser.parse(Data(xml.utf8))
        #expect(strokes.map(\.multiplicity) == [nil, nil, 4])
        #expect(strokes[0].peakCurrent == -12 && strokes[0].isCloudToGround)
    }

    @Test func mismatchedBlocksThrow() {
        let xml = """
        <wfs:FeatureCollection xmlns:wfs="http://www.opengis.net/wfs/2.0" xmlns:gml="http://www.opengis.net/gml/3.2"
          xmlns:gmlcov="http://www.opengis.net/gmlcov/1.0" xmlns:swe="http://www.opengis.net/swe/2.0"><wfs:member>
        <gmlcov:positions>60.1 25.0 1786887061 60.2 25.1 1786887063</gmlcov:positions>
        <gml:doubleOrNilReasonTupleList>1 2 0 1</gml:doubleOrNilReasonTupleList>
        <swe:field name="multiplicity"/><swe:field name="peak_current"/><swe:field name="cloud_indicator"/>
        </wfs:member></wfs:FeatureCollection>
        """
        #expect(throws: RadarDataError.self) { try FMILightningParser.parse(Data(xml.utf8)) }
        #expect(throws: RadarDataError.self) { try FMILightningParser.parse(Data("<html>busy</html>".utf8)) }
    }

    @Test func compactCacheRecordRoundTrips() throws {
        let strokes = [
            LightningStroke(time: utcDate(2026, 8, 16, 13, 40, 7), latitude: 61.4, longitude: 23.5, peakCurrent: -14.2,
                            multiplicity: 3, isCloudToGround: true, locationAccuracyKm: 0.4),
            LightningStroke(time: utcDate(2026, 8, 16, 13, 40, 8), latitude: 61.41, longitude: 23.51, peakCurrent: nil,
                            multiplicity: nil, isCloudToGround: false, locationAccuracyKm: nil),
        ]
        let data = try JSONEncoder().encode(strokes.map(CachedStroke.init))
        #expect(try JSONDecoder().decode([CachedStroke].self, from: data).map(\.stroke) == strokes)
    }
}

@Suite struct LightningSummaryTests {
    static func trombiStrokes() throws -> [LightningStroke] {
        try FMILightningParser.parse(try DataFixtures.data("lightning/fmi_wfs_trombi_12km.xml"))
    }

    /// The report's timeline: first strokes in the 13:15 bin, peak 81 strokes (14 CG) in the 13:40 bin.
    @Test func reproducesTheTrombiTimeline() throws {
        let summary = LightningSummary.compute(try Self.trombiStrokes(), area: TrombiCase.area, interval: TrombiCase.interval)
        #expect(summary.bins.count == 36)
        #expect(summary.bins.first?.start == utcDate(2026, 8, 16, 12, 30))
        #expect(summary.bins.last?.end == utcDate(2026, 8, 16, 15, 30))
        #expect(summary.firstActiveBin?.start == utcDate(2026, 8, 16, 13, 15))
        #expect(summary.firstStrokeTime == utcDate(2026, 8, 16, 13, 18, 10))
        let peak = try #require(summary.peakBin)
        #expect(peak.start == utcDate(2026, 8, 16, 13, 40))
        #expect(peak.counts.total == 81 && peak.counts.cloudToGround == 14 && peak.counts.intraCloud == 67)
        #expect(summary.totals.total == 529)
        let series = summary.bins.map(\.counts.total)
        #expect(Array(series[9...14]) == [4, 39, 40, 23, 67, 81])
    }

    @Test func binsAreHalfOpenAndAligned() {
        let t0 = utcDate(2026, 8, 16, 13, 0)
        func stroke(_ seconds: TimeInterval, cg: Bool = false, kA: Double? = 5) -> LightningStroke {
            LightningStroke(time: t0.addingTimeInterval(seconds), latitude: 61, longitude: 23, peakCurrent: kA, isCloudToGround: cg)
        }
        let strokes = [stroke(-1), stroke(0, cg: true, kA: -30), stroke(299), stroke(300), stroke(899), stroke(900)]
        let area = LatLonArea.box(LatLonBox(south: 60, west: 22, north: 62, east: 24))
        // 13:02–13:15: bins start 13:00 (aligned), strokes before 13:02 and at/after 13:15 are not counted.
        let summary = LightningSummary.compute(strokes, area: area,
                                               interval: DateInterval(start: t0.addingTimeInterval(120), end: t0.addingTimeInterval(900)))
        #expect(summary.bins.map(\.start) == [t0, t0.addingTimeInterval(300), t0.addingTimeInterval(600)])
        #expect(summary.bins.map(\.counts.total) == [1, 1, 1])
        let full = LightningSummary.compute(strokes, area: area, interval: DateInterval(start: t0, end: t0.addingTimeInterval(900)))
        #expect(full.bins.map(\.counts.total) == [2, 1, 1])
        #expect(full.bins[0].counts.cloudToGround == 1 && full.bins[0].counts.maxAbsPeakCurrent == 30)
        #expect(full.peakBin?.start == t0)
        let empty = LightningSummary.compute([], area: area, interval: DateInterval(start: t0, end: t0.addingTimeInterval(600)))
        #expect(empty.peakBin == nil && empty.firstActiveBin == nil && empty.totals.maxAbsPeakCurrent == nil)
    }

    @Test func indexQueriesMatchBruteForce() throws {
        let strokes = try Self.trombiStrokes()
        let data = LightningData(sourceID: "fmi", attribution: "x", box: LatLonBox(centre: TrombiCase.point, radiusKm: 12),
                                 interval: TrombiCase.interval, coverage: .covered, strokes: strokes.reversed())
        #expect(data.strokes.count == 529)
        #expect(zip(data.strokes, data.strokes.dropFirst()).allSatisfy { $0.time <= $1.time })
        let view = LatLonBox(south: 61.3, west: 23.3, north: 61.42, east: 23.5)
        let t = utcDate(2026, 8, 16, 13, 40)
        let fast = data.strokes(around: t, minutes: 5, in: view)
        let slow = strokes.filter { $0.time >= t.addingTimeInterval(-300) && $0.time < t.addingTimeInterval(300) && view.contains(latitude: $0.latitude, longitude: $0.longitude) }
        #expect(fast.count == slow.count && fast.count > 0)
        #expect(Set(fast) == Set(slow))
        #expect(data.strokes(from: t, to: t).isEmpty)
        let counts = data.counts(in: TrombiCase.area, from: t, to: t.addingTimeInterval(300))
        #expect(counts.total == 81 && counts.cloudToGround == 14)
    }

    @Test func polygonAndCircleAreas() {
        let square = LatLonArea.polygon([LatLon(latitude: 61, longitude: 23), LatLon(latitude: 61, longitude: 24),
                                         LatLon(latitude: 62, longitude: 24), LatLon(latitude: 62, longitude: 23)])
        #expect(square.contains(latitude: 61.5, longitude: 23.5))
        #expect(!square.contains(latitude: 62.5, longitude: 23.5))
        #expect(square.boundingBox == LatLonBox(south: 61, west: 23, north: 62, east: 24))
        let circle = LatLonArea.circle(centre: TrombiCase.point, radiusKm: 12)
        let box = circle.boundingBox
        #expect(abs(box.north - TrombiCase.point.latitude - 12 / 111.195) < 0.001)
        #expect(circle.contains(latitude: 61.365, longitude: 23.41 + 11.9 / 53.37))
        #expect(!circle.contains(latitude: 61.365, longitude: 23.41 + 12.1 / 53.37))
        #expect(!LatLonArea.circle(centre: TrombiCase.point, radiusKm: 0).isValid)
        #expect(!LatLonArea.polygon([TrombiCase.point]).isValid)
    }

    @Test func trackRatesAndJump() throws {
        let strokes = try Self.trombiStrokes()
        let data = LightningData(sourceID: "fmi", attribution: "x", box: TrombiCase.area.boundingBox,
                                 interval: TrombiCase.interval, coverage: .covered, strokes: strokes)
        let track = stride(from: 0, to: 12, by: 1).map {
            LightningTrackPoint(time: utcDate(2026, 8, 16, 13, 0).addingTimeInterval(Double($0) * 300), area: TrombiCase.area)
        }
        let samples = data.rateSamples(track: track)
        #expect(samples.map(\.counts.total) == [0, 0, 0, 4, 39, 40, 23, 67, 81, 49, 41, 53])
        #expect(samples[8].ratePerMinute == 81.0 / 5)

        // Flat, then a step: a jump when the change exceeds 2σ of the earlier changes and the rate is ≥ 10/min.
        let t0 = utcDate(2026, 8, 16, 13, 0)
        let rates: [Double] = [10, 11, 10, 12, 11, 30, 31]
        let synthetic = rates.enumerated().map { i, r in
            LightningRateSample(time: t0.addingTimeInterval(Double(i) * 300), periodMinutes: 5,
                                counts: LightningCounts([LightningStroke](repeating: LightningStroke(time: t0, latitude: 0, longitude: 0,
                                    peakCurrent: nil, isCloudToGround: false), count: Int(r * 5))))
        }
        let points = LightningJump.evaluate(synthetic)
        #expect(points.map(\.isJump) == [false, false, false, false, false, true, false])
        #expect(points[0].rateChange == nil && points[3].sigma == nil && points[4].sigma != nil)
        // Below the activation rate nothing is a jump.
        #expect(LightningJump.evaluate(synthetic, activationRate: 100).allSatisfy { !$0.isJump })
    }
}

@Suite struct LightningGridTests {
    @Test func tilesAndChunks() {
        let box = LatLonBox(centre: TrombiCase.point, radiusKm: 12)
        #expect(TileIndex.covering(box) == [TileIndex(row: 61, column: 11)])
        #expect(TileIndex(row: 61, column: 11).box == LatLonBox(south: 61, west: 22, north: 62, east: 24))
        #expect(TileIndex(row: 61, column: 11).name == "61_22")
        #expect(TileIndex(latitude: -0.5, longitude: -0.1).name == "-1_-2")
        // An edge on a tile boundary does not pull in the next tile.
        #expect(TileIndex.covering(LatLonBox(south: 61, west: 22, north: 62, east: 24)).count == 1)
        #expect(TileIndex.covering(LatLonBox(south: 60.5, west: 21, north: 62.5, east: 25)).count == 9)
        let rect = TileIndex.rectangle([TileIndex(row: 61, column: 11), TileIndex(row: 62, column: 13)])
        #expect(rect.tiles.count == 6 && rect.box == LatLonBox(south: 61, west: 22, north: 63, east: 28))

        let chunks = TimeChunks.covering(TrombiCase.interval, length: 6 * 3600)
        #expect(chunks == [DateInterval(start: utcDate(2026, 8, 16, 12), duration: 6 * 3600)])
        #expect(TimeChunks.covering(DateInterval(start: utcDate(2026, 8, 16, 17), end: utcDate(2026, 8, 17, 0, 0, 1)),
                                    length: 6 * 3600).count == 3)
        #expect(TimeChunks.name(utcDate(2026, 8, 16, 12)) == "2026-08-16T12")
    }

    @Test func coverageVerdicts() {
        let source = FMILightningSource(cacheDirectory: nil)
        #expect(source.coverage(of: LatLonBox(centre: TrombiCase.point, radiusKm: 12)) == .covered)
        if case .partial = source.coverage(of: LatLonBox(south: 55, west: 10, north: 57, east: 12)) {} else {
            Issue.record("Denmark should be partly covered")
        }
        let spain = source.coverage(of: LatLonBox(south: 40, west: -4, north: 41, east: -3))
        #expect(!spain.hasData)
        #expect(spain.note?.contains("no data") == true)
        #expect(LightningSources.best(for: LatLonBox(centre: TrombiCase.point, radiusKm: 50))?.id == "fmi")
        #expect(LightningSources.best(for: LatLonBox(south: 40, west: -4, north: 41, east: -3)) == nil)
        #expect(LightningSources.source(id: "fmi")?.attribution == "Lightning: FMI open data (CC BY 4.0)")
    }
}

@Suite struct FMILightningSourceTests {
    @Test func fetchesOneTileChunkAndCachesIt() async throws {
        let body = try DataFixtures.data("lightning/fmi_wfs_trombi_12km.xml")
        let (source, log, directory) = try mockLightningSource { _ in .body(body) }
        let box = TrombiCase.area.boundingBox
        let data = try await source.strokes(in: box, during: TrombiCase.interval)
        #expect(log.count == 1)
        let request = try #require(log.requests.first)
        #expect(queryItem(request, "storedquery_id") == "fmi::observations::lightning::multipointcoverage")
        #expect(queryItem(request, "bbox") == "22.0000,61.0000,24.0000,62.0000")
        #expect(queryItem(request, "starttime") == "2026-08-16T12:00:00Z")
        #expect(queryItem(request, "endtime") == "2026-08-16T18:00:00Z")
        #expect(queryItem(request, "parameters") == "multiplicity,peak_current,cloud_indicator,ellipse_major")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "RadarView/\(RadarViewVersion.current)")
        #expect(data.coverage == .covered && data.attribution == "Lightning: FMI open data (CC BY 4.0)")

        let summary = LightningSummary.compute(data, area: TrombiCase.area)
        #expect(summary.peakBin?.counts.total == 81 && summary.peakBin?.counts.cloudToGround == 14)
        #expect(summary.firstActiveBin?.start == utcDate(2026, 8, 16, 13, 15))
        #expect(summary.coverage == .covered)

        // Again, and a smaller view inside the same tile: memory.
        _ = try await source.strokes(in: box, during: TrombiCase.interval)
        _ = try await source.strokes(in: LatLonBox(south: 61.3, west: 23.3, north: 61.4, east: 23.5),
                                     during: DateInterval(start: utcDate(2026, 8, 16, 13), end: utcDate(2026, 8, 16, 14)))
        #expect(log.count == 1)
        // A fresh source on the same directory: disk.
        let (second, secondLog, _) = try mockLightningSource(directory: directory) { _ in .text("unexpected", status: 500) }
        let again = try await second.strokes(in: box, during: TrombiCase.interval)
        #expect(secondLog.count == 0 && again.strokes == data.strokes)
        let file = directory.appendingPathComponent("fmi/2026-08-16T12/61_22.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func missingTilesAreFetchedAsOneRectangle() async throws {
        let (source, log, _) = try mockLightningSource { _ in .body((try? DataFixtures.data("lightning/fmi_wfs_empty.xml")) ?? Data()) }
        let interval = DateInterval(start: utcDate(2026, 8, 16, 13), end: utcDate(2026, 8, 16, 14))
        _ = try await source.strokes(in: LatLonBox(south: 61.2, west: 23, north: 61.8, east: 23.5), during: interval)
        let data = try await source.strokes(in: LatLonBox(south: 60.5, west: 21, north: 62.5, east: 25), during: interval)
        #expect(data.strokes.isEmpty)
        #expect(log.count == 2)
        #expect(queryItem(log.requests[1], "bbox") == "20.0000,60.0000,26.0000,63.0000")
    }

    @Test func outsideCoverageIsNoCoverageWithoutARequest() async throws {
        let (source, log, _) = try mockLightningSource { _ in .text("unexpected", status: 500) }
        let data = try await source.strokes(in: LatLonBox(south: 40, west: -4, north: 41, east: -3), during: TrombiCase.interval)
        #expect(log.count == 0 && data.strokes.isEmpty && !data.coverage.hasData)
        let summary = LightningSummary.compute(data)
        #expect(summary.coverage?.hasData == false)
    }

    @Test func serviceErrorsAreReadable() async throws {
        let body = try DataFixtures.data("lightning/fmi_wfs_exception_168h.xml")
        let (source, _, _) = try mockLightningSource { _ in .body(body).with(status: 400) }
        do {
            _ = try await source.strokes(in: TrombiCase.area.boundingBox, during: TrombiCase.interval)
            Issue.record("expected an error")
        } catch {
            let text = error.localizedDescription
            #expect(text.contains("HTTP 400") && text.contains("No more than 168.000000 hours allowed") && !text.contains("URI:"))
        }
        await #expect(throws: ObservationDataError.self) {
            _ = try await source.strokes(in: TrombiCase.area.boundingBox,
                                         during: DateInterval(start: utcDate(2026, 7, 1), end: utcDate(2026, 8, 16)))
        }
    }

    @Test func retriesOverloadOnce() async throws {
        let body = try DataFixtures.data("lightning/fmi_wfs_small.xml")
        let calls = Box(0)
        let (source, log, _) = try mockLightningSource { _ in
            calls.update { $0 += 1; return $0 } == 1 ? .text("busy", status: 503) : .body(body)
        }
        let data = try await source.strokes(in: TrombiCase.area.boundingBox, during: TrombiCase.interval)
        #expect(log.count == 2 && data.strokes.count == 12)
    }

    @Test func recentChunksStayInMemoryOnly() async throws {
        let body = try DataFixtures.data("lightning/fmi_wfs_small.xml")
        let now = utcDate(2026, 8, 16, 14, 0)
        let (source, log, directory) = try mockLightningSource(now: now) { _ in .body(body) }
        // Runs into the next chunk, which has not started yet: one request, ending now.
        let interval = DateInterval(start: utcDate(2026, 8, 16, 13), end: utcDate(2026, 8, 16, 20))
        _ = try await source.strokes(in: TrombiCase.area.boundingBox, during: interval)
        #expect(log.count == 1)
        #expect(queryItem(try #require(log.requests.first), "endtime") == "2026-08-16T14:00:00Z")
        _ = try await source.strokes(in: TrombiCase.area.boundingBox, during: interval)
        #expect(log.count == 1)   // within the live TTL
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("fmi/2026-08-16T12/61_22.json").path))
    }

    @Test(.timeLimit(.minutes(2))) func cancellationStopsTheFetch() async throws {
        let gate = Gate()
        let body = try DataFixtures.data("lightning/fmi_wfs_small.xml")
        let (source, log, _) = try mockLightningSource { _ in
            var response = MockResponse.body(body, chunks: 2)
            response.gate = gate
            response.gateIndex = 1
            return response
        }
        let task = Task { try await source.strokes(in: TrombiCase.area.boundingBox, during: TrombiCase.interval) }
        await gate.held.wait(for: 1)   // the transfer is under way, held after its first half
        #expect(log.count >= 1)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        gate.release()
    }
}

/// Regression: an expired live entry left its key in the eviction order; the refetched entry was appended again, so
/// the order held the key twice (overstating the count) and evicted the fresh entry at the old position.
@Suite struct TileChunkCacheEvictionTests {
    private struct Point: Codable, Sendable {
        var latitude: Double
        var longitude: Double
    }

    @Test func expiredEntriesLeaveTheEvictionOrder() async throws {
        let cache = TileChunkCache<Point>(directory: nil, chunkLength: 3600, finalAge: 3600, liveTTL: 60, maxMemoryEntries: 16) {
            TileIndex(latitude: $0.latitude, longitude: $0.longitude)
        }
        let fetches = Mutex(0)
        let fetch: @Sendable (LatLonBox, DateInterval) async throws -> [Point] = { box, _ in
            fetches.withLock { $0 += 1 }
            return [Point(latitude: (box.south + box.north) / 2, longitude: (box.west + box.east) / 2)]
        }
        let now = utcDate(2026, 12, 9, 12, 0)
        let live = DateInterval(start: now.addingTimeInterval(-600), end: now)
        let box = LatLonBox(south: 60.2, west: 24.2, north: 60.8, east: 25.8)   // one tile
        _ = try await cache.items(box: box, interval: live, variant: "v", now: now, fetch: fetch)
        let perLookup = await cache.memoryCounts.entries                     // one entry per time chunk
        // Three expiries and refetches of the same live tile.
        for k in 1...3 {
            _ = try await cache.items(box: box, interval: live, variant: "v", now: now.addingTimeInterval(Double(k) * 61), fetch: fetch)
        }
        #expect(fetches.withLock { $0 } == 4 * perLookup)
        let counts = await cache.memoryCounts
        #expect(counts.entries == perLookup && counts.order == counts.entries)
        // Fill the rest of the memory with other tiles: the live tile, refetched last, stays.
        let later = now.addingTimeInterval(3 * 61 + 1)
        for t in 0..<(16 / perLookup - 1) {
            let other = LatLonBox(south: 40.2 + Double(t), west: 10.2, north: 40.8 + Double(t), east: 11.8)
            _ = try await cache.items(box: other, interval: live, variant: "v", now: later, fetch: fetch)
        }
        let before = fetches.withLock { $0 }
        _ = try await cache.items(box: box, interval: live, variant: "v", now: later, fetch: fetch)
        #expect(fetches.withLock { $0 } == before, "the fresh entry was evicted")
    }
}
