import CoreGraphics
import Foundation
import RadarCore
import Testing
@testable import RadarView

/// The hodograph viewport's layout over panel sizes: the diagrams are always there at a usable size, and no line of
/// text lies on a diagram or another line (a 1×2 layout of a 1200×600 image once drew no diagram, only text laid over
/// text).
/// The limit covers the wait for the main actor when the whole target runs in parallel (the suite itself takes
/// about 2 s): 2 minutes was exceeded once the target grew.
@MainActor @Suite(.timeLimit(.minutes(10)))
struct HodographLayoutTests {
    /// The smallest diagram side (points) the panels below must get: rings every 10 m/s still 20 points apart at
    /// 20 m/s full scale.
    static let usable: CGFloat = 80

    /// A VAD from 0.1 km and the model from the ground, with the texts of Vihti 24 August 2023 14 UTC.
    static func trace(model: Bool) -> HodographChartContent.Trace {
        let base = model ? 0.0 : 100
        let column: [(heightAGL: Double, wind: WindVector)] = stride(from: base, through: model ? 12_000 : 6700, by: 200).map { h in
            (h, WindVector(u: 2 + 6 * h / 6000, v: -1 + 4 * sin(h / 2000)))
        }
        let bunkers = SoundingWind.bunkers(column)
        let note = model ? "model, effective layer" : "0–6 km of this VAD"
        let motion = WindVector(u: 4.1, v: 0.2)
        return .init(title: model ? "Model" : "Radar VAD · 14:00:00Z",
                     subtitle: model ? "ERA5 0.25° (reanalysis) · valid 2023-08-24 14Z · at the radar · km above the model ground"
                         : "34 levels 0.1–6.7 km above the radar · VRADDH",
                     levels: column.map { .init(height: $0.heightAGL, wind: $0.wind) }, right: bunkers?.right, left: bunkers?.left,
                     readout: HodographChartContent.readout(column, motion: motion, motionName: "×", bunkers: bunkers, bunkersNote: note),
                     compact: HodographChartContent.readout(column, motion: motion, motionName: "×", bunkers: bunkers, bunkersNote: note,
                                                            compact: true, shortName: "×"),
                     model: model)
    }

    /// Both profiles; the VAD alone with the note to fetch the environment; the model alone, the VAD missing.
    static let contents: [(name: String, content: HodographChartContent)] = {
        var both = HodographChartContent()
        both.traces = [trace(model: false), trace(model: true)]
        both.motion = WindVector(u: 4.1, v: 0.2)
        both.motionTitle = "VAD mean 0.1–5.9 km AGL (30 levels): from 267° at 4.1 m/s"
        var vad = both
        vad.traces = [trace(model: false)]
        vad.footer = ["Model hodograph: fetch the environment (⌥⇧E)."]
        var model = HodographChartContent()
        model.traces = [trace(model: true)]
        model.message = "VAD: no radial velocity in this volume"
        return [("both", both), ("VAD", vad), ("model", model)]
    }()

    /// What is wrong with `layout` in `rect`, if anything.
    static func faults(_ layout: HodographLayout, rect: CGRect, traces: Int) -> [String] {
        var faults: [String] = []
        func overlap(_ a: CGRect, _ b: CGRect) -> Bool {
            let i = a.intersection(b)
            return !i.isNull && i.width * i.height > 0.5
        }
        let inside = rect.insetBy(dx: -0.5, dy: -0.5)
        if layout.boxes.count != traces { faults.append("\(layout.boxes.count) diagrams for \(traces) traces") }
        for (k, box) in layout.boxes.enumerated() {
            if box.width < usable || abs(box.width - box.height) > 0.01 { faults.append("diagram \(k) \(box.size)") }
            if box.size != layout.boxes[0].size { faults.append("diagram \(k) \(box.size), not the first's \(layout.boxes[0].size)") }
            if !inside.contains(box) { faults.append("diagram \(k) \(box) outside") }
            for other in layout.boxes[(k + 1)...] where overlap(box, other) { faults.append("diagrams \(k) on another") }
        }
        for (k, line) in layout.lines.enumerated() {
            if line.text.isEmpty { faults.append("empty line \(k)") }
            if line.role == .title, line.text.hasSuffix("…") { faults.append("title cut: '\(line.text)'") }
            if !inside.contains(line.rect) { faults.append("'\(line.text)' \(line.rect) outside") }
            for box in layout.boxes where overlap(line.rect, box) { faults.append("'\(line.text)' on a diagram") }
            for other in layout.lines[(k + 1)...] where overlap(line.rect, other.rect) {
                faults.append("'\(line.text)' on '\(other.text)'")
            }
        }
        return faults
    }

    /// Panels from 200×140 to 1600×1000 points (a 3×3 layout in a small window to one viewport on a large screen).
    @Test func everyPanelSizeGetsItsDiagramsAndNoTextOnText() async {
        var failures: [String] = []
        var tiers: [String: Set<HodographLayout.Tier>] = [:]
        for (name, content) in Self.contents {
            for height in stride(from: 140, through: 1000, by: 60) {
                var previous: HodographLayout.Tier?
                for width in stride(from: 200, through: 1600, by: 100) {
                    let rect = CGRect(x: 0, y: 0, width: width, height: height)
                    let layout = AnalysisCharts.hodographLayout(rect, content: content)
                    failures += Self.faults(layout, rect: rect, traces: content.traces.count).map { "\(name) \(width)×\(height): \($0)" }
                    // A wider panel never keeps less text.
                    if let previous, layout.tier.rawValue > previous.rawValue {
                        failures.append("\(name) \(width)×\(height): \(layout.tier) after \(previous) narrower")
                    }
                    previous = layout.tier
                    tiers[name, default: []].insert(layout.tier)
                    await Task.yield()
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.count) faults: \(failures.prefix(12).joined(separator: "; "))")
        // The range reaches every tier with text, the both-profiles case down to the titles alone.
        #expect(tiers["both"] == [.full, .compact, .titles], "\(tiers)")
        #expect(tiers["VAD"]?.contains(.full) == true && tiers["model"]?.contains(.full) == true)
    }

    /// The panel of the defect (B of a 1×2 layout, 1200×600 pixels at 2 pixels per point) and the two the audit found
    /// fine (1800×1000 in 1×2, 1000×800 alone).
    @Test func theAuditsPanels() throws {
        let both = try #require(Self.contents.first?.content)
        let small = AnalysisCharts.hodographLayout(CGRect(x: 0, y: 0, width: 300, height: 209), content: both)
        #expect(small.tier == .titles && small.boxes.allSatisfy { $0.width >= 120 }, "\(small.tier) \(small.boxes)")
        #expect(small.lines.map(\.text).contains { $0.hasPrefix("× storm motion 267°/4.1 m/s") })
        for rect in [CGRect(x: 0, y: 0, width: 450, height: 375), CGRect(x: 0, y: 0, width: 500, height: 330)] {
            let layout = AnalysisCharts.hodographLayout(rect, content: both)
            #expect(layout.tier == .full && layout.boxes.allSatisfy { $0.width >= 120 }, "\(rect.size): \(layout.tier) \(layout.boxes)")
            #expect(Self.faults(layout, rect: rect, traces: 2).isEmpty)
        }
    }

    @Test func compactReadoutKeepsTheNumbers() throws {
        let column = HodographCompareTests.column
        let motion = WindVector(u: 12, v: 2)
        let full = HodographChartContent.readout(column, motion: motion, motionName: "×", bunkers: SoundingWind.bunkers(column),
                                                 bunkersNote: "0–6 km of this VAD")
        let compact = HodographChartContent.readout(column, motion: motion, motionName: "×", bunkers: SoundingWind.bunkers(column),
                                                    bunkersNote: "0–6 km of this VAD", compact: true, shortName: "×")
        let srh1 = SoundingWind.helicity(column, motion: motion, to: 1000)!.value
        let srh3 = SoundingWind.helicity(column, motion: motion, to: 3000)!.value
        #expect(compact[0] == "Shear 0–1/3/6 km 10.0/14.1/22.4 m/s")
        #expect(compact[1] == String(format: "SRH 0–1/3 km %.0f/%.0f m²/s² (×)", srh1, srh3))
        let b = try #require(SoundingWind.bunkers(column))
        #expect(compact[2] == "Bunkers R " + HodographChartContent.short(b.right) + " · L " + HodographChartContent.short(b.left) + " m/s")
        #expect(full[2].hasSuffix("(0–6 km of this VAD)") && !compact[2].contains("("))
        // Raised, shallow, no motion; the lowest wind too high.
        let raised = HodographChartContent.readout([(400, WindVector(u: 2, v: 1)), (2000, WindVector(u: 12, v: 6))], motion: nil,
                                                   motionName: "", bunkers: nil, bunkersNote: "the VAD stops at 2.0 km, short of 6 km",
                                                   compact: true)
        #expect(raised[0].hasPrefix("Shear 0.4–1/3/6 km ") && raised[0].hasSuffix("/–/– m/s"), "\(raised[0])")
        #expect(raised[1] == "SRH: no storm motion" && raised[2] == "Bunkers: the VAD stops at 2.0 km, short of 6 km")
        let high = HodographChartContent.readout([(800, WindVector(u: 2, v: 1)), (3000, WindVector(u: 12, v: 6))], motion: nil,
                                                 motionName: "", bunkers: nil, bunkersNote: "none", compact: true)
        #expect(high == ["No shear or SRH: lowest wind 0.8 km up", "Bunkers: none"])
    }
}
