import Foundation
import RadarModel
import RadarRender

// Multi-radar sessions (M6). Several radars load side by side (an event with several sites, files of several
// radars); each viewport shows one radar or the composite of all visible ones. Time is matched per frame: a
// viewport fixed to a radar shows that radar's volume nearest the step's time, a composite takes every
// visible radar's nearest volume within the tolerance and states each one's offset.

/// One radar of the session.
struct SessionRadar: Codable, Hashable {
    var id: String
    var name: String
    var latitude: Double
    var longitude: Double
    /// Shown in composites.
    var visible = true
    /// Relative weight in the weighted mean.
    var weight = 1.0
    /// As shown (NEXRAD ICAO ids in capitals); `id` is the volumes' own.
    var label: String = ""

    var location: GeoPoint { GeoPoint(latitude: latitude, longitude: longitude) }
    var shownID: String { label.isEmpty ? id : label }
}

/// How composites are made and shown (remembered between launches).
struct CompositeSettings: Codable, Equatable {
    var method: CompositeMethod = .max
    var diagnostic: CompositeDiagnostic = .value
    /// A radar joins a composite when its nearest volume is at most this far from the composite's time (s).
    var tolerance: TimeInterval = 600
    var dualDoppler = false
    var weighting = CompositeWeighting()

    static let diagnosticTitles = ["value", "source radar", "lowest beam height", "radars measuring", "difference A − B"]
}

/// The session's radar state as plain data: radars (order, visibility, weights), composite settings and what
/// each viewport shows. Saved with the layout; `--render-png --session-state` prints it.
struct RadarSessionState: Codable, Equatable {
    struct ViewportSource: Codable, Equatable {
        var radar: String?
        var composite: Bool
    }

    var radars: [SessionRadar]
    var composite: CompositeSettings
    var viewports: [ViewportSource]
}

extension LoadedVolume {
    /// The radar's id (its name when the file has none).
    var siteID: String { volume.site.id.isEmpty ? volume.site.name : volume.site.id }
}

extension ViewerModel {
    // MARK: Session radars

    /// Brings `radars` in line with the loaded volumes: new radars are appended (in time order of arrival),
    /// radars without volumes leave; viewports fixed to a radar that left follow the time again.
    @discardableResult
    func syncRadars() -> Bool {
        var present: [String: LoadedVolume] = [:]
        var order: [String] = []
        for v in volumes where present[v.siteID] == nil {
            present[v.siteID] = v
            order.append(v.siteID)
        }
        var next = radars.filter { present[$0.id] != nil }
        for id in order where !next.contains(where: { $0.id == id }) {
            let volume = present[id]!.volume
            let site = volume.site
            next.append(SessionRadar(id: id, name: site.name, latitude: site.latitude, longitude: site.longitude,
                                     label: Presentation.siteLabel(volume)))
        }
        guard next != radars else { return false }
        radars = next
        dualDopplerCache = nil
        for i in viewports.indices where viewports[i].radar.map({ present[$0] == nil }) == true { viewports[i].radar = nil }
        // A multi-radar layout chosen before the radars arrived: its radar slots take them as they come.
        if let n = protocolNumber, let preset = HangingProtocol.all[safe: n - 1] {
            for (i, slot) in preset.slots.enumerated() where viewports.indices.contains(i) && viewports[i].radar == nil {
                guard case .radar(let k) = slot.source, let radar = radars[safe: k] else { continue }
                viewports[i].radar = radar.id
                if viewports[i].volumeKey != nil {
                    viewports[i].volumeKey = matchedKey(viewports[i].volumeKey, radar: radar.id)
                    resolve(i, like: nil)
                }
            }
        }
        return true
    }

    var isMultiRadar: Bool { radars.count > 1 }

    /// Drops cached samplers of volumes no longer loaded.
    func pruneSamplers() {
        let gpus = volumes.map(\.gpu)
        context.volumeSamplers.keepOnly(gpus)
        context.compositeSamplers.keepOnly(gpus)
    }

    /// The radar viewport `i` shows (a composite: the radar whose time it follows).
    func radarID(_ i: Int) -> String? { viewports[safe: i]?.radar ?? loaded(i)?.siteID }

    /// The volumes stepping and looping go through: those of the focused viewport's radar (all volumes with one radar).
    var timeline: [LoadedVolume] {
        guard radars.count > 1, let site = radarID(focused) ?? radars.first?.id else { return volumes }
        return volumes.filter { $0.siteID == site }
    }

    /// Radar `site`'s volume nearest to `time`.
    func nearestVolume(site: String, to time: Date) -> LoadedVolume? {
        volumes.filter { $0.siteID == site }.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
    }

    /// `key`, or for a viewport fixed to another radar that radar's volume nearest in time.
    func matchedKey(_ key: String?, viewport i: Int) -> String? {
        matchedKey(key, radar: viewports[safe: i]?.radar)
    }

    func matchedKey(_ key: String?, radar site: String?) -> String? {
        guard let site, let time = key.flatMap({ k in volumes.first { $0.key == k } })?.time ?? volumes.last?.time,
              let match = nearestVolume(site: site, to: time) else { return key }
        return match.key
    }

    // MARK: Which radar a viewport shows

    /// Shows radar `id` (nil: keep following the time step's radar) or the composite in viewport `i`.
    func setRadar(_ id: String?, composite: Bool, viewport i: Int, notifying: Bool = true) {
        guard viewports.indices.contains(i) else { return }
        let reference = currentSweep(i)
        let time = loaded(i)?.time ?? current?.time ?? volumes.last?.time
        viewports[i].radar = id
        viewports[i].composite = composite
        if let id, let time, let v = nearestVolume(site: id, to: time) { viewports[i].volumeKey = v.key }
        if composite, case .max(var p) = viewports[i].content, p.sidePanels {
            // MAX side panels are one radar's (its own E–W / N–S projections).
            p.sidePanels = false
            viewports[i].content = .max(p)
        }
        resolve(i, like: reference)
        rebuildDerived()
        if notifying {
            note("\(viewportLetter(i)): " + (composite ? compositeDescription() : (id ?? radarID(i) ?? "radar")))
            notify(.all)
        }
    }

    /// ⇧N / ⌥N: the next or previous radar of the session in the focused viewport, the composite after the last.
    func cycleRadar(_ delta: Int) {
        let f = focused
        guard radars.count > 1 else {
            note("One radar loaded: open an event with several (fmi,fiuta+finur,…, or fmi,Oulu~250km,…)")
            return
        }
        let count = radars.count + 1
        let index = viewports[f].composite ? radars.count : (radarID(f).flatMap { id in radars.firstIndex { $0.id == id } } ?? 0)
        let next = ((index + delta) % count + count) % count
        if next == radars.count {
            setRadar(viewports[f].radar ?? radarID(f), composite: true, viewport: f)
        } else {
            setRadar(radars[next].id, composite: false, viewport: f)
        }
    }

    /// ⇧K: the composite in the focused viewport on / off.
    func toggleComposite() {
        let f = focused
        guard isMultiRadar || viewports[f].composite else {
            note("One radar loaded: a composite needs several")
            return
        }
        setRadar(viewports[f].radar ?? radarID(f), composite: !viewports[f].composite, viewport: f)
    }

    func compositeDescription() -> String {
        let shown = radars.filter(\.visible).count
        return "composite of \(shown) radar\(shown == 1 ? "" : "s"), \(compositeSettings.method.title)"
            + (compositeSettings.diagnostic == .value ? "" : ", showing \(compositeSettings.diagnostic.title)")
    }

    // MARK: Composite settings

    func setCompositeMethod(_ method: CompositeMethod) {
        compositeSettings.method = method
        compositeChanged("Composite method: \(method.title)"
                         + (viewports.indices.contains { derived[safe: $0]?.composite?.resolvedMethod != derived[safe: $0]?.composite?.method
                             && derived[safe: $0]?.composite != nil } ? " (velocity: nearest radar, never averaged)" : ""))
    }

    func cycleCompositeMethod() { setCompositeMethod(compositeSettings.method.next) }

    /// 0 value, 1 source radar, 2 lowest beam height, 3 radars measuring, 4 A − B (the first two visible radars).
    func setCompositeDiagnostic(_ n: Int) {
        let visible = radars.indices.filter { radars[$0].visible }
        let diagnostic: CompositeDiagnostic
        switch n {
        case 1: diagnostic = .source
        case 2: diagnostic = .beamHeight
        case 3: diagnostic = .coverage
        case 4:
            guard visible.count >= 2 else {
                note("A − B needs two visible radars")
                return
            }
            diagnostic = .difference(visible[0], visible[1])
        default: diagnostic = .value
        }
        compositeSettings.diagnostic = diagnostic
        var text = "Composite shows: " + CompositeSettings.diagnosticTitles[min(max(n, 0), 4)]
        if case .difference(let a, let b) = diagnostic { text += " (\(radars[a].shownID) − \(radars[b].shownID))" }
        compositeChanged(text)
    }

    var compositeDiagnosticNumber: Int {
        switch compositeSettings.diagnostic {
        case .value: 0
        case .source: 1
        case .beamHeight: 2
        case .coverage: 3
        case .difference: 4
        }
    }

    func cycleCompositeDiagnostic() { setCompositeDiagnostic((compositeDiagnosticNumber + 1) % 5) }

    func setCompositeTolerance(minutes: Int) {
        compositeSettings.tolerance = TimeInterval(minutes * 60)
        compositeChanged("Composite time tolerance ±\(minutes) min")
    }

    func toggleDualDoppler() {
        compositeSettings.dualDoppler.toggle()
        compositeChanged(compositeSettings.dualDoppler ? "Dual-Doppler lobes: beams crossing at 30°–150°" : "Dual-Doppler lobes off")
    }

    func setRadarVisible(_ id: String, _ visible: Bool) {
        guard let n = radars.firstIndex(where: { $0.id == id }) else { return }
        radars[n].visible = visible
        dualDopplerCache = nil
        compositeChanged("\(id) \(visible ? "in" : "left out of") composites")
    }

    func setRadarWeight(_ id: String, _ weight: Double) {
        guard let n = radars.firstIndex(where: { $0.id == id }) else { return }
        radars[n].weight = max(0.05, min(10, weight))
        compositeChanged(String(format: "%@ weight %.2f (weighted mean)", id, radars[n].weight))
    }

    /// ⇧P: the focused viewport's radar in composites on / off.
    func toggleRadarInComposite() {
        guard let id = radarID(focused), let r = radars.first(where: { $0.id == id }) else { return }
        setRadarVisible(id, !r.visible)
    }

    private func compositeChanged(_ message: String) {
        if persists { Preferences.compositeSettings = compositeSettings }
        rebuildDerived()
        note(message)
        notify(.all)
    }

    // MARK: Serialisable state

    var radarSessionState: RadarSessionState {
        RadarSessionState(radars: radars, composite: compositeSettings,
                          viewports: viewports.map { .init(radar: $0.radar, composite: $0.composite) })
    }

    func apply(_ state: RadarSessionState) {
        compositeSettings = state.composite
        for r in state.radars {
            guard let n = radars.firstIndex(where: { $0.id == r.id }) else { continue }
            radars[n].visible = r.visible
            radars[n].weight = r.weight
        }
        for (i, v) in state.viewports.enumerated() where viewports.indices.contains(i) {
            setRadar(v.radar.flatMap { id in radars.contains { $0.id == id } ? id : nil }, composite: v.composite, viewport: i,
                     notifying: false)
        }
        rebuildDerived()
        notify(.all)
    }

    // MARK: Composite layers

    /// Viewport `i`'s composite of `quantity` (each radar: the first of the viewport's chain it carries): every
    /// visible radar's volume nearest the viewport's time within the tolerance. `excluded` names the others.
    func compositeLayer(_ i: Int, quantity: Quantity, valueScale: ColorScale, diagnostic: CompositeDiagnostic? = nil)
        -> (layer: CompositeLayer, excluded: [String])? {
        guard let reference = loaded(i), radars.count >= 1 else { return nil }
        let time = reference.time
        let chain = [quantity] + effectiveChain(viewports[i].quantities)
        var members: [CompositeMember] = []
        var excluded: [String] = []
        for (n, radar) in radars.enumerated() where radar.visible {
            guard let v = nearestVolume(site: radar.id, to: time),
                  abs(v.time.timeIntervalSince(time)) <= compositeSettings.tolerance + 0.5 else {
                excluded.append("\(radar.shownID): none within ±\(Int(compositeSettings.tolerance / 60)) min")
                continue
            }
            guard let q = HangingProtocol.firstAvailable(chain, in: v.volume.quantities) else {
                excluded.append("\(radar.shownID): no \(quantity.name)")
                continue
            }
            guard members.count < CompositeLayer.maxMembers else { break }
            members.append(CompositeMember(volume: v.gpu, quantity: q, weight: radar.weight, index: n, label: radar.shownID,
                                           timeOffset: v.time.timeIntervalSince(time)))
        }
        guard !members.isEmpty else { return nil }
        let shown = diagnostic ?? compositeSettings.diagnostic
        let scale = CompositeScales.scale(for: shown, valueScale: valueScale, labels: radars.map(\.shownID))
        // Low-confidence dimming when every member shows a dimmed quantity (a raw-velocity member has no confidence
        // of its own) and some carries the confidence; never on diagnostics.
        let dim = shown == .value && members.allSatisfy({ lowConfidenceDim($0.quantity) != nil })
            && members.contains(where: { dimsLowConfidence($0.quantity, volume: $0.volume.volume) }) ? lowConfidenceDim(quantity) : nil
        let layer = CompositeLayer(members: members, method: compositeSettings.method, diagnostic: shown,
                                   weighting: compositeSettings.weighting, scale: scale,
                                   centre: CompositeLayer.centre(of: radars.map(\.location)), dim: dim)
        return (layer, excluded)
    }

    /// Title parts of a composite: "Composite of 3 · max" and the per-radar time offsets.
    func compositeTitle(_ layer: CompositeLayer, excluded: [String], quantity: Quantity, pointProduct: Bool = true)
        -> (name: String, method: String, offsets: String) {
        let method: String
        if layer.resolvedMethod != layer.method {
            method = "nearest radar (velocity never averaged)"
        } else {
            method = layer.method.title(for: quantity, pointProduct: pointProduct)
        }
        let offsets = layer.members.map { m -> String in
            let minutes = (m.timeOffset / 60).rounded()
            return m.label + (minutes == 0 ? "" : String(format: " %+.0f min", minutes))
        }
        // Many radars: only those off time (and the ones left out) by name.
        if layer.members.count > 4 {
            let late = layer.members.filter { abs($0.timeOffset) >= 30 }.map { m in m.label + String(format: " %+.0f min", m.timeOffset / 60) }
            let onTime = layer.members.count - late.count
            let summary = ["\(onTime) on time"] + late + (excluded.isEmpty ? [] : ["\(excluded.count) left out"])
            return ("Composite of \(layer.members.count)", method, summary.joined(separator: ", "))
        }
        return ("Composite of \(layer.members.count)", method, (offsets + excluded).joined(separator: ", "))
    }

    // MARK: Probe

    /// The probe of a composite viewport: the shown value and its provenance (deciding radar, its distance, beam
    /// height and time offset; the other radars' values).
    func compositeProbe(_ i: Int, cursor: Cursor4D) -> (value: String, context: String, hasValue: Bool)? {
        guard let layer = derived[safe: i]?.composite else { return nil }
        let content = viewports[i].content
        let selection = content.kind == .volume3D ? SweepSelection.all : content.sweepSelection
        guard let sampler = context.compositeSamplers.sampler(layer, selection: selection, context: context) else {
            return ("—", "composite · no sweeps", false)
        }
        let reference = sampler.reference(layer)
        let result: CompositeReference.Result
        var what: String
        switch content {
        case .ppi:
            result = reference.plan(.lowest, at: cursor.point)
            what = "lowest sweep"
        case .cappi(let p):
            result = reference.plan(.cappi(altitude: p.height, mode: p.mode, pseudoFill: p.pseudo), at: cursor.point)
            what = String(format: "CAPPI %.2f km", p.height / 1000)
        case .max(let p):
            result = reference.plan(.layer(bottom: p.bottom, top: p.top, operator: p.operator), at: cursor.point)
            what = String(format: "%@ %g–%g km", p.operator.title(for: layer.quantity), p.bottom / 1000, p.top / 1000)
        case .echoTop(let p):
            result = reference.plan(.echoTop(threshold: p.threshold, output: p.output), at: cursor.point)
            what = String(format: "beam top ≥ %.0f dBZ", p.threshold)
        case .vil(let p):
            result = reference.plan(.vil(cap: p.cap), at: cursor.point)
            what = "VIL"
        case .verticalSection(let p):
            guard let h = cursor.height else { return ("—", "composite section · no height at the cursor", false) }
            result = reference.point(at: cursor.point, altitude: h, mode: p.mode)
            what = "section " + Presentation.altitude(h)
        case .volume3D(let p):
            guard let h = cursor.height else { return ("—", "3D composite · no height at the cursor", false) }
            result = reference.point(at: cursor.point, altitude: h, mode: p.sampling)
            what = "3D " + Presentation.altitude(h)
        case .hail:
            return ("—", "a hail map shows one radar", false)
        case .rotationTrack:
            return ("—", "a rotation track shows one radar", false)
        case .hodograph:
            return ("—", "a hodograph shows one radar's wind profile", false)
        }
        let quantity = layer.quantity ?? Quantity("DBZH")
        func valueText(_ state: VolumeSampleState, _ v: Double?) -> String {
            guard state == .value, let v else { return Presentation.volumeStateText(state) }
            switch content {
            case .echoTop: return String(format: "%.1f km", v)
            case .vil: return String(format: "%.1f kg/m²", v)
            default: return Presentation.value(v, quantity: quantity)
            }
        }
        let shownValue: String
        switch layer.diagnostic {
        case .value: shownValue = valueText(result.state, result.value)
        case .source: shownValue = result.source.flatMap { s in radars[safe: s]?.id } ?? Presentation.volumeStateText(result.state)
        case .beamHeight: shownValue = result.lowestBeam.map { Presentation.altitude($0) } ?? "—"
        case .coverage: shownValue = "\(result.measured) of \(layer.members.count) measuring"
        case .difference(let a, let b):
            shownValue = result.value.map { String(format: "%+.1f (%@ − %@)", $0, radars[safe: a]?.id ?? "?", radars[safe: b]?.id ?? "?") }
                ?? "—"
        }
        var parts = [what, layer.resolvedMethod == .mean
                     ? layer.resolvedMethod.title(for: quantity, pointProduct: content.kind != .echoTop && content.kind != .vil)
                     : layer.resolvedMethod.shortTitle]
        if let s = result.source, let c = result.contributions.first(where: { $0.index == s }) {
            var from = "from \(c.label) " + String(format: "%.0f km", c.distance / 1000)
            if let lb = c.lowestBeam { from += ", lowest beam " + Presentation.altitude(lb) }
            if abs(c.timeOffset) >= 30 { from += String(format: ", %+.0f min", c.timeOffset / 60) }
            parts.append(from)
        }
        let others = result.contributions.filter { $0.index != result.source }.map { c in
            "\(c.label) \(valueText(c.sample.state, c.sample.value))"
        }
        if !others.isEmpty { parts.append(others.joined(separator: ", ")) }
        let has = layer.diagnostic == .value ? result.state == .value : result.measured > 0
        return (shownValue, parts.joined(separator: " · "), has)
    }

    // MARK: 3D composites

    /// The composite and its sampler of a 3D composite viewport.
    func composite3D(_ i: Int) -> (layer: CompositeLayer, sampler: CompositeSampler)? {
        guard viewports[safe: i]?.content.kind == .volume3D, let layer = derived[safe: i]?.composite,
              let sampler = context.compositeSamplers.sampler(layer, selection: .all, context: context) else { return nil }
        return (layer, sampler)
    }

    // MARK: Dual-Doppler lobes

    /// Lobes of every pair of visible radars whose Doppler coverages overlap (cached until the radars change).
    func dualDopplerAnnotations() -> [MapAnnotation] {
        guard compositeSettings.dualDoppler, radars.count > 1 else { return [] }
        let visible = radars.filter(\.visible)
        let key = visible.map(\.id)
        if let cache = dualDopplerCache, cache.key == key { return cache.lines }
        var lines: [MapAnnotation] = []
        let reachOf: [String: Double] = Dictionary(uniqueKeysWithValues: visible.map { r in
            let time = current?.time ?? volumes.last?.time ?? Date()
            let reach = nearestVolume(site: r.id, to: time).map { v -> Double in
                let q = [Quantity("VRADH"), Quantity("VRAD"), Quantity("VRADDH")].first { v.volume.quantities.contains($0) }
                return q.map { CompositeLayer.reach(of: CompositeMember(volume: v.gpu, quantity: $0, index: 0, label: r.id)) } ?? 0
            } ?? 0
            return (r.id, reach)
        })
        func distance(_ a: Int, _ b: Int) -> Double {
            Sphere.distanceAndBearing(from: visible[a].location, to: visible[b].location).distance
        }
        let doppler = visible.indices.filter { (reachOf[visible[$0].id] ?? 0) > 0 }
        for a in visible.indices {
            for b in visible.indices where b > a {
                let ra = reachOf[visible[a].id] ?? 0, rb = reachOf[visible[b].id] ?? 0
                let reach = min(ra, rb)
                guard reach > 0 else { continue }
                let d = distance(a, b)
                guard d < ra + rb else { continue }
                // A network (more than three radars): neighbouring pairs only (the relative neighbourhood graph,
                // no third Doppler radar nearer to both), so a national mosaic shows its useful baselines.
                if doppler.count > 3, doppler.contains(where: { c in c != a && c != b && max(distance(a, c), distance(b, c)) < d }) {
                    continue
                }
                let n = radars.firstIndex { $0.id == visible[a].id } ?? a
                var colour = CompositeScales.radarColour(n)
                colour.a = 230
                lines += DualDoppler.lobes(a: visible[a].location, b: visible[b].location, reach: reach, color: colour,
                                           label: "\(visible[a].shownID)–\(visible[b].shownID)")
            }
        }
        dualDopplerCache = (key, lines)
        return lines
    }
}
