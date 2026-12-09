import Foundation
@testable import RadarCore
import RadarData
import RadarRender
import Testing
@testable import RadarView

/// Defects found while the user manual was written: the command line, the Open dialog's file filter, the open_event
/// thinning note, credits, the caliper in a 2 × 2 and the hodograph's ring labels.
@MainActor
struct ManualDefectTests {
    // MARK: Command line

    @Test func helpVersionAndUnknownOptions() {
        #expect(CommandLineOptions.parse(["RadarView", "--help"]).help)
        #expect(CommandLineOptions.parse(["RadarView", "-h"]).help)
        #expect(CommandLineOptions.parse(["RadarView", "--version"]).version)
        let unknown = CommandLineOptions.parse(["RadarView", "--render-png", "out.png", "--bogus", "a.h5"])
        #expect(unknown.errors == ["unknown option --bogus"], "an unknown option is an error: exit 2, no window, no render")
        // The usage covers every mode and the options added with it.
        for text in ["--render-png", "--mcp", "--socket PATH", "--fetch", "--live-demo", "--colour-range QUANTITY=min,max",
                     "--help", "--version"] {
            #expect(CommandLineOptions.usage.contains(text), "\(text)")
        }
        #expect(CommandLineOptions.usage.contains("1…\(HangingProtocol.all.count)"))
    }

    @Test func colourRangeAndScaleValues() {
        let ok = CommandLineOptions.parse(["RadarView", "--colour-range", "VRADDH=-30,30", "--color-range", "reflectivity=0,60"])
        #expect(ok.errors.isEmpty)
        #expect(ok.colourRanges.map(\.quantity) == [Quantity("VRADDH"), .dbzh])
        #expect(ok.colourRanges.map(\.range) == [-30...30, 0...60])
        for bad in ["VRADDH=30,-30", "VRADDH", "=1,2", "VRADDH=1", "VRADDH=a,b"] {
            #expect(CommandLineOptions.parse(["RadarView", "--colour-range", bad]).errors.count == 1, "\(bad)")
        }
        // The message says what is accepted: above 0, at most 4.
        let scale = CommandLineOptions.parse(["RadarView", "--scale", "0"]).errors
        #expect(scale == ["--scale expects a pixel scale above 0 and at most 4 (e.g. 2)"])
        #expect(CommandLineOptions.parse(["RadarView", "--scale", "0.5"]).errors.isEmpty)
        #expect(CommandLineOptions.parse(["RadarView", "--scale", "4"]).errors.isEmpty)
    }

    @Test func loggedNumbersHaveNoFloatingPointNoise() {
        #expect(RenderPNGCommand.number(-31.999999999) == "-32")
        #expect(RenderPNGCommand.number(47.880000001) == "47.9")
        #expect(RenderPNGCommand.number(0.30000000000000004) == "0.3")
        #expect(RenderPNGCommand.number(-0.0001) == "0")
        #expect(RenderPNGCommand.number(2.25) == "2.25")
    }

    // MARK: Open dialog

    @Test func openDialogAcceptsNEXRADLevelII() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, _ bytes: [UInt8] = Array("hello".utf8)) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data(bytes).write(to: url)
            return url
        }
        #expect(AppDelegate.isVolumeFile(try file("201306201400_fivan_PVOL.h5")))
        #expect(AppDelegate.isVolumeFile(try file("KTLX20130520_200356_V06")))
        #expect(AppDelegate.isVolumeFile(try file("KTLX20130520_200356_V06.gz")))
        #expect(AppDelegate.isVolumeFile(try file("20250101-120000-001-S.bz2")))
        // No extension, no NEXRAD name: by the first bytes (an Archive II header).
        #expect(AppDelegate.isVolumeFile(try file("volume", Array("AR2V0006.123".utf8) + [0, 0, 0, 0])))
        #expect(!AppDelegate.isVolumeFile(try file("README")))
        #expect(!AppDelegate.isVolumeFile(try file("notes.txt")))
        #expect(AppDelegate.isVolumeFile(dir), "folders stay enabled so the dialog can enter them")
    }

    // MARK: open_event

    @Test func thinningIsNeverSilent() {
        #expect(MCPToolbox.thinningNote([("fikan", 34, 34, 1)]) == "")
        #expect(MCPToolbox.thinningNote([("fikan", 17, 34, 2)])
            == " Thinned: fikan every 2nd volume (17 of 34); for every volume set max_volumes_per_radar to 34.")
        let long = MCPToolbox.thinningNote([("fikan", 25, 73, 3), ("fiuta", 30, 30, 1)])
        #expect(long.contains("fikan every 3rd volume (25 of 73)") && !long.contains("fiuta"))
        #expect(long.hasSuffix("split the range into calls of at most \(EventPlanner.maximumVolumes) volumes per radar."))
    }

    // MARK: Credits

    @Test func exportCreditUsesTheViewsMapCredit() {
        let map = Basemap.credit(names: .landSurvey)
        let line = ExportCredit.make(data: "Data: local file", width: 4000, scale: 1, mapCredit: map)
        #expect(line == "Data: local file · Map " + map)
        #expect(!line.contains("GeoNames"))
        #expect(ExportCredit.make(data: nil, width: 4000, scale: 1, mapCredit: map) == map)
    }

    // MARK: Caliper and hodograph

    @Test func caliperDrawsInFullOnVelocityViewsOnly() {
        for q in [Quantity.vradh, .dealiasedVelocity, .stormRelativeVelocity, .velocityFoldNumber, .dealiasingConfidence] {
            #expect(ViewerModel.showsCaliper(q), "\(q.name)")
        }
        for q in [Quantity.dbzh, .zdr, .rhohv] { #expect(!ViewerModel.showsCaliper(q), "\(q.name)") }
    }

    @Test func ringLabelsAvoidTheStormMotion() {
        // A veering profile in the north-east quadrant with the motion there too: labels go elsewhere.
        let trace = [WindVector(u: 2, v: 3), WindVector(u: 8, v: 10), WindVector(u: 15, v: 14)]
        let q = AnalysisCharts.ringLabelQuadrant(trace, motion: WindVector(u: 9, v: 8))
        #expect(!(q.0 > 0 && q.1 > 0))
        // The motion alone decides when the trace leaves every quadrant free: never its quadrant.
        let m = AnalysisCharts.ringLabelQuadrant([], motion: WindVector(u: 5, v: 5))
        #expect(!(m.0 > 0 && m.1 > 0))
        #expect(AnalysisCharts.ringLabelQuadrant([], motion: nil) == (1, 1), "north-east when free")
    }

    /// The environment panel's T/Td chart: an isotherm label never covers its marker. Kuopio 2009-06-28 15Z: the
    /// −10 °C label, right-aligned at the chart's edge, began on the marker's ring and the ring hid its minus sign.
    @Test func isothermLabelsKeepClearOfTheirMarker() {
        let label = CGSize(width: 60, height: 10)
        let marker = CGPoint(x: 134.5, y: 124)                      // −10 °C at 4.58 km in the 200 pt chart
        let frame = EnvironmentPanelView.isothermLabelFrame(marker: marker, label: label, chartWidth: 200)
        let ring = CGRect(x: marker.x - 3.6, y: marker.y - 3.6, width: 7.2, height: 7.2)   // 3 pt radius, 1.2 pt line
        #expect(!frame.insetBy(dx: -1, dy: -1).intersects(ring))
        #expect(frame.maxX == 196 && frame.maxY < marker.y)        // still at the edge, just above the marker
        // A marker clear of the label keeps the label at its height.
        let clear = EnvironmentPanelView.isothermLabelFrame(marker: CGPoint(x: 60, y: 124), label: label, chartWidth: 200)
        #expect(clear.midY == 124 && clear.maxX == 196)
    }

    // MARK: New-updraft cue

    /// The same updraft seen from successive track points (one volume step apart, a column over) is one event.
    @Test func updraftsMergeIntoDistinctEvents() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let base = LatLon(latitude: 61.365, longitude: 23.41)
        func finding(_ minutes: Double, km: Double, value: Double = 35) -> MCPToolbox.UpdraftFinding {
            MCPToolbox.UpdraftFinding(point: base.destination(azimuth: 90, distance: km * 1000),
                                      result: ColumnHistory.FirstEchoAloft(time: t0.addingTimeInterval(minutes * 60), height: 6000,
                                                                           value: value, elevation: 3))
        }
        let merged = MCPToolbox.merge([finding(5, km: 3), finding(0, km: 0)], [finding(10, km: 6), finding(30, km: 0), finding(0, km: 20)])
        #expect(merged.count == 3, "13:15 at 0–6 km is one; 13:45 and 20 km away are others")
        #expect(merged.first?.result.time == t0, "the earliest first echo kept")
        // trombi: an updraft at 13:05 that reached the lowest beam at 13:10 does not swallow the first echo aloft
        // of 13:15 five km away.
        var early = finding(0, km: 5)
        early.result.lowestBeamTime = t0.addingTimeInterval(300)
        #expect(MCPToolbox.merge([early], [finding(10, km: 0)]).count == 2)
        #expect(MCPToolbox.merge([early], [finding(0, km: 0)]).count == 1, "the same volume is one updraft")
        #expect(MCPToolbox.maximumUpdrafts == 3 && MCPToolbox.updraftGrowth == 5 && MCPToolbox.overhangMargin == 6)
    }

    @Test func compositeMethodWordingMatchesTheMenu() {
        let shiftG = KeyBindings.binding(for: .nextCompositeMethod)?.title ?? ""
        #expect(shiftG.contains("linear-Z mean across radars"))
        for m in CompositeMethod.allCases { #expect(shiftG.contains(m.title), "\(m.title)") }
    }
}
