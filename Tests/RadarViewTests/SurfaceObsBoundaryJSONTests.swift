import Foundation
import RadarCore
import RadarMCP
import Testing
@testable import RadarData
@testable import RadarView

/// surface_obs `boundaries` for the Helsinki case of 2023-08-24 (the FMI fixture of RadarDataTests).
struct SurfaceObsBoundaryJSONTests {
    @Test func helsinkiBoundariesJSON() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/obs")
        let names: [String: SurfaceObsParameter] = ["wd_pt10m_avg": .windDirection, "ws_pt10m_avg": .windSpeed, "ta_pt1m_avg": .temperature,
                                                    "td_pt1m_avg": .dewPoint]
        let raw = try FMICoverageJSON.series(Data(contentsOf: fixtures.appendingPathComponent("fmi_edr_area_helsinki_2023-08-24.json")), parameters: names)
        let stations = try FMIObsMetadata.parseLocations(Data(contentsOf: fixtures.appendingPathComponent("fmi_edr_locations_helsinki.json")))
        let area = LatLonArea.circle(centre: LatLon(latitude: 60.18, longitude: 24.9), radiusKm: 30)
        let span = DateInterval(start: SavedEvent.parseTime("2023-08-24T11:00Z")!, end: SavedEvent.parseTime("2023-08-24T17:30Z")!)
        let series = FMISurfaceObsSource.finish(raw, area: area, interval: span, resolution: .tenMinutes, stations: stations)
        let window = DateInterval(start: SavedEvent.parseTime("2023-08-24T12:30Z")!, end: SavedEvent.parseTime("2023-08-24T16:30Z")!)
        let json = MCPToolbox.boundariesJSON(BoundaryDetector.analyse(series, window: window))
        let summary = try #require(json["front"]?["summary"]?.stringValue)
        #expect(summary.hasPrefix("wind shift 12:30–") && summary.contains(" stations, "))
        #expect((json["front"]?["stations"]?.intValue ?? 0) >= 6)
        let passages = try #require(json["passages"]?.arrayValue)
        let kaisaniemi = try #require(passages.first { $0["station"]?.stringValue == "Helsinki Kaisaniemi" })
        #expect(kaisaniemi["time"]?.stringValue == "2023-08-24T14:20:00Z")
        #expect(kaisaniemi["support"]?.arrayValue?.first?.stringValue == "dew point rose 1.3 K")
        #expect(json["rule"]?.stringValue?.contains("40°") == true)
    }
}
