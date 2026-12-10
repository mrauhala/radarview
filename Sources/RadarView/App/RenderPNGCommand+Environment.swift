import AppKit
import Foundation
import RadarCore
import RadarData
import RadarRender
import SwiftUI

extension RenderPNGCommand {
    /// `--environment [source]`, `--no-soundings`, `--isotherms`, `--environment-panel`: the environment of the shown
    /// radar is planned and fetched here, synchronously, before the analysis (which takes its freezing level, model
    /// storm motions and dealiasing first guess from it). The plan's cost and the result are printed.
    static func applyEnvironmentOptions(_ options: CommandLineOptions, model: ViewerModel) {
        if options.isotherms { model.environment.preferences.isotherms = true }
        if options.environmentPanel != nil { model.environment.preferences.panel = true }
        guard let wanted = options.environment else {
            if options.isotherms || options.environmentPanel != nil {
                print("environment: none fetched (--environment fetches one; isotherms and the panel need it)")
            }
            return
        }
        let store = model.environment
        store.synchronous = true
        store.preferences.policy = .always
        store.preferences.soundings = !options.noSoundings
        store.forcedSource = wanted == "auto" ? nil : wanted
        let start = ContinuousClock.now
        model.refreshEnvironment(force: true)
        let ms = start.duration(to: .now).milliseconds
        guard let c = model.environmentCase else {
            print("environment: no radar volume")
            return
        }
        if let plan = c.plan {
            print("environment source: \(plan.sourceName) — \(plan.reason)")
            print("environment cost: " + plan.costText)
            for r in plan.rankings { print("  ranked: \(r.name) — \(r.usable ? "usable" : "not usable"): \(r.reason)") }
            for n in plan.soundings?.notes ?? [] { print("  soundings: " + n) }
        }
        print("environment: " + (model.environmentStatusText ?? "—") + String(format: " (%.1f s)", ms / 1000))
        guard let data = c.data else { return }
        print(String(format: "  fetched %@ in %.1f s: %d cached, %d fetched", EnvironmentCost.megabytes(data.report.bytes), data.seconds,
                     data.report.cached, data.report.fetched))
        for n in data.notes.prefix(4) { print("  note: " + n) }
        if let key = model.current?.key {
            let content = model.environmentPanelContent(key: key)
            if !content.source.isEmpty { print("  " + content.source) }
            for v in content.validity { print("  " + v) }
            for row in content.levels + content.winds + content.thermo {
                print("  " + row.name + ": " + row.value + (row.reliability.map { " (" + $0 + ")" } ?? "") + (row.note.map { "; " + $0 } ?? ""))
            }
            for s in content.soundings {
                print("  sounding " + s.title + " — " + s.subtitle)
                for row in s.rows { print("    " + row.name + ": " + row.value + (row.note.map { " (" + $0 + ")" } ?? "")) }
            }
            for n in content.soundingNotes { print("  soundings: " + n) }
        }
        for credit in model.environmentCredits { print("  credit: " + credit) }
    }

    /// The environment panel as an image (the window's SwiftUI view, laid out at full height).
    static func writeEnvironmentPanel(_ model: ViewerModel, key: String? = nil, to url: URL) throws {
        let view = EnvironmentPanelView(content: model.environmentPanelContent(key: key), scrollable: false)
            .frame(width: AnalysisPanelStack.width)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
        try writePNG(image, to: url)
    }
}
