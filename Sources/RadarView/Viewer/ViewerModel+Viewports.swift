import CoreGraphics
import Foundation
import RadarModel
import RadarRender
import simd

/// A window/level drag in progress.
struct WindowLevelDrag {
    var group: ScaleGroup
    var quantity: Quantity
    var start: ClosedRange<Double>
    var defaultRange: ClosedRange<Double>
    var transform: ValueTransform
    var startPixel: SIMD2<Double>
    var moved = false
}

extension ViewerModel {
    // MARK: Geometry

    /// Gap between viewports, framebuffer pixels (one point).
    var dividerWidth: Double { max(1, uiScale.rounded()) }
    var bounds: CGRect { CGRect(x: 0, y: 0, width: drawableSize.x, height: drawableSize.y) }
    var viewportRects: [CGRect] { layout.rects(in: bounds, gap: dividerWidth) }

    func viewportIndex(atPixel p: SIMD2<Double>) -> Int? {
        layout.viewportIndex(at: p, in: bounds, gap: dividerWidth)
    }

    func rect(_ i: Int) -> CGRect { viewportRects[safe: i] ?? bounds }

    /// Where viewport `i`'s camera centre is drawn (the middle of its map: a MAX view's plan beside its panels).
    func centrePixel(_ i: Int) -> SIMD2<Double> {
        let r = viewports[safe: i].map { Viewport.mapRect(rect: rect(i), content: $0.content) } ?? rect(i)
        return SIMD2(Double(r.midX), Double(r.midY))
    }

    /// Called by the view after a resize.
    func setDrawable(size: SIMD2<Double>, scale: Double) {
        guard size != drawableSize || scale != uiScale else { return }
        drawableSize = size
        uiScale = scale
        if viewports.contains(where: { $0.camera == nil }), current != nil { resetView(notifying: false) }
        updateLoupeAnchor()
        notify(.scene)
    }

    // MARK: Layouts

    /// ⌘1…⌘9: a hanging protocol (layout and what each viewport shows). Keeps the time, the camera's
    /// centre and visible extent, and the elevation.
    func applyProtocol(_ number: Int) {
        guard let preset = HangingProtocol.all[safe: number - 1] else { return }
        let reference = currentSweep(focused)
        let oldCamera = viewports[safe: focused]?.camera
        let oldRect = rect(focused)
        let key = viewports[safe: focused]?.volumeKey ?? viewports.compactMap(\.volumeKey).first
        layout = preset.layout
        protocolNumber = number
        let rects = viewportRects
        let camera = oldCamera.map { Self.keepingExtent($0, from: oldRect, to: rects.first ?? bounds) }
        viewports = preset.slots.enumerated().map { index, slot in
            var state = ViewportState(content: makeContent(slot.content, camera: camera, rect: rects[safe: index] ?? bounds),
                                      quantities: slot.quantities)
            state.camera = camera
            state.volumeKey = key
            state.sectionBearing = slot.sectionBearing
            // Multi-radar slots: the n-th radar of the session (its volume nearest the time), or the composite.
            switch slot.source {
            case .focused: break
            case .radar(let n):
                if let radar = radars[safe: n] {
                    state.radar = radar.id
                    state.volumeKey = matchedKey(key, radar: radar.id)
                }
            case .composite: state.composite = true
            }
            return state
        }
        sectionsFollowCursor = preset.sectionsFollowCursor
        sectionDrawArmed = false
        sectionEdit = nil
        lastSectionViewport = nil
        focused = 0
        hover = nil
        loupe = nil
        keepPin { _ in nil }  // every slot is new
        for i in viewports.indices { resolve(i, like: reference) }
        if camera == nil, current != nil { resetView(notifying: false) }
        placeSections()
        rebuildDerived()
        remember()
        note(preset.name)
        notify(.all)
    }

    /// View ▸ Layout: a raw layout. Existing viewports are kept; new ones copy the focused viewport.
    func setLayout(_ newLayout: ViewportLayout) {
        guard newLayout != layout || protocolNumber != nil else { return }
        let oldRect = rect(focused)
        let template = viewports[safe: focused] ?? ViewportState(quantities: HangingProtocol.singlePPI.slots[0].quantities)
        layout = newLayout
        protocolNumber = nil
        var next = Array(viewports.prefix(newLayout.viewportCount))
        while next.count < newLayout.viewportCount { next.append(template) }
        viewports = next
        let newRect = rect(0)
        for i in viewports.indices {
            viewports[i].camera = viewports[i].camera.map { Self.keepingExtent($0, from: oldRect, to: newRect) }
        }
        focused = min(focused, viewports.count - 1)
        hover = nil
        loupe = nil
        keepPin { $0 < newLayout.viewportCount ? $0 : nil }  // the first ones stay
        rebuildDerived()
        remember()
        notify(.all)
    }

    private func makeContent(_ kind: ViewportContentKind, camera: Camera?, rect: CGRect) -> ViewportContent {
        let centre = camera?.centre ?? current.map { GeoPoint(latitude: $0.volume.site.latitude, longitude: $0.volume.site.longitude) }
            ?? GeoPoint(latitude: 60, longitude: 25)
        switch kind {
        case .ppi: return .ppi
        case .cappi: return .cappi(CAPPIParameters())
        case .max: return .max(MAXParameters())
        case .echoTop: return .echoTop(EchoTopParameters())
        case .vil: return .vil(VILParameters())
        case .verticalSection: return .verticalSection(.eastWest(through: centre, length: 200_000))
        case .volume3D: return .volume3D(Volume3DParameters())
        case .hail: return .hail(HailParameters())
        case .rotationTrack: return .rotationTrack(RotationTrackParameters())
        case .hodograph: return .hodograph
        }
    }

    /// The camera with the same centre and the same visible extent of the shorter side in a new rectangle.
    static func keepingExtent(_ camera: Camera, from old: CGRect, to new: CGRect) -> Camera {
        let a = Double(min(old.width, old.height)), b = Double(min(new.width, new.height))
        guard a > 1, b > 1 else { return camera }
        return Camera(centre: camera.centre, metresPerPixel: camera.metresPerPixel * a / b)
    }

    func restoreLayout(_ saved: String) {
        if saved.hasPrefix("preset:"), let n = Int(saved.dropFirst(7)), HangingProtocol.all.indices.contains(n - 1) {
            let preset = HangingProtocol.all[n - 1]
            layout = preset.layout
            protocolNumber = n
            viewports = preset.slots.map {
                var state = ViewportState(content: makeContent($0.content, camera: nil, rect: bounds), quantities: $0.quantities)
                state.sectionBearing = $0.sectionBearing
                state.composite = $0.source == .composite
                return state
            }
            sectionsFollowCursor = preset.sectionsFollowCursor
        } else if saved.hasPrefix("layout:"), let raw = ViewportLayout(rawValue: String(saved.dropFirst(7))) {
            layout = raw
            protocolNumber = nil
            viewports = Array(repeating: ViewportState(quantities: HangingProtocol.singlePPI.slots[0].quantities), count: raw.viewportCount)
        }
        derived = Array(repeating: ViewportDerived(), count: viewports.count)
    }

    func remember() {
        guard persists else { return }
        Preferences.lastLayout = protocolNumber.map { "preset:\($0)" } ?? "layout:\(layout.rawValue)"
    }

    // MARK: Focus

    func focus(_ i: Int) {
        guard viewports.indices.contains(i), i != focused else { return }
        focused = i
        notify([.scene, .info])
    }

    func cycleFocus(_ delta: Int) {
        guard viewports.count > 1 else { return }
        focused = (focused + delta + viewports.count) % viewports.count
        notify([.scene, .info])
    }

    // MARK: Links

    func toggleLink(_ link: ViewLinks) {
        if links.contains(link) { links.remove(link) } else { links.insert(link) }
        if persists { Preferences.links = links }
        if links.contains(link) {
            // Bring the others in line with the focused viewport.
            if link == .camera, let camera = viewports[safe: focused]?.camera { setCamera(camera, viewport: focused) }
            if link == .elevation, let sweep = viewports[safe: focused]?.sweepIndex { applySweep(sweep, viewport: focused) }
            if link == .time, let key = viewports[safe: focused]?.volumeKey { setTime(key, source: focused) }
        }
        notify(.info)
    }

    // MARK: Quantity and sweep

    /// The sweep viewport `i` draws now.
    func currentSweep(_ i: Int) -> Sweep? {
        guard let volume = loaded(i)?.volume, let s = viewports[safe: i]?.sweepIndex else { return nil }
        return volume.sweeps[safe: s]
    }

    /// Re-resolves viewport `i`'s quantity and sweep against its volume.
    func resolve(_ i: Int, like reference: Sweep?) {
        guard let volume = loaded(i)?.volume else {
            viewports[i].quantity = nil
            viewports[i].sweepIndex = nil
            return
        }
        var state = viewports[i]
        // The first available of the chain (velocity: dealiased first unless raw is chosen, see effectiveChain).
        state.quantity = HangingProtocol.firstAvailable(effectiveChain(state.quantities), in: volume.quantities)
        if state.content.kind == .ppi, let q = state.quantity {
            var like = reference
            if like == nil, links.contains(.elevation) {
                // Join the other PPIs' elevation.
                like = viewports.indices.lazy.filter { $0 != i && self.viewports[$0].content.kind == .ppi }
                    .compactMap { self.currentSweep($0) }.first
            }
            state.sweepIndex = SweepMatching.match(in: volume, quantity: q, like: like)
        } else {
            state.sweepIndex = nil
        }
        viewports[i] = state
    }

    /// Letter keys: the quantity of the focused viewport.
    func selectQuantity(key: Character) {
        guard let names = QuantityKeys.names(for: key) else { return }
        selectQuantity(names.map { Quantity($0) }, viewport: focused)
    }

    /// Shows the first available of `chain` in viewport `i`.
    func selectQuantity(_ chain: [Quantity], viewport i: Int) {
        guard viewports.indices.contains(i), let first = chain.first else { return }
        guard let volume = loaded(i)?.volume else {
            viewports[i].quantities = chain
            return
        }
        guard let quantity = HangingProtocol.firstAvailable(effectiveChain(chain), in: volume.quantities) else {
            note("\(first.name) is not in this volume")
            return
        }
        let reference = currentSweep(i)
        viewports[i].quantities = chain
        viewports[i].quantity = quantity
        if viewports[i].content.kind == .ppi {
            if let reference, reference.moments[quantity] != nil, !SweepMatching.isBirdbath(reference),
               !(QuantityFamily(quantity).isVelocityLike || QuantityFamily(quantity) == .spectrumWidth) {
                // The same sweep carries it: stay.
            } else {
                viewports[i].sweepIndex = SweepMatching.match(in: volume, quantity: quantity, like: reference)
            }
            if viewports[i].sweepIndex == nil { note("No PPI sweep carries \(quantity.name)") }
        }
        rebuildDerived()
        notify(.all)
    }

    /// PPI sweeps of viewport `i`'s quantity by elevation (birdbath scans excluded).
    func elevationOrder(_ i: Int) -> [Int] {
        guard let volume = loaded(i)?.volume, let q = viewports[safe: i]?.quantity else { return [] }
        return SweepMatching.ppiOrder(volume, quantity: q)
    }

    /// The viewport that drives elevation changes from viewport `i`: itself if it shows a PPI sweep,
    /// otherwise (with linked elevations) the first PPI that does.
    private func elevationDriver(_ i: Int) -> Int? {
        if viewports[safe: i]?.content.kind == .ppi, viewports[i].sweepIndex != nil { return i }
        guard links.contains(.elevation) else { return nil }
        return viewports.indices.first { viewports[$0].content.kind == .ppi && viewports[$0].sweepIndex != nil }
    }

    /// ↑/↓ and the wheel: elevation in a PPI, height in a CAPPI, sideways offset of a section, threshold of an
    /// echo top; MAX, VIL and 3D pass it to the linked PPIs.
    func stepThirdDimension(_ delta: Int, viewport i: Int) {
        guard viewports.indices.contains(i), delta != 0 else { return }
        switch viewports[i].content {
        case .ppi:
            stepElevation(delta, viewport: i)
        case .cappi:
            stepCAPPI(delta, viewport: i)
        case .verticalSection:
            slideSection(delta, viewport: i)
        case .echoTop:
            stepEchoTopThreshold(delta, viewport: i)
        case .max, .vil, .volume3D, .hail, .rotationTrack, .hodograph:
            if let driver = elevationDriver(i) { stepElevation(delta, viewport: driver) }
        }
    }

    func stepElevation(_ delta: Int, viewport i: Int) {
        guard let driver = elevationDriver(i), let sweep = viewports[driver].sweepIndex else { return }
        let order = elevationOrder(driver)
        // A sweep picked from the menu that is not a step of its own (a NEXRAD repeat): its elevation's step.
        guard let volume = loaded(driver)?.volume, volume.sweeps.indices.contains(sweep),
              let position = order.firstIndex(of: sweep)
                ?? order.firstIndex(where: { abs(volume.sweeps[$0].elevation - volume.sweeps[sweep].elevation)
                    <= SweepMatching.sameElevationTolerance }) else { return }
        let next = max(0, min(order.count - 1, position + delta))
        guard next != position else {
            note(delta > 0 ? "Highest elevation" : "Lowest elevation")
            return
        }
        applySweep(order[next], viewport: driver)
    }

    /// Digit keys: the nth elevation (1-based) of the focused viewport's quantity.
    func jumpToElevation(_ n: Int) {
        guard let driver = elevationDriver(focused) else { return }
        let order = elevationOrder(driver)
        guard n >= 1, n <= order.count else {
            note("Only \(order.count) PPI elevations carry \(viewports[driver].quantity?.name ?? "this quantity")")
            return
        }
        applySweep(order[n - 1], viewport: driver)
    }

    /// Sets viewport `i`'s sweep; linked PPIs follow to their nearest matching sweep.
    func applySweep(_ sweep: Int, viewport i: Int) {
        let result = LinkLogic.sweeps(viewports.map(\.sweepIndex), volumes: viewports.indices.map { loaded($0)?.volume },
                                      quantities: viewports.map(\.quantity), kinds: viewports.map(\.content.kind),
                                      source: i, newSweep: sweep, links: links)
        for j in viewports.indices where viewports[j].content.kind == .ppi { viewports[j].sweepIndex = result[j] }
        rebuildDerived()
        updateLoupe()
        notify([.scene, .info])
    }

    // MARK: Camera

    func setCamera(_ camera: Camera, viewport i: Int) {
        let cameras = LinkLogic.cameras(viewports.map(\.camera), kinds: viewports.map(\.content.kind), source: i,
                                        camera: camera, links: links)
        for j in viewports.indices { viewports[j].camera = cameras[j] }
        updateLoupe()
        markInteracting()
        notify(.scene)
    }

    func pan(viewport i: Int, byPixels delta: SIMD2<Double>) {
        guard viewports[safe: i]?.content.isPlanView == true, let camera = viewports[i].camera else { return }
        setCamera(camera.panned(byPixels: delta, centrePixel: centrePixel(i)), viewport: i)
    }

    func zoom(viewport i: Int, by factor: Double, aboutPixel p: SIMD2<Double>) {
        guard factor.isFinite, factor > 0, viewports[safe: i]?.content.isPlanView == true, let camera = viewports[i].camera
        else { return }
        setCamera(camera.zoomed(by: factor, aboutPixel: p, centrePixel: centrePixel(i)), viewport: i)
    }

    /// Drag panning keeps the grabbed point under the pointer.
    func geoPoint(viewport i: Int, atPixel p: SIMD2<Double>) -> GeoPoint? {
        guard viewports[safe: i]?.content.isPlanView == true else { return nil }
        return viewports[i].camera?.geoPoint(atPixel: p, centrePixel: centrePixel(i))
    }

    func place(_ anchor: GeoPoint, atPixel p: SIMD2<Double>, viewport i: Int) {
        guard let camera = viewports[safe: i]?.camera else { return }
        setCamera(camera.placing(anchor, atPixel: p, centrePixel: centrePixel(i)), viewport: i)
    }

    /// The ground distance the volume's widest plan sweep reaches. Vertical (birdbath) sweeps reach no distance
    /// and are left out; a volume with nothing else gets 100 km, and no volume less than 5 km.
    static func coverageRadius(of volume: RadarVolume) -> Double {
        let reach = volume.sweeps.filter { abs($0.elevation) < 80 }
            .map { BeamGeometry.standard.groundDistance(range: $0.maxRange, elevation: $0.elevation) }.max()
        return max(5_000, reach ?? 100_000)
    }

    /// Fits the focused volume into the main viewport, centred on the radar. The Reset View command
    /// (`notifying`) fits the sweep shown; an automatic fit (a new radar, the first data) fits the volume's widest
    /// sweep, so that a radar opened on a high or vertical sweep does not start zoomed in on an empty map.
    func resetView(notifying: Bool = true) {
        guard let volume = current?.volume ?? volumes.last?.volume else { return }
        var site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        var radius = Self.coverageRadius(of: volume)
        if notifying, let sweep = currentSweep(focused), abs(sweep.elevation) < 80 {
            radius = max(5_000, BeamGeometry.standard.groundDistance(range: sweep.maxRange, elevation: sweep.elevation))
        }
        if viewports[safe: focused]?.composite == true, radars.count > 1 {
            // A composite: every radar of the session.
            site = CompositeLayer.centre(of: radars.map(\.location))
            radius = min(radius, 250_000) + (radars.map { Sphere.distanceAndBearing(from: site, to: $0.location).distance }.max() ?? 0)
        }
        let main = rect(0)
        let camera = Camera.fitting(radius: radius, around: site,
                                    viewportSize: SIMD2(Double(max(1, main.width)), Double(max(1, main.height))))
        if links.contains(.camera) {
            for i in viewports.indices { viewports[i].camera = camera }
        } else {
            for i in viewports.indices {
                let r = rect(i)
                viewports[i].camera = Camera.fitting(radius: radius, around: site,
                                                     viewportSize: SIMD2(Double(max(1, r.width)), Double(max(1, r.height))))
            }
        }
        autoFit = notifying ? nil : (viewports.map(\.camera), radius)
        updateLoupe()
        if notifying { notify(.scene) }
    }

    // MARK: Cursor

    /// The pointer moved to `p` in viewport `i` (nil: left the view).
    func setHover(viewport i: Int?, pixel p: SIMD2<Double>?) {
        guard let i, let p, let cursor = cursor(viewport: i, pixel: p) else {
            if hover != nil {
                hover = nil
                notify([.scene, .info])
            }
            return
        }
        hover = (cursor, i)
        followCursor(cursor, source: i)
        notify([.scene, .info])
    }

    /// Click: pins the cursor at `p` (Esc releases).
    func pin(viewport i: Int, pixel p: SIMD2<Double>) {
        guard current != nil, let cursor = cursor(viewport: i, pixel: p) else { return }
        pinned = (cursor, i)
        followCursor(cursor, source: i)
        notify([.scene, .info])
    }

    /// The shared cursor under pixel `p` of viewport `i` (3D: what the ray hits).
    func cursor(viewport i: Int, pixel p: SIMD2<Double>) -> Cursor4D? {
        if viewports[safe: i]?.content.kind == .volume3D { return cursor3D(viewport: i, pixel: p) }
        if let c = sidePanelCursor(viewport: i, pixel: p) { return c }
        return viewport(i).cursor(atPixel: p, uiScale: uiScale)
    }

    /// Pins the cursor at a geographic point of viewport `i` (command line).
    func pin(_ point: GeoPoint, viewport i: Int) {
        guard let camera = viewports[safe: i]?.camera else { return }
        pin(viewport: i, pixel: camera.pixel(for: point, centrePixel: centrePixel(i)))
    }

    func unpin() {
        guard pinned != nil else { return }
        pinned = nil
        notify([.scene, .info])
    }

    /// Pins exactly `cursor` (a reported or saved one, without moving sections; the caller redraws) as picked in
    /// viewport `i`, or in the focused viewport where the layout has no `i`: views saved by 0.2.0 and 0.2.1 can name
    /// one, as their pin kept the index of a viewport a layout change had removed.
    func restorePin(_ cursor: Cursor4D, viewport i: Int) {
        pinned = (cursor, viewports.indices.contains(i) ? i : focused)
    }

    /// The pin after the viewports were rearranged or rebuilt: it stays at its point, height and time (every viewport
    /// shows it). Its viewport (the one it was picked in: the probe's marked line and "All quantities in", the station
    /// readout, `settings.cursor.viewport`) stays where `kept` gives that viewport's new index; where it is gone or its
    /// slot was rebuilt to show something else (nil), the pin belongs to the focused viewport. Never an index the
    /// layout does not have.
    func keepPin(_ kept: (Int) -> Int?) {
        guard let (cursor, i) = pinned else { return }
        pinned = (cursor, kept(i).flatMap { viewports.indices.contains($0) ? $0 : nil } ?? focused)
    }

    // MARK: Gate loupe

    /// Shows the gate loupe of viewport `i` around pixel `p` (hidden where there is no PPI gate).
    func showLoupe(viewport i: Int, pixel p: SIMD2<Double>) {
        guard viewports[safe: i]?.content.kind == .ppi, let layer = derived[safe: i]?.layer, let camera = viewports[i].camera
        else {
            hideLoupe()
            return
        }
        let point = camera.geoPoint(atPixel: p, centrePixel: centrePixel(i))
        loupe = GateLoupe.make(layer: layer, at: point, anchor: p).map { (i, $0) }
        notify(.scene)
    }

    func hideLoupe() {
        guard loupe != nil else { return }
        loupe = nil
        notify(.scene)
    }

    /// Re-reads the loupe after the sweep or the camera changed (same pointer position).
    private func updateLoupe() {
        guard let current = loupe else { return }
        showLoupe(viewport: current.viewport, pixel: current.loupe.anchor)
    }

    private func updateLoupeAnchor() {
        if let current = loupe, !rect(current.viewport).contains(CGPoint(x: current.loupe.anchor.x, y: current.loupe.anchor.y)) {
            loupe = nil
        }
    }

    // MARK: Colour ranges

    /// Starts a window/level drag in viewport `i` at pixel `p`. False (with a note) when not possible.
    func beginWindowLevel(viewport i: Int, pixel p: SIMD2<Double>) -> Bool {
        if viewports[safe: i]?.content.kind == .volume3D { return beginOpacityWindow(viewport: i, pixel: p) }
        guard !coloursLocked else {
            note("Colour ranges are locked (View ▸ Range ▸ Lock Colour Ranges)")
            return false
        }
        guard let quantity = viewports[safe: i]?.quantity, let scale = derived[safe: i]?.scale,
              let base = derived[i].defaultScale, WindowLevel.isAdjustable(scale) else {
            note("No adjustable colour scale in this view")
            return false
        }
        windowLevelDrag = WindowLevelDrag(group: ScaleGroup(quantity), quantity: quantity, start: scale.range,
                                          defaultRange: base.range, transform: scale.transform, startPixel: p)
        note("Window/level \(quantity.name): drag → wider, ← narrower, ↑ higher, ↓ lower", duration: 4)
        return true
    }

    func moveWindowLevel(to p: SIMD2<Double>) {
        if opacityDrag != nil {
            moveOpacityWindow(to: p)
            return
        }
        guard var drag = windowLevelDrag else { return }
        let range = WindowLevel.range(from: drag.start, delta: p - drag.startPixel, transform: drag.transform,
                                      defaultRange: drag.defaultRange)
        drag.moved = drag.moved || simd_length(p - drag.startPixel) > 2
        windowLevelDrag = drag
        guard rangeOverrides[drag.group] != range else { return }
        rangeOverrides[drag.group] = range
        rebuildDerived()
        markInteracting()
        notify(.scene)
    }

    /// Ends the drag; returns whether the range moved.
    @discardableResult
    func endWindowLevel() -> Bool {
        if opacityDrag != nil { return endOpacityWindow() }
        guard let drag = windowLevelDrag else { return false }
        windowLevelDrag = nil
        if drag.moved, let range = rangeOverrides[drag.group] {
            note("\(drag.quantity.name) colour range \(Presentation.range(range, quantity: drag.quantity))")
        }
        return drag.moved
    }

    /// Double-tap ⌥W, View ▸ Range ▸ Reset: the focused viewport's quantity back to its default range.
    func resetColourRange() {
        if viewports[safe: focused]?.content.kind == .volume3D {
            resetOpacityWindow()
            return
        }
        guard let quantity = viewports[safe: focused]?.quantity else { return }
        rangeOverrides[ScaleGroup(quantity)] = nil
        rebuildDerived()
        note("\(quantity.name) colour range reset")
        notify(.scene)
    }

    /// ⌥1…⌥3: reflectivity range presets (Standard is the default range).
    func applyRangePreset(_ number: Int) {
        guard let preset = RangePreset.reflectivity[safe: number - 1] else { return }
        rangeOverrides[.reflectivity] = preset == .standard ? nil : preset.range
        rebuildDerived()
        note("Reflectivity range: \(preset.name) \(Presentation.range(preset.range, quantity: .dbzh))")
        notify(.scene)
    }

    /// The reflectivity preset in effect (for menu check marks).
    var activeRangePreset: Int? {
        guard let range = rangeOverrides[.reflectivity] else { return 1 }
        return RangePreset.reflectivity.firstIndex { $0.range == range }.map { $0 + 1 }
    }

    func toggleColourLock() {
        coloursLocked.toggle()
        if persists { Preferences.coloursLocked = coloursLocked }
        note(coloursLocked ? "Colour ranges locked" : "Colour ranges unlocked")
    }

    // MARK: Options

    func toggleSmoothing() {
        smoothing.toggle()
        let velocity = viewports.contains { $0.quantity.map { QuantityFamily($0).isVelocityLike } ?? false }
        note(smoothing ? (velocity ? "Smoothing on (never applied to velocity)" : "Smoothing on") : "Smoothing off (native gates)")
        rebuildDerived()
        notify(.scene)
    }

    func toggleRings() {
        showRings.toggle()
        notify(.scene)
    }

    func toggleSpokes() {
        showSpokes.toggle()
        notify(.scene)
    }

    func togglePalettes() {
        palettes = palettes == .cvdSafe ? .conventional : .cvdSafe
        note(palettes == .cvdSafe ? "Colour-vision-safe palettes" : "Conventional palettes")
        rebuildDerived()
        notify(.scene)
    }
}
