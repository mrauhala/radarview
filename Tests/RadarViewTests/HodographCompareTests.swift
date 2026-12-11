import Foundation
import RadarCore
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The hodograph viewport's readout, and two sweeps compared (View ▸ Compare Sweeps): the layout and links it sets
/// and the difference the probe reads.
@MainActor @Suite
struct HodographCompareTests {
    static let column: [(heightAGL: Double, wind: WindVector)] = [
        (0, WindVector(u: 0, v: 0)), (1000, WindVector(u: 10, v: 0)), (3000, WindVector(u: 10, v: 10)), (6000, WindVector(u: 20, v: 10)),
    ]

    @Test func readoutGivesShearSRHAndBunkersOfTheProfile() {
        let motion = WindVector(u: 12, v: 2)
        let lines = HodographChartContent.readout(Self.column, motion: motion, motionName: "×",
                                                  bunkers: SoundingWind.bunkers(Self.column), bunkersNote: "0–6 km of this VAD")
        #expect(lines[0] == "Bulk shear 0–1 km 10.0 · 0–3 km 14.1 · 0–6 km 22.4 m/s")
        let srh1 = SoundingWind.helicity(Self.column, motion: motion, to: 1000)!.value
        let srh3 = SoundingWind.helicity(Self.column, motion: motion, to: 3000)!.value
        #expect(lines[1] == String(format: "SRH 0–1 km %.0f · 0–3 km %.0f m²/s² relative to ×", srh1, srh3))
        #expect(lines[2].hasPrefix("Bunkers R ") && lines[2].hasSuffix("(0–6 km of this VAD)"))
    }

    @Test func aShallowOrRaisedProfileSaysSo() {
        // A VAD from 0.4 to 2 km: the layers it misses are "not reached", the ones it starts inside say where.
        let column: [(heightAGL: Double, wind: WindVector)] = [(400, WindVector(u: 2, v: 1)), (2000, WindVector(u: 12, v: 6))]
        let lines = HodographChartContent.readout(column, motion: nil, motionName: "", bunkers: nil,
                                                  bunkersNote: "the VAD stops at 2.0 km, short of 6 km")
        #expect(lines[0].hasPrefix("Bulk shear 0.4–1 km "))
        #expect(lines[0].contains("0–3 km not reached") && lines[0].contains("0–6 km not reached"))
        #expect(lines[1] == "SRH: no storm motion to compute it against")
        #expect(lines[2] == "Bunkers: the VAD stops at 2.0 km, short of 6 km")
        // Lowest wind 0.8 km up: no near-surface wind to start from (as vad_profile).
        let high = HodographChartContent.readout([(800, WindVector(u: 2, v: 1)), (3000, WindVector(u: 12, v: 6))], motion: nil,
                                                 motionName: "", bunkers: nil, bunkersNote: "none")
        #expect(high == ["Bulk shear and SRH: none (the lowest wind is 0.8 km up, above 0.5 km)", "Bunkers: none"])
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"))
    func compareSweepsSetsUpTwoLinkedPPIsAndTheProbeDifference() throws {
        let url = SavedViewRoundTripTests.fixtures.appendingPathComponent("202106221400_fiuta_PVOL.h5")
        let context = try RenderContext()
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1200, 600), scale: 1)
        model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(try ODIMReader.read(url: url), context: context),
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: true)
        model.compareSweeps()
        #expect(model.layout == .oneByTwo && model.viewports.count == 2)
        #expect(model.links.contains(.camera) && model.links.contains(.time) && !model.links.contains(.elevation))
        let volume = try #require(model.loaded(0)?.volume)
        let a = try #require(model.viewports[0].sweepIndex), b = try #require(model.viewports[1].sweepIndex)
        #expect(volume.sweeps[b].elevation > volume.sweeps[a].elevation, "B is one elevation up")
        // Where both sweeps have echo (the probe reads 9.3 and 3.3 dBZ there).
        let camera = try #require(model.viewports[0].camera)
        model.pin(viewport: 0, pixel: camera.pixel(for: GeoPoint(latitude: 64.9, longitude: 26.3), centrePixel: model.centrePixel(0)))
        let report = try #require(model.probe())
        #expect(report.lines.count == 2 && report.lines.allSatisfy(\.hasValue))
        #expect(report.differences.count == 1)
        #expect(report.differences.first?.hasPrefix("B − A  ") == true)
        #expect(report.differences.first?.contains("beam centres") == true)
        // The hodograph content in a slot: no colour scale, a chart once the volume is there.
        model.showContent(.hodograph, viewport: 1)
        #expect(model.viewport(1).chart != nil)
        #expect(model.viewport(1).overlays.colorBar == false)
    }

    @Test func commandLineOptions() {
        let step = CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--compare-sweeps", "2", "--probe-panel", "p.png", "a.h5"])
        #expect(step.errors.isEmpty && step.compareSweeps?.step == 2 && step.compareSweeps?.quantity == nil && step.probePanel != nil)
        let moment = CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--compare-sweeps", "ZDR", "a.h5"])
        #expect(moment.compareSweeps?.quantity == Quantity("ZDR"))
        #expect(!CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--compare-sweeps", "0", "a.h5"]).errors.isEmpty)
        #expect(CommandLineOptions.parse(["RadarView", "--render-png", "a.png", "--plan", "hodograph", "a.h5"]).plan == .hodograph)
    }
}
