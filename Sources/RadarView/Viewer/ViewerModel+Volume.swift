import Foundation
import RadarModel
import RadarRender
import simd

/// A drag that edits a vertical section: in a plan view (its ground line), or on the section's height axis.
struct SectionEdit {
    enum Part {
        /// X, then drag: a new line from `start`.
        case draw(start: GeoPoint)
        /// An endpoint handle.
        case start, end
        /// The line's body: translate it (`anchor` is the grabbed point).
        case body(anchor: GeoPoint, original: VerticalSectionParameters)
        /// ⌥-drag: rotate about the midpoint (`bearing` of the grabbed point from it).
        case rotate(bearing: Double, original: VerticalSectionParameters)
        /// Drag on the section's height axis: scales the top.
        case heightAxis(startY: Double, top: Double)
    }

    /// The viewport dragged in and the section viewport edited.
    var source: Int
    var target: Int
    var part: Part
}

/// Sections, CAPPI, MAX, echo top and VIL: their parameters, the section tool and the probe readout.
extension ViewerModel {
    static let reflectivityChain = ["DBZH", "DBZHC", "TH", "DBZ"].map { Quantity($0) }
    /// Slab half-widths ⌥-scroll steps through (0 = off).
    static let slabSteps: [Double] = [0, 500, 1000, 2000, 3000, 5000, 7500, 10_000, 15_000, 25_000]
    /// Tops of the section height axis `,` and `.` step through.
    static let sectionTops: [Double] = [2000, 3000, 4000, 5000, 6000, 8000, 10_000, 12_000, 15_000, 20_000]

    // MARK: Motion

    /// What the renderer trades for frame rate: reduced resolution while interacting, coarse MAX panels while looping.
    var motion: SceneMotion { interacting ? .interacting : isPlaying ? .animating : .idle }

    var hasVolumeViews: Bool { viewports.contains { $0.content.kind.isVolumeView || $0.composite } }

    /// Heavy volume views draw at reduced resolution until 0.25 s after the last change.
    func markInteracting() {
        guard hasVolumeViews else { return }
        interacting = true
        interactionTimer?.invalidate()
        interactionTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.interacting else { return }
                self.interacting = false
                self.notify(.scene)
            }
        }
    }

    // MARK: Content

    var sectionViewports: [Int] { viewports.indices.filter { viewports[$0].content.kind == .verticalSection } }

    func sectionParameters(_ i: Int) -> VerticalSectionParameters? {
        if case .verticalSection(let p) = viewports[safe: i]?.content { return p }
        return nil
    }

    /// Replaces viewport `i`'s content with one of the same kind (live edits: only its derived state is rebuilt).
    func updateContent(_ content: ViewportContent, viewport i: Int, interactive: Bool = false) {
        guard viewports.indices.contains(i) else { return }
        viewports[i].content = content
        rebuildDerived(i)
        if interactive { markInteracting() }
        notify([.scene, .info])
    }

    /// Changes what viewport `i` shows (View ▸ Viewport Content, E, L). Plan views keep the map camera; echo top and
    /// VIL switch to reflectivity.
    func setContent(_ content: ViewportContent, viewport i: Int) {
        guard viewports.indices.contains(i) else { return }
        let reference = currentSweep(i) ?? viewports.indices.lazy.compactMap { self.currentSweep($0) }.first
        let wasPlan = viewports[i].content.isPlanView
        viewports[i].content = content
        if content.kind.needsReflectivity, !(viewports[i].quantity.map { QuantityFamily($0) == .reflectivity } ?? false) {
            viewports[i].quantities = Self.reflectivityChain
        }
        if content.isPlanView, viewports[i].camera == nil || !wasPlan {
            viewports[i].camera = viewports.first(where: { $0.content.isPlanView && $0.camera != nil })?.camera ?? viewports[i].camera
        }
        resolve(i, like: reference)
        if content.kind == .verticalSection { placeSection(i) }
        if viewports[i].camera == nil, content.isPlanView { resetView(notifying: false) }
        protocolNumber = nil
        rebuildDerived()
        notify(.all)
    }

    /// View ▸ Viewport Content: what the focused viewport shows.
    func showContent(_ kind: ViewportContentKind, viewport i: Int) {
        guard viewports.indices.contains(i), viewports[i].content.kind != kind else { return }
        let selection = viewports[i].content.sweepSelection
        var content: ViewportContent
        switch kind {
        case .ppi: content = .ppi
        case .cappi: content = .cappi(CAPPIParameters())
        case .max: content = .max(MAXParameters())
        case .echoTop: content = .echoTop(EchoTopParameters())
        case .vil: content = .vil(VILParameters())
        case .verticalSection:
            let centre = viewports[i].camera?.centre ?? GeoPoint(latitude: 60, longitude: 25)
            content = .verticalSection(.eastWest(through: centre, length: 200_000))
        case .volume3D: content = .volume3D(Volume3DParameters())
        case .hail: content = .hail(HailParameters())
        case .rotationTrack: content = .rotationTrack(RotationTrackParameters())
        case .hodograph: content = .hodograph
        }
        if kind.isVolumeView { content.sweepSelection = selection }
        viewports[i].savedContent = nil
        setContent(content, viewport: i)
    }

    /// E / L: echo top or VIL in the focused plan view; again: back to what it showed. `content`: the product's
    /// parameters (a hail map's product), else the default.
    func toggleProduct(_ kind: ViewportContentKind, content product: ViewportContent? = nil) {
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if viewports[i].content.kind == kind {
            let saved = viewports[i].savedContent
            viewports[i].savedContent = nil
            if let saved {
                viewports[i].quantities = saved.quantities
                setContent(saved.content, viewport: i)
            } else {
                setContent(.ppi, viewport: i)
            }
            return
        }
        guard viewports[i].content.isPlanView else {
            note("\(kind.title) is a map product: focus a map view")
            return
        }
        if viewports[i].savedContent == nil, !viewports[i].content.kind.needsReflectivity {
            viewports[i].savedContent = (viewports[i].content, viewports[i].quantities)
        }
        let selection = viewports[i].content.sweepSelection
        setContent(product ?? (kind == .echoTop ? .echoTop(EchoTopParameters(selection: selection)) : .vil(VILParameters(selection: selection))),
                   viewport: i)
    }

    /// The volume view whose controls the keys act on: the focused one, else (for section keys) the last edited section.
    private func volumeTarget(_ kinds: Set<ViewportContentKind>) -> Int? {
        if let k = viewports[safe: focused]?.content.kind, kinds.contains(k) { return focused }
        if kinds.contains(.verticalSection), let s = sectionTarget() { return s }
        return viewports.indices.first { kinds.contains(viewports[$0].content.kind) }
    }

    /// I: beam → interpolated → nearest (sections, CAPPI, MAX side panels).
    func cycleSamplingMode() {
        guard let i = volumeTarget([.verticalSection, .cappi, .max]), let mode = viewports[i].content.samplingMode else {
            note("Sampling modes apply to sections, CAPPI and the MAX side panels")
            return
        }
        var content = viewports[i].content
        content.samplingMode = mode.next
        updateContent(content, viewport: i)
        note("\(viewportLetter(i)) sampling: \(mode.next.title)")
    }

    /// G: all sweeps → low-PRF (coarse gates) → Doppler (fine gates).
    func cycleSweepSet() {
        guard let i = volumeTarget([.verticalSection, .cappi, .max, .echoTop, .vil]) else {
            note("Sweep sets apply to sections, CAPPI, MAX, echo top and VIL")
            return
        }
        setSweepSet(viewports[i].content.sweepSelection.next, viewport: i)
    }

    func setSweepSet(_ selection: SweepSelection, viewport i: Int) {
        guard viewports[safe: i]?.content.kind.isVolumeView == true else { return }
        var content = viewports[i].content
        content.sweepSelection = selection
        updateContent(content, viewport: i)
        if let gpu = loaded(i)?.gpu, let q = viewports[i].quantity,
           context.volumeSamplers.sampler(gpu, quantity: q, selection: selection) == nil {
            note("No \(selection.title) sweeps carry \(q.name)", isError: true)
        } else {
            note("\(viewportLetter(i)) sweeps: \(selection.title)")
        }
    }

    func toggleBeamLines() {
        guard let i = volumeTarget([.verticalSection]), var p = sectionParameters(i) else { return note("No section view") }
        p.beamCentreLines.toggle()
        updateContent(.verticalSection(p), viewport: i)
    }

    func togglePseudoFill() {
        guard let i = volumeTarget([.cappi]), case .cappi(var p) = viewports[i].content else { return note("No CAPPI view") }
        p.pseudo.toggle()
        updateContent(.cappi(p), viewport: i)
        note(p.pseudo ? "CAPPI: pseudo fill (hatched) beyond the highest / below the lowest beam" : "CAPPI: no pseudo fill")
    }

    func toggleSidePanels() {
        guard let i = volumeTarget([.max]), case .max(var p) = viewports[i].content else { return note("No MAX view") }
        p.sidePanels.toggle()
        updateContent(.max(p), viewport: i)
    }

    func setMaxLayer(_ n: Int) {
        guard let layer = MAXParameters.layerPresets[safe: n - 1], let i = volumeTarget([.max]), case .max(var p) = viewports[i].content
        else { return note("No MAX view") }
        p.bottom = layer.lowerBound
        p.top = layer.upperBound
        updateContent(.max(p), viewport: i)
        updateLocalizers()
    }

    func setMaxOperator(_ op: VolumeOperator) {
        guard let i = volumeTarget([.max]), case .max(var p) = viewports[i].content else { return note("No MAX view") }
        p.operator = op
        updateContent(.max(p), viewport: i)
    }

    func setSlabOperator(_ op: VolumeOperator) {
        guard let i = volumeTarget([.verticalSection]), var p = sectionParameters(i) else { return note("No section view") }
        p.slabOperator = op
        if p.slabHalfWidth == 0 { p.slabHalfWidth = 2000 }
        updateContent(.verticalSection(p), viewport: i)
        updateLocalizers()
    }

    /// The other viewports draw this one's localizers: rebuild after their geometry changed.
    private func updateLocalizers() { notify(.scene) }

    // MARK: Third dimension

    /// Scroll or ↑/↓ in a CAPPI: 100 m steps below 2 km, 250 m above.
    func stepCAPPI(_ delta: Int, viewport i: Int) {
        guard case .cappi(var p) = viewports[safe: i]?.content else { return }
        for _ in 0..<abs(delta) { p.height = CAPPIParameters.step(p.height, direction: delta > 0 ? 1 : -1) }
        updateContent(.cappi(p), viewport: i, interactive: true)
        note(String(format: "CAPPI %.2f km", p.height / 1000), duration: 1.5)
    }

    func stepEchoTopThreshold(_ delta: Int, viewport i: Int) {
        guard case .echoTop(var p) = viewports[safe: i]?.content else { return }
        p.threshold = max(-10, min(60, p.threshold + 2 * Double(delta)))
        updateContent(.echoTop(p), viewport: i, interactive: true)
    }

    /// Scroll in a section: slide the line sideways (positive: to the right of its direction).
    func slideSection(_ steps: Int, viewport i: Int) {
        guard let p = sectionParameters(i) else { return }
        let step = max(500, (p.length / 60 / 100).rounded() * 100)
        setSection(p.offset(by: step * Double(steps)), viewport: i)
    }

    /// ⌥-scroll in a section: slab half-width (0 = off).
    func stepSlab(_ steps: Int, viewport i: Int) {
        guard var p = sectionParameters(i) else { return }
        let index = Self.slabSteps.lastIndex { $0 <= p.slabHalfWidth + 1 } ?? 0
        let next = max(0, min(Self.slabSteps.count - 1, index + steps))
        p.slabHalfWidth = Self.slabSteps[next]
        setSection(p, viewport: i)
        note(p.slabHalfWidth > 0 ? String(format: "Slab ±%g km %@", p.slabHalfWidth / 1000,
                                          p.slabOperator.title(for: viewports[safe: i]?.quantity)) : "Slab off",
             duration: 1.5)
    }

    func stepSectionTop(_ delta: Int) {
        guard let i = volumeTarget([.verticalSection]), var p = sectionParameters(i) else { return note("No section view") }
        let index = Self.sectionTops.firstIndex { $0 >= p.top - 1 } ?? Self.sectionTops.count - 1
        p.top = Self.sectionTops[max(0, min(Self.sectionTops.count - 1, index + delta))]
        p.autoHeight = false
        setSection(p, viewport: i)
        note(String(format: "Section height 0–%g km", p.top / 1000), duration: 1.5)
    }

    func toggleAutoHeight() {
        guard let i = volumeTarget([.verticalSection]), var p = sectionParameters(i) else { return note("No section view") }
        p.autoHeight.toggle()
        if !p.autoHeight { p.top = 12_000 }
        setSection(p, viewport: i)
        note(p.autoHeight ? String(format: "Auto height: 0–%g km", (sectionParameters(i)?.top ?? p.top) / 1000)
                          : "Height 0–12 km")
    }

    // MARK: Section geometry

    /// The section the tool edits: the focused one, the last edited one, or the first.
    func sectionTarget() -> Int? {
        if sectionParameters(focused) != nil { return focused }
        if let last = lastSectionViewport, sectionParameters(last) != nil { return last }
        return sectionViewports.first
    }

    /// Sets section `i` (with auto height re-fitted) and redraws; `interactive` marks the scene as moving.
    func setSection(_ p: VerticalSectionParameters, viewport i: Int, interactive: Bool = true) {
        var p = p
        if p.autoHeight, let top = autoTop(p, viewport: i) { p.top = top }
        lastSectionViewport = i
        updateContent(.verticalSection(p), viewport: i, interactive: interactive)
    }

    /// "Auto height": 1 km above the highest beam-centre echo along the line (whole km, 3…20 km).
    func autoTop(_ p: VerticalSectionParameters, viewport i: Int) -> Double? {
        guard let gpu = loaded(i)?.gpu, let q = viewports[i].quantity,
              let sampler = context.volumeSamplers.sampler(gpu, quantity: q, selection: p.selection) else { return nil }
        let reference = sampler.reference
        let floor: Double? = QuantityFamily(q) == .reflectivity ? 5 : nil
        var highest: Double?
        let n = 48
        for k in 0...n {
            let polar = reference.point(at: p.point(atDistance: p.length * Double(k) / Double(n)), altitude: 0)
            for g in reference.column(groundDistance: polar.groundDistance, azimuth: polar.azimuth)
            where g.state == .value && (floor == nil || (g.value ?? -.infinity) >= floor!) {
                highest = max(highest ?? 0, g.centre + reference.table.antennaHeight)
            }
        }
        guard let highest else { return nil }
        return max(3000, min(20_000, ((highest + 1000) / 1000).rounded(.up) * 1000))
    }

    /// The section line of another viewport under pixel `p` of plan view `i`: an endpoint (within 9 pt) or the line.
    func sectionHit(viewport i: Int, pixel p: SIMD2<Double>) -> (target: Int, part: SectionEdit.Part)? {
        guard viewports[safe: i]?.content.isPlanView == true, let camera = viewports[i].camera else { return nil }
        let centre = centrePixel(i)
        var best: (target: Int, part: SectionEdit.Part, distance: Double)?
        for j in sectionViewports where j != i {
            guard let s = sectionParameters(j) else { continue }
            for (end, part) in [(s.start, SectionEdit.Part.start), (s.end, .end)] {
                let d = simd_distance(camera.pixel(for: end, centrePixel: centre), p)
                if d <= 9 * uiScale, d < (best?.distance ?? .infinity) { best = (j, part, d) }
            }
        }
        if let best { return (best.target, best.part) }
        guard let anchor = geoPoint(viewport: i, atPixel: p) else { return nil }
        for j in sectionViewports where j != i {
            guard let s = sectionParameters(j), let section = s.section else { continue }
            let pixels = section.groundTrace(spacing: max(500, section.length / 64)).map { camera.pixel(for: $0, centrePixel: centre) }
            for k in pixels.indices.dropFirst() where Self.distance(p, toSegment: pixels[k - 1], pixels[k]) <= 6 * uiScale {
                return (j, .body(anchor: anchor, original: s))
            }
        }
        return nil
    }

    static func distance(_ p: SIMD2<Double>, toSegment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let ab = b - a
        let t = simd_length_squared(ab) > 0 ? max(0, min(1, simd_dot(p - a, ab) / simd_length_squared(ab))) : 0
        return simd_distance(p, a + t * ab)
    }

    /// X: the next drag in a plan view draws the section (with no section view, ⌘5 brings one).
    func armSectionDrawing() {
        guard current != nil else { return note("Open a volume first") }
        if sectionViewports.isEmpty, let n = HangingProtocol.all.firstIndex(of: .ppiAndSection) {
            applyProtocol(n + 1)
        }
        sectionDrawArmed = true
        note("Drag in a map view to draw the section · ⇧ snaps to a radial through the radar · Esc cancels", duration: 6)
    }

    /// Mouse down: starts a section edit when the press is on a section line (or X was pressed, or ⌥ is held),
    /// or on a section's height axis. False: the drag pans as usual.
    func beginSectionEdit(viewport i: Int, pixel p: SIMD2<Double>, modifiers: KeyModifiers) -> Bool {
        guard viewports.indices.contains(i) else { return false }
        if let s = sectionParameters(i) {
            guard let view = viewport(i).sectionView(uiScale: uiScale), p.x < Double(view.rect.minX),
                  p.y >= Double(view.rect.minY) - 8 * uiScale, p.y <= Double(view.rect.maxY) + 8 * uiScale else { return false }
            sectionEdit = SectionEdit(source: i, target: i, part: .heightAxis(startY: p.y, top: s.top))
            return true
        }
        guard viewports[i].content.isPlanView, let point = geoPoint(viewport: i, atPixel: p) else { return false }
        if sectionDrawArmed, let target = sectionTarget() {
            sectionDrawArmed = false
            sectionEdit = SectionEdit(source: i, target: target, part: .draw(start: point))
            return true
        }
        let hit = sectionHit(viewport: i, pixel: p)
        if modifiers.contains(.option), let target = hit?.target ?? sectionTarget(), let s = sectionParameters(target) {
            let bearing = Sphere.distanceAndBearing(from: s.midpoint, to: point).bearing
            sectionEdit = SectionEdit(source: i, target: target, part: .rotate(bearing: bearing, original: s))
            return true
        }
        guard let hit else { return false }
        sectionEdit = SectionEdit(source: i, target: hit.target, part: hit.part)
        lastSectionViewport = hit.target
        return true
    }

    func moveSectionEdit(to p: SIMD2<Double>, modifiers: KeyModifiers) {
        guard let edit = sectionEdit, var s = sectionParameters(edit.target) else { return }
        let snap = modifiers.contains(.shift)
        if case .heightAxis(let y0, let top0) = edit.part {
            guard let view = viewport(edit.target).sectionView(uiScale: uiScale) else { return }
            // Down: the labels move down, so more height shows.
            let factor = pow(2, (p.y - y0) / max(40, Double(view.rect.height) / 2))
            s.top = max(s.bottom + 1000, min(25_000, (top0 * factor / 100).rounded() * 100))
            s.autoHeight = false
            setSection(s, viewport: edit.target)
            return
        }
        guard let point = geoPoint(viewport: edit.source, atPixel: p) else { return }
        switch edit.part {
        case .draw(let start):
            s = s.with(start: start, end: point)
        case .start:
            s = s.with(start: point, end: s.end)
        case .end:
            s = s.with(start: s.start, end: point)
        case .body(let anchor, let original):
            s = original.translated(from: anchor, to: point)
        case .rotate(let b0, let original):
            s = original.rotated(by: Sphere.distanceAndBearing(from: original.midpoint, to: point).bearing - b0)
        case .heightAxis:
            return
        }
        if snap, let site = loaded(edit.target)?.volume.site { s = Self.snappedToRadial(s, site: site) }
        guard s.length >= 1000 else { return }
        setSection(s, viewport: edit.target)
    }

    func endSectionEdit() {
        guard sectionEdit != nil else { return }
        sectionEdit = nil
        notify(.scene)
    }

    /// The line moved onto the radial through the radar (a pseudo-RHI): each end keeps its distance from the radar,
    /// the farther end sets the azimuth, and an end behind the radar stays behind it.
    static func snappedToRadial(_ s: VerticalSectionParameters, site: RadarSite) -> VerticalSectionParameters {
        let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let a = Sphere.distanceAndBearing(from: radar, to: s.start), b = Sphere.distanceAndBearing(from: radar, to: s.end)
        let azimuth = b.distance >= a.distance ? b.bearing : a.bearing
        func place(_ d: (distance: Double, bearing: Double)) -> GeoPoint {
            var diff = (d.bearing - azimuth).truncatingRemainder(dividingBy: 360)
            if diff > 180 { diff -= 360 } else if diff < -180 { diff += 360 }
            return Sphere.destination(from: radar, bearing: abs(diff) > 90 ? azimuth + 180 : azimuth, distance: d.distance)
        }
        return s.with(start: place(a), end: place(b))
    }

    // MARK: Placement

    /// Places every section viewport (first data, a new protocol, a new site).
    func placeSections() {
        for i in sectionViewports { placeSection(i) }
    }

    /// MPR slots: through the cursor (or the map centre) on their bearing. Others: from the radar through the pinned
    /// cursor, else along the radial through the strongest echo near the map centre.
    func placeSection(_ i: Int) {
        guard let p = sectionParameters(i) else { return }
        let plan = viewports.indices.first { viewports[$0].content.isPlanView && viewports[$0].camera != nil }
        let camera = plan.flatMap { viewports[$0].camera }
        let width = plan.map { Double(rect($0).width) * (camera?.metresPerPixel ?? 500) } ?? 300_000
        let centre = pinned?.cursor.point ?? camera?.centre
        var placed: VerticalSectionParameters?
        let volume = loaded(i)?.volume ?? current?.volume
        let reach = volume?.sweeps.map { BeamGeometry.standard.groundDistance(range: $0.maxRange, elevation: $0.elevation) }.max()
            ?? 250_000
        if let bearing = viewports[i].sectionBearing, let centre {
            // Two thirds of the map, at most the radar's coverage diameter.
            placed = .through(centre, bearing: bearing, length: max(20_000, min(width * 2 / 3, reach * 1.2)))
        } else if let volume {
            let site = volume.site
            let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
            if let pinned {
                let d = Sphere.distanceAndBearing(from: radar, to: pinned.cursor.point)
                placed = .radial(site: site, azimuth: d.bearing, range: min(reach, max(20_000, d.distance * 1.3)))
            } else if let echo = Self.strongestEcho(volume, quantity: viewports[i].quantity, near: camera?.centre,
                                                    radius: width / 2) {
                placed = .radial(site: site, azimuth: echo.azimuth, range: min(reach, max(echo.range + 40_000, echo.range * 1.5)))
            } else if let centre {
                placed = .eastWest(through: centre, length: max(20_000, width * 2 / 3))
            }
        }
        if let placed { viewports[i].content = .verticalSection(p.with(start: placed.start, end: placed.end)) }
    }

    /// MPR: sections with a bearing are re-centred on the cursor (from a plan view) while "follow" is on.
    func followCursor(_ cursor: Cursor4D, source: Int) {
        guard sectionsFollowCursor, viewports[safe: source]?.content.isPlanView == true else { return }
        var moved = false
        for i in sectionViewports {
            guard let p = sectionParameters(i), let bearing = viewports[i].sectionBearing else { continue }
            let through = VerticalSectionParameters.through(cursor.point, bearing: bearing, length: p.length)
            viewports[i].content = .verticalSection(p.with(start: through.start, end: through.end))
            rebuildDerived(i)
            moved = true
        }
        if moved { markInteracting() }
    }

    func toggleSectionsFollowCursor() {
        sectionsFollowCursor.toggle()
        if sectionsFollowCursor, !viewports.contains(where: { $0.sectionBearing != nil }) {
            // Any section follows with its current bearing.
            for i in sectionViewports { viewports[i].sectionBearing = sectionParameters(i)?.bearing }
        }
        note(sectionsFollowCursor ? "Sections follow the cursor" : "Sections stay put")
    }

    /// Azimuth and range of the strongest reflectivity (mean of ~3° × 2 km blocks of the lowest PPI sweep, undetect
    /// counted as −10 dBZ) within `radius` of `centre` and beyond 10 km from the radar.
    static func strongestEcho(_ volume: RadarVolume, quantity: Quantity? = nil, near centre: GeoPoint?, radius: Double)
        -> (azimuth: Double, range: Double)? {
        let chain = (quantity.map { QuantityFamily($0) == .reflectivity ? [$0] : [] } ?? []) + reflectivityChain
        guard let q = HangingProtocol.firstAvailable(chain, in: volume.quantities),
              let s = SweepMatching.ppiOrder(volume, quantity: q).first, let moment = volume.sweeps[s].moments[q] else { return nil }
        let sweep = volume.sweeps[s]
        let radar = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let bins = max(1, Int((2000 / sweep.rangeStep).rounded())), rays = max(1, sweep.rayCount / 120)
        let measured = sweep.azimuthStart.count == sweep.rayCount && sweep.azimuthStop.count == sweep.rayCount
        func azimuth(_ ray: Double) -> Double {
            let r = Int(ray)
            guard measured, sweep.rayCount > 0 else { return (ray + 0.5) * 360 / Double(max(1, sweep.rayCount)) }
            let a = Double(sweep.azimuthStart[r]), b = Double(sweep.azimuthStop[r])
            var d = (b - a).truncatingRemainder(dividingBy: 360)
            if d < 0 { d += 360 }
            return (a + d / 2).truncatingRemainder(dividingBy: 360)
        }
        var best: (score: Double, azimuth: Double, range: Double)?
        for r0 in stride(from: 0, to: sweep.rayCount, by: rays) {
            // The block's real middle ray: the last block may be short (e.g. 241 rays in blocks of 2).
            let az = azimuth(Double((r0 + min(r0 + rays, sweep.rayCount) - 1) / 2))
            for b0 in stride(from: 0, to: max(0, sweep.binCount - bins), by: bins) {
                let range = sweep.rangeStart + (Double(b0) + Double(bins) / 2) * sweep.rangeStep
                guard range > 10_000 else { continue }
                var sum = 0.0, n = 0
                for r in r0..<min(r0 + rays, sweep.rayCount) {
                    for b in b0..<(b0 + bins) {
                        let code = moment.plane[r, b]
                        if code == MomentEncoding.nodataCode { continue }
                        sum += moment.encoding.value(code) ?? -10
                        n += 1
                    }
                }
                guard n > 0 else { continue }
                let score = sum / Double(n)
                guard score > (best?.score ?? 10) else { continue }
                if let centre {
                    let point = Sphere.destination(from: radar, bearing: az, distance: range)
                    guard Sphere.distanceAndBearing(from: point, to: centre).distance <= radius else { continue }
                }
                best = (score, az, range)
            }
        }
        return best.map { ($0.azimuth, $0.range) }
    }

    // MARK: Probe

    /// The probe line of volume view `i` at the cursor, from the CPU reference of its sampler: value, state (gap,
    /// outside coverage, …) and the sweep(s) read.
    /// The pointer over a MAX side panel: the cursor at the extreme the panel shows there (at the table cell's
    /// height), remembered with the panel's value for the probe.
    func sidePanelCursor(viewport i: Int, pixel p: SIMD2<Double>) -> Cursor4D? {
        guard case .max(let m) = viewports[safe: i]?.content else { return nil }
        let v = viewport(i)
        guard let layout = v.maxLayout else { return nil }
        let point = CGPoint(x: p.x, y: p.y)
        let axis: MaxPanelAxis
        let rect: CGRect
        if layout.eastWest.contains(point) {
            (axis, rect) = (.eastWest, layout.eastWest)
        } else if layout.northSouth.contains(point) {
            (axis, rect) = (.northSouth, layout.northSouth)
        } else {
            return nil
        }
        guard let layer = derived[safe: i]?.volumeLayer,
              let sampler = context.volumeSamplers.sampler(layer.volume, quantity: layer.quantity, selection: m.selection) else { return nil }
        let box = v.maxProjectionBox(altitudeRange: m.bottom...m.top)
        let location = box.panelLocation(axis, rect: rect, transposed: axis == .northSouth, pixel: p)
        let r = sampler.reference.panelReadout(axis, box: box, options: .idle(layout: layout, mode: m.panelMode, operator: m.operator),
                                               along: location.along, altitude: location.altitude)
        let cursor = Cursor4D(point: box.point(east: r.east, north: r.north), height: r.altitude, time: v.dataTime)
        // Only the hovered and pinned cursors need theirs.
        let keep = Set([hover?.cursor, pinned?.cursor].compactMap { $0 })
        panelReadouts = panelReadouts.filter { keep.contains($0.key) }
        panelReadouts[cursor] = (axis, r.sample)
        return cursor
    }

    func volumeProbe(_ i: Int, cursor: Cursor4D) -> (value: String, context: String, hasValue: Bool)? {
        guard let layer = derived[safe: i]?.volumeLayer else { return nil }
        let content = viewports[i].content
        guard let sampler = context.volumeSamplers.sampler(layer.volume, quantity: layer.quantity,
                                                           selection: content.sweepSelection) else {
            return ("—", "no \(content.sweepSelection.title) sweeps", false)
        }
        let reference = sampler.reference
        let volume = layer.volume.volume
        let polar = reference.point(at: cursor.point, altitude: cursor.height ?? reference.table.antennaHeight)
        func sweeps(_ s: VolumeSample) -> String {
            guard let a = s.sweepIndex, let lower = volume.sweeps[safe: a] else { return "" }
            if let b = s.upperSweepIndex, s.weight > 0, let upper = volume.sweeps[safe: b] {
                return "\(Presentation.elevation(lower.elevation))–\(Presentation.elevation(upper.elevation))"
                    + String(format: " (%.0f%% upper)", s.weight * 100)
            }
            return Presentation.elevation(lower.elevation)
        }
        func text(_ state: VolumeSampleState, _ value: Double?) -> String {
            if state == .value, let value { return Presentation.value(value, quantity: layer.quantity) }
            return Presentation.volumeStateText(state)
        }
        func join(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
        switch content {
        case .verticalSection(let p):
            guard let h = cursor.height else { return ("—", "section · no height at the cursor", false) }
            let s = reference.sample(at: cursor.point, altitude: h, mode: p.mode)
            return (text(s.state, s.value), join(["section " + p.mode.title, sweeps(s)]), s.state == .value)
        case .cappi(let p):
            let r = reference.cappi(reference.point(at: cursor.point, altitude: p.height), mode: p.mode, pseudoFill: p.pseudo)
            return (text(r.sample.state, r.sample.value),
                    join([String(format: "CAPPI %.2f km", p.height / 1000), sweeps(r.sample), r.pseudo ? "pseudo fill" : ""]),
                    r.sample.state == .value)
        case .max(let p):
            if let (axis, s) = panelReadouts[cursor], let h = cursor.height {
                let panel = axis == .eastWest ? "E–W panel" : "N–S panel"
                return (text(s.state, s.value),
                        join([String(format: "%@ %@ at %.2f km", panel, p.operator.title(for: layer.quantity), h / 1000), sweeps(s)]),
                        s.state == .value)
            }
            let s = reference.layer(groundDistance: polar.groundDistance, azimuth: polar.azimuth, bottom: p.bottom, top: p.top,
                                    operator: p.operator)
            return (text(s.state, s.value),
                    join([String(format: "%@ %g–%g km", p.operator.title(for: layer.quantity), p.bottom / 1000, p.top / 1000), sweeps(s)]),
                    s.state == .value)
        case .echoTop(let p):
            let e = reference.echoTop(groundDistance: polar.groundDistance, azimuth: polar.azimuth, threshold: p.threshold)
            let value = e.top.map { String(format: "%.1f km", $0 / 1000) } ?? Presentation.volumeStateText(e.state)
            let sweep = e.entry.flatMap { reference.table.entries[safe: $0] }.flatMap { volume.sweeps[safe: $0.sweepIndex] }
            return (value, join([String(format: "beam top ≥ %.0f dBZ", p.threshold),
                                 sweep.map { Presentation.elevation($0.elevation) } ?? "",
                                 e.uncertainty.map { String(format: "next beam %.1f km up", $0 / 1000) } ?? (e.top != nil ? "open top" : "")]),
                    e.top != nil)
        case .vil(let p):
            let v = reference.vil(groundDistance: polar.groundDistance, azimuth: polar.azimuth, cap: p.cap)
            let value = v.value.map { String(format: "%.1f kg/m²", $0) } ?? Presentation.volumeStateText(v.state)
            return (value, String(format: "VIL (dBZ capped at %.0f)", p.cap), v.value != nil)
        case .volume3D(let p):
            // What the 3D view shows at the cursor's height (the ray's hit when the cursor comes from the 3D view).
            guard let h = cursor.height else { return ("—", "3D · no height at the cursor", false) }
            let s = reference.sample(at: cursor.point, altitude: h, mode: p.sampling)
            var context = ["3D " + p.mode.title(for: QuantityFamily(layer.quantity)), "height " + Presentation.altitude(h), sweeps(s)]
            if let m = derived[safe: i]?.maskLayer, let threshold = p.transferPreset(for: layer.quantity).echoMask,
               let ms = self.context.volumeSamplers.sampler(m.volume, quantity: m.quantity, selection: .all) {
                let z = ms.reference.sample(at: cursor.point, altitude: h, mode: p.sampling).value
                if (z ?? -.infinity) < threshold { context.append(String(format: "hidden: %@ below %.0f dBZ", m.quantity.name, threshold)) }
            }
            return (text(s.state, s.value), join(context), s.state == .value)
        case .ppi, .hail, .rotationTrack, .hodograph:
            return nil
        }
    }
}
