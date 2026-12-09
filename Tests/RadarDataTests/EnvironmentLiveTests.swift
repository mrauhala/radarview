import Foundation
import RadarCore
import Testing
@testable import RadarData

/// The environment providers against the real services, reproducing the validation table of
/// docs/research/model-data.md. Off by default; run with
/// `RADARVIEW_LIVE_TESTS=1 swift test --filter EnvironmentLiveTests`. Downloads ~190 MB from ARCO-ERA5 (GCS) and
/// ~115 MB of IGRA zips (Jyväskylä, Norman), into temporary caches that are removed afterwards.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct EnvironmentLiveTests {
    struct Case: Sendable {
        var label: String
        var point: LatLon
        var time: Date
        var h0: Double
    }

    static let cases: [Case] = [
        Case(label: "Tottijärvi 2026-08-16 13Z", point: LatLon(latitude: 61.365, longitude: 23.41), time: utcDate(2026, 8, 16, 13), h0: 2803),
        Case(label: "Jokioinen 2026-08-16 12Z", point: LatLon(latitude: 60.814, longitude: 23.498), time: utcDate(2026, 8, 16, 12), h0: 2853),
        Case(label: "Kuopio area 2009-06-28 15Z", point: LatLon(latitude: 63.0, longitude: 27.8), time: utcDate(2009, 6, 28, 15), h0: 2923),
        Case(label: "Moore 2013-05-20 20Z", point: LatLon(latitude: 35.33, longitude: -97.5), time: utcDate(2013, 5, 20, 20), h0: 4268),
    ]

    static func line(_ label: String, _ p: AtmosphericProfile) -> String {
        let d = EnvironmentDiagnostics(profile: p)
        func f(_ x: Double?) -> String { x.map { String(format: "%.0f", $0) } ?? "–" }
        let rm = d.bunkers2000?.right
        let eff = d.stormMotion?.value.right
        return String(format: "%@ | %@ %@ | H0 %@ (lowest %@, highest %@) H−10 %@ H−20 %@ Hw0 %@ | S06 %@ m/s | RM2000 %@ | RM %@ (%@) | SBCAPE %@ MLCAPE %@ | deg0l %@ | %@",
                      label, p.model, p.kind.description, f(d.freezingLevel?.value), f(d.zeroCrossings.lowest), f(d.zeroCrossings.highest),
                      f(d.isotherm10?.value), f(d.isotherm20?.value), f(d.wetBulbZero?.value),
                      d.shear06.map { String(format: "%.1f", $0.value.speed) } ?? "–",
                      rm.map { String(format: "%03.0f/%.1f", $0.directionFrom, $0.speed) } ?? "–",
                      eff.map { String(format: "%03.0f/%.1f", $0.directionFrom, $0.speed) } ?? "–",
                      d.stormMotion?.value.method.rawValue ?? "–",
                      f(d.surfaceBased?.value.cape), f(d.mixedLayer?.value.cape), f(p.providerDiagnostics["deg0l_msl"]),
                      d.freezingLevel?.reliability.rawValue ?? "–")
    }

    @Test(.timeLimit(.minutes(2))) func arcoStoreLayoutAndAvailability() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = ERA5Source(configuration: .init(cache: EnvironmentCache(directory: directory)))
        let started = Date()
        let availability = try await source.refreshAvailability()
        print(String(format: "ARCO layout OK in %.1f s; ERA5 %@ … final %@, ERA5T %@, updated %@", Date().timeIntervalSince(started),
                     EnvironmentFormat.hour(availability.start), EnvironmentFormat.hour(availability.finalEnd),
                     EnvironmentFormat.hour(availability.preliminaryEnd), availability.lastUpdated.map(UTC.iso8601) ?? "?"))
        #expect(availability.start == utcDate(1940, 1, 1))
        #expect(availability.preliminaryEnd > Date().addingTimeInterval(-15 * 86_400))
        let lag = source.coverage(at: LatLon(latitude: 61.4, longitude: 23.4), time: Date().addingTimeInterval(-2 * 86_400), now: Date())
        print("ERA5 two days ago:", lag.reason)
        #expect(!lag.isCovered)
    }

    @Test(.timeLimit(.minutes(10))) func era5ValidationTable() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = ERA5Source(configuration: .init(cache: EnvironmentCache(directory: directory)))
        for c in Self.cases {
            let (profile, cold) = try await source.profileAndReport(at: c.point, time: c.time, progress: nil)
            let clock = ContinuousClock()
            var cachedReport = EnvironmentFetchReport()
            let warm = try await clock.measure {
                cachedReport = try await source.profileAndReport(at: c.point, time: c.time, progress: nil).report
            }
            print(Self.line("ERA5 " + c.label, profile))
            print(String(format: "    cold: %d requests, %.1f MB, %.1f s (%@); cached: %.3f s, %d requests", cold.requests,
                         Double(cold.bytes) / 1e6, cold.seconds, cold.notes.joined(separator: "; "),
                         Double(warm.components.attoseconds) / 1e18 + Double(warm.components.seconds), cachedReport.requests))
            let h0 = try #require(EnvironmentDiagnostics(profile: profile).freezingLevel?.value)
            #expect(abs(h0 - c.h0) <= 5, "\(c.label): H0 \(h0) against \(c.h0)")
            #expect(cachedReport.requests == 0)
        }
    }

    @Test(.timeLimit(.minutes(10))) func soundingsBesideTheCases() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = EnvironmentCache(directory: directory)
        let sources: [any SoundingSource] = [FMISoundingSource(cache: cache), IGRASoundingSource(cache: cache)]
        let expected: [String: Double] = ["Tottijärvi 2026-08-16 13Z": 2893, "Kuopio area 2009-06-28 15Z": 2897, "Moore 2013-05-20 20Z": 4128]
        for c in Self.cases where expected[c.label] != nil {
            let started = Date()
            // The nearest station only: IGRA's period-of-record zips are 30–90 MB each.
            let matches = try await EnvironmentSources.nearestSoundings(to: c.point, time: c.time, maximumStations: 1, sources: sources) { p in
                if p.phase == "download" && p.completed == p.total && p.total > 0 {
                    print(String(format: "    %@ download %.1f MB", p.sourceID, Double(p.bytes) / 1e6))
                }
            }
            print(String(format: "Soundings near %@ (%.1f s):", c.label, Date().timeIntervalSince(started)))
            for m in matches {
                print(Self.line(String(format: "  %@ %@, %@ away, %@", m.sourceID, EnvironmentFormat.hour(m.profile.validTime),
                                       EnvironmentFormat.distance(m.distance), EnvironmentFormat.offset(m.timeOffset)), m.profile))
            }
            #expect(!matches.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(2))) func openMeteoAndMEPS() async throws {
        let cache = EnvironmentCache(directory: nil)
        let om = OpenMeteoSource(cache: cache)
        let c = Self.cases[0]
        var started = Date()
        let profile = try await om.profile(at: c.point, time: c.time)
        print(Self.line("Open-Meteo " + c.label, profile) + String(format: " (%.1f s)", Date().timeIntervalSince(started)))
        #expect(profile.levels.count >= 8)

        let now = Date()
        let hour = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600 + 3600)
        for type in [FMIMEPSSource.LevelType.hybrid, .pressure] {
            let meps = FMIMEPSSource(levelType: type, cache: cache)
            started = Date()
            let p = try await meps.profile(at: c.point, time: hour)
            print(Self.line("FMI MEPS \(type.rawValue) \(EnvironmentFormat.hour(hour))", p) + String(format: " (%.1f s, %d levels)", Date().timeIntervalSince(started), p.levels.count))
            for note in p.notes { print("    note:", note) }
        }
        for c in Self.cases + [Case(label: "Jokioinen two days ago", point: LatLon(latitude: 60.814, longitude: 23.498),
                                    time: now.addingTimeInterval(-2 * 86_400), h0: 0),
                               Case(label: "Jokioinen now", point: LatLon(latitude: 60.814, longitude: 23.498), time: hour, h0: 0)] {
            print("Choice \(c.label):", EnvironmentSources.choose(at: c.point, time: c.time).reason)
        }
    }
}
