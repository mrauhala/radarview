import Foundation
import RadarModel
import Testing
@testable import RadarData

/// Credits that follow what is shown: a local file's data source, and the map's name sources only where their names
/// can be drawn.
struct CreditTests {
    private let site = RadarSite(id: "fikuo", name: "Kuopio", latitude: 62.86, longitude: 27.38, height: 268)

    @Test func localFileDataCredit() {
        let t = Date(timeIntervalSince1970: 1_750_000_000)
        let odim = RadarVolume(site: site, nominalTime: t, sweeps: [], conventions: "ODIM_H5/V2_3",
                               sourceDescription: "WMO:02918,RAD:FI47,PLC:Kuopio,NOD:fikuo")
        #expect(SourceAttribution.local(odim) == "Data: Finnish Meteorological Institute, local file")
        let byRAD = RadarVolume(site: site, nominalTime: t, sweeps: [], conventions: "ODIM_H5/V2_2", sourceDescription: "RAD:SE50")
        #expect(SourceAttribution.local(byRAD) == "Data: SMHI, local file")
        let nexrad = RadarVolume(site: site, nominalTime: t, sweeps: [], conventions: "NEXRAD Level II AR2V0006")
        #expect(SourceAttribution.local(nexrad) == "Data: NOAA National Weather Service (NEXRAD Level II), local file")
        let unknown = RadarVolume(site: site, nominalTime: t, sweeps: [], conventions: "ODIM_H5/V2_3", sourceDescription: "PLC:Somewhere")
        #expect(SourceAttribution.local(unknown) == "Data: local file")
    }

    @Test func mapCreditNamesOnlyTheSourcesInView() {
        // Sorted by rank, as `bundledPlaces` is.
        let places = [
            BasemapPlace(name: "Helsinki", longitude: 24.94, latitude: 60.17, rank: 2, countryCode: "FI"),
            BasemapPlace(name: "Stockholm", longitude: 18.07, latitude: 59.33, rank: 2, countryCode: "SE"),
            BasemapPlace(name: "Norman", longitude: -97.44, latitude: 35.22, rank: 9, countryCode: "US"),
            BasemapPlace(name: "Moore", longitude: -97.49, latitude: 35.34, rank: 11, countryCode: "US"),
            BasemapPlace(name: "Lohja", longitude: 24.07, latitude: 60.25, rank: 12, countryCode: "FI"),
        ]
        func view(_ lat: Double, _ lon: Double, km: Double, rank: Int) -> Basemap.LabelledView {
            Basemap.LabelledView(latitude: lat, longitude: lon, halfWidth: km * 1000, halfHeight: km * 1000, maxRank: rank)
        }
        // Over Helsinki: the Survey's names; no GeoNames town.
        #expect(Basemap.nameSources(of: [view(60.2, 24.9, km: 50, rank: 13)], places: places) == .landSurvey)
        // Over Oklahoma zoomed in: GeoNames towns.
        #expect(Basemap.nameSources(of: [view(35.3, -97.5, km: 30, rank: 13)], places: places) == .geoNames)
        // Zoomed out over Oklahoma: only Natural Earth's large places can be named.
        #expect(Basemap.nameSources(of: [view(35.3, -97.5, km: 30, rank: 6)], places: places) == [])
        // Over Stockholm (Natural Earth): neither.
        #expect(Basemap.nameSources(of: [view(59.3, 18.1, km: 20, rank: 13)], places: places) == [])
        #expect(Basemap.nameSources(of: [], places: places) == [])
        // A 1 × 2 over both.
        let both = Basemap.nameSources(of: [view(60.2, 24.9, km: 50, rank: 13), view(35.3, -97.5, km: 30, rank: 13)], places: places)
        #expect(both == [.geoNames, .landSurvey])

        #expect(Basemap.credit(names: []) == "© OpenStreetMap contributors, Overture Maps Foundation · Natural Earth")
        #expect(Basemap.credit(names: .landSurvey).hasSuffix("Natural Earth · Nimistö © Maanmittauslaitos (CC BY 4.0)"))
        #expect(Basemap.credit(names: .geoNames).hasSuffix("Natural Earth · GeoNames (CC BY 4.0)"))
        #expect(Basemap.credit(names: [.geoNames, .landSurvey]) == Basemap.attribution, "both: the full line")
    }
}
