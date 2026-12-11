import Foundation
import RadarModel
import RadarRender
import simd

/// A 3D region being moved or resized on a plan view.
struct RegionEdit {
    enum Kind { case move, resize }
    var viewport3D: Int
    var planViewport: Int
    var kind: Kind
    var start: VolumeRegion
    /// (east, north) of the pointer when the drag began.
    var anchor: SIMD2<Double>
}

/// 3D window/level: horizontal drag widens the opacity ramp, vertical moves it.
struct OpacityDrag {
    var viewport: Int
    var startShift: Double
    var startGain: Double
    var startPixel: SIMD2<Double>
    /// Value span of the colour scale (one span per 400 px of vertical drag).
    var span: Double
    var moved = false
}

/// The 3D view: camera, transfer function, clipping, region, picking.
extension ViewerModel {
    /// What the 3D view's controls reach, and what a saved view or set_view_state accepts back (one range each, so
    /// every value the view can be given round-trips).
    static let exaggerationRange = 0.5...20.0
    static let opacityShiftRange = -100.0...100.0
    static let floorCeilingRange = -1000.0...30_000.0
    /// The box of interest's half width (m): as set_view_state's volume3d.region.half_size_km (5–250 km).
    static let regionHalfSizes = 5_000.0...250_000.0

    /// A floor or ceiling height as the 3D view takes it: within `floorCeilingRange`; nil for NaN or infinity
    /// (the ⌥C form parses "nan" and "inf").
    static func floorCeiling(_ height: Double) -> Double? {
        height.isFinite ? min(max(height, floorCeilingRange.lowerBound), floorCeilingRange.upperBound) : nil
    }

    var volume3DViewports: [Int] { viewports.indices.filter { viewports[$0].content.kind == .volume3D } }

    func volume3DParameters(_ i: Int) -> Volume3DParameters? {
        if case .volume3D(let p) = viewports[safe: i]?.content { return p }
        return nil
    }

    /// The 3D viewport commands act on: the focused one, else the first.
    var target3D: Int? { volume3DParameters(focused) != nil ? focused : volume3DViewports.first }

    func sampler3D(_ i: Int) -> VolumeSampler? {
        guard let loaded = loaded(i), let quantity = viewports[safe: i]?.quantity else { return nil }
        return context.volumeSamplers.sampler(loaded.gpu, quantity: quantity, selection: .all)
    }

    /// The origin of viewport `i`'s 3D frame: the radar, or a composite's centre (the session frame).
    func site3D(_ i: Int) -> GeoPoint? {
        if viewports[safe: i]?.composite == true, let c = derived[safe: i]?.composite { return c.centre }
        return loaded(i).map { GeoPoint(latitude: $0.volume.site.latitude, longitude: $0.volume.site.longitude) }
    }

    /// The camera and region viewport `i` shows, resolved like the renderer does.
    func geometry3D(_ i: Int) -> Volume3DGeometry? {
        guard let p = volume3DParameters(i) else { return nil }
        let coverage: VolumeRegion
        if viewports[i].composite, let c = derived[safe: i]?.composite {
            coverage = c.coverage(reach: CompositeLayer.reach(of:))
        } else {
            guard let sampler = sampler3D(i) else { return nil }
            coverage = .coverage(reach: sampler.table.maxGroundReach)
        }
        let r = rect(i)
        let size = SIMD2(Double(max(1, r.width)), Double(max(1, r.height)))
        return Volume3DGeometry(region: p.resolvedRegion(coverage: coverage), exaggeration: p.resolvedExaggeration(coverage: coverage),
                                camera: p.resolvedCamera(coverage: coverage, aspect: size.x / size.y), size: size)
    }

    /// Edits viewport `i`'s 3D parameters, with the region and camera made concrete first (edits are relative to
    /// what is shown).
    func edit3D(_ i: Int, interactive: Bool = false, _ change: (inout Volume3DParameters, Volume3DGeometry) -> Void) {
        guard var p = volume3DParameters(i), let g = geometry3D(i) else { return }
        // The data-driven top stays live (it follows the data) until the user sets a region.
        if p.region == nil && p.automatic?.top == nil { p.region = g.region }
        if p.camera == nil { p.camera = g.camera }
        change(&p, g)
        updateContent(.volume3D(p), viewport: i, interactive: interactive)
    }

    // MARK: Camera

    func orbit3D(viewport i: Int, byPixels d: SIMD2<Double>) {
        edit3D(i, interactive: true) { p, g in p.camera = g.camera.orbited(by: d) }
    }

    func pan3D(viewport i: Int, byPixels d: SIMD2<Double>) {
        edit3D(i, interactive: true) { p, g in p.camera = g.panned(by: d) }
    }

    func rotate3D(viewport i: Int, degrees: Double) {
        edit3D(i, interactive: true) { p, g in p.camera = g.camera.rotated(byDegrees: degrees) }
    }

    /// Zoom about what is under the pointer (the first opaque hit, else the ground, else the target).
    func zoom3D(viewport i: Int, by factor: Double, aboutPixel pixel: SIMD2<Double>) {
        let hit = pick3D(viewport: i, pixel: pixel)
        edit3D(i, interactive: true) { p, g in
            p.camera = g.zoomed(by: factor, about: hit.map { g.world($0.position) })
        }
    }

    /// Double-click: orbit about the first opaque hit under the pointer (the eye stays).
    func centre3D(viewport i: Int, pixel: SIMD2<Double>) {
        guard let hit = pick3D(viewport: i, pixel: pixel) else { return }
        edit3D(i) { p, g in p.camera = g.centred(on: g.world(hit.position)) }
        note(hit.isVolumeHit ? "Orbiting the echo at \(Presentation.altitude(hit.position.z))" : "Orbiting the ground point")
    }

    /// Canonical views; nil cycles top → S → E → N → W → oblique.
    func showCanonical3D(_ view: OrbitCamera.Canonical? = nil) {
        guard let i = target3D else { return }
        var chosen = view ?? .top
        edit3D(i) { p, g in
            if view == nil {
                let all = OrbitCamera.Canonical.allCases
                let current = all.firstIndex { c in
                    abs(c.angles.azimuth - g.camera.azimuth).truncatingRemainder(dividingBy: 360) < 0.5
                        && abs(c.angles.elevation - g.camera.elevation) < 0.5
                }
                chosen = all[((current ?? all.count - 1) + 1) % all.count]
            }
            p.camera = g.camera.viewing(chosen, region: g.region, exaggeration: g.exaggeration, aspect: g.aspect)
        }
        note("3D view: \(chosen.title)")
    }

    func reset3DCamera(viewport i: Int) {
        guard var p = volume3DParameters(i) else { return }
        p.camera = nil
        updateContent(.volume3D(p), viewport: i)
    }

    // MARK: What is shown

    func cycle3DMode() {
        guard let i = target3D, let q = viewports[i].quantity else { return }
        edit3D(i) { p, _ in
            let all = Volume3DMode.allCases
            p.mode = all[((all.firstIndex(of: p.mode) ?? 0) + 1) % all.count]
        }
        if let p = volume3DParameters(i) { note("3D: \(p.mode.title(for: QuantityFamily(q)))") }
    }

    func cycle3DPreset(_ delta: Int) {
        guard let i = target3D, let q = viewports[i].quantity, let p = volume3DParameters(i) else { return }
        let presets = TransferPreset.presets(for: q)
        let current = presets.firstIndex { $0.id == p.transferPreset(for: q).id } ?? 0
        apply3DPreset(presets[((current + delta) % presets.count + presets.count) % presets.count].id, viewport: i)
    }

    /// Switches viewport `i` to a transfer-function preset: its mode, its floor (replacing the previous preset's),
    /// a fresh opacity window, and the Snow colour range with the winter preset.
    func apply3DPreset(_ id: String, viewport i: Int) {
        guard let q = viewports[safe: i]?.quantity, volume3DParameters(i) != nil else { return }
        let next = TransferPreset.preset(id: id, for: q)
        let level = freezingLevel(viewport: i)
        // ZDR columns stand above the 0 °C level: the freezing level (yours, else the bright band) when known.
        func floor(_ preset: TransferPreset) -> Double? {
            preset.id == TransferPreset.zdrColumns.id ? (level ?? preset.floor) : preset.floor
        }
        edit3D(i) { p, _ in
            let previous = p.transferPreset(for: q)
            p.preset = next.id
            p.mode = next.mode
            p.opacityShift = 0
            p.opacityGain = 1
            if let f = floor(next) {
                p.floor = f
            } else if let f = floor(previous) ?? previous.floor, p.floor == f || p.floor == previous.floor {
                p.floor = nil
            }
        }
        let preset = volume3DParameters(i)?.transferPreset(for: q)
        if let range = preset?.range, QuantityFamily(q) == .reflectivity {
            rangeOverrides[.reflectivity] = range
            rebuildDerived()
            notify(.scene)
        } else if preset?.range == nil, rangeOverrides[.reflectivity] == RangePreset.snow.range, QuantityFamily(q) == .reflectivity {
            rangeOverrides[.reflectivity] = nil
            rebuildDerived()
            notify(.scene)
        }
        if let preset {
            let f = volume3DParameters(i)?.floor
            let source = preset.id == TransferPreset.zdrColumns.id
                ? (level != nil ? " = freezing level " + freezingLevelTitle(viewports[i].volumeKey) : " (no freezing level: assumed; ⌥⇧Z sets one)")
                : ""
            note("3D preset: \(preset.name)" + (preset.floor != nil ? (f.map { " (floor \(Presentation.altitude($0))" + source + ")" } ?? "") : ""))
        }
    }

    func scaleExaggeration(_ factor: Double) {
        guard let i = target3D else { return }
        edit3D(i) { p, g in
            let e = min(Self.exaggerationRange.upperBound, max(Self.exaggerationRange.lowerBound, (g.exaggeration * factor * 4).rounded() / 4))
            // Keep the target's apparent place: scale the world distance with the box height ratio.
            p.exaggeration = e
            if var c = p.camera { c.distance *= (1 + (e / g.exaggeration - 1) * 0.3); p.camera = c }
        }
        if let g = geometry3D(i) { note(String(format: "Vertical exaggeration ×%g", g.exaggeration)) }
    }

    func toggle3DQuality() {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in p.quality = p.quality == .standard ? .high : .standard }
        if let p = volume3DParameters(i) {
            let d = p.quality.dimensions
            note("3D brick \(d.x) × \(d.y) × \(d.z)")
        }
    }

    /// Isosurface colouring: own level → velocity → ZDR → height → own level.
    func cycleFusion() {
        guard let i = target3D, let loaded = loaded(i) else { return }
        let available = loaded.volume.quantities
        let velocity = HangingProtocol.firstAvailable(["VRADH", "VRADDH", "VRAD", "VRADV"].map { Quantity($0) }, in: available)
        let zdr = HangingProtocol.firstAvailable(["ZDR", "ZDRC"].map { Quantity($0) }, in: available)
        var order: [FusionSource] = [.none]
        if let velocity { order.append(.quantity(velocity)) }
        if let zdr { order.append(.quantity(zdr)) }
        order.append(.height)
        edit3D(i) { p, _ in
            p.fusion = order[((order.firstIndex(of: p.fusion) ?? 0) + 1) % order.count]
            if p.fusion != .none { p.mode = .isosurface }
        }
        rebuildDerived()
        if let p = volume3DParameters(i) { note("Isosurfaces coloured by \(Self.fusionTitle(p.fusion))") }
    }

    static func fusionTitle(_ f: FusionSource) -> String {
        switch f {
        case .none: "their level"
        case .height: "height"
        case .quantity(let q): q.name
        }
    }

    func toggle3DShadow() {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in p.showsShadow.toggle() }
    }

    func toggleSweepCones() {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in p.showsSweepCones.toggle() }
        note(volume3DParameters(i)?.showsSweepCones == true ? "Lowest and highest beam cones shown" : "Beam cones hidden")
    }

    // MARK: Clipping

    /// J: a vertical clip plane through the region centre, facing the camera (again: off).
    func toggleClipPlane() {
        guard let i = target3D else { return }
        edit3D(i) { p, g in
            if p.clipPlane == nil || !p.clipEnabled {
                if p.clipPlane == nil {
                    let target = g.camera.target
                    p.clipPlane = .vertical(through: SIMD3(target.x, target.y, 0), facing: (g.camera.azimuth + 180).truncatingRemainder(dividingBy: 360))
                }
                p.clipEnabled = true
                p.sectionClip = false
            } else {
                p.clipEnabled = false
            }
        }
        note(volume3DParameters(i)?.clipEnabled == true ? "Clip plane on (scroll moves it, ⌥J turns it)" : "Clip plane off")
    }

    /// ⇧J: the active vertical section is the clip plane.
    func toggleSectionClip() {
        guard let i = target3D else { return }
        guard !sectionViewports.isEmpty else {
            note("No vertical section in this layout")
            return
        }
        edit3D(i) { p, _ in p.sectionClip.toggle() }
        note(volume3DParameters(i)?.sectionClip == true ? "The vertical section cuts the 3D view" : "Section clip off")
    }

    /// Scroll in 3D: the clip plane along its normal (by 1 % of the region per step).
    func moveClipPlane(_ steps: Int, viewport i: Int) {
        edit3D(i, interactive: true) { p, g in
            guard let plane = p.clipPlane, p.clipEnabled else { return }
            p.clipPlane = plane.moved(by: Double(steps) * g.region.halfSize * 0.02)
        }
    }

    func rotateClipPlane(_ degrees: Double) {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in
            guard let plane = p.clipPlane, p.clipEnabled else { return }
            p.clipPlane = plane.rotated(byDegrees: degrees)
        }
    }

    /// Floor and ceiling (m MSL; nil = off).
    func setFloorCeiling(floor: Double?, ceiling: Double?) {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in
            p.floor = floor.flatMap(Self.floorCeiling)
            p.ceiling = ceiling.flatMap(Self.floorCeiling)
        }
        let text = [floor.flatMap(Self.floorCeiling).map { "floor " + Presentation.altitude($0) },
                    ceiling.flatMap(Self.floorCeiling).map { "ceiling " + Presentation.altitude($0) }]
            .compactMap { $0 }.joined(separator: ", ")
        note(text.isEmpty ? "3D floor and ceiling off" : "3D " + text)
    }

    // MARK: Region of interest

    /// ⌥F: a 60 × 60 km, 0–15 km box around the cursor (or the focused map's centre).
    func frameRegionAroundCursor() {
        guard let i = target3D, let site = site3D(i) else { return }
        let point = (pinned ?? hover)?.cursor.point
            ?? viewports.first(where: { $0.content.isPlanView })?.camera?.centre ?? site
        let local = Volume3DGeometry.local(point, site: site)
        guard var p = volume3DParameters(i) else { return }
        // Shallow echo: the box ends where the data-driven top does (else 15 km).
        let top = p.automatic?.top ?? 15_000
        p.region = .around(local, top: top)
        p.camera = nil
        p.exaggeration = nil
        p.clipPlane = nil
        p.clipEnabled = false
        updateContent(.volume3D(p), viewport: i)
        note(String(format: "3D region: 60 × 60 km, 0–%.0f km around ", top / 1000) + Presentation.coordinate(point))
    }

    /// ⌥⇧F: the whole coverage again.
    func resetRegion() {
        guard let i = target3D, var p = volume3DParameters(i) else { return }
        p.region = nil
        p.camera = nil
        p.exaggeration = nil
        p.clipPlane = nil
        p.clipEnabled = false
        updateContent(.volume3D(p), viewport: i)
        note("3D region: whole coverage")
    }

    /// The region's outline (closed, 16 points per side) for the plan views.
    func regionOutline(_ j: Int) -> [GeoPoint] {
        guard let g = geometry3D(j), let site = site3D(j) else { return [] }
        let lo = g.region.minimum, hi = g.region.maximum
        let corners = [SIMD2(lo.x, hi.y), SIMD2(hi.x, hi.y), SIMD2(hi.x, lo.y), SIMD2(lo.x, lo.y)]
        var points: [GeoPoint] = []
        for k in 0..<4 {
            let a = corners[k], b = corners[(k + 1) % 4]
            for n in 0..<16 { points.append(Volume3DGeometry.geoPoint(a + (b - a) * (Double(n) / 16), site: site)) }
        }
        points.append(points[0])
        return points
    }

    /// A drag on a plan view near a 3D region's outline: corners resize, edges move.
    func beginRegionEdit(viewport i: Int, pixel: SIMD2<Double>) -> Bool {
        guard viewports[safe: i]?.content.isPlanView == true, let camera = viewports[i].camera else { return false }
        for j in volume3DViewports {
            guard let g = geometry3D(j), let site = site3D(j), let point = geoPoint(viewport: i, atPixel: pixel) else { continue }
            let outline = regionOutline(j)
            guard outline.count > 48 else { continue }
            let pixels = outline.map { camera.pixel(for: $0, centrePixel: centrePixel(i)) }
            let corners = [pixels[0], pixels[16], pixels[32], pixels[48]]
            let anchor = Volume3DGeometry.local(point, site: site)
            if corners.contains(where: { simd_length($0 - pixel) <= 10 * uiScale }) {
                regionEdit = RegionEdit(viewport3D: j, planViewport: i, kind: .resize, start: g.region, anchor: anchor)
                return true
            }
            for k in 1..<pixels.count where Self.distance(pixel, segment: pixels[k - 1], pixels[k]) <= 6 * uiScale {
                regionEdit = RegionEdit(viewport3D: j, planViewport: i, kind: .move, start: g.region, anchor: anchor)
                return true
            }
        }
        return false
    }

    static func distance(_ p: SIMD2<Double>, segment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let d = b - a
        let l = simd_length_squared(d)
        let t = l > 0 ? min(1, max(0, simd_dot(p - a, d) / l)) : 0
        return simd_length(p - (a + d * t))
    }

    func moveRegionEdit(to pixel: SIMD2<Double>) {
        guard let edit = regionEdit, let site = site3D(edit.viewport3D),
              let point = geoPoint(viewport: edit.planViewport, atPixel: pixel), var p = volume3DParameters(edit.viewport3D) else { return }
        let local = Volume3DGeometry.local(point, site: site)
        var region = edit.start
        switch edit.kind {
        case .move: region.centre = edit.start.centre + (local - edit.anchor)
        case .resize:
            region.halfSize = min(max(abs(local.x - region.centre.x), abs(local.y - region.centre.y)), Self.regionHalfSizes.upperBound)
            region.halfSize = max(region.halfSize, Self.regionHalfSizes.lowerBound)
        }
        let previous = p.region?.centre ?? edit.start.centre
        p.region = region
        if edit.kind == .move, var c = p.camera ?? geometry3D(edit.viewport3D)?.camera {
            // The camera travels with the box.
            c.target.x += region.centre.x - previous.x
            c.target.y += region.centre.y - previous.y
            p.camera = c
        }
        updateContent(.volume3D(p), viewport: edit.viewport3D, interactive: true)
    }

    func endRegionEdit() {
        guard let edit = regionEdit else { return }
        regionEdit = nil
        if let g = geometry3D(edit.viewport3D) {
            note(String(format: "3D region %.0f × %.0f km", 2 * g.region.halfSize / 1000, 2 * g.region.halfSize / 1000))
        }
        markInteracting()
    }

    // MARK: Picking

    /// What the pointer at `pixel` hits in 3D viewport `i`.
    func pick3D(viewport i: Int, pixel: SIMD2<Double>) -> Volume3DPick? {
        guard let p = volume3DParameters(i), let g = geometry3D(i), let scale = derived[safe: i]?.scale,
              let site = site3D(i) else { return nil }
        let r = rect(i)
        let local = pixel - SIMD2(Double(r.minX), Double(r.minY))
        let others = viewports.indices.filter { $0 != i }.flatMap { localizers(from: $0) }
        let plane = p.effectiveClipPlane(section: g.sectionClipPlane(others, site: site))
        if let (layer, composite) = composite3D(i) {
            // The composite in the session frame, exactly as the brick combines it.
            let reference = composite.reference(layer)
            let centre = layer.centre
            let mode = p.sampling
            return Volume3DPicker.pick(geometry: g, pixel: local, parameters: p, quantity: layer.quantity ?? .dbzh,
                                       floor: composite.samplers.first?.table.rules.undetectFloor, scale: scale, clipPlane: plane,
                                       field: { q in
                                           reference.point(at: Volume3DGeometry.geoPoint(SIMD2(q.x, q.y), site: centre), altitude: q.z,
                                                           mode: mode).sample
                                       })
        }
        guard let sampler = sampler3D(i) else { return nil }
        let mask = derived[safe: i]?.maskLayer.flatMap { context.volumeSamplers.sampler($0.volume, quantity: $0.quantity, selection: .all) }
        return Volume3DPicker.pick(geometry: g, pixel: local, parameters: p, sampler: sampler, scale: scale, clipPlane: plane, mask: mask)
    }

    /// The shared cursor at the 3D hit (height known only on the volume).
    func cursor3D(viewport i: Int, pixel: SIMD2<Double>) -> Cursor4D? {
        guard let hit = pick3D(viewport: i, pixel: pixel), let site = site3D(i) else { return nil }
        let point = Volume3DGeometry.geoPoint(SIMD2(hit.position.x, hit.position.y), site: site)
        return Cursor4D(point: point, height: hit.isVolumeHit ? hit.position.z : nil, time: loaded(i)?.volume.nominalTime)
    }

    // MARK: Opacity window (window/level in 3D)

    func beginOpacityWindow(viewport i: Int, pixel: SIMD2<Double>) -> Bool {
        guard let p = volume3DParameters(i), let scale = derived[safe: i]?.scale else { return false }
        opacityDrag = OpacityDrag(viewport: i, startShift: p.opacityShift, startGain: p.opacityGain, startPixel: pixel,
                                  span: scale.range.upperBound - scale.range.lowerBound)
        note("3D opacity: drag → wider ramp, ← narrower, ↑ to higher values, ↓ lower", duration: 4)
        return true
    }

    func moveOpacityWindow(to pixel: SIMD2<Double>) {
        guard var drag = opacityDrag, var p = volume3DParameters(drag.viewport) else { return }
        let d = pixel - drag.startPixel
        drag.moved = drag.moved || simd_length(d) > 2
        opacityDrag = drag
        p.opacityGain = min(8, max(0.1, drag.startGain * pow(2, d.x / WindowLevel.pixelsPerDoubling)))
        p.opacityShift = min(max(drag.startShift - d.y * WindowLevel.centrePerPixel * drag.span, Self.opacityShiftRange.lowerBound),
                             Self.opacityShiftRange.upperBound)
        // Adjusting the window is a choice of the preset in effect: the data no longer switches it.
        if drag.moved, p.preset == nil, let q = viewports[safe: drag.viewport]?.quantity { p.preset = p.transferPreset(for: q).id }
        updateContent(.volume3D(p), viewport: drag.viewport, interactive: true)
    }

    @discardableResult
    func endOpacityWindow() -> Bool {
        guard let drag = opacityDrag else { return false }
        opacityDrag = nil
        if drag.moved, let p = volume3DParameters(drag.viewport) {
            note(String(format: "3D opacity ramp shifted %+.1f, width ×%.2f (double-tap ⌥W resets)", p.opacityShift, p.opacityGain))
        }
        return drag.moved
    }

    func resetOpacityWindow() {
        guard let i = target3D else { return }
        edit3D(i) { p, _ in
            p.opacityShift = 0
            p.opacityGain = 1
        }
        note("3D opacity ramp reset")
    }

    // MARK: Title

    func title3D(_ p: Volume3DParameters, quantity: Quantity, exaggeration: Double?) -> String {
        let family = QuantityFamily(quantity)
        var parts = ["3D", p.mode.title(for: family)]
        let preset = p.transferPreset(for: quantity)
        if p.mode != .mip || preset.mode == .mip { parts.append(preset.name + (p.presetIsAutomatic ? " (auto)" : "")) }
        if p.mode == .isosurface, p.fusion != .none { parts.append("by " + Self.fusionTitle(p.fusion)) }
        if let e = exaggeration { parts.append(String(format: "×%g", e)) }
        // The box's altitude range whenever it is not the default 0–16 km.
        if let r = geometry3DRegion(p), r.bottom != 0 || r.top != VolumeRegion.coverage(reach: 1).top {
            parts.append(String(format: "%g–%g km", r.bottom / 1000, r.top / 1000))
        }
        if p.clipEnabled || p.sectionClip { parts.append("clipped") }
        if p.floor != nil || p.ceiling != nil {
            parts.append([p.floor.map { Presentation.altitude($0) } ?? "", p.ceiling.map { Presentation.altitude($0) } ?? ""].joined(separator: "–"))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Data-driven 3D defaults

/// Echo summaries (`Volume3DAutomatic.summary`) per volume, quantity and region, computed once on demand
/// (a few milliseconds a volume). Entries die with their volume.
final class EchoSummaryCache {
    static let shared = EchoSummaryCache()

    private struct Key: Hashable {
        var volume: ObjectIdentifier
        var quantity: Quantity
        var region: VolumeRegion?
        var vertical: Bool
    }

    private struct Entry {
        weak var volume: GPUVolume?
        var summary: EchoSummary
    }

    private var entries: [Key: Entry] = [:]

    func summary(_ volume: GPUVolume, quantity: Quantity, region: VolumeRegion?, vertical: Bool) -> EchoSummary {
        let key = Key(volume: ObjectIdentifier(volume), quantity: quantity, region: region, vertical: vertical)
        if let e = entries[key], e.volume === volume { return e.summary }
        if entries.count > 256 { entries = entries.filter { $0.value.volume != nil } }
        let s = Volume3DAutomatic.summary(volume: volume.volume, quantity: quantity, region: region, verticalLimits: vertical)
        entries[key] = Entry(volume: volume, summary: s)
        return s
    }
}

extension ViewerModel {
    /// The region the title reports (the stored one, or the default with the data-driven top).
    func geometry3DRegion(_ p: Volume3DParameters) -> VolumeRegion? {
        if let r = p.region { return r }
        guard let top = p.automatic?.top else { return nil }
        return VolumeRegion(centre: .zero, halfSize: 1_000, bottom: 0, top: top)
    }

    /// The reflectivity that judges the echo of viewport `i`'s volume: its own quantity when that is a
    /// reflectivity, else DBZH, DBZHC or TH.
    private func echoQuantity(_ quantity: Quantity, in volume: RadarVolume) -> Quantity? {
        if QuantityFamily(quantity) == .reflectivity { return quantity }
        return [Quantity.dbzh, Quantity("DBZHC"), .th].first { volume.quantities.contains($0) }
    }

    /// The echo summary of viewport `i` (a composite: its members' together, each over its whole coverage), over
    /// the region's square, and with `vertical` within the region's altitude range clipped by floor and ceiling.
    func echoSummary3D(_ i: Int, vertical: Bool) -> (summary: EchoSummary, coverage: VolumeRegion)? {
        guard let p = volume3DParameters(i), let quantity = viewports[safe: i]?.quantity else { return nil }
        let cache = EchoSummaryCache.shared
        if viewports[i].composite {
            guard let layer = derived[safe: i]?.composite else { return nil }
            var total = EchoSummary()
            for m in layer.members {
                guard let q = echoQuantity(m.quantity, in: m.volume.volume) else { continue }
                var r: VolumeRegion? = nil
                if vertical {
                    var limits = VolumeRegion.coverage(reach: 10_000_000)
                    let resolved = p.resolvedRegion(coverage: layer.coverage(reach: CompositeLayer.reach(of:)))
                    limits.bottom = max(resolved.bottom, p.floor ?? -1e9)
                    limits.top = min(resolved.top, p.ceiling ?? 1e9)
                    r = limits
                }
                total = total + cache.summary(m.volume, quantity: q, region: r, vertical: vertical)
            }
            return (total, layer.coverage(reach: CompositeLayer.reach(of:)))
        }
        guard let loaded = loaded(i), let sampler = sampler3D(i),
              let q = echoQuantity(quantity, in: loaded.volume) else { return nil }
        let coverage = VolumeRegion.coverage(reach: sampler.table.maxGroundReach)
        var region = p.region
        if vertical {
            var r = p.resolvedRegion(coverage: coverage)
            r.bottom = max(r.bottom, p.floor ?? -1e9)
            r.top = min(r.top, p.ceiling ?? 1e9)
            region = r
        }
        return (cache.summary(loaded.gpu, quantity: q, region: region, vertical: vertical), coverage)
    }

    /// Fills in every 3D viewport's data-driven defaults (`Volume3DParameters.automatic`): the preset, the
    /// default box top and exaggeration (see `Volume3DAutomatic`). They follow the data — a new volume, site or
    /// live sweep re-evaluates them — and give way to the user's choices (U / menu preset, the opacity window,
    /// a region or exaggeration set). Returns the viewports whose defaults changed.
    @discardableResult
    func refresh3DDefaults() -> [Int] {
        var changed: [Int] = []
        for i in volume3DViewports {
            guard var p = volume3DParameters(i), let quantity = viewports[i].quantity else { continue }
            var defaults: Volume3DDefaults?
            if let (summary, coverage) = echoSummary3D(i, vertical: false) {
                defaults = Volume3DAutomatic.defaults(summary: summary, quantity: quantity, coverage: coverage)
            }
            guard defaults != p.automatic else { continue }
            p.automatic = defaults
            viewports[i].content = .volume3D(p)
            changed.append(i)
        }
        return changed
    }

    /// The in-viewport hint of a 3D view the transfer function leaves empty although there is echo.
    func empty3DHint(_ i: Int) -> String? {
        guard let p = volume3DParameters(i), let quantity = viewports[safe: i]?.quantity,
              let (summary, _) = echoSummary3D(i, vertical: true) else { return nil }
        if QuantityFamily(quantity) != .reflectivity {
            // Other fields: judged on their own values within the box.
            guard !viewports[i].composite, let loaded = loaded(i), let sampler = sampler3D(i) else { return nil }
            var r = p.resolvedRegion(coverage: .coverage(reach: sampler.table.maxGroundReach))
            r.bottom = max(r.bottom, p.floor ?? -1e9)
            r.top = min(r.top, p.ceiling ?? 1e9)
            let own = EchoSummaryCache.shared.summary(loaded.gpu, quantity: quantity, region: r, vertical: true)
            guard summary.echoGates >= Volume3DAutomatic.minimumEchoGates else { return nil }
            return Volume3DAutomatic.emptyHint(summary: own, parameters: p, quantity: quantity)
        }
        return Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: quantity)
    }
}
