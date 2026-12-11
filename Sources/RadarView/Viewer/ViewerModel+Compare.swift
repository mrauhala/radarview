import Foundation
import RadarModel
import RadarRender

// MARK: Compare two sweeps

extension ViewerModel {
    /// View ▸ Compare Sweeps (`--compare-sweeps`): the focused viewport's PPI beside a copy of it, side by side
    /// (1 × 2), pan/zoom and time linked, elevation unlinked; the copy `step` elevations higher (lower when there is no
    /// higher one), or, given `quantity`, the same sweep's `quantity` (two moments). The probe then reads both at the
    /// shared cursor with their difference (`ProbeReport.differences`). Nothing new is linked: the existing view links.
    func compareSweeps(step: Int = 1, quantity: Quantity? = nil) {
        guard current != nil, viewports.indices.contains(focused) else { return }
        let oldRect = rect(focused)
        let compared = focused
        var template = viewports[focused]
        template.savedContent = nil
        layout = .oneByTwo
        protocolNumber = nil
        viewports = [template, template]
        let newRect = rect(0)
        for i in viewports.indices {
            viewports[i].camera = viewports[i].camera.map { Self.keepingExtent($0, from: oldRect, to: newRect) }
        }
        focused = 0
        hover = nil
        loupe = nil
        keepPin { $0 == compared ? 0 : nil }  // the compared viewport is A; B is a new copy
        links.insert([.camera, .time])
        links.remove(.elevation)
        if persists { Preferences.links = links }
        for i in viewports.indices where viewports[i].content.kind != .ppi { showContent(.ppi, viewport: i) }
        if viewports[0].camera == nil { resetView(notifying: false) }
        rebuildDerived()
        if let quantity {
            selectQuantity([quantity], viewport: 1)
        } else if step != 0 {
            let before = viewports[1].sweepIndex
            stepElevation(step, viewport: 1)
            if viewports[1].sweepIndex == before { stepElevation(-step, viewport: 1) }
        }
        // One colour range for both when they show the same kind of quantity (an adaptive velocity range follows each
        // sweep's Nyquist interval): the wider of the two, unless the user has set one.
        var shared = ""
        if let qa = viewports[0].quantity, let qb = viewports[1].quantity, ScaleGroup(qa) == ScaleGroup(qb),
           rangeOverrides[ScaleGroup(qa)] == nil, let a = derived[safe: 0]?.scale, let b = derived[safe: 1]?.scale,
           WindowLevel.isAdjustable(a), WindowLevel.isAdjustable(b), a.range != b.range {
            let range = min(a.range.lowerBound, b.range.lowerBound)...max(a.range.upperBound, b.range.upperBound)
            rangeOverrides[ScaleGroup(qa)] = range
            rebuildDerived()
            shared = "; one colour range \(Presentation.range(range, quantity: qa)) (⌥W double-tap resets)"
        }
        remember()
        note("Compare sweeps: A and B share pan, zoom and time; ↑/↓ moves the focused one only" + shared, duration: 5)
        notify(.all)
    }
}
