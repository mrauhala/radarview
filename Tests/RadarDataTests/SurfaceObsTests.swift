import Foundation
import RadarCore
import Testing
@testable import RadarData

/// The trombi case's stations: Tampere-Pirkkala airport, Tampere Härmälä and Tampere Siilinkari.
enum TrombiStations {
    static let box = LatLonBox(south: 61.38, west: 23.5, north: 61.55, east: 23.85)
    static let interval = DateInterval(start: utcDate(2026, 8, 16, 13), end: utcDate(2026, 8, 16, 15, 30))
}

/// Serves the EDR fixtures by path; `area` overrides the area response.
private func edrHandler(collection: Data? = nil, area: (@Sendable (URLRequest) -> MockResponse)? = nil) throws -> MockURLProtocol.Handler {
    let collectionBody = try collection ?? DataFixtures.data("obs/fmi_edr_collection_opendata_trimmed.json")
    let locations = try DataFixtures.data("obs/fmi_edr_locations_trimmed.json")
    let areaBody = try DataFixtures.data("obs/fmi_edr_area_trombi.json")
    return { request in
        switch request.url?.path ?? "" {
        case "/edr/collections/opendata": return .body(collectionBody)
        case "/edr/collections/opendata/locations": return .body(locations)
        case "/edr/collections/opendata/area": return area?(request) ?? .body(areaBody)
        default: return .text("not found", status: 404)
        }
    }
}

private func mockObsSource(now: Date = utcDate(2026, 12, 9), _ handler: @escaping MockURLProtocol.Handler) throws
    -> (FMISurfaceObsSource, RequestLog, URL) {
    let (host, log) = MockURLProtocol.register(handler)
    let directory = try temporaryDirectory()
    let source = FMISurfaceObsSource(session: MockURLProtocol.session(), baseURL: "https://\(host)/edr",
                                     cache: FMISurfaceObsSource.makeCache(directory: directory),
                                     metadata: FMIObsMetadata(directory: directory), now: { now }, retryDelays: [.zero])
    return (source, log, directory)
}

private func areaRequests(_ log: RequestLog) -> [URLRequest] {
    log.requests.filter { $0.url?.path.hasSuffix("/area") == true }
}

@Suite struct SurfaceObsParsingTests {
    static let names: [String: SurfaceObsParameter] = ["wg_pt10m_max": .windGust, "wd_pt10m_avg": .windDirection,
                                                       "ws_pt10m_avg": .windSpeed, "ta_pt1m_avg": .temperature]

    @Test func readsPointSeriesAndDropsEmptySteps() throws {
        let series = try FMICoverageJSON.series(try DataFixtures.data("obs/fmi_edr_area_trombi.json"), parameters: Self.names)
        #expect(series.count == 3)
        let pirkkala = try #require(series.first { $0.station.id == "61.4194,23.6226" })
        #expect(pirkkala.times.count == 16)   // 10-minute station inside a 1-minute axis
        #expect(pirkkala.maximum(.windGust)?.value == 12.6)
        #expect(pirkkala.maximum(.windGust)?.time == utcDate(2026, 8, 16, 14, 20))
        let siilinkari = try #require(series.first { $0.station.id == "61.5176,23.7539" })
        #expect(siilinkari.times.count == 151)
        #expect(siilinkari.maximum(.windGust)?.time == utcDate(2026, 8, 16, 14, 46))
        let harmala = try #require(series.first { $0.station.id == "61.4656,23.7468" })
        #expect(harmala.samples(.windGust).isEmpty && harmala.samples(.temperature).count == 16)
    }

    @Test func rejectsNonCoverageJSON() {
        #expect(throws: RadarDataError.self) { try FMICoverageJSON.series(Data("<html/>".utf8), parameters: Self.names) }
    }

    @Test func metadataAndErrorText() throws {
        let names = try FMIObsMetadata.parseParameterNames(try DataFixtures.data("obs/fmi_edr_collection_opendata_trimmed.json"))
        #expect(names.contains("wg_pt10m_max") && !names.contains("pr_pt10m_acc"))
        let stations = try FMIObsMetadata.parseLocations(try DataFixtures.data("obs/fmi_edr_locations_trimmed.json"))
        #expect(stations["61.4194,23.6226"] == FMIObsMetadata.Station(id: "101118", name: "Tampere-Pirkkala lentoasema"))
        let detail = FMIOpenData.errorText(try DataFixtures.data("obs/fmi_edr_400_unknown_parameter.json"))
        #expect(detail.hasPrefix("Unknown parameter-name value(s) 'pr_pt10m_acc'"))
        #expect(FMISurfaceObsSource.quotedNames(detail) == ["pr_pt10m_acc", "opendata"])
    }

    @Test func appendSkipsRepeatedTimes() {
        let station = SurfaceObsStation(id: "1", name: nil, latitude: 61, longitude: 23)
        let t = utcDate(2026, 8, 16, 12)
        var a = SurfaceObsSeries(station: station, times: [t, t.addingTimeInterval(600)], values: [.windGust: [1, 2]])
        a.append(SurfaceObsSeries(station: station, times: [t.addingTimeInterval(600), t.addingTimeInterval(1200)],
                                  values: [.windGust: [2, 3], .temperature: [nil, 15]]))
        #expect(a.times.count == 3 && a.values[.windGust] == [1, 2, 3] && a.values[.temperature] == [nil, nil, 15])
    }

    /// The window's total from 10-min mean intensities (mm/h): the steps ending inside it, each × 1/6 h; a missing
    /// step is counted as missing, not as dry.
    @Test func precipitationTotalOverTheWindow() throws {
        let station = SurfaceObsStation(id: "100968", name: "Helsinki-Vantaa", latitude: 60.33, longitude: 24.96)
        let t = utcDate(2023, 8, 24, 13)
        // 13:00 … 14:00; 13:00 ends before the window (12:50–13:00), 13:30 is missing.
        let times = (0...6).map { t.addingTimeInterval(Double($0) * 600) }
        let series = SurfaceObsSeries(station: station, times: times, values: [.precipitationIntensity: [60, 6, 12, nil, 30, 0, 18]])
        let total = try #require(series.precipitationTotal(during: DateInterval(start: t, end: t.addingTimeInterval(3600))))
        #expect(abs(total.millimetres - (6 + 12 + 30 + 0 + 18) / 6.0) < 1e-9)
        #expect(total.steps == 6 && total.missing == 1)
        #expect(SurfaceObsSeries(station: station, times: times, values: [.windGust: Array(repeating: 1, count: 7)])
            .precipitationTotal(during: DateInterval(start: t, end: t.addingTimeInterval(3600))) == nil)
    }
}

@Suite struct FMISurfaceObsSourceTests {
    @Test func fetchesNamesAndCachesStations() async throws {
        let (source, log, directory) = try mockObsSource(try edrHandler())
        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval)
        #expect(data.attribution == "Observations: FMI open data (CC BY 4.0)")
        #expect(data.coverage == .covered && data.parameters == SurfaceObsParameter.standard)
        #expect(data.series.map(\.station.id) == ["101118", "101311", "61.4656,23.7468"])
        #expect(data.series(station: "pirkkala")?.station.name == "Tampere-Pirkkala lentoasema")
        #expect(data.series(station: "101311")?.station.name == "Tampere Siilinkari")

        let request = try #require(areaRequests(log).first)
        #expect(queryItem(request, "coords") == "POLYGON((22.0000 61.0000,24.0000 61.0000,24.0000 62.0000,22.0000 62.0000,22.0000 61.0000))")
        #expect(queryItem(request, "datetime") == "2026-08-16T12:00:00Z/2026-08-16T18:00:00Z")
        #expect(queryItem(request, "parameter-name") == "ta_pt1m_avg,wd_pt10m_avg,wg_pt10m_max,ws_pt10m_avg")
        #expect(queryItem(request, "f") == "CoverageJSON")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "RadarView/\(RadarViewVersion.current)")

        // The report's gusts, on 10-minute observations.
        let pirkkala = try #require(data.series(station: "101118")?.maximum(.windGust))
        #expect(pirkkala.value == 12.6 && pirkkala.time == utcDate(2026, 8, 16, 14, 20))
        let siilinkari = try #require(data.series(station: "101311")?.maximum(.windGust))
        #expect(siilinkari.value == 14.5 && siilinkari.time == utcDate(2026, 8, 16, 14, 50))
        #expect(data.series.allSatisfy { $0.times.allSatisfy { Int($0.timeIntervalSince1970) % 600 == 0 } })

        // Native steps from the cache: no new area request; Siilinkari's rolling maximum first reaches 14.5 at 14:46.
        let native = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval,
                                                   resolution: .native)
        #expect(native.series(station: "101311")?.maximum(.windGust)?.time == utcDate(2026, 8, 16, 14, 46))
        #expect(areaRequests(log).count == 1)
        #expect(log.requests.filter { $0.url?.path.hasSuffix("/opendata") == true }.count == 1)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(
            "fmi/ta_pt1m_avg.wd_pt10m_avg.wg_pt10m_max.ws_pt10m_avg/2026-08-16T12/61_22.json").path))
    }

    @Test func detectsTheGustFronts() async throws {
        let (source, _, _) = try mockObsSource(try edrHandler())
        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval)
        let fronts = data.gustFronts()
        #expect(fronts.map(\.station.id) == ["101118", "101311"])
        let pirkkala = try #require(fronts.first)
        #expect(pirkkala.time == utcDate(2026, 8, 16, 14, 20) && pirkkala.maxGust == 12.6)
        #expect((pirkkala.temperatureDrop ?? 0) > 5 && (pirkkala.directionShift ?? 0) > 30)
        #expect(pirkkala.evidence.contains { $0.hasPrefix("temperature fell") })
        let siilinkari = try #require(fronts.last)
        #expect(siilinkari.time == utcDate(2026, 8, 16, 14, 50) && (siilinkari.temperatureDrop ?? 0) > 4)
        // Härmälä has no wind: no verdict.
        #expect(data.series(station: "61.4656,23.7468").flatMap { GustFrontDetector.detect($0) } == nil)
    }

    @Test func circleKeepsOnlyStationsInside() async throws {
        let (source, _, _) = try mockObsSource(try edrHandler())
        let data = try await source.observations(in: .circle(centre: LatLon(latitude: 61.42, longitude: 23.62), radiusKm: 5),
                                                 during: TrombiStations.interval, parameters: [.windGust])
        #expect(data.series.map(\.station.id) == ["101118"])
        #expect(data.parameters == [.windGust])
    }

    @Test func unknownNamesAreLeftOutBeforeAsking() async throws {
        let collection = """
        {"id":"opendata","parameter_names":{"wg_pt10m_max":{},"wd_pt10m_avg":{},"ws_pt10m_avg":{},"ta_pt1m_avg":{}}}
        """
        let (source, log, _) = try mockObsSource(try edrHandler(collection: Data(collection.utf8)))
        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval,
                                                 parameters: [.windGust, .dewPoint])
        #expect(data.parameters == [.windGust])
        #expect(data.notes.contains { $0.contains("dew_point") })
        #expect(queryItem(try #require(areaRequests(log).first), "parameter-name") == "wg_pt10m_max")
        #expect(try await source.supportedParameters() == [.windGust, .windSpeed, .windDirection, .temperature])
    }

    @Test func aRejectedNameIsDroppedAndRetried() async throws {
        let areaBody = try DataFixtures.data("obs/fmi_edr_area_trombi.json")
        let (source, log, _) = try mockObsSource(try edrHandler(area: { request in
            if queryItem(request, "parameter-name")?.contains("td_pt1m_avg") == true {
                return .text("""
                {"title":"An error occurred","status":400,"detail":"Unknown parameter-name value(s) 'td_pt1m_avg' for collection 'opendata', see the parameter_names of the collection metadata"}
                """, status: 400)
            }
            return .body(areaBody)
        }))
        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval,
                                                 parameters: [.windGust, .dewPoint])
        #expect(areaRequests(log).count == 2)
        #expect(data.parameters == [.windGust] && data.series.count == 2)
        #expect(data.notes.contains { $0.contains("rejected td_pt1m_avg") })
    }

    @Test func noStationsAndNoCoverage() async throws {
        let (source, log, _) = try mockObsSource(try edrHandler(area: { _ in MockResponse().with(status: 204) }))
        let empty = try await source.observations(in: .box(LatLonBox(south: 61.1, west: 22.1, north: 61.2, east: 22.2)),
                                                  during: TrombiStations.interval)
        #expect(empty.series.isEmpty && empty.coverage == .covered)
        #expect(areaRequests(log).count == 1)

        let outside = try await source.observations(in: .box(LatLonBox(south: 50, west: 10, north: 51, east: 11)),
                                                    during: TrombiStations.interval)
        #expect(!outside.coverage.hasData && outside.series.isEmpty)
        #expect(areaRequests(log).count == 1)
        #expect(SurfaceObsSources.best(for: LatLonBox(south: 50, west: 10, north: 51, east: 11)) == nil)
        #expect(SurfaceObsSources.source(id: "fmi")?.attribution == "Observations: FMI open data (CC BY 4.0)")
    }

    @Test func worksWithoutMetadataOrStationList() async throws {
        let areaBody = try DataFixtures.data("obs/fmi_edr_area_trombi.json")
        let (source, _, _) = try mockObsSource { request in
            request.url?.path.hasSuffix("/area") == true ? .body(areaBody) : .text("down", status: 500)
        }
        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval)
        #expect(data.series.count == 3)
        #expect(data.series.allSatisfy { $0.station.name == nil })
        #expect(data.notes.contains { $0.contains("parameter list unavailable") })
        #expect(data.notes.contains { $0.contains("station list unavailable") })
    }

    @Test(.timeLimit(.minutes(2))) func cancellationStopsTheFetch() async throws {
        let gate = Gate()
        let areaBody = try DataFixtures.data("obs/fmi_edr_area_trombi.json")
        let (source, log, _) = try mockObsSource(try edrHandler(area: { _ in
            var response = MockResponse.body(areaBody, chunks: 2)
            response.gate = gate
            response.gateIndex = 1
            return response
        }))
        let task = Task { try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval) }
        await gate.held.wait(for: 1)   // the area request is under way, held after its first half
        #expect(areaRequests(log).count == 1)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        gate.release()
    }

    @Test func rejectsBadRequests() async throws {
        let (source, log, _) = try mockObsSource(try edrHandler())
        await #expect(throws: ObservationDataError.self) {
            _ = try await source.observations(in: .circle(centre: LatLon(latitude: 61, longitude: 23), radiusKm: -1),
                                              during: TrombiStations.interval)
        }
        await #expect(throws: ObservationDataError.self) {
            _ = try await source.observations(in: .box(TrombiStations.box),
                                              during: DateInterval(start: utcDate(2026, 1, 1), end: utcDate(2026, 3, 1)))
        }
        #expect(log.count == 0)
    }
}

@Suite struct GustFrontDetectorTests {
    @Test func directionsAndMedians() {
        #expect(GustFrontDetector.turn(from: 350, to: 10) == 20)
        #expect(GustFrontDetector.turn(from: 10, to: 350) == -20)
        #expect(abs((GustFrontDetector.circularMean([350, 10]) ?? -1).truncatingRemainder(dividingBy: 360)) < 1e-9)
        #expect(GustFrontDetector.circularMean([0, 180]) == nil)
        #expect(GustFrontDetector.median([3, 1, 2]) == 2 && GustFrontDetector.median([1, 2, 3, 4]) == 2.5)
    }

    @Test func calmSeriesIsNoPassage() {
        let t0 = utcDate(2026, 8, 16, 12)
        let times = (0..<20).map { t0.addingTimeInterval(Double($0) * 600) }
        let series = SurfaceObsSeries(station: SurfaceObsStation(id: "1", name: nil, latitude: 61, longitude: 23), times: times,
                                      values: [.windGust: times.indices.map { 3 + Double($0 % 3) },
                                               .temperature: times.map { _ in 20 }, .windDirection: times.map { _ in 180 }])
        let verdict = GustFrontDetector.detect(series)
        #expect(verdict?.isPassage == false)
    }
}
