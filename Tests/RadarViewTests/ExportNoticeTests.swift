import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// What exported images say beside the picture: the low-confidence statement first in the `--render-png` credit
/// line, and the ERA5 credit with the data's own date before the licence notice's year.
struct ExportNoticeTests {
    @Test func notesLeadTheCreditLine() {
        let map = "© OpenStreetMap contributors"
        let note = "Low-confidence dealiased gates (VCONF < 50 %) dimmed"
        let line = ExportCredit.make(data: "Data: FMI", width: 4000, scale: 1, mapCredit: map, notes: [note])
        #expect(line == note + " · Data: FMI · Map " + map)
        #expect(ExportCredit.make(data: nil, width: 4000, scale: 1, mapCredit: map, notes: [note]) == note + " · " + map)
        // Narrow: the data credit is shortened, the note kept.
        let narrow = ExportCredit.make(data: "Contains data from DMI", width: 200, scale: 1, mapCredit: map, notes: [note])
        #expect(narrow.hasPrefix(note + " · DMI"))
        #expect(ExportCredit.make(data: "Data: FMI", width: 4000, scale: 1, mapCredit: map) == "Data: FMI · Map " + map)
    }

    /// A scene drawn outside the window (the hail image) credits the Survey's names only where they can be drawn.
    @Test func sceneMapCreditFollowsItsView() throws {
        try #require(!Basemap.bundledPlaces.isEmpty)
        func scene(_ lat: Double, _ lon: Double, labels: Bool = true) -> Scene {
            var v = Viewport(rect: CGRect(x: 0, y: 0, width: 1200, height: 1200),
                             camera: Camera(centre: GeoPoint(latitude: lat, longitude: lon), metresPerPixel: 100))
            v.overlays.placeLabels = labels
            return Scene(viewports: [v], theme: .dark)
        }
        let finland = ExportCredit.mapCredit(of: scene(62.86, 27.38), uiScale: 2)
        #expect(finland.contains("Nimistö © Maanmittauslaitos"), "\(finland)")
        let oklahoma = ExportCredit.mapCredit(of: scene(35.33, -97.28), uiScale: 2)
        #expect(!oklahoma.contains("Maanmittauslaitos") && oklahoma.contains("OpenStreetMap"), "\(oklahoma)")
        #expect(ExportCredit.mapCredit(of: scene(62.86, 27.38, labels: false), uiScale: 2) == Basemap.credit(names: []))
    }

    @MainActor @Test func era5CreditDatesTheDataBeforeTheLicenceYear() throws {
        let request = EnvironmentStoreTests.request()
        let data = EnvironmentStoreTests.data(EnvironmentStoreTests.plan(request, cheap: true), soundings: false)
        try #require(!data.hourly.isEmpty)
        let credit = ViewerModel.environmentCredit(data)
        // 2009-06-28 15:00Z: the case's date, then the licence's wording kept exact.
        #expect(credit.hasPrefix("Isotherms: ERA5 2009-06-28 15 UTC (CC BY 4.0); "), "\(credit)")
        #expect(credit.hasSuffix(ERA5Source.licenceNotice))
        #expect(ERA5Source.licenceNotice.hasPrefix("Contains modified Copernicus Climate Change Service information "))
        // Hours across midnight give both dates.
        var two = data
        let later = data.hourly[0].validTime.addingTimeInterval(10 * 3600)
        var next = data.hourly[0]
        next.validTime = later
        two.hourly.append(next)
        #expect(ViewerModel.environmentCredit(two).hasPrefix("Isotherms: ERA5 2009-06-28 15–2009-06-29 01 UTC"))
        var same = data
        next.validTime = data.hourly[0].validTime.addingTimeInterval(3 * 3600)
        same.hourly.append(next)
        #expect(ViewerModel.environmentCredit(same).hasPrefix("Isotherms: ERA5 2009-06-28 15–18 UTC"))
    }
}
