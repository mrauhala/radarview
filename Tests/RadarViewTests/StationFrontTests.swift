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

    @Test func theOverlayDrawsTheFrontAtTheViewsTime() async throws {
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
}
