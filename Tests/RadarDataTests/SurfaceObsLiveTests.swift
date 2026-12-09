import Foundation
import Testing
@testable import RadarData

/// Against the real FMI EDR. Off by default; run with `RADARVIEW_LIVE_TESTS=1 swift test --filter SurfaceObsLive`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct SurfaceObsLiveTests {
    /// Regression: the trombi case's gust front (Pirkkala 12.6 m/s at 14:20, Siilinkari 14.5 m/s at 14:50 on
    /// 10-minute observations), with every parameter validated against the live collection metadata.
    @Test func trombiGusts() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = FMISurfaceObsSource(cacheDirectory: directory)
        let supported = try await source.supportedParameters()
        #expect(supported == SurfaceObsParameter.allCases)

        let data = try await source.observations(in: .box(TrombiStations.box), during: TrombiStations.interval,
                                                 parameters: SurfaceObsParameter.allCases)
        for series in data.series {
            let gust = series.maximum(.windGust)
            print("LIVE obs \(series.station.id) \(series.station.name ?? "?"): \(series.times.count) steps, max gust "
                  + "\(gust.map { "\($0.value) at \(UTC.iso8601($0.time))" } ?? "none")")
        }
        for front in data.gustFronts() {
            print("LIVE gust front \(front.station.name ?? front.station.id) \(UTC.iso8601(front.time)): \(front.evidence)")
        }
        print("LIVE obs notes: \(data.notes)")
        let pirkkala = try #require(data.series(station: "101118")?.maximum(.windGust))
        #expect(pirkkala.value == 12.6 && pirkkala.time == utcDate(2026, 8, 16, 14, 20))
        let siilinkari = try #require(data.series(station: "101311")?.maximum(.windGust))
        #expect(siilinkari.value == 14.5 && siilinkari.time == utcDate(2026, 8, 16, 14, 50))
        #expect(data.gustFronts().map(\.station.id).contains("101118"))
        #expect(data.parameters == SurfaceObsParameter.allCases)
    }
}
