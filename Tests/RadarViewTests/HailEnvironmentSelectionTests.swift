import Foundation
import RadarCore
import RadarMCP
import RadarRender
import Testing
@testable import RadarView

/// Which 0 °C and −20 °C heights the column products take: the model's sloping surface per grid point when the
/// model's value is the one used, one value otherwise; the user's value overrides everything; the −20 °C height
/// comes from the sounding only when the freezing level does.
@MainActor
struct HailEnvironmentSelectionTests {
    static func candidate(_ h: Double, _ origin: FreezingLevelCandidate.Origin) -> FreezingLevelCandidate {
        origin == .model
            ? .model(EnvironmentValue(value: h, reliability: .higher, typicalError: 150, reason: "ERA5"), label: "ERA5 0.25° 15Z", atSite: false)
            : FreezingLevelCandidate(origin: .sounding, height: h, label: "Jokioinen 12Z sounding", reliability: .higher, typicalError: 100,
                                     caveat: nil)
    }

    @Test func freezingSurfaceAndMinus20Precedence() throws {
        guard let context = try? RenderContext() else { return }
        let store = AnalysisStore(context: context)
        let surface0 = IsothermSurface(temperature: 0, latitudes: [60, 64], longitudes: [24, 28], heights: [2800, 2800, 3100, 3100])
        let surface20 = IsothermSurface(temperature: -20, latitudes: [60, 64], longitudes: [24, 28], heights: [5900, 5900, 6200, 6200])
        store.environmentFreezing["v"] = VolumeFreezingInputs(
            model: Self.candidate(2980, .model), field: surface0, sounding: Self.candidate(2850, .sounding),
            minus20Model: Self.candidate(6060, .model), minus20Field: surface20, minus20Sounding: Self.candidate(5950, .sounding))
        // The model's value: its surfaces per grid point.
        #expect(store.freezingLevel("v") == 2980)
        #expect(store.freezingField("v") == surface0)
        #expect(store.minus20("v")?.candidate.height == 6060 && store.minus20("v")?.field == surface20)
        // The sounding picked: its −20 °C height, no surfaces.
        store.preferSoundingFreezingLevel = true
        #expect(store.freezingLevel("v") == 2850 && store.freezingField("v") == nil)
        #expect(store.minus20("v")?.candidate.height == 5950 && store.minus20("v")?.field == nil)
        // The user's value overrides everything: one value everywhere; the model's −20 °C level still serves MESH.
        store.preferSoundingFreezingLevel = false
        store.userFreezingLevel = 3300
        #expect(store.freezingLevel("v") == 3300 && store.freezingField("v") == nil)
        #expect(store.minus20("v")?.candidate.height == 6060)
        // No environment: no −20 °C height, so no hail indices.
        #expect(store.minus20("other") == nil)
    }
}

/// FMI's survey criterion along a track: the longest run of consecutive volumes at or above HHI 8 and 10.
struct HHIPersistenceTests {
    @Test func longestRunAboveEachThreshold() throws {
        let t0 = Date(timeIntervalSince1970: 1_786_886_400)
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        let samples: [(time: Date, hhi: Double?)] = [(at(0), 9), (at(5), 10.5), (at(10), 11), (at(15), 8.2), (at(20), 7),
                                                     (at(25), 12), (at(45), 12), (at(50), nil)]
        let runs = try #require(MCPToolbox.hhiPersistence(samples).arrayValue)
        let eight = try #require(runs.first { $0["threshold"]?.doubleValue == 8 })
        #expect(eight["longest_minutes"]?.doubleValue == 15 && eight["volumes"]?.intValue == 4)
        // HHI ≥ 10 at 5 and 10 min (5 min); 25 and 45 min are 20 min apart: two runs of one volume each.
        let ten = try #require(runs.first { $0["threshold"]?.doubleValue == 10 })
        #expect(ten["longest_minutes"]?.doubleValue == 5 && ten["volumes"]?.intValue == 2)
    }
}

/// The cell table keeps the HHI column and shows THI and FMI's open-top estimate when a value is hovered.
@MainActor
struct CellTableHailToolTipTests {
    @Test func hhiAndPOHToolTips() {
        var row = CellRow(trackID: 2, cellIndex: 0, score: 44, maxReflectivity: 70, maxHeight: 700, echoTop45: 12_800,
                          echoTop45Open: true, vil: 44, vilDensity: 3.1, probabilityOfHail: 1, rotationalVelocity: nil, motion: nil,
                          centroid: GeoPoint(latitude: 35.3, longitude: -97.6))
        row.hhi = 14.2
        row.hhiRange = 13.4...15
        row.thi = 13.2
        row.thiRange = 12.4...14
        row.hhiFreezingLevel = 4210
        #expect(CellPanel.text("hhi", row) == "14.2")
        let plain = CellPanel.toolTip("hhi", row) ?? ""
        #expect(plain.contains("THI 13.2") && plain.contains("HHI -1") && !plain.contains("open"))
        #expect(CellPanel.toolTip("poh", row) == nil, "no open top: no POH tooltip")
        row.openTop45 = OpenTop45Estimate(columns: 799, echoTop45: 12_800, freezingLevel: 4210, extrapolated: true, poh: 1, hhi: 14.5, thi: 13.5)
        let open = CellPanel.toolTip("hhi", row) ?? ""
        #expect(open.contains("HHI 14.5") && open.contains("Saltikoff"))
        #expect(CellPanel.toolTip("poh", row)?.contains("the value shown is measured") == true)
    }
}
