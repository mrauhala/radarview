import Foundation
import RadarCore
import Testing
@testable import RadarData

/// The environment providers offline: a synthetic ARCO-like Zarr store (9 × 13 points at 0.25°, the 37 levels and
/// values of the research ERA5 column at 61.365 N 23.41 E 2026-08-16 13Z, a 12Z hour 1 K colder, u growing by
/// 0.4 m/s per column) served with byte ranges, and trimmed real answers of Open-Meteo, FMI EDR/WFS and IGRA.
@Suite struct EnvironmentProviderTests {
    static let casePoint = LatLon(latitude: 61.365, longitude: 23.41)

    /// Serves `Fixtures/environment/zarr/store` under `https://<mock>/store.zarr`, honouring Range headers.
    static func mockStore() -> (url: URL, log: RequestLog) {
        let directory = DataFixtures.url("environment/zarr/store")
        let (host, log) = MockURLProtocol.register { request in
            guard let path = request.url?.path, path.hasPrefix("/store.zarr/") else { return .text("no", status: 404) }
            let key = String(path.dropFirst("/store.zarr/".count))
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(key)) else { return .text("NoSuchKey", status: 404) }
            if let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") {
                let parts = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
                guard parts.count == 2, parts[0] < data.count else { return .text("range", status: 416) }
                return MockResponse.body(data.subdata(in: parts[0]..<min(parts[1] + 1, data.count))).with(status: 206)
            }
            return .body(data)
        }
        return (URL(string: "https://\(host)/store.zarr") ?? DataFixtures.root, log)
    }

    static func era5(_ url: URL, cache: EnvironmentCache) -> ERA5Source {
        ERA5Source(configuration: .init(storeURL: url, session: MockURLProtocol.session(), cache: cache, maximumParallelRequests: 4))
    }

    static func fixtureColumn(_ name: String, at pressure: Double) throws -> Double {
        struct File: Decodable {
            var levels_hPa: [Double]
            var pl: [String: [Double?]]
        }
        let file = try JSONDecoder().decode(File.self, from: DataFixtures.data("environment/era5/case2026_13z.json"))
        let i = try #require(file.levels_hPa.firstIndex(of: pressure))
        return try #require(file.pl[name]?[i] ?? nil)
    }

    // MARK: ERA5

    @Test func era5ProfileFromBloscBlockRanges() async throws {
        let (url, log) = Self.mockStore()
        let source = Self.era5(url, cache: EnvironmentCache(directory: try temporaryDirectory()))
        let progress = Box<[EnvironmentProgress]>([])
        let (profile, report) = try await source.profileAndReport(at: Self.casePoint, time: utcDate(2026, 8, 16, 13)) { p in
            progress.update { $0.append(p) }
        }
        let d = EnvironmentDiagnostics(profile: profile)
        // A horizontally uniform column: the research values come back exactly.
        #expect(abs((d.freezingLevel?.value ?? 0) - 2803) <= 2)
        #expect(abs((d.isotherm10?.value ?? 0) - 4398) <= 5)
        #expect(abs((d.isotherm20?.value ?? 0) - 5875) <= 5)
        #expect(profile.kind == .reanalysis)
        #expect(profile.sourceID == "era5-arco")
        #expect(profile.attribution.contains("Copernicus"))
        #expect(profile.levels.allSatisfy { ($0.pressure ?? 0) >= 100 })
        #expect(profile.providerDiagnostics["deg0l_msl"] != nil)
        #expect(!profile.notes.contains { $0.contains("ERA5T") })   // 2026-08-16 is final ERA5 (to 2026-08-31)
        // Bilinear: u grows 0.4 m/s per 0.25° column from 22.0°E, so +0.4 × 5.64 at 23.41°E.
        let u500 = try #require(profile.level(atPressure: 500)?.wind?.u)
        #expect(abs(u500 - (try Self.fixtureColumn("u_component_of_wind", at: 500) + 0.4 * 5.64)) < 0.01)
        // Chunk reads are byte ranges (header, then blocks); only metadata, axes and the time chunk are whole.
        let chunkRequests = log.requests.filter { ($0.url?.path ?? "").contains(".0.0") }
        #expect(chunkRequests.count >= 28)
        #expect(chunkRequests.allSatisfy { $0.value(forHTTPHeaderField: "Range") != nil })
        #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "RadarView/\(RadarViewVersion.current)" })
        #expect(report.fetched == 1 && report.cached == 0 && report.bytes > 0)
        #expect(progress.value.contains { $0.phase == "blocks" })
        #expect(source.availability.map { EnvironmentFormatTestsSupport.hour($0.preliminaryEnd) } == "2026-12-03 23Z")

        // The second time: the tile cache, no request.
        let before = log.count
        let (again, cached) = try await source.profileAndReport(at: Self.casePoint, time: utcDate(2026, 8, 16, 13), progress: nil)
        #expect(log.count == before)
        #expect(cached.cached == 1 && cached.fetched == 0)
        #expect(again.levels == profile.levels)
        // A fresh source on the same cache directory: still no request.
        let reopened = Self.era5(url, cache: EnvironmentCache(directory: source.configuration.cache.directory))
        _ = try await reopened.profile(at: LatLon(latitude: 61.8, longitude: 23.9), time: utcDate(2026, 8, 16, 13))
        #expect(log.count == before)
    }

    @Test func era5InterpolatesBetweenHours() async throws {
        let (url, _) = Self.mockStore()
        let source = Self.era5(url, cache: EnvironmentCache(directory: try temporaryDirectory()))
        let profile = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 12, 30))
        let t850 = try #require(profile.level(atPressure: 850)?.temperature)
        #expect(abs(t850 - (try Self.fixtureColumn("temperature", at: 850) - 273.15 - 0.5)) < 0.01)
        #expect(profile.timeInterpolation?.weight == 0.5)
        #expect(profile.timeOffset == 0)
    }

    @Test func era5MissingChunkIsNoDataNotAnEmptyProfile() async throws {
        let (url, _) = Self.mockStore()
        let source = Self.era5(url, cache: EnvironmentCache(directory: try temporaryDirectory()))
        await #expect(throws: EnvironmentError.self) {
            _ = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 14))
        }
        do {
            _ = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 14))
        } catch let EnvironmentError.noData(text) {
            #expect(text.contains("2026-08-16 14Z"))
        }
        // Outside the store's grid (the fixture is 60–62 N, 22–25 E).
        await #expect(throws: EnvironmentError.self) {
            _ = try await source.profile(at: LatLon(latitude: 35.33, longitude: -97.5), time: utcDate(2026, 8, 16, 13))
        }
    }

    @Test func era5BoxPlanAndPrepare() async throws {
        let (url, log) = Self.mockStore()
        let source = Self.era5(url, cache: EnvironmentCache(directory: try temporaryDirectory()))
        let box = LatLonBox(south: 60.2, west: 22.5, north: 61.9, east: 23.8)   // 2 × 2 tiles
        let interval = DateInterval(start: utcDate(2026, 8, 16, 12), end: utcDate(2026, 8, 16, 13))
        #expect(source.plan(box, during: interval) == (tileHours: 8, cached: 0, chunks: 28))
        let report = try await source.prepare(box, during: interval, progress: nil)
        #expect(report.fetched == 8 && report.cached == 0)
        #expect(source.plan(box, during: interval).cached == 8)
        let before = log.count
        let grid = try #require(try await source.box(box, time: utcDate(2026, 8, 16, 12, 30)))
        #expect(log.count == before)
        #expect(grid.rows == 9 && grid.columns == 9 && grid.levelCount == 27)
        #expect(grid.isConsistent)
        #expect(grid.pressures.first == 1000 && grid.pressures.last == 100)
        // 12:30 is half a kelvin colder than 13Z: the 0 °C surface sits ~80 m lower than the 13Z column's 2 803 m.
        let heights = grid.isothermHeights(0).filter(\.isFinite)
        #expect(heights.count == 81)
        #expect(heights.allSatisfy { abs(Double($0) - 2720) < 30 })
        let at13 = try #require(try await source.box(box, time: utcDate(2026, 8, 16, 13)))
        #expect(at13.isothermHeights(0).allSatisfy { abs(Double($0) - 2803) < 3 })
        #expect(log.count == before)
        await #expect(throws: EnvironmentError.self) {
            _ = try await source.box(LatLonBox(south: 0, west: 0, north: 30, east: 30), time: utcDate(2026, 8, 16, 13))
        }
    }

    @Test func era5CoverageSaysWhy() async throws {
        let (url, _) = Self.mockStore()
        let source = Self.era5(url, cache: EnvironmentCache(directory: nil))
        let now = utcDate(2026, 12, 9, 12)
        // Before the store was read: an estimate, said so.
        let estimated = source.coverage(at: Self.casePoint, time: utcDate(2026, 12, 8), now: now)
        #expect(!estimated.isCovered && estimated.reason.contains("estimated"))
        try await source.refreshAvailability()
        let recent = source.coverage(at: Self.casePoint, time: utcDate(2026, 12, 7, 12), now: now)
        #expect(!recent.isCovered)
        #expect(recent.reason == "ERA5 not yet available for the last 6 days (ERA5T ends 2026-12-03 23Z)")
        let early = source.coverage(at: Self.casePoint, time: utcDate(1939, 6, 1), now: now)
        #expect(early.reason == "ERA5 begins 1940-01-01 00Z")
        let preliminary = source.coverage(at: Self.casePoint, time: utcDate(2026, 10, 1), now: now)
        #expect(preliminary.isCovered && preliminary.rank == 80 && preliminary.reason.contains("ERA5T"))
        #expect(source.coverage(at: Self.casePoint, time: utcDate(2009, 6, 28, 15), now: now).reason == "ERA5 reanalysis, 0.25°, hourly")
        #expect(!source.coverage(at: Self.casePoint, time: utcDate(2026, 12, 10), now: now).isCovered)
    }

    @Test func tileFilesRoundTripAndRejectDamage() throws {
        let header = ERA5Tile.Header(version: 1, latitudes: [61, 61.25], longitudes: [23, 23.25], pressures: [1000, 500],
                                     pressureVariables: ["temperature"], surfaceVariables: ["surface_pressure"],
                                     validTime: utcDate(2026, 8, 16, 13), preliminary: true, fetched: utcDate(2026, 12, 9), store: "s")
        let tile = ERA5Tile(header: header, pressureFields: ["temperature": [1, 2, 3, 4, 5, 6, 7, .nan]],
                            surfaceFields: ["surface_pressure": [9, 8, 7, 6]])
        let data = tile.encoded()
        let back = try #require(ERA5Tile(data))
        #expect(back.header == header)
        #expect(back.surfaceFields == tile.surfaceFields)
        #expect(back.pressureFields["temperature"]?.prefix(7) == tile.pressureFields["temperature"]?.prefix(7))
        #expect(back.pressureFields["temperature"]?.last?.isNaN == true)
        #expect(ERA5Tile(data.prefix(data.count - 1)) == nil)
        #expect(ERA5Tile(Data("RVE5xxxx".utf8)) == nil)
        #expect(ERA5TileID(containing: LatLon(latitude: -0.1, longitude: -179.9)) == ERA5TileID(latitude: -1, longitude: -180))
        #expect(ERA5TileID(containing: LatLon(latitude: 90, longitude: 180)) == ERA5TileID(latitude: 89, longitude: -180))
        #expect(ERA5Hours.bracketing(utcDate(2026, 8, 16, 13)) == [1_109_965])
        #expect(ERA5Hours.bracketing(utcDate(2026, 8, 16, 12, 30)) == [1_109_964, 1_109_965])
    }

    // MARK: Chooser

    @Test func chooserRanksAndExplains() async throws {
        let (url, _) = Self.mockStore()
        let cache = EnvironmentCache(directory: nil)
        let era5 = Self.era5(url, cache: cache)
        try await era5.refreshAvailability()
        let sources: [any EnvironmentSource] = [FMIMEPSSource(cache: cache), era5, OpenMeteoSource(cache: cache)]
        let now = utcDate(2026, 12, 9, 12)
        let kuopio = LatLon(latitude: 63.0, longitude: 27.8)

        let old = EnvironmentSources.choose(at: kuopio, time: utcDate(2009, 6, 28, 15), now: now, sources: sources)
        #expect(old.source?.id == "era5-arco")
        #expect(old.reason.hasPrefix("ERA5: only source for 2009-06-28 15Z"))
        #expect(old.reason.contains("no pressure levels before 2021-03-23"))

        let recent = EnvironmentSources.choose(at: kuopio, time: utcDate(2026, 12, 7, 12), now: now, sources: sources)
        #expect(recent.source?.id == "open-meteo")
        #expect(recent.reason.contains("ERA5 not yet available for the last 6 days"))

        let live = EnvironmentSources.choose(at: Self.casePoint, time: now, now: now, sources: sources)
        #expect(live.source?.id == "fmi-meps")
        #expect(live.reason.contains("also available: Open-Meteo"))
        #expect(live.rankings.map(\.source.id) == ["fmi-meps", "open-meteo", "era5-arco"])

        let both = EnvironmentSources.choose(at: Self.casePoint, time: utcDate(2026, 8, 16, 13), now: now, sources: sources)
        #expect(both.source?.id == "era5-arco")
        // FMI MEPS (rank 90 at its best) is passed over: the reason says why.
        #expect(both.reason.contains("FMI keeps only the current MEPS runs"))

        let off = EnvironmentSources.choose(at: kuopio, time: utcDate(2026, 12, 7, 12), now: now,
                                            settings: EnvironmentSettings(disabledSources: ["open-meteo"]), sources: sources)
        #expect(off.source == nil)
        #expect(off.reason.hasPrefix("No environmental data for 2026-12-07 12Z"))
        #expect(off.reason.contains("Open-Meteo switched off in the settings"))
        #expect(EnvironmentSources.choose(at: kuopio, time: utcDate(1935, 1, 1), now: now, sources: sources).source == nil)
        #expect(EnvironmentSources.all.map(\.id) == ["fmi-meps", "era5-arco", "open-meteo"])
    }

    // MARK: Open-Meteo

    @Test func openMeteoHistoricalForecast() async throws {
        let body = try DataFixtures.data("environment/openmeteo/historical_2026-08-16.json")
        let (host, log) = MockURLProtocol.register { _ in .body(body) }
        let source = OpenMeteoSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: try temporaryDirectory()),
                                     historicalBase: "https://\(host)/v1/forecast", forecastBase: "https://\(host)/fc")
        let profile = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 13))
        let request = try #require(log.requests.first)
        #expect(request.url?.path == "/v1/forecast")
        #expect(queryItem(request, "models") == "ecmwf_ifs025")
        #expect(queryItem(request, "start_date") == "2026-08-16" && queryItem(request, "end_date") == "2026-08-16")
        #expect(queryItem(request, "wind_speed_unit") == "ms" && queryItem(request, "timezone") == "GMT")
        #expect(queryItem(request, "hourly")?.contains("geopotential_height_850hPa") == true)
        #expect(Set(URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? [])
                == ["latitude", "longitude", "hourly", "models", "start_date", "end_date", "timezone", "wind_speed_unit"])
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "RadarView/\(RadarViewVersion.current)")
        #expect(profile.kind == .analysis)
        #expect(profile.location == LatLon(latitude: 61.25, longitude: 23.5))
        #expect(abs(profile.distance - 13_800) < 500)
        #expect(profile.levels.count >= 5)
        #expect(profile.surface?.elevation == 122)
        let h0 = try #require(EnvironmentDiagnostics(profile: profile).freezingLevel?.value)
        #expect(h0 > 2600 && h0 < 3100)
        // Cached: no second request.
        _ = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 13))
        #expect(log.count == 1)
        await #expect(throws: EnvironmentError.self) { _ = try await source.profile(at: Self.casePoint, time: utcDate(2020, 6, 1)) }
    }

    @Test func openMeteoErrorsAreReadable() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text(#"{"error":true,"reason":"Parameter 'hourly' is invalid"}"#, status: 400) }
        let source = OpenMeteoSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: nil),
                                     historicalBase: "https://\(host)/v1/forecast", forecastBase: "https://\(host)/fc")
        do {
            _ = try await source.profile(at: Self.casePoint, time: utcDate(2026, 8, 16, 13))
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("Parameter 'hourly' is invalid"))
        }
    }

    // MARK: FMI

    static func mepsMock() -> (host: String, log: RequestLog) {
        MockURLProtocol.register { request in
            let path = request.url?.path ?? ""
            let file: String
            switch path {
            case "/edr/collections/harmonie_scandinavia_hybrid": file = "meps_hybrid_collection.json"
            case "/edr/collections/harmonie_scandinavia_pressure": file = "meps_pressure_collection.json"
            case "/edr/collections/harmonie_scandinavia_hybrid/position": file = "meps_hybrid_position.json"
            case "/edr/collections/harmonie_scandinavia_pressure/position": file = "meps_pressure_position.json"
            case "/edr/collections/harmonie_scandinavia_surface/position": file = "meps_surface_position.json"
            default: return .text(#"{"detail":"unknown"}"#, status: 404)
            }
            return (try? DataFixtures.data("environment/fmi/\(file)")).map { .body($0) } ?? .text("", status: 500)
        }
    }

    @Test func mepsHybridColumnWithSurface() async throws {
        let (host, log) = Self.mepsMock()
        var source = FMIMEPSSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: nil))
        source.edrBase = "https://\(host)/edr"
        let profile = try await source.profile(at: Self.casePoint, time: utcDate(2026, 12, 9, 15))
        #expect(profile.kind == .forecast(leadTime: 3 * 3600))
        #expect(profile.surface?.elevation == 106.193)
        #expect(profile.surface?.pressure == 1008.5)
        #expect(profile.levels.count >= 50)
        #expect(profile.levels.allSatisfy { ($0.pressure ?? 0) >= 100 })
        #expect(profile.levels.allSatisfy { $0.modelLevel != nil && $0.dewPoint != nil })
        #expect(!profile.notes.contains { $0.contains("hypsometric") || $0.contains("geopotential") })
        let positions = log.requests.filter { $0.url?.path.hasSuffix("/position") == true }
        #expect(positions.count == 2)
        #expect(positions.allSatisfy { queryItem($0, "datetime") == "2026-12-09T15:00:00Z" && queryItem($0, "coords") == "POINT(23.4100 61.3650)" })
        // Outside the run span: not covered, with the span in the reason.
        await #expect(throws: EnvironmentError.self) { _ = try await source.profile(at: Self.casePoint, time: utcDate(2026, 12, 1)) }
        #expect(source.coverage(at: Self.casePoint, time: utcDate(2026, 12, 1), now: utcDate(2026, 12, 9, 16)).reason
                == "FMI keeps only the current MEPS runs (2026-12-09 12Z to 2026-12-12 06Z)")
        #expect(!source.coverage(at: LatLon(latitude: 35, longitude: -97), time: utcDate(2026, 12, 9, 15), now: utcDate(2026, 12, 9, 16)).isCovered)
    }

    @Test func edrProfilesAddressTimeAndLevelWhateverTheLayout() throws {
        func coverage(_ times: [String], _ values: String, shape: String, axes: String) -> String {
            """
            {"type":"Coverage","domain":{"type":"Domain","axes":{"t":{"values":[\(times.map { "\"\($0)\"" }.joined(separator: ","))]},\
            "x":{"values":[23.41]},"y":{"values":[61.365]},"z":{"values":[64,65]}}},\
            "ranges":{"temperature":{"type":"NdArray","axisNames":\(axes),"shape":\(shape),"values":\(values)}}}
            """
        }
        let one = try EDRProfile.parse(Data(coverage(["2026-12-09T15:00:00Z", "2026-12-09T16:00:00Z"], "[1,2,3,null]",
                                                     shape: "[2,2]", axes: #"["t","z"]"#).utf8))
        #expect(one.times.count == 2 && one.z == [64, 65] && one.x == 23.41)
        #expect(one.value("temperature", t: 1, z: 0) == 3)
        #expect(one.value("temperature", t: 1, z: 1) == nil)
        #expect(one.value("temperature", t: 2, z: 0) == nil)
        // A collection with one coverage per time is merged along t.
        let a = coverage(["2026-12-09T15:00:00Z"], "[1,2]", shape: "[2]", axes: #"["z"]"#)
        let b = coverage(["2026-12-09T16:00:00Z"], "[3,4]", shape: "[2]", axes: #"["z"]"#)
        let merged = try EDRProfile.parse(Data(#"{"type":"CoverageCollection","coverages":[\#(a),\#(b)]}"#.utf8))
        #expect(merged.times.count == 2)
        #expect(merged.value("temperature", t: 1, z: 1) == 4 && merged.value("temperature", t: 0, z: 1) == 2)
        #expect(throws: EnvironmentError.self) { try EDRProfile.parse(Data(#"{"type":"CoverageCollection","coverages":[]}"#.utf8)) }
    }

    @Test func mepsPressureLevelGeopotentialIsRepaired() async throws {
        let (host, _) = Self.mepsMock()
        var source = FMIMEPSSource(levelType: .pressure, session: MockURLProtocol.session(), cache: EnvironmentCache(directory: nil))
        source.edrBase = "https://\(host)/edr"
        let profile = try await source.profile(at: Self.casePoint, time: utcDate(2026, 12, 9, 15))
        // FMI served 39 167 for 600 hPa: geopotential, not height.
        #expect(profile.notes.contains { $0.hasPrefix("600 hPa height 39167 m is geopotential") })
        let z600 = try #require(profile.level(atPressure: 600)?.height)
        #expect(abs(z600 - 39_167 / Thermo.g) < 0.5)
        #expect(profile.levels.map(\.height) == profile.levels.map(\.height).sorted())
    }

    @Test func fmiSoundingFromWFS() async throws {
        let body = try DataFixtures.data("environment/fmi/sounding_jokioinen_2026081612.xml")
        let (host, log) = MockURLProtocol.register { _ in .body(body) }
        var source = FMISoundingSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: try temporaryDirectory()))
        source.wfsBase = "https://\(host)/wfs"
        let jokioinen = try #require(FMISoundingSource.stations.first)
        let profiles = try await source.soundings(station: jokioinen, around: utcDate(2026, 8, 16, 13), window: 6 * 3600, progress: nil)
        let request = try #require(log.requests.first)
        #expect(queryItem(request, "storedquery_id") == "fmi::observations::weather::sounding::multipointcoverage")
        #expect(queryItem(request, "fmisid") == "101104")
        #expect(queryItem(request, "starttime") == "2026-08-16T07:00:00Z" && queryItem(request, "endtime") == "2026-08-16T19:00:00Z")
        let p = try #require(profiles.first)
        #expect(profiles.count == 1)
        #expect(p.kind == .sounding && p.sourceID == "fmi-sounding")
        #expect(EnvironmentFormatTestsSupport.hour(p.validTime) == "2026-08-16 12Z")
        #expect(p.launchTime.map(UTC.iso8601) == "2026-08-16T11:30:06Z")
        #expect(p.station?.wmo == "02963" && p.station?.name == "Jokioinen Ilmala")
        #expect(p.notes.contains("5 trailing records without position ignored"))
        // The research value from the 2-second data: 2 893 m.
        let h0 = try #require(EnvironmentDiagnostics(profile: p).freezingLevel?.value)
        #expect(abs(h0 - 2893) < 20)
        _ = try await source.soundings(station: jokioinen, around: utcDate(2026, 8, 16, 13), window: 6 * 3600, progress: nil)
        #expect(log.count == 1)
        #expect(try await source.stations(near: Self.casePoint, radiusKm: 100, at: utcDate(2026, 8, 16)).map(\.id) == ["101104"])
        #expect(try await source.stations(near: Self.casePoint, radiusKm: 100, at: utcDate(1975, 1, 1)).isEmpty)
    }

    // MARK: IGRA

    static func igraMock() -> (host: String, log: RequestLog) {
        MockURLProtocol.register { request in
            switch request.url?.path ?? "" {
            case "/igra/doc/igra2-station-list.txt":
                return (try? DataFixtures.data("environment/igra/igra2-station-list.txt")).map { .body($0) } ?? .text("", status: 500)
            case "/igra/access/data-por/FIM00002935-data.txt.zip":
                return (try? DataFixtures.data("environment/igra/FIM00002935-data.txt.zip")).map { .body($0) } ?? .text("", status: 500)
            default:
                return .text("Not Found", status: 404)
            }
        }
    }

    @Test func igraStationListAndSoundings() async throws {
        let (host, log) = Self.igraMock()
        let cache = EnvironmentCache(directory: try temporaryDirectory())
        let source = IGRASoundingSource(session: MockURLProtocol.session(), cache: cache, base: "https://\(host)/igra")
        let list = try await source.stationList()
        let belgrade = try #require(list.first { $0.station.id == "RIM00013275" })
        #expect(belgrade.station.name == "Beograd/Košutnjak" && belgrade.firstYear == 1971 && belgrade.lastYear == 2026)
        let near = try await source.stations(near: LatLon(latitude: 63.0, longitude: 27.8), radiusKm: 300, at: utcDate(2009, 6, 28))
        #expect(near.map(\.id) == ["FIM00002935"])
        let jyvaskyla = try #require(near.first)
        #expect(jyvaskyla.wmo == "02935")

        let profiles = try await source.soundings(station: jyvaskyla, around: utcDate(2009, 6, 28, 15), window: 6 * 3600, progress: nil)
        // Jyväskylä launched at 06Z and 18Z: within ±6 h of 15Z only the 18Z ascent (released 17:30).
        #expect(profiles.map { EnvironmentFormatTestsSupport.hour($0.validTime) } == ["2009-06-28 18Z"])
        let p18 = try #require(profiles.last)
        #expect(p18.launchTime.map(UTC.iso8601) == "2009-06-28T17:30:00Z")
        #expect(p18.kind == .sounding && p18.sourceID == "igra")
        // Research (IGRA, same levels): 2 897 m.
        let h0 = try #require(EnvironmentDiagnostics(profile: p18).freezingLevel?.value)
        #expect(abs(h0 - 2897) < 10)
        #expect(cache.data("igra/FIM00002935/2009-06.txt") != nil)
        // The month is cached: no download the second time; the zip was deleted.
        let before = log.count
        _ = try await source.soundings(station: jyvaskyla, around: utcDate(2009, 6, 28, 15), window: 6 * 3600, progress: nil)
        #expect(log.count == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: try #require(cache.directory).path).filter { $0.hasSuffix(".zip") }
        #expect(leftovers.isEmpty)
        // A station without a file: "no data", readable.
        let missing = AtmosphericProfile.Station(id: "FIM00009999", name: "Nowhere", latitude: 0, longitude: 0)
        await #expect(throws: EnvironmentError.self) {
            _ = try await source.soundings(station: missing, around: utcDate(2009, 6, 28, 15), window: 3600, progress: nil)
        }
    }

    @Test func nearestSoundingsPreferFMIAndNeverBlend() async throws {
        let (igraHost, _) = Self.igraMock()
        let igra = IGRASoundingSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: try temporaryDirectory()),
                                      base: "https://\(igraHost)/igra")
        let body = try DataFixtures.data("environment/fmi/sounding_jokioinen_2026081612.xml")
        let (fmiHost, _) = MockURLProtocol.register { _ in .body(body) }
        var fmi = FMISoundingSource(session: MockURLProtocol.session(), cache: EnvironmentCache(directory: nil))
        fmi.wfsBase = "https://\(fmiHost)/wfs"

        // Near Jokioinen: FMI's ascent; IGRA's copy of Jokioinen (WMO 02963) is not asked for.
        let matches = try await EnvironmentSources.nearestSoundings(to: Self.casePoint, time: utcDate(2026, 8, 16, 13), radiusKm: 100,
                                                                     sources: [fmi, igra])
        let m = try #require(matches.first)
        #expect(matches.count == 1)
        #expect(m.sourceID == "fmi-sounding")
        #expect(abs(m.distance - 61_500) < 1500)
        #expect(m.timeOffset == -3600)
        #expect(m.profile.requestedLocation == Self.casePoint)

        // 2009 east of Jyväskylä: IGRA only (FMI's stations are farther than 300 km).
        let old = try await EnvironmentSources.nearestSoundings(to: LatLon(latitude: 63.0, longitude: 27.8), time: utcDate(2009, 6, 28, 15),
                                                                 sources: [fmi, igra])
        let j = try #require(old.first)
        #expect(j.sourceID == "igra")
        #expect(abs(j.distance - 128_000) < 5000)
        #expect(j.timeOffset == 3 * 3600)
    }
}
