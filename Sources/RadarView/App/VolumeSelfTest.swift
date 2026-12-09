import AppKit
import Foundation
import RadarModel
import RadarRender
import simd

/// Part of the resize self-test (`RADARVIEW_RESIZE_TEST=1`): the volume views driven through the same input paths as
/// the pointer and keys: drag a section endpoint, its body, ⌥-rotate it, draw a new one with X, step the CAPPI height,
/// toggle echo top and VIL, cycle the sweep set and the sampling mode, let the MPR sections follow the cursor, and play
/// the time loop. Returns the number of steps (each must present at least one frame), or nil with a message.
@MainActor
enum VolumeSelfTest {
    static func run(_ controller: ViewerWindowController) async -> (steps: Int, failure: String?) {
        let model = controller.model
        var steps = 0
        func pause(_ ms: Int = 30) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func distance(_ a: GeoPoint, _ b: GeoPoint) -> Double { Sphere.distanceAndBearing(from: a, to: b).distance }

        guard model.current != nil else { return (0, nil) }   // no data: nothing to drive
        controller.perform(.layoutPreset(4))
        await pause(300)
        guard let section = model.sectionViewports.first, let plan = model.viewports.indices.first(where: {
            model.viewports[$0].content.kind == .ppi
        }), let camera = model.viewports[plan].camera, var p = model.sectionParameters(section) else {
            return (steps, "layout 4 has no PPI and section")
        }
        let centre = model.centrePixel(plan)
        let rect = model.rect(plan)

        // 1. Drag the end handle 25 % of the view to the left, in 20 moves.
        let end0 = camera.pixel(for: p.end, centrePixel: centre)
        controller.dragBegan(atPixel: end0, modifiers: [])
        guard model.sectionEdit != nil else { return (steps, "pressing on the section end did not grab it") }
        let shift = SIMD2(-Double(rect.width) * 0.25, Double(rect.height) * 0.1)
        for k in 1...20 {
            controller.dragMoved(toPixel: end0 + shift * Double(k) / 20, modifiers: [])
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        let target = camera.geoPoint(atPixel: end0 + shift, centrePixel: centre)
        guard let moved = model.sectionParameters(section), distance(moved.end, target) < 2 * camera.metresPerPixel,
              distance(moved.start, p.start) < 1 else {
            return (steps, "the section end did not follow the drag")
        }
        p = moved

        // 2. Drag the line's body: both ends move by the same amount.
        let mid = camera.pixel(for: p.midpoint, centrePixel: centre)
        controller.dragBegan(atPixel: mid, modifiers: [])
        for k in 1...10 {
            controller.dragMoved(toPixel: mid + SIMD2(0, 4 * Double(k)), modifiers: [])
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let translated = model.sectionParameters(section), abs(translated.length - p.length) < 0.01 * p.length,
              distance(translated.midpoint, p.midpoint) > 10 * camera.metresPerPixel else {
            return (steps, "dragging the section body did not translate it")
        }
        p = translated

        // 3. ⌥-drag rotates about the midpoint.
        let grab = camera.pixel(for: p.end, centrePixel: centre) + SIMD2(30, 30)
        controller.dragBegan(atPixel: grab, modifiers: .option)
        for k in 1...10 {
            controller.dragMoved(toPixel: grab + SIMD2(0, 15 * Double(k)), modifiers: .option)
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let rotated = model.sectionParameters(section), distance(rotated.midpoint, p.midpoint) < 100,
              abs(rotated.bearing - p.bearing) > 2 else {
            return (steps, "⌥-drag did not rotate the section")
        }

        // 4. X, then drag: a new line; ⇧ snaps it onto a radial through the radar.
        controller.perform(.drawSection)
        let a = centre + SIMD2(Double(rect.width) * 0.1, -Double(rect.height) * 0.15)
        let b = centre + SIMD2(Double(rect.width) * 0.3, Double(rect.height) * 0.2)
        controller.dragBegan(atPixel: a, modifiers: [])
        for k in 1...10 {
            controller.dragMoved(toPixel: a + (b - a) * Double(k) / 10, modifiers: k == 10 ? .shift : [])
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let drawn = model.sectionParameters(section), let site = model.loaded(section)?.volume.site else {
            return (steps, "drawing a section failed")
        }
        let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let bearings = [Sphere.distanceAndBearing(from: radar, to: drawn.start), Sphere.distanceAndBearing(from: radar, to: drawn.end)]
        var turn = abs(bearings[0].bearing - bearings[1].bearing).truncatingRemainder(dividingBy: 180)
        turn = min(turn, 180 - turn)
        guard bearings[0].distance < 1000 || turn < 0.5 else { return (steps, "⇧ did not snap the section onto a radial") }

        // 5. Scroll-equivalents in the section: slide and slab width.
        model.slideSection(3, viewport: section)
        model.stepSlab(3, viewport: section)
        steps += 2
        await pause(150)
        guard (model.sectionParameters(section)?.slabHalfWidth ?? 0) > 0 else { return (steps, "⌥-scroll did not set a slab") }

        // 6. CAPPI height: 100 m steps below 2 km.
        if let cappi = model.viewports.indices.first(where: { model.viewports[$0].content.kind == .cappi }),
           case .cappi(var c) = model.viewports[cappi].content {
            c.height = 1_500
            model.updateContent(.cappi(c), viewport: cappi)
            for _ in 0..<7 {   // 1.5 → 2.0 km in 100 m steps, then 2.25, 2.5
                model.stepThirdDimension(1, viewport: cappi)
                steps += 1
                await pause(60)
            }
            guard case .cappi(let after) = model.viewports[cappi].content, abs(after.height - 2_500) < 1 else {
                return (steps, "CAPPI steps are not 100 m below 2 km and 250 m above")
            }
        }

        // 7. Keys: sampling mode, sweep set, beam lines, echo top and VIL in the PPI (and back).
        model.focus(section)
        for command in [ViewerCommand.cycleSamplingMode, .cycleSweepSet, .toggleBeamLines, .autoHeight, .sectionTopHigher] {
            controller.perform(command)
            steps += 1
            await pause(120)
        }
        model.focus(plan)
        for command in [ViewerCommand.echoTop, .vil, .vil] {
            controller.perform(command)
            steps += 1
            await pause(200)
        }
        guard model.viewports[plan].content.kind == .ppi else { return (steps, "L twice did not return to the PPI") }

        // 7b. The pointer over a MAX side panel: a cursor with height, and the probe reports the panel's value.
        if let maxView = model.viewports.indices.first(where: { model.viewports[$0].content.kind == .max }),
           let layout = model.viewport(maxView).maxLayout {
            for (k, panel) in [layout.eastWest, layout.northSouth].enumerated() {
                let over = SIMD2(Double(panel.midX), Double(panel.midY)) + (k == 0 ? SIMD2(Double(panel.width) * 0.1, 0) : SIMD2(0, -Double(panel.height) * 0.1))
                controller.hover(atPixel: over)
                steps += 1
                await pause(60)
                guard let hover = model.hover, hover.viewport == maxView, hover.cursor.height != nil else {
                    return (steps, "the pointer over a MAX side panel gave no cursor with height")
                }
                guard model.probe()?.lines.contains(where: { $0.context.contains("panel") }) == true else {
                    return (steps, "the probe does not report the MAX side panel's value")
                }
            }
            controller.hover(atPixel: nil)
        }

        // 8. MPR: the sections follow the pointer over the PPI.
        controller.perform(.layoutPreset(6))
        await pause(300)
        let mprPlan = 0
        let before = model.sectionViewports.compactMap { model.sectionParameters($0)?.midpoint }
        let c6 = model.centrePixel(mprPlan)
        for k in 1...10 {
            controller.hover(atPixel: c6 + SIMD2(6 * Double(k), 3 * Double(k)))
            steps += 1
            await pause(20)
        }
        let after = model.sectionViewports.compactMap { model.sectionParameters($0)?.midpoint }
        guard before.count == 2, after.count == 2, zip(before, after).allSatisfy({ distance($0, $1) > 100 }) else {
            return (steps, "MPR sections did not follow the cursor")
        }

        // 9. Time animation with the volume views on screen.
        controller.perform(.layoutPreset(4))
        await pause(200)
        if model.timeline.count > 1 {
            controller.perform(.playPause)
            try? await Task.sleep(for: .seconds(2))
            controller.perform(.playPause)
            steps += 4
        } else {
            controller.perform(.nextTime)
            controller.perform(.previousTime)
        }

        // 10–15. The 3D view.
        let (more, failure) = await run3D(controller)
        return (steps + more, failure)
    }

    /// The 3D quad and the single 3D view: orbit, ⇧-pan and zoom by the pointer, presets and modes, the clip plane
    /// moved by scrolling and turned, the region framed around the cursor and dragged on the map, the opacity
    /// window, and the time loop.
    private static func run3D(_ controller: ViewerWindowController) async -> (steps: Int, failure: String?) {
        let model = controller.model
        var steps = 0
        func pause(_ ms: Int = 30) async { try? await Task.sleep(for: .milliseconds(ms)) }

        controller.perform(.layoutPreset(7))
        await pause(400)
        guard let v = model.volume3DViewports.first, let plan = model.viewports.indices.first(where: {
            model.viewports[$0].content.kind == .ppi
        }), let g0 = model.geometry3D(v) else {
            return (steps, "layout 7 has no 3D view and PPI")
        }
        let c = model.centrePixel(v)

        // 10. Drag orbits, ⇧-drag pans, pinch zooms about the pointer.
        controller.dragBegan(atPixel: c, modifiers: [])
        for k in 1...20 {
            controller.dragMoved(toPixel: c + SIMD2(8 * Double(k), 2 * Double(k)), modifiers: [])
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let g1 = model.geometry3D(v), abs(g1.camera.azimuth - g0.camera.azimuth) > 5 else {
            return (steps, "dragging in 3D did not orbit")
        }
        controller.dragBegan(atPixel: c, modifiers: .shift)
        for k in 1...10 {
            controller.dragMoved(toPixel: c + SIMD2(6 * Double(k), 0), modifiers: .shift)
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let g2 = model.geometry3D(v), simd_distance(g2.camera.target, g1.camera.target) > 100 else {
            return (steps, "⇧-drag in 3D did not pan")
        }
        for _ in 0..<8 {
            controller.zoom(by: 1.1, aboutPixel: c + SIMD2(30, -20))
            steps += 1
            await pause(30)
        }
        guard let g3 = model.geometry3D(v), g3.camera.distance < 0.8 * g2.camera.distance else {
            return (steps, "pinching in 3D did not zoom")
        }

        // 11. Presets and modes there and back.
        model.focus(v)
        guard let quantity = model.viewports[v].quantity, let p0 = model.volume3DParameters(v) else {
            return (steps, "the 3D view has no quantity")
        }
        let preset0 = p0.transferPreset(for: quantity).id
        for command in [ViewerCommand.next3DPreset, .next3DPreset, .cycle3DMode, .cycle3DMode, .cycle3DMode,
                        .previous3DPreset, .previous3DPreset] {
            controller.perform(command)
            steps += 1
            await pause(120)
        }
        guard let p1 = model.volume3DParameters(v), p1.transferPreset(for: quantity).id == preset0, p1.mode == p0.mode else {
            return (steps, "U U Y Y Y ⇧U ⇧U did not return to the first preset and mode")
        }

        // 12. Region: ⌥F around the cursor over the PPI, then drag the outline's edge on the map.
        let rp = model.rect(plan)
        let over = model.centrePixel(plan) + SIMD2(Double(rp.width) * 0.1, -Double(rp.height) * 0.05)
        controller.hover(atPixel: over)
        controller.perform(.frameRegion)
        await pause(300)
        steps += 1
        guard let r0 = model.geometry3D(v)?.region, abs(r0.halfSize - 30_000) < 1, let camera = model.viewports[plan].camera else {
            return (steps, "⌥F did not frame a 60 km region")
        }
        let outline = model.regionOutline(v).map { camera.pixel(for: $0, centrePixel: model.centrePixel(plan)) }
        guard outline.count > 48 else { return (steps, "no region outline on the PPI") }
        let edge = outline[8]
        controller.dragBegan(atPixel: edge, modifiers: [])
        guard model.regionEdit != nil else { return (steps, "pressing on the region outline did not grab it") }
        for k in 1...10 {
            controller.dragMoved(toPixel: edge + SIMD2(4 * Double(k), 3 * Double(k)), modifiers: [])
            steps += 1
            await pause(20)
        }
        controller.dragEnded()
        guard let r1 = model.geometry3D(v)?.region, simd_distance(r1.centre, r0.centre) > 5 * camera.metresPerPixel,
              abs(r1.halfSize - r0.halfSize) < 1 else {
            return (steps, "dragging the region outline did not move the region")
        }

        // 13. Clip plane: J, scroll moves it, ⌥J turns it, ⇧J makes the section cut instead; off again.
        model.focus(v)
        controller.perform(.toggleClipPlane)
        guard let plane0 = model.volume3DParameters(v)?.clipPlane, model.volume3DParameters(v)?.clipEnabled == true,
              let binding = GestureBindings.all.first(where: { $0.scroll == .thirdDimension && $0.device != .trackpad }) else {
            return (steps, "J did not enable a clip plane")
        }
        for _ in 0..<6 {
            controller.scroll(ScrollInput(device: .mouseWheel, modifiers: binding.modifiers, physical: SIMD2(0, 1), contentDelta: SIMD2(0, 1),
                                          pixel: c, began: false, isMomentum: false))
            steps += 1
            await pause(40)
        }
        guard let plane1 = model.volume3DParameters(v)?.clipPlane, simd_distance(plane1.point, plane0.point) > 100 else {
            return (steps, "scrolling did not move the clip plane")
        }
        controller.perform(.rotateClipPlane)
        guard let plane2 = model.volume3DParameters(v)?.clipPlane, simd_dot(plane2.normal, plane1.normal) < 0.99 else {
            return (steps, "⌥J did not turn the clip plane")
        }
        for command in [ViewerCommand.sectionClipPlane, .sectionClipPlane, .toggleClipPlane] {
            controller.perform(command)
            steps += 1
            await pause(150)
        }
        guard model.volume3DParameters(v)?.clipEnabled == false else { return (steps, "J did not turn the clip plane off") }

        // 14. Opacity window: a right-drag widens the ramp; R… the reset is a double tap, so reset directly.
        controller.secondaryDragBegan(atPixel: c)
        for k in 1...8 {
            controller.secondaryDragMoved(toPixel: c + SIMD2(10 * Double(k), -6 * Double(k)))
            steps += 1
            await pause(20)
        }
        controller.secondaryDragEnded()
        guard let gain = model.volume3DParameters(v)?.opacityGain, gain != 1 else {
            return (steps, "right-dragging in 3D did not change the opacity window")
        }
        model.resetOpacityWindow()

        // 15. Single 3D view: the whole coverage again, canonical views, and the time loop with prebuilt bricks.
        controller.perform(.layoutPreset(8))
        await pause(300)
        controller.perform(.resetRegion)
        for _ in 0..<3 {
            controller.perform(.canonical3DView)
            steps += 1
            await pause(150)
        }
        if model.timeline.count > 1 {
            controller.perform(.playPause)
            try? await Task.sleep(for: .seconds(2))
            controller.perform(.playPause)
            steps += 4
        }

        // 16. Several radars (M6): the multi-radar layout (radar A | radar B | composite | 3D composite), cycling the
        // radar of a viewport, every composite method and diagnostic, a composite section, panning the composite.
        if model.isMultiRadar {
            controller.perform(.layoutPreset(HangingProtocol.all.count))
            await pause(400)
            guard model.viewports.count == 4, model.viewports[2].composite, model.viewports[3].composite,
                  model.derived[2].composite != nil, model.radarID(0) != model.radarID(1) else {
                return (steps, "the multi-radar layout does not show two radars and their composite")
            }
            model.focus(0)
            let first = model.radarID(0)
            controller.perform(.nextRadar)
            await pause(100)
            guard model.radarID(0) != first || model.viewports[0].composite else { return (steps, "⇧N did not change the radar") }
            controller.perform(.previousRadar)
            steps += 2
            model.focus(2)
            for _ in CompositeMethod.allCases {
                controller.perform(.nextCompositeMethod)
                steps += 1
                await pause(80)
            }
            for _ in 0..<5 {
                controller.perform(.nextCompositeDiagnostic)
                steps += 1
                await pause(80)
            }
            guard model.compositeDiagnosticNumber == 0 else { return (steps, "the diagnostic cycle did not return to the value") }
            controller.perform(.dualDopplerLobes)
            await pause(80)
            controller.perform(.dualDopplerLobes)
            // Pan the composite plan view (half resolution while moving, full at rest).
            let r = model.rect(2)
            let start = SIMD2(Double(r.midX), Double(r.midY))
            controller.dragBegan(atPixel: start, modifiers: [])
            for k in 1...20 {
                controller.dragMoved(toPixel: start + SIMD2(Double(k) * 6, Double(k) * 2), modifiers: [])
                steps += 1
                await pause(20)
            }
            controller.dragEnded()
            // The composite as a section and back.
            controller.perform(.showContent(.verticalSection))
            await pause(200)
            guard model.derived[2].composite != nil else { return (steps, "the composite section lost its composite") }
            controller.perform(.showContent(.ppi))
            steps += 2
            // Orbit the 3D composite.
            model.focus(3)
            for _ in 0..<2 {
                controller.perform(.canonical3DView)
                steps += 1
                await pause(200)
            }
            guard model.derived[3].composite != nil else { return (steps, "the 3D composite has no composite") }
        }
        controller.perform(.layoutPreset(4))
        await pause(200)
        return (steps, nil)
    }
}
