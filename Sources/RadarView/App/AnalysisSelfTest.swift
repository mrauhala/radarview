import AppKit
import Foundation
import RadarModel
import RadarRender

/// Part of the resize self-test (`RADARVIEW_RESIZE_TEST=1`): the analysis tools through the key and pointer paths.
/// Velocity resolves to dealiased VRADDH and ⇧V flips it to raw and back; the derived quantities show with a
/// "derived" tag; cells are segmented in the background and drawn as annotations; a cell row is selected (the map
/// centres on it); the caliper is armed and measures by a click (auto-find) and by a drag; the side panels open
/// and close. The user's analysis settings are restored at the end. Returns the number of steps, or a failure.
@MainActor
enum AnalysisSelfTest {
    static func run(_ controller: ViewerWindowController) async -> (steps: Int, failure: String?) {
        let model = controller.model
        guard let current = model.current else { return (0, nil) }
        let original = model.analysis.settings
        defer {
            model.analysis.settings = original
            model.saveAnalysisSettings()
            for i in model.viewports.indices { model.resolve(i, like: model.currentSweep(i)) }
            model.rebuildDerived()
            model.notify(.all)   // the window's info update also lays out the side panels
        }
        var steps = 0
        func pause(_ ms: Int = 40) async { try? await Task.sleep(for: .milliseconds(ms)) }
        /// Polls `condition` every 100 ms for up to `seconds`.
        func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 10) {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return condition()
        }

        controller.perform(.layoutPreset(1))
        model.analysis.settings.dealiased = true
        await pause(200)
        let plan = 0
        guard model.viewports.indices.contains(plan), model.viewports[plan].content.kind == .ppi else {
            return (steps, "layout 1 has no PPI")
        }
        // The analysis runs in the background (seconds per volume in a debug build).
        guard await wait(120, { model.analysis.analysis(current.key) != nil }) else {
            return (steps, "the shown volume was not analysed within 120 s")
        }
        let quantities = model.current?.volume.quantities ?? []

        // 1. Velocity: dealiased by default, ⇧V raw, ⇧V back.
        if quantities.contains(.dealiasedVelocity) {
            controller.perform(.quantity("v"))
            await pause()
            guard model.viewports[plan].quantity == .dealiasedVelocity else {
                return (steps, "V did not show dealiased velocity (shows \(model.viewports[plan].quantity?.name ?? "nothing"))")
            }
            controller.perform(.toggleDealiased)
            await pause()
            guard model.viewports[plan].quantity != .dealiasedVelocity else { return (steps, "⇧V did not switch to raw velocity") }
            controller.perform(.toggleDealiased)
            await pause()
            guard model.viewports[plan].quantity == .dealiasedVelocity else { return (steps, "⇧V did not switch back to VRADDH") }
            steps += 3
        }

        // 2. Derived quantities, each tagged "derived" in the title strip.
        for entry in DerivedQuantityKeys.table where quantities.contains(Quantity(entry.name)) {
            controller.perform(.derived(entry.name))
            await pause()
            guard model.viewports[plan].quantity == Quantity(entry.name) else { return (steps, "\(entry.name) was not shown") }
            guard model.viewport(plan).tags.contains(where: { $0.text == "derived" }) else {
                return (steps, "\(entry.name) has no derived tag")
            }
            steps += 1
        }

        // 3. Cells: outlines appear as annotations; the most severe row centres the map.
        controller.perform(.quantity("z"))
        controller.perform(.toggleCells)
        guard await wait(120, { model.analysis.cells != nil }) else { return (steps, "cells were not segmented within 120 s") }
        await pause(100)
        steps += 1
        let rows = model.cellRows()
        if let top = rows.first {
            guard !model.viewport(plan).annotations.isEmpty else { return (steps, "cells found but no outlines drawn") }
            controller.perform(.toggleCellPanel)
            await pause(100)
            guard !controller.analysisPanels.cells.isHidden else { return (steps, "the cell panel did not open") }
            model.selectTrack(top.trackID)
            await pause(100)
            guard let centre = model.viewports[plan].camera?.centre,
                  Sphere.distanceAndBearing(from: centre, to: GeoPoint(latitude: top.centroid.latitude, longitude: top.centroid.longitude))
                    .distance < 2_000 else {
                return (steps, "selecting cell \(top.trackID) did not centre the map on it")
            }
            controller.perform(.toggleCellPanel)
            steps += 3
        }
        let threshold = model.analysis.settings.cellThreshold
        controller.perform(.cycleCellThreshold)
        await pause(100)
        guard model.analysis.settings.cellThreshold != threshold else { return (steps, "⇧Z did not change the cell threshold") }
        steps += 1

        // 4. The caliper on velocity: a click (auto-find), then a drag between two gates; ⌥R clears them.
        if quantities.contains(.dealiasedVelocity) {
            controller.perform(.quantity("v"))
            await pause()
            let before = model.analysis.calipers.count
            let target = model.centrePixel(plan) + SIMD2(40, -30)
            controller.perform(.caliper)
            guard model.analysis.caliperArmed else { return (steps, "⇧R did not arm the caliper") }
            controller.dragBegan(atPixel: target, modifiers: [])
            controller.click(atPixel: target)
            controller.dragEnded()
            await pause()
            guard model.analysis.calipers.count == before + 1, !model.analysis.caliperArmed else {
                return (steps, "a click with the caliper armed did not measure")
            }
            controller.perform(.caliper)
            controller.dragBegan(atPixel: target, modifiers: [])
            for k in 1...6 {
                controller.dragMoved(toPixel: target + SIMD2(6 * Double(k), 2 * Double(k)), modifiers: [])
                await pause(15)
            }
            controller.dragEnded()
            await pause()
            guard model.analysis.calipers.count == before + 2 else { return (steps, "a caliper drag did not measure") }
            controller.perform(.clearCalipers)
            await pause()
            guard model.analysis.calipers.isEmpty else { return (steps, "⌥R did not clear the calipers") }
            steps += 3
        }

        // 5. The VAD and QVP panels open and close.
        for command in [ViewerCommand.vadPanel, .qvpPanel] {
            controller.perform(command)
            await pause(150)
            guard controller.analysisPanels.anyShown else { return (steps, "\(command) did not open its panel") }
            controller.perform(command)
            await pause(80)
            steps += 2
        }
        return (steps, nil)
    }
}
