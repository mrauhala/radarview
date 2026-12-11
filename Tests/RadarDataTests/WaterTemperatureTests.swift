import Foundation
import RadarCore
import Testing
@testable import RadarData

/// FMI water temperatures for the Utö waterspout case, 2017-07-18 around 10Z: recorded EDR responses (the tide gauges'
/// hourly means `tw_pt1h_avg` of `opendata_mareograph` over the 1° × 2° tiles round Utö, 06–12Z; the station lists of
/// `opendata_mareograph` and `opendata_buoy`) and a WFS response of `fmi::observations::wave::simple` (the buoys'
/// TWATER, which EDR does not serve), trimmed to three readings.
@Suite struct WaterTemperatureTests {
    static let wave = "obs/fmi_wfs_wave_twater_2017-07-18.xml"
    static let gauges = "obs/fmi_edr_mareograph_tw_pt1h_avg_2017-07-18.json"
    static let gaugeList = "obs/fmi_edr_locations_mareograph.json"
    static let buoyList = "obs/fmi_edr_locations_buoy.json"
    static let uto = LatLon(latitude: 59.78, longitude: 21.37)
    static let ten = utcDate(2017, 7, 18, 10)

    @Test func parsesBuoysAndTideGauges() throws {
        let buoys = try FMISimpleFeatureParser.parse(try DataFixtures.data(Self.wave), parameter: "TWATER", kind: .buoy)
        #expect(buoys.count == 3 && buoys.allSatisfy { $0.kind == .buoy })
        let first = try #require(buoys.first)
        #expect(first.latitude == 59.25 && first.longitude == 20.99683 && first.time == utcDate(2017, 7, 18, 9) && first.celsius == 16.0)
        // Another parameter's values are not water temperature.
        #expect(try FMISimpleFeatureParser.parse(try DataFixtures.data(Self.wave), parameter: "TW", kind: .buoy).isEmpty)
        // Seven gauges, 06–12Z hourly: Degerby (60.0319 N 20.3848 E) 16.2 °C over the hour to 10Z.
        let gauges = try FMIWaterTemperatureSource.parseCoverage(try DataFixtures.data(Self.gauges), parameter: "tw_pt1h_avg", kind: .tideGauge)
        #expect(gauges.count == 49 && gauges.allSatisfy { $0.kind == .tideGauge })
        let degerby = try #require(gauges.first { $0.latitude == 60.0319 && $0.time == Self.ten })
        #expect(degerby.longitude == 20.3848 && degerby.celsius == 16.2)
        let lists = try FMIObsMetadata.parseLocationList(try DataFixtures.data(Self.buoyList))
        #expect(lists.contains(FMIObsMetadata.Location(id: "134220", name: "Pohjois-Itämeri aaltopoiju", latitude: 59.2482, longitude: 20.9983)))
    }

    @Test func missingValuesAndServiceErrors() throws {
        let nan = """
            <wfs:FeatureCollection xmlns:wfs="http://www.opengis.net/wfs/2.0" xmlns:gml="http://www.opengis.net/gml/3.2" \
            xmlns:BsWfs="http://xml.fmi.fi/schema/wfs/2.0"><wfs:member><BsWfs:BsWfsElement><BsWfs:Location><gml:Point>\
            <gml:pos>59.25 20.99 </gml:pos></gml:Point></BsWfs:Location><BsWfs:Time>2017-07-18T08:00:00Z</BsWfs:Time>\
            <BsWfs:ParameterName>TWATER</BsWfs:ParameterName><BsWfs:ParameterValue>NaN</BsWfs:ParameterValue>\
            </BsWfs:BsWfsElement></wfs:member></wfs:FeatureCollection>
            """
        #expect(try FMISimpleFeatureParser.parse(Data(nan.utf8), parameter: "TWATER", kind: .buoy).isEmpty)
        let exception = """
            <ExceptionReport xmlns="http://www.opengis.net/ows/1.1"><Exception><ExceptionText>Invalid time interval!</ExceptionText>\
            </Exception></ExceptionReport>
            """
        #expect(throws: RadarDataError.self) { try FMISimpleFeatureParser.parse(Data(exception.utf8), parameter: "TWATER", kind: .buoy) }
        // EDR: a null (missing) and an implausible value are left out.
        let coverage = """
            {"type":"CoverageCollection","coverages":[{"type":"Coverage","domain":{"type":"Domain","axes":{\
            "t":{"values":["2017-07-18T09:00:00Z","2017-07-18T10:00:00Z","2017-07-18T11:00:00Z"]},"x":{"values":[20.3848]},\
            "y":{"values":[60.0319]}}},"ranges":{"tw_pt1h_avg":{"type":"NdArray","values":[16.1,null,99]}}}]}
            """
        let parsed = try FMIWaterTemperatureSource.parseCoverage(Data(coverage.utf8), parameter: "tw_pt1h_avg", kind: .tideGauge)
        #expect(parsed.map(\.celsius) == [16.1])
        #expect(throws: RadarDataError.self) { try FMIWaterTemperatureSource.parseCoverage(Data("<html/>".utf8), parameter: "tw", kind: .tideGauge) }
    }

    /// A mock FMI: EDR area queries answer the recorded gauges, the station lists their recordings, the WFS the buoys.
    static func source(_ directory: URL, failing: String? = nil) throws -> (FMIWaterTemperatureSource, RequestLog) {
        let wave = try DataFixtures.data(Self.wave), gauges = try DataFixtures.data(Self.gauges)
        let gaugeList = try DataFixtures.data(Self.gaugeList), buoyList = try DataFixtures.data(Self.buoyList)
        let (host, log) = MockURLProtocol.register { request in
            let url = request.url?.absoluteString ?? ""
            if let failing, url.contains(failing) { return .text(#"{"detail":"broken"}"#, status: 500) }
            if url.contains("opendata_mareograph/locations") { return .body(gaugeList) }
            if url.contains("opendata_buoy/locations") { return .body(buoyList) }
            if url.contains("/edr/collections/opendata_mareograph/area") { return .body(gauges) }
            if url.contains("/wfs") { return .body(wave) }
            return .text("", status: 404)
        }
        let source = FMIWaterTemperatureSource(session: MockURLProtocol.session(), edrBase: "https://\(host)/edr",
                                               wfsBase: "https://\(host)/wfs", directory: directory,
                                               now: { utcDate(2026, 12, 10) }, retryDelays: [.zero])
        return (source, log)
    }

    /// The nearest reading to Utö is the Northern Baltic Proper buoy (59.25 N 21.00 E, 62.6 km, named from the EDR list):
    /// the Degerby tide gauge is nearer (61.7 km) but counts at twice its distance (harbour water). One EDR area query
    /// per chunk for the tiles round the point and one WFS request per chunk for every buoy, then the cache.
    @Test func nearestToUtoFromOneRequestPerQueryAndChunk() async throws {
        let (source, log) = try Self.source(try temporaryDirectory())
        let found = try await source.nearest(to: Self.uto, at: Self.ten)
        #expect(found.notes.isEmpty)
        let reading = try #require(found.reading)
        #expect(reading.observation.kind == .buoy && reading.observation.celsius == 16.0)
        #expect(reading.observation.name == "Pohjois-Itämeri aaltopoiju" && reading.observation.station == "134220")
        #expect(abs(reading.distance / 1000 - 62.6) < 0.5, "\(reading.distance)")
        #expect(reading.offset == 0)
        // 07:00–13:00 spans the 06Z and 12Z chunks: two area queries, two WFS requests, and each station list once.
        let urls = log.requests.compactMap { $0.url?.absoluteString.removingPercentEncoding }
        let areas = urls.filter { $0.contains("/area?") }
        #expect(areas.count == 2 && urls.filter { $0.contains("/wfs?") }.count == 2 && urls.count == 6, "\(urls)")
        // The area is the tiles round the 150 km circle (18–26 E, 58–62 N), not the network.
        for area in areas {
            #expect(area.contains("coords=POLYGON((18.0000 58.0000,26.0000 58.0000,26.0000 62.0000,18.0000 62.0000,18.0000 58.0000))"))
            #expect(area.contains("parameter-name=tw_pt1h_avg") && area.contains("f=CoverageJSON"))
        }
        #expect(!urls.contains { $0.contains("bbox") })
        #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("RadarView/") == true })
        // Another point in the same tiles and hours: from the cache. The Hanko tide gauge's hourly mean to 10Z.
        let hanko = try #require(try await source.nearest(to: LatLon(latitude: 59.82, longitude: 22.95), at: Self.ten).reading)
        #expect(hanko.observation.celsius == 13.6 && hanko.observation.name == "Hanko Pikku Kolalahti" && log.count == 6)
    }

    /// The WFS down: the tide gauges still answer, with a note; both down: an error.
    @Test func onePartFailingLeavesTheOther() async throws {
        let (source, _) = try Self.source(try temporaryDirectory(), failing: "/wfs")
        let found = try await source.nearest(to: Self.uto, at: Self.ten)
        #expect(found.reading?.observation.kind == .tideGauge && found.reading?.observation.name == "Föglö Degerby")
        #expect(found.notes.count == 1 && found.notes[0].contains("buoys (WFS)"), "\(found.notes)")
        let (down, _) = try Self.source(try temporaryDirectory(), failing: "/")
        await #expect(throws: (any Error).self) { try await down.nearest(to: Self.uto, at: Self.ten) }
    }

    @Test func reliabilityAndT850() {
        func reading(_ kind: WaterTemperature.Kind, km: Double, minutes: Double) -> WaterTemperature.Reading {
            WaterTemperature.Reading(observation: .init(latitude: 0, longitude: 0, time: Self.ten, celsius: 16, kind: kind),
                                     distance: km * 1000, bearing: 0, offset: minutes * 60)
        }
        #expect(WaterTemperature.reliability(reading(.buoy, km: 20, minutes: -30)).grade == "good")
        #expect(WaterTemperature.reliability(reading(.buoy, km: 62, minutes: 0)).grade == "fair")
        #expect(WaterTemperature.reliability(reading(.buoy, km: 140, minutes: 0)).grade == "poor")
        // A tide gauge and the model analysis are at best fair.
        #expect(WaterTemperature.reliability(reading(.tideGauge, km: 5, minutes: 0)).grade == "fair")
        #expect(WaterTemperature.reliability(reading(.era5, km: 10, minutes: 0)).grade == "fair")
        // Nothing within 150 km and 3 h.
        let far = WaterTemperature.Observation(latitude: 62, longitude: 25, time: Self.ten, celsius: 15, kind: .buoy)
        let late = WaterTemperature.Observation(latitude: 59.8, longitude: 21.4, time: Self.ten.addingTimeInterval(4 * 3600), celsius: 15, kind: .buoy)
        #expect(WaterTemperature.nearest([far, late], to: Self.uto, at: Self.ten) == nil)
        // T850 between 925 and 700 hPa, linear in ln p.
        let profile = AtmosphericProfile(
            levels: [.init(pressure: 1000, height: 100, temperature: 20), .init(pressure: 925, height: 760, temperature: 12),
                     .init(pressure: 700, height: 3000, temperature: -4)],
            validTime: Self.ten, location: Self.uto, sourceID: "test", model: "test", kind: .reanalysis, attribution: "")
        let t850 = WaterTemperature.temperature(profile, atPressure: 850)
        let f = (log(925.0) - log(850)) / (log(925.0) - log(700))
        #expect(abs((t850 ?? 0) - (12 - 16 * f)) < 1e-9)
        #expect(WaterTemperature.temperature(profile, atPressure: 500) == nil)
    }
}

/// ERA5's sea-surface temperature through the synthetic ARCO store (its `sea_surface_temperature` array holds a copy
/// of the 2 m temperature chunks: finite everywhere, so the nearest grid point wins).
@Suite struct WaterTemperatureERA5Tests {
    @Test func nearestSeaPointFromItsOwnCache() async throws {
        let (url, log) = EnvironmentProviderTests.mockStore()
        let source = EnvironmentProviderTests.era5(url, cache: EnvironmentCache(directory: try temporaryDirectory()))
        let point = EnvironmentProviderTests.casePoint   // 61.365 N 23.41 E
        let found = try #require(try await source.seaSurfaceTemperature(near: point, time: utcDate(2026, 8, 16, 13, 10), searchKm: 20))
        let o = found.reading.observation
        // The nearest 0.25° point is 61.25 N 23.5 E (12.9 km) and the nearest hour 13Z.
        #expect(o.kind == .era5 && o.latitude == 61.25 && o.longitude == 23.5 && o.time == utcDate(2026, 8, 16, 13))
        #expect(abs(found.reading.distance - 13_900) < 1500, "\(found.reading.distance)")
        #expect(o.celsius > 0 && o.celsius < 40 && found.bytes > 0)
        // Only the one field is read: its chunk, by byte ranges.
        let chunks = log.requests.compactMap(\.url?.path).filter { $0.contains(".0.0") }
        #expect(!chunks.isEmpty && chunks.allSatisfy { $0.contains("sea_surface_temperature") }, "\(chunks)")
        // Again: from the cache (era5-sst/), no request.
        let before = log.count
        let again = try #require(try await source.seaSurfaceTemperature(near: point, time: utcDate(2026, 8, 16, 13, 10), searchKm: 20))
        #expect(log.count == before && again.reading.observation.celsius == o.celsius)
    }
}
