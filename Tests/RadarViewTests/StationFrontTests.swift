import Foundation
import RadarCore
import RadarModel
import RadarRender
import Testing
@testable import RadarData
@testable import RadarView

/// The wind-shift front of the station overlay: its drawing, and the model drawing it with the overlay.
@MainActor struct StationFrontTests {
    static func distance(_ a: GeoPoint, _ b: GeoPoint) -> Double { Sphere.distanceAndBearing(from: a, to: b).distance }
    static let t0 = Date(timeIntervalSince1970: 1_692_885_600)   // 2023-08-24 14:00Z

    static func front() -> BoundaryFront {
        BoundaryFront(centre: LatLon(latitude: 60.2, longitude: 24.9), time: t0, motionToward: 160, motionFrom: 340, speed: 5,
                      residualRMS: 240, stations: 6, excluded: [], first: t0.addingTimeInterval(-3600),
                      last: t0.addingTimeInterval(3000), halfLength: 20_000, reliability: .moderate, reasons: [])
    }

    @Test func lineArrowAndLabelAtTheShownTime() throws {
        let front = Self.front()
        // 30 min after the centre passage the line is 9 km on (5 m/s toward 160°).
        let time = Self.t0.addingTimeInterval(1800)
        let drawn = StationFrontDrawing.annotations(front, at: time)
        #expect(drawn.count == 4)
        let line = try #require(drawn.first)
        let centre = Sphere.destination(from: GeoPoint(latitude: 60.2, longitude: 24.9), bearing: 160, distance: 9000)
        let middle = line.points[line.points.count / 2]
        #expect(Self.distance(middle, centre) < 50)
        // The line is across the motion and 2 × (half-length + 10 km) long.
        #expect(abs(Self.distance(line.points.first!, line.points.last!) - 60_000) < 100)
        let ends = Self.distance(line.points.first!, centre) - Self.distance(line.points.last!, centre)
        #expect(abs(ends) < 100)
        // The arrow: from the centre toward 160°, 30 min of motion long (9 km).
        let shaft = drawn[1].points
        #expect(Self.distance(shaft[0], centre) < 50 && abs(Self.distance(shaft[0], shaft[1]) - 9000) < 50)
        #expect(abs(Sphere.distanceAndBearing(from: shaft[0], to: shaft[1]).bearing - 160) < 0.5)
        #expect(drawn[2].points.count == 3 && Self.distance(drawn[2].points[1], shaft[1]) < 1)
        #expect(drawn[3].label == ["wind shift 13:00–14:50Z, from 340° at 5.0 m/s, 6 stations, moderate"])
        #expect(drawn[3].width == 0)
        // The label hangs below the arrow's tip (the front moves south): beside the line, not across it.
        #expect(drawn[3].labelPoint.map { Self.distance($0, shaft[1]) < 1 } == true && !drawn[3].labelAbove)
        #expect(drawn[3].labelCandidates.count == 4 && drawn[3].labelPanel)
        // Within 30 min of the first and last passage; nothing beyond.
        #expect(!StationFrontDrawing.annotations(front, at: front.last.addingTimeInterval(1700)).isEmpty)
        #expect(StationFrontDrawing.annotations(front, at: front.last.addingTimeInterval(1900)).isEmpty)
        #expect(StationFrontDrawing.annotations(front, at: front.first.addingTimeInterval(-1900)).isEmpty)
    }

    /// Nine stations round the radar with a wind shift passing them toward 160° at 5 m/s, over the radar at `time`.
    static func data(around site: RadarSite, time: Date) -> SurfaceObsData {
        let centre = LatLon(latitude: site.latitude, longitude: site.longitude)
        var series: [SurfaceObsSeries] = []
        for (n, (east, north)) in [(-25.0, -25.0), (0, -25), (25, -25), (-25, 0), (0, 0), (25, 0), (-25, 25), (0, 25), (25, 25)].enumerated() {
            let p = centre.destination(azimuth: 90, distance: east * 1000).destination(azimuth: 0, distance: north * 1000)
            let (d, az) = centre.distanceAndAzimuth(to: p)
            let passes = time.addingTimeInterval(d * cos((az - 160) * .pi / 180) / 5)
            let times = (-18...18).map { time.addingTimeInterval(Double($0) * 600) }
            func values(_ before: Double, _ after: Double) -> [Double?] { times.map { $0 >= passes ? after : before } }
            series.append(SurfaceObsSeries(
                station: SurfaceObsStation(id: "S\(n)", name: "Station \(n)", latitude: p.latitude, longitude: p.longitude), times: times,
                values: [.windDirection: values(220, 320), .windSpeed: values(5, 4), .temperature: values(18, 16), .dewPoint: values(13, 11)]))
        }
        let box = LatLonBox(centre: centre, radiusKm: 300)
        return SurfaceObsData(sourceID: "fake", attribution: "Observations: fake (test)", area: .box(box),
                              interval: DateInterval(start: time.addingTimeInterval(-3 * 3600), end: time.addingTimeInterval(3 * 3600)),
                              resolution: .native, parameters: StationPlanner.parameters, series: series, coverage: .covered, notes: [])
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func theOverlayDrawsTheFrontAtTheViewsTime() async throws {
        let setup = StationOverlayModelTests()
        guard let model = try await setup.model() else { return }
        _ = model.makeScene()
        let time = try #require(model.derived.first?.dataTime ?? model.current?.time)
        let site = try #require(model.current?.volume.site)
        model.stations.source = StationOverlayModelTests.FakeSource()
        model.stations.shown = true
        model.installStations(Self.data(around: site, time: time), request: try #require(model.stationRequest()), fetchedAt: Date())
        let front = try #require(model.stationFront)
        #expect(front.stations == 9 && abs(front.motionFrom - 340) < 10 && abs(front.speed - 5) < 1)
        let annotations = try #require(model.makeScene().viewports.first?.annotations)
        let label = try #require(annotations.first { $0.label == [front.summary] })
        #expect(label.color == StationFrontDrawing.color)
        // The line passes over the radar at the volume's time (the passages are at whole 10-min steps: within a step).
        let line = try #require(annotations.first { $0.color == StationFrontDrawing.color && $0.points.count == 9 })
        let middle = line.points[4]
        #expect(Self.distance(middle, GeoPoint(latitude: site.latitude, longitude: site.longitude)) < 3000)
        // Three of the stations: a fit, but of low reliability (nothing checks it), so nothing is drawn.
        var three = Self.data(around: site, time: time)
        three.series = [three.series[0], three.series[4], three.series[8]].map { s in
            var s = s
            // Off the diagonal, so the three are not in a line.
            if s.station.id == "S4" { s.station.longitude += 0.2 }
            return s
        }
        #expect(three.boundaries(window: three.interval).front?.reliability == .low)
        model.installStations(three, request: try #require(model.stationRequest()), fetchedAt: Date())
        #expect(model.stationFront == nil)
        #expect(model.makeScene().viewports.first?.annotations.contains { $0.color == StationFrontDrawing.color } == false)
        model.installStations(Self.data(around: site, time: time), request: try #require(model.stationRequest()), fetchedAt: Date())
        #expect(model.stationFront != nil)
        // Off with the overlay.
        model.toggleStations()
        #expect(model.makeScene().viewports.first?.annotations.contains { $0.color == StationFrontDrawing.color } == false)
    }

    /// The Helsinki stations of 2023-08-24 (the FMI fixture of RadarDataTests) as the overlay would fetch them for
    /// `request` (every sample in its span, the overlay's parameters).
    static func helsinki(_ request: LightningRequest) throws -> SurfaceObsData {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/obs")
        let names: [String: SurfaceObsParameter] = ["wd_pt10m_avg": .windDirection, "ws_pt10m_avg": .windSpeed, "wg_pt10m_max": .windGust,
                                                    "ta_pt1m_avg": .temperature, "td_pt1m_avg": .dewPoint]
        let raw = try FMICoverageJSON.series(Data(contentsOf: fixtures.appendingPathComponent("fmi_edr_area_helsinki_2023-08-24.json")),
                                             parameters: names)
        let stations = try FMIObsMetadata.parseLocations(Data(contentsOf: fixtures.appendingPathComponent("fmi_edr_locations_helsinki.json")))
        let series = FMISurfaceObsSource.finish(raw, area: .box(request.box), interval: request.interval, resolution: .native, stations: stations)
        return SurfaceObsData(sourceID: "fmi", attribution: "test", area: .box(request.box), interval: request.interval, resolution: .native,
                              parameters: StationPlanner.parameters, series: series, coverage: .covered, notes: [])
    }

    /// One volume loaded (Vihti, 14:00Z on 2023-08-24): the fetch reaches from an hour before it to half an hour
    /// after, so the boundary passing Helsinki then is found from that fetch alone: Malmi at 13:30, Kumpula and
    /// Tapiola at 14:00. The old ±20 min fetch (the tolerance and the lightning margin) left the detector at most
    /// 20 min before a turn and found only one of them.
    @Test func aSingleVolumeFetchesEnoughForTheWindShift() throws {
        let vihti = [(centre: LatLon(latitude: 60.5561, longitude: 24.4955), radiusKm: 250.0)]
        let request = try #require(StationPlanner.request(sites: vihti, times: [Self.t0], minutes: 10))
        #expect(request.interval == DateInterval(start: Self.t0.addingTimeInterval(-3600), end: Self.t0.addingTimeInterval(1800)))
        #expect(request.box == LightningPlanner.request(sites: vihti, times: [Self.t0], minutes: 10)?.box)
        // A wider tolerance widens it further; several volumes: from the first to the last.
        let wide = try #require(StationPlanner.request(sites: vihti, times: [Self.t0, Self.t0.addingTimeInterval(1200)], minutes: 30))
        #expect(wide.interval == DateInterval(start: Self.t0.addingTimeInterval(-3600), end: Self.t0.addingTimeInterval(1200 + 2400)))

        let data = try Self.helsinki(request)
        #expect(data.series.count == 10)
        let analysis = data.boundaries(window: data.interval)   // as `stationFront` asks
        print("[station window] 13:00–14:30Z: " + analysis.passages.map {
            "\($0.station.name ?? $0.station.id) \(Presentation.utcTime($0.time)) \($0.reliability)"
        }.joined(separator: ", ") + " · front: " + (analysis.front.map { "\($0.summary)" } ?? "none"))
        for station in ["Helsinki Kumpula", "Espoo Tapiola"] {
            let p = try #require(analysis.passages.first { $0.station.name == station }, "\(station) not found")
            #expect(abs(p.time.timeIntervalSince(Self.t0)) <= 600 && p.isSupported && abs(p.turn) >= 40)
        }
        let old = try #require(LightningPlanner.request(sites: vihti, times: [Self.t0], minutes: 10))
        let before = try Self.helsinki(old).boundaries(window: old.interval)
        print("[station window] 13:40–14:20Z: " + before.passages.map { "\($0.station.name ?? $0.station.id) \(Presentation.utcTime($0.time))" }
            .joined(separator: ", ") + " · front: " + (before.front.map(\.summary) ?? "none"))
        #expect(before.passages.count < analysis.passages.count)
        // Those three make no front; volumes loaded from 12:30 to 15:30 (fetched 11:30–16:00) do.
        let span = try #require(StationPlanner.request(sites: vihti, times: [Self.t0.addingTimeInterval(-5400), Self.t0.addingTimeInterval(5400)],
                                                       minutes: 10))
        let long = try Self.helsinki(span).boundaries(window: span.interval)
        print("[station window] 11:30–16:00Z: front " + (long.front.map(\.summary) ?? "none"))
        #expect(analysis.front == nil && (long.front?.reliability ?? .low) >= .moderate)
    }
}
