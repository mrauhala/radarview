import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarView

/// The analysis panels' text at the window's 430-point width and in their images, and the dimming statement of an
/// exported image's credit.
struct DisplayDefectTests {
    // MARK: Dimming statement

    /// In a layout of several views the statement names the velocity views it is about; alone it needs no letter.
    @Test func dimmingStatementNamesItsViews() {
        let what = "Low-confidence dealiased gates (VCONF < 50 %)"
        #expect(ViewerModel.lowConfidenceStatement(views: ["B"], dimmed: [], dimming: false, oneView: false) == what + " not dimmed in B")
        #expect(ViewerModel.lowConfidenceStatement(views: ["A"], dimmed: [], dimming: false, oneView: true) == what + " not dimmed")
        #expect(ViewerModel.lowConfidenceStatement(views: ["B", "D"], dimmed: ["B", "D"], dimming: true, oneView: false)
            == what + " dimmed in B, D")
        #expect(ViewerModel.lowConfidenceStatement(views: ["B"], dimmed: [], dimming: true, oneView: false)
            == what + " not dimmed in B (no confidence for its gates)")
        #expect(ViewerModel.lowConfidenceStatement(views: ["B", "D"], dimmed: ["B"], dimming: true, oneView: false)
            == what + " dimmed in B; not in D (no confidence for its gates)")
    }

    /// A title strip too narrow for the time with the colour range and the dimming note keeps the dimming note (the
    /// colour bar still shows the range) before it falls back to the time alone.
    @Test func titleKeepsTheDimmingNoteLongest() {
        let t = Date(timeIntervalSince1970: 1_369_080_508)   // 2013-05-20 20:08:28Z
        let forms = ViewerModel.titleDetailForms(time: t, colourNote: "colours ±32 m/s (adaptive)", dimmed: true)
        let stamp = Presentation.utcStamp(t), compact = Presentation.utcCompactStamp(t)
        let dim = ViewerModel.lowConfidenceNote
        #expect(forms == [stamp + " · colours ±32 m/s (adaptive) · " + dim, compact + " · colours ±32 m/s (adaptive) · " + dim,
                          stamp + " · " + dim, compact + " · " + dim, stamp, compact])
        #expect(ViewerModel.titleDetailForms(time: t, colourNote: "colours ±32 m/s (adaptive)", dimmed: false)
            == [stamp + " · colours ±32 m/s (adaptive)", compact + " · colours ±32 m/s (adaptive)", stamp, compact])
        #expect(ViewerModel.titleDetailForms(time: t, colourNote: nil, dimmed: false) == [stamp, compact])
    }

    // MARK: Dealiasing panel

    static let dealias = [
        "Dealiasing 2021-06-22 14:05Z · input VRADH · chained from 14:00:00Z",
        " 0 0.3° NI  7.6 · GOOD · conf 94 %, 3.0 % unresolved, 49.1 % unfolded · refined vs coincident 0.4° (NI 48.0) · other elevation 2.0° · previous volume",
        "    68 gates unfolded by ≥ 3 left out: the other elevations within 0.5° disagree",
        " 1 0.7° NI  7.6 · GOOD · conf 97 %",
        "10 25.0° NI 48.0 · GOOD · conf 100 %",
        "LLSD shear · confidence mask auto (on below NI 25 m/s)",
        " 0 0.3° VRADDH: mask on, 2650 low-confidence gates left out",
        "10 25.0° VRADDH: mask off",
    ]

    /// Every sweep's row is drawn alike: rows of sweeps below 10 start with a space (" 0 0.3° …") and were drawn dim,
    /// so the rows of sweep 10 and up (25.0° in the Kankaanpää volume) looked highlighted.
    @Test func dealiasPanelRowsAreAlike() {
        let lines = PanelLine.dealias(Self.dealias)
        #expect(lines.map(\.style) == [.title, .row, .detail, .row, .row, .heading, .row, .row])
        #expect(PanelLine.sweepIndex(" 0 0.3° NI") == 0)
        #expect(PanelLine.sweepIndex("10 25.0° NI") == 10)
        #expect(PanelLine.sweepIndex("LLSD shear") == nil)
        #expect(PanelLine.sweepIndex("    68 gates") == nil)
    }

    /// Lines wider than the panel are wrapped (continuations indented), not cut off at its right edge.
    @Test func dealiasPanelLinesAreWrapped() {
        let width: CGFloat = 600
        let lines = AnalysisCharts.wrappedPanelLines(PanelLine.dealias(Self.dealias)
                                                     + [PanelLine("Freezing level for POH: 3.42 km MSL: bright band, confidence 50 % · from the 2021-06-22 12Z sounding at Oulu, 112 km away")],
                                                     width: width)
        #expect(lines.count > Self.dealias.count + 1)
        for line in lines {
            #expect(AnalysisCharts.textWidth(line.text, size: 10.5, bold: line.style.isBold) <= width, "\(line.text)")
        }
        #expect(lines[1].style == .row && lines[2].style == .row && lines[2].text.hasPrefix("        "),
                "a wrapped row keeps its style, its continuation indented")
        // The freezing level's line (cut off at the right of the Kankaanpää still) is wrapped too.
        let freezing = AnalysisCharts.wrappedPanelLines([PanelLine("Freezing level for POH: none: no widespread precipitation around the radar (QVP 16.0°: 0 levels ≥ 10 dBZ, max 44 dBZ); POH undefined; fetch an environment (⌥⇧E) or enter one (⌥⇧Z)")], width: 760)
        #expect(freezing.count == 2 && freezing.allSatisfy { AnalysisCharts.textWidth($0.text, size: 10.5) <= 760 })
    }

    // MARK: Cell panel

    /// The cell table's title is followed by the freezing level its POH and HHI use (as the manual says), wrapped
    /// to the panel's width.
    @Test func cellTableLevelsFitThePanel() {
        let levels = "Freezing level for POH: 2.98 km MSL (ERA5 0.25°, 14 UTC, sloping) · warm: POH/HHI overestimated hail at such 0 °C in Finland (THI = HHI −1) · −20 °C for MESH 6.03 km MSL (per column)"
        let lines = AnalysisCharts.cellTableLevels(levels, width: 430)
        #expect(lines.count >= 2 && lines.first?.hasPrefix("Freezing level for POH: ") == true)
        #expect(lines.allSatisfy { AnalysisCharts.textWidth($0, size: 9.5) <= 430 - 16 }, "\(lines)")
    }

    /// The trend's footer lists the common sweeps; with many it wraps instead of running off the panel.
    @Test func trendFooterWraps() {
        let footer = "Like with like: 14 common sweeps 0.3° 0.5° 0.7° 1.0° 1.5° 2.0° 3.0° 4.0° 5.0° 7.0° 9.0° 11.0° 13.0° 15.0° · hollow = open top"
        let lines = AnalysisCharts.wrap(footer, width: 430 - 16, size: 9)
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { AnalysisCharts.textWidth($0, size: 9) <= 430 - 16 })
    }

    // MARK: VAD panel

    /// At the window's 430 points the hodograph's captions (with the storm motion) stay in the hodograph's column,
    /// short of the time–height plot's height labels, and the time–height caption is wrapped to its plot.
    @Test(arguments: [CGSize(width: 430, height: 300), CGSize(width: 430, height: 520), CGSize(width: 520, height: 330)])
    func vadCaptionsKeepToTheirColumns(size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let layout = AnalysisCharts.vadLayout(rect, motionTitle: "storm motion from 230° at 21.0 m/s (entered) · Bunkers right 245° at 14.2 m/s")
        let heightLabels = layout.timeHeight.minX - 20   // the height labels: right-aligned 4 points left of the plot
        for line in layout.captions {
            #expect(layout.hodograph.minX + AnalysisCharts.textWidth(line.text, size: 9) <= heightLabels, "\(line.text)")
        }
        #expect(layout.captions.contains { $0.motion })
        for line in layout.timeHeightCaption {
            #expect(layout.timeHeight.minX + AnalysisCharts.textWidth(line, size: 9) <= rect.maxX - 4, "\(line)")
        }
        // Everything inside the panel: the captions below the hodograph, the plot's caption below its time labels.
        let captionsBottom = layout.hodograph.maxY + 12 + AnalysisCharts.vadCaptionLine * CGFloat(layout.captions.count - 1) + 4
        #expect(captionsBottom <= rect.maxY)
        let thCaptionBottom = layout.timeHeight.maxY + 24 + AnalysisCharts.vadCaptionLine * CGFloat(layout.timeHeightCaption.count - 1) + 4
        #expect(thCaptionBottom <= rect.maxY)
        #expect(layout.timeHeight.minY >= rect.minY + 36, "\"km AGL\" below the title")
    }
}
