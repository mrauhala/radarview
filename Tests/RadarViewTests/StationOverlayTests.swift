import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The station overlay's time matching, order and legend, free of the model.
struct StationPlannerTests {
    static let t0 = Date(timeIntervalSince1970: 1_786_887_600)   // 2026-08-16 13:40Z

    static func series(_ id: String, lat: Double = 61.4, lon: Double = 23.6, steps: [(minutes: Double, complete: Bool)],
                       wind: Bool = true) -> SurfaceObsSeries {
        let station = SurfaceObsStation(id: id, name: "Station \(id)", latitude: lat, longitude: lon)
        let times = steps.map { t0.addingTimeInterval($0.minutes * 60) }
        func column(_ value: Double, always: Bool) -> [Double?] { steps.map { always || $0.complete ? value : nil } }
        var values: [SurfaceObsParameter: [Double?]] = [.temperature: column(18.4, always: true)]
        if wind {
            values[.windDirection] = column(270, always: false)
            values[.windSpeed] = column(7.7, always: false)
            values[.windGust] = column(12.3, always: false)
            values[.dewPoint] = column(12.1, always: false)
        }
        return SurfaceObsSeries(station: station, times: times, values: values)
    }

    @Test func matchTakesTheLatestStepAtOrBeforeTheTime() {
        // 10-minute steps with everything, 1-minute steps with temperature only.
        let s = Self.series("1", steps: [(-10, true), (-1, false), (0, false), (1, false), (10, true)])
        let at = { (minutes: Double, tolerance: Double) in
            StationPlanner.match(s, at: Self.t0.addingTimeInterval(minutes * 60), minutes: tolerance).map { s.times[$0].timeIntervalSince(Self.t0) / 60 }
        }
        // 13:40 itself: of the steps at or before it a complete one (13:30) wins over the partial 13:39 and 13:40;
        // never the complete 13:50 after it.
        #expect(at(0, 10) == -10)
        // 13:45:01: the latest before it (the partial 13:41), not the complete 13:50; 13:35: the complete 13:30.
        #expect(at(5 + 1 / 60, 10) == 1)
        #expect(at(-5, 10) == -10)
        // Within 3 minutes only partial steps: the latest at or before the time (a step 30 s after it still counts).
        #expect(at(0, 3) == 0)
        #expect(at(0.4, 3) == 0)
        #expect(at(0.6, 3) == 1)
        // Nothing within the tolerance.
        #expect(at(30, 10) == nil)
        #expect(at(-25, 10) == nil)
    }

    @Test func aLaterStepOnlyWhenNothingEarlierIsWithinTheTolerance() {
        // 13:45 between complete 13:40 and 13:50: the earlier; an earlier partial step still beats a later complete one.
        let s = Self.series("1", steps: [(0, true), (10, true)])
        #expect(StationPlanner.match(s, at: Self.t0.addingTimeInterval(300), minutes: 10) == 0)
        let partial = Self.series("1", steps: [(0, false), (10, true)])
        #expect(StationPlanner.match(partial, at: Self.t0.addingTimeInterval(300), minutes: 10) == 0)
        // Nothing earlier within ±10 min: the later steps, the most complete and then the nearest.
        let after = Self.series("1", steps: [(-20, true), (4, false), (6, true), (8, true)])
        #expect(StationPlanner.match(after, at: Self.t0, minutes: 10) == 2)
        #expect(StationPlanner.match(after, at: Self.t0, minutes: 5) == 1)
    }

    @Test func plotsCarryTheirTimeAndOffset() throws {
        let s = Self.series("1", steps: [(-5, true)])
        let plot = StationPlanner.plot(s, index: 0, at: Self.t0)
        #expect(plot.offset == -300 && plot.time == Self.t0.addingTimeInterval(-300))
        #expect(plot.windDirection == 270 && plot.windSpeed == 7.7 && plot.gust == 12.3 && plot.temperature == 18.4 && plot.dewPoint == 12.1)
        // A volume's data time a few seconds past the minute (13:40:03): the 13:40 observation is at the volume time.
        let exact = Self.series("2", steps: [(0, true)])
        #expect(StationPlanner.plot(exact, index: 0, at: Self.t0.addingTimeInterval(3)).offset == 0)
        // Within a minute or two it is at the volume time; beyond, the plot shows its age.
        #expect(StationPlanner.plot(exact, index: 0, at: Self.t0.addingTimeInterval(110)).offset == 0)
        #expect(StationPlanner.plot(exact, index: 0, at: Self.t0.addingTimeInterval(150)).offset == -150)
    }

    @Test func orderIsByStationNotTime() {
        let box = LatLonBox(south: 60, west: 20, north: 63, east: 27)
        let data = SurfaceObsData(sourceID: "test", attribution: "test", area: .box(box),
                                  interval: DateInterval(start: Self.t0.addingTimeInterval(-3600), end: Self.t0.addingTimeInterval(3600)),
                                  resolution: .native, parameters: StationPlanner.parameters,
                                  series: [Self.series("9", steps: [(0, true), (5, true)], wind: false),
                                           Self.series("5", steps: [(0, true), (5, false)]),
                                           Self.series("7", steps: [(-20, true)])],
                                  coverage: .covered, notes: [])
        // Wind stations first (5), then the others (9); 7 has nothing within ±10 min.
        #expect(StationPlanner.plots(data, at: Self.t0, minutes: 10).map(\.id) == ["5", "9"])
        #expect(StationPlanner.plots(data, at: Self.t0.addingTimeInterval(300), minutes: 10).map(\.id) == ["5", "9"])
    }

    @Test func legendStatesTheRuleAndTheUnitsOfWhatIsDrawn() {
        let full = StationPlanner.plot(Self.series("1", steps: [(0, true)]), index: 0, at: Self.t0)
        #expect(StationPlanner.legend(minutes: 10, inView: 12, thinned: true, plots: [full])
                == ["Stations ±10 min: 12 in view (thinned)", "barb m/s (full 5) · G gust m/s · T Td °C"])
        let old = StationPlanner.plot(Self.series("2", steps: [(-5, false)]), index: 0, at: Self.t0)
        #expect(StationPlanner.legend(minutes: 5, inView: 3, thinned: false, plots: [old])
                == ["Stations ±5 min: 3 in view", "T °C · grey: obs − volume time"])
        #expect(StationPlanner.legend(minutes: 5, inView: 0, thinned: false, plots: []) == ["Stations ±5 min: none in view"])
    }
}

/// The overlay in the model: nothing fetched until it is turned on, "no coverage" outside the provider, the plots
/// matched and thinned, the credit and the cursor readout. Drawing tests install their data directly.
@MainActor struct StationOverlayModelTests {
    final class FakeSource: SurfaceObsSource, @unchecked Sendable {
        let id = "fake", name = "Fake stations", attribution = "Observations: fake (test)"
        let servedRegion = LatLonBox(south: 59, west: 18, north: 70.1, east: 33)
        let covered: Bool
        let lock = NSLock()
        var calls = 0
        init(covered: Bool = true) { self.covered = covered }
        func coverage(of box: LatLonBox) -> ObservationCoverage { covered ? .covered : .none("Fake has no stations there") }
        func supportedParameters() async throws -> [SurfaceObsParameter] { SurfaceObsParameter.allCases }
        func observations(in area: LatLonArea, during interval: DateInterval, parameters: [SurfaceObsParameter],
                          resolution: SurfaceObsResolution) async throws -> SurfaceObsData {
            lock.withLock { calls += 1 }
            return SurfaceObsData(sourceID: id, attribution: attribution, area: area, interval: interval, resolution: resolution,
                                  parameters: parameters, series: [], coverage: coverage(of: area.boundingBox), notes: [])
        }
    }

    /// Stations near the radar at `time`: A (wind, 0.1° north), C (1 km east of A), B (temperature only, 5 min old,
    /// 60 km north-east of A), E (20 min old: shown only with a wider tolerance).
    static func data(around site: RadarSite, time: Date) -> SurfaceObsData {
        func series(_ id: String, _ dLat: Double, _ dLon: Double, minutes: [Double], wind: Bool) -> SurfaceObsSeries {
            let station = SurfaceObsStation(id: id, name: "Station \(id)", latitude: site.latitude + dLat, longitude: site.longitude + dLon)
            let times = minutes.map { time.addingTimeInterval($0 * 60) }
            var values: [SurfaceObsParameter: [Double?]] = [.temperature: times.map { _ in 18.4 }, .pressureMSL: times.map { _ in 1006.2 }]
            if wind {
                values[.windDirection] = times.map { _ in 270 }
                values[.windSpeed] = times.map { _ in 7.7 }
                values[.windGust] = times.map { _ in 12.3 }
                values[.dewPoint] = times.map { _ in 12.1 }
                values[.precipitationIntensity] = times.map { _ in 0.4 }
            }
            return SurfaceObsSeries(station: station, times: times, values: values)
        }
        let box = LatLonBox(centre: LatLon(latitude: site.latitude, longitude: site.longitude), radiusKm: 300)
        return SurfaceObsData(sourceID: "fake", attribution: "Observations: fake (test)", area: .box(box),
                              interval: DateInterval(start: time.addingTimeInterval(-3600), end: time.addingTimeInterval(3600)),
                              resolution: .native, parameters: StationPlanner.parameters,
                              series: [series("A", 0.1, 0, minutes: [-10, 0, 10], wind: true),
                                       series("C", 0.1, 0.02, minutes: [-10, 0, 10], wind: true),
                                       series("B", 0.6, 1.2, minutes: [-5], wind: false),
                                       series("E", 0.2, -0.4, minutes: [-20], wind: true)],
                              coverage: .covered, notes: [])
    }

    /// A model with the fixture volume (read and uploaded off the main actor), the view 1200 × 900 at scale 1.
    func model() async throws -> ViewerModel? {
        let url = LightningOverlayModelTests.fixture
        guard let context = try? RenderContext(), FileManager.default.fileExists(atPath: url.path) else { return nil }
        let gpu = try await Task.detached(priority: .userInitiated) {
            try GPUVolume.upload(try ODIMReader.read(url: url), context: context)
        }.value
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1200, 900), scale: 1)
        model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: gpu,
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        return model
    }

    /// The overlay on with `data(around:time:)` installed directly (no fetch).
    func install(_ model: ViewerModel) throws -> (time: Date, site: RadarSite) {
        _ = model.makeScene()
        let time = try #require(model.derived[safe: 0]?.dataTime ?? model.current?.time)
        let site = try #require(model.current?.volume.site)
        model.stations.source = FakeSource()
        model.stations.shown = true
        model.installStations(Self.data(around: site, time: time), request: try #require(model.stationRequest()), fetchedAt: Date())
        return (time, site)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func nothingIsFetchedUntilTheOverlayIsOn() async throws {
        guard let model = try await model() else { return }
        let source = FakeSource()
        model.stations.source = source
        #expect(!model.stations.shown, "off by default")
        model.refreshStations()
        model.notify(.list)
        _ = model.makeScene()
        #expect(model.stations.fetchCount == 0 && model.stations.task == nil && source.calls == 0)
        #expect(model.stationLayer(0) == nil && model.stationCredits.isEmpty && model.stationStatusText == nil)
        // On: one fetch starts (off the main thread, after a short wait); asking again while it runs starts no other.
        model.toggleStations()
        #expect(model.stations.fetchCount == 1 && model.stations.task != nil && model.stations.status == .loading)
        let request = try #require(model.stations.pending)
        let site = try #require(model.current?.volume.site)
        #expect(request.box.south < site.latitude && site.latitude < request.box.north)
        #expect(request.box.west < site.longitude && site.longitude < request.box.east)
        model.refreshStations()
        model.notify(.list)
        #expect(model.stations.fetchCount == 1)
        #expect(model.stationLayer(0)?.legend == ["Stations: loading…"])
        // Off: the fetch is cancelled and nothing is drawn.
        model.toggleStations()
        #expect(model.stations.task == nil && model.stations.pending == nil && model.stations.status == .off)
        #expect(model.stationLayer(0) == nil)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func outsideCoverageSaysSo() async throws {
        guard let model = try await model() else { return }
        let source = FakeSource(covered: false)
        model.stations.source = source
        model.toggleStations()
        #expect(model.stations.fetchCount == 0 && source.calls == 0, "no request where the provider has no stations")
        #expect(model.stationLayer(0)?.legend == ["No station observations here"])
        #expect(model.stationLayer(0)?.plots.isEmpty == true)
        #expect(model.stationStatusText == "No station observations here")
        #expect(model.stationCredits.isEmpty)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func installedObservationsArePlottedMatchedAndThinned() async throws {
        guard let model = try await model() else { return }
        let (_, site) = try install(model)
        let layer = try #require(model.stationLayer(0))
        // The radar's whole reach in view: A and C are a few pixels apart, so C gives way; E is too old.
        #expect(layer.plots.map(\.id) == ["A", "B"])
        #expect(layer.plots[0].offset == 0 && layer.plots[1].offset == -300)
        #expect(layer.legend == ["Stations ±10 min: 3 in view (thinned)", "barb m/s (full 5) · G gust m/s · T Td °C · precip mm/h · grey: obs − volume time"])
        #expect(model.stationCredits == ["Observations: fake (test)"])
        #expect(model.overlayCredits.contains("Observations: fake (test)"))
        #expect(model.stationStatusText == "Stations ±10 min: 3 in view (thinned)")
        // The scene carries the layer to the renderer.
        #expect(model.makeScene().viewports.first?.stations?.plots.count == 2)
        // Zoomed in on A: A and C both have room.
        let whole = model.viewports[0].camera
        model.viewports[0].camera = Camera(centre: GeoPoint(latitude: site.latitude + 0.1, longitude: site.longitude + 0.01), metresPerPixel: 10)
        let close = try #require(model.stationLayer(0))
        #expect(Set(close.plots.map(\.id)) == ["A", "C"])
        #expect(close.legend.first == "Stations ±10 min: 2 in view")
        // A wider tolerance reaches E's 20-minute-old observation (thinned here: it is near A).
        model.viewports[0].camera = whole
        model.setStationTolerance(25)
        #expect(model.stationLayer(0)?.legend.first == "Stations ±25 min: 4 in view (thinned)")
        // Off: no plots, no credit (and the wider request just started is cancelled).
        model.toggleStations()
        #expect(model.stationLayer(0) == nil && model.stationCredits.isEmpty && model.stations.task == nil)
        #expect(!model.overlayCredits.contains("Observations: fake (test)"))
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func cursorReadsTheStationUnderIt() async throws {
        guard let model = try await model() else { return }
        let (_, site) = try install(model)
        let a = GeoPoint(latitude: site.latitude + 0.1, longitude: site.longitude)
        model.viewports[0].camera = Camera(centre: a, metresPerPixel: 100)
        model.pin(a, viewport: 0)
        let report = try #require(model.probe())
        #expect(report.station.first == "Station A (A)")
        #expect(report.station.contains("Wind 270° 7.7 m/s (15 kt) · gust 12.3 m/s"))
        #expect(report.station.contains("T 18.4 °C · Td 12.1 °C · MSL 1006.2 hPa"))
        #expect(report.station.contains("Precipitation 0.4 mm/h (10-min mean)"))
        #expect(report.station.last == "Observations: fake (test)")
        #expect(report.station[1].hasSuffix("at the volume time"))
        // 3 km away (30 pixels at 100 m per pixel): no station.
        model.pin(GeoPoint(latitude: site.latitude + 0.1 + 0.027, longitude: site.longitude), viewport: 0)
        #expect(model.probe()?.station.isEmpty == true)
    }

    @Test func commandLineTakesTheTolerance() {
        #expect(CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--stations", "a.h5"]).stationMinutes == 10)
        #expect(CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--stations", "5", "a.h5"]).stationMinutes == 5)
        #expect(CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "a.h5"]).stationMinutes == nil)
    }
}

/// The overlay through the MCP view document, run_command and the caption: what Claude asks for is what the window
/// shows. The observations are installed directly (no fetch is waited on).
@MainActor struct StationMCPTests {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test func viewSchemaTakesStations() throws {
        let good = try json(#"{"overlays": {"stations": {"on": true, "tolerance_minutes": 5}}}"#)
        #expect(SchemaValidator.validate(good, against: MCPToolbox.viewSchema, path: "view").isEmpty)
        for bad in [#"{"overlays": {"stations": {"tolerance_minutes": 45}}}"#, #"{"overlays": {"stations": {"tolerance_minutes": 0}}}"#,
                    #"{"overlays": {"stations": {"on": "yes"}}}"#, #"{"overlays": {"stations": {"units": "kt"}}}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: MCPToolbox.viewSchema, path: "view").isEmpty, "\(bad)")
        }
        #expect(MCPCommandTable.entries.contains { $0.name == "toggle_stations" })
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func stationsInTheViewDocumentAndTheCaption() async throws {
        let url = LightningOverlayModelTests.fixture
        guard FileManager.default.fileExists(atPath: url.path), let (box, model) = try MCPFollowUpTests.makeBox() else { return }
        let context = model.context
        let gpu = try await Task.detached(priority: .userInitiated) {
            try GPUVolume.upload(try ODIMReader.read(url: url), context: context)
        }.value
        model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: gpu,
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        model.stations.source = StationOverlayModelTests.FakeSource()
        #expect(try box.applyView(json(#"{"overlays": {"stations": {"on": true, "tolerance_minutes": 5}}}"#)).isEmpty)
        #expect(model.stations.shown && model.stations.toleranceMinutes == 5 && model.stations.fetchCount == 1)
        // The fetch it started is replaced by the test's observations.
        _ = model.makeScene()
        let time = try #require(model.derived[safe: 0]?.dataTime ?? model.current?.time)
        model.installStations(StationOverlayModelTests.data(around: gpu.volume.site, time: time),
                              request: try #require(model.stationRequest()), fetchedAt: Date())
        let state = box.stationsState()
        #expect(state["on"]?.boolValue == true && state["tolerance_minutes"]?.doubleValue == 5 && state["status"]?.stringValue == "ready")
        #expect(state["after_thinning"]?.intValue == 2, "A (C thinned) and B; E is 20 minutes off")
        #expect(state["credit"]?.stringValue == "Observations: fake (test)")
        #expect(box.viewState()["overlays"]?["stations"]?["on"]?.boolValue == true)
        #expect(box.creditLine().contains("Observations: fake (test)"))
        #expect(box.captionLines(width: 1600).contains { $0.text.contains("Observations: fake (test)") })
        #expect(await box.settleStations(nil).isEmpty, "nothing to wait for: the data covers the view")
        // run_command toggles it like the key; off: no credit.
        MCPCommandTable.perform(.toggleStations, model: model)
        #expect(!model.stations.shown && !box.creditLine().contains("Observations"))
        #expect(box.stationsState()["status"]?.stringValue == "off")
    }
}
