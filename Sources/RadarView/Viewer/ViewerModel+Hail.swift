import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// The hail maps (`ViewportContent.hail`): POH or MESH of the shown volume per 1 km column, computed off the main
/// thread by `HailMapStore` with the same inputs as the cells (the freezing level by the precedence rule, the
/// −20 °C height of the environment) and drawn as a product grid on the plan view's map.
extension ViewerModel {
    // MARK: Showing

    /// ⌥⇧H: POH → MESH → back to what the focused plan view showed.
    func cycleHailMap() {
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if case .hail(let p) = viewports[i].content {
            if let next = p.product.next {
                setContent(.hail(HailParameters(product: next)), viewport: i)
            } else {
                toggleProduct(.hail)
            }
            return
        }
        toggleProduct(.hail, content: .hail(HailParameters(product: .poh)))
    }

    /// View ▸ POH / MESH map: that map in the focused plan view; again: back.
    func toggleHailMap(_ product: HailProduct) {
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if case .hail(let p) = viewports[i].content {
            if p.product == product { toggleProduct(.hail) } else { setContent(.hail(HailParameters(product: product)), viewport: i) }
            return
        }
        toggleProduct(.hail, content: .hail(HailParameters(product: product)))
    }

    /// A hail map in viewport `i` (View ▸ Viewport Content, the view document, `--plan poh|mesh`).
    func showHailMap(_ product: HailProduct, viewport i: Int) {
        guard viewports.indices.contains(i) else { return }
        if case .hail(let p) = viewports[i].content, p.product == product { return }
        if viewports[i].content.kind != .hail { viewports[i].savedContent = nil }
        setContent(.hail(HailParameters(product: product)), viewport: i)
    }

    // MARK: Inputs and computation

    /// The reflectivity the maps use: DBZH as the cells and `--hail-probe`, else the first the volume carries.
    static func hailQuantity(_ volume: RadarVolume) -> Quantity? {
        volume.quantities.contains(.dbzh) ? .dbzh : reflectivityChain.first { volume.quantities.contains($0) }
    }

    /// The inputs of `key`'s maps: the freezing level by the precedence rule and the −20 °C height
    /// (`AnalysisStore.freezingChoice`, `minus20`). nil without reflectivity.
    func hailInputs(key: String, volume: RadarVolume) -> HailMapInputs? {
        guard let quantity = Self.hailQuantity(volume) else { return nil }
        let choice = analysis.freezingChoice(key)
        let m20 = choice == nil ? nil : analysis.minus20(key)
        return HailMapInputs(quantity: quantity, freezingLevel: choice?.height,
                             freezingField: choice == nil ? nil : analysis.freezingField(key), freezingOrigin: choice?.used.origin,
                             freezingLabel: choice?.used.label, minus20: m20?.candidate.height, minus20Field: m20?.field,
                             minus20Label: m20?.candidate.label)
    }

    func hailJob(_ loaded: LoadedVolume) -> HailMapStore.Job? {
        guard let inputs = hailInputs(key: loaded.key, volume: loaded.volume), inputs.freezingLevel != nil else { return nil }
        return HailMapStore.Job(key: loaded.key, volume: loaded.volume, inputs: inputs,
                                signature: inputs.signature(key: loaded.key, volume: loaded.volume))
    }

    /// The viewports showing a hail map of one radar.
    var hailViewports: [Int] {
        viewports.indices.filter { viewports[$0].content.kind == .hail && !viewports[$0].composite }
    }

    /// Asks for the maps the hail views need: their volumes first, then the other volumes of their radars outward
    /// in time (stepping and loops find them ready). Nothing without a hail view.
    func scheduleHailMaps() {
        let shown = hailViewports
        guard !shown.isEmpty else {
            if !hailMaps.isIdle { hailMaps.want([]) }
            return
        }
        var jobs: [HailMapStore.Job] = []
        var seen = Set<String>()
        func add(_ v: LoadedVolume, product: HailProduct) {
            // A MESH view without a −20 °C level has nothing to compute (it says so).
            guard !seen.contains(v.key), let job = hailJob(v), product == .poh || job.inputs.minus20 != nil else { return }
            seen.insert(v.key)
            jobs.append(job)
        }
        func product(_ i: Int) -> HailProduct { if case .hail(let p) = viewports[i].content { p.product } else { .poh } }
        for i in shown { if let v = loaded(i) { add(v, product: product(i)) } }
        for i in shown {
            guard let v = loaded(i) else { continue }
            let line = volumes.filter { $0.siteID == v.siteID }
            guard let k = line.firstIndex(where: { $0.key == v.key }) else { continue }
            let order = line.indices.sorted { abs($0 - k) < abs($1 - k) || (abs($0 - k) == abs($1 - k) && $0 > $1) }
            for j in order.prefix(HailMapStore.prefetch) { add(line[j], product: product(i)) }
        }
        hailMaps.retain(Set(volumes.map(\.key)))
        hailMaps.want(jobs)
    }

    /// Every hail view has its map, or cannot have one (no freezing level and no estimate to wait for): snapshots
    /// and renders wait for this, not for the volumes computed ahead.
    var hailMapsSettled: Bool {
        !hailViewports.contains { i in
            guard let loaded = loaded(i) else { return false }
            if let job = hailJob(loaded) {
                if case .hail(let p) = viewports[i].content, p.product == .mesh, job.inputs.minus20 == nil { return false }
                return hailMaps.frame(loaded.key, signature: job.signature) == nil
            }
            // No freezing level yet: the volume's bright-band estimate may still give one.
            return analysis.analysis(loaded.key) == nil && analysis.pendingCount > 0
        }
    }

    /// A map came in: the views showing its volume are redrawn.
    func hailMapArrived(_ key: String) {
        guard hailViewports.contains(where: { viewports[$0].volumeKey == key }) else { return }
        rebuildDerived()
        notify([.scene, .info])
    }

    /// The map viewport `i` shows, when computed with the current inputs.
    func hailFrame(_ i: Int) -> HailMapFrame? {
        guard case .hail = viewports[safe: i]?.content, let loaded = loaded(i), let job = hailJob(loaded) else { return nil }
        return hailMaps.frame(loaded.key, signature: job.signature)
    }

    // MARK: Title, legend, messages

    /// "0 °C 2.92 km (ERA5 0.25° 15:00Z, per column)"; for MESH also the −20 °C level and the calibration caveat.
    /// `short`: without the sources (for a narrow title strip; the credit line keeps them).
    static func hailSourceNote(_ inputs: HailMapInputs, product: HailProduct, short: Bool = false) -> String {
        guard let h0 = inputs.freezingLevel else { return "no freezing level" }
        func source(_ label: String?, field: Bool) -> String {
            short ? "" : " (" + ([label].compactMap { $0 } + (field ? ["per column"] : [])).joined(separator: ", ") + ")"
        }
        let zero = source(inputs.freezingLabel, field: inputs.freezingField != nil)
        guard product == .mesh else { return String(format: "0 °C %.2f km", h0 / 1000) + zero }
        guard let m20 = inputs.minus20 else { return "no −20 °C level · " + hailCalibration }
        let minus = source(inputs.minus20Label, field: inputs.minus20Field != nil)
        let levels = zero == minus
            ? String(format: "0/−20 °C %.2f/%.2f km", h0 / 1000, m20 / 1000) + zero
            : String(format: "0 °C %.2f km", h0 / 1000) + zero + String(format: ", −20 °C %.2f km", m20 / 1000) + minus
        return levels + " · " + hailCalibration
    }

    /// Shorter notes for narrower title strips: the levels without their sources, then (MESH) the calibration alone.
    static func hailShortNotes(_ inputs: HailMapInputs, product: HailProduct) -> [String] {
        let short = hailSourceNote(inputs, product: product, short: true)
        return product == .mesh && inputs.freezingLevel != nil && inputs.minus20 != nil ? [short, hailCalibration] : [short]
    }

    static let hailCalibration = "US S-band calibration"

    /// Why viewport `i` has no hail map to draw (nil: it has one, or it is on the way).
    private func hailMessage(_ product: HailProduct, loaded: LoadedVolume, inputs: HailMapInputs?) -> String? {
        guard let inputs else { return "No reflectivity in this volume: hail maps need DBZH or TH" }
        guard inputs.freezingLevel != nil else {
            if analysis.userFreezingLevel == nil, environmentCase?.data == nil, analysis.analysis(loaded.key) == nil {
                return product.title + ": waiting for the volume's bright-band estimate (or fetch an environment, ⌥⇧E; "
                    + "enter a freezing level, ⌥⇧Z)"
            }
            return product.title + " needs a freezing level: " + freezingLevelTitle(loaded.key)
        }
        if product == .mesh, inputs.minus20 == nil {
            let why = environmentCase?.data == nil
                ? "fetch an environment (⌥⇧E): a freezing level entered or from the bright band has no −20 °C partner"
                : "the environment has no −20 °C height for this volume"
            return "MESH needs the −20 °C level — " + why + "; POH (⌥⇧H) needs only the 0 °C level"
        }
        return nil
    }

    /// Viewport `i` showing a hail map: the product grid when computed, else why not (or that it is computing).
    func makeHailDerived(_ i: Int, _ base: ViewportDerived, loaded: LoadedVolume, product: HailProduct, prefix: String) -> ViewportDerived {
        var d = base
        let volume = loaded.volume
        let scale = product == .poh ? VolumeColorScales.probabilityOfHail : VolumeColorScales.mesh
        d.scale = scale
        d.defaultScale = scale
        d.dataTime = volume.nominalTime
        d.layer = nil
        d.volumeLayer = nil
        let what = Presentation.contentTitle(viewports[i].content)
        let site = Presentation.siteLabel(volume)
        guard !viewports[i].composite else {
            d.title = prefix + ["Composite", what].joined(separator: " · ")
            d.message = "A hail map shows one radar: turn the composite off"
            return d
        }
        let inputs = hailInputs(key: loaded.key, volume: volume)
        d.title = prefix + [site, inputs?.quantity.name, what].compactMap { $0 }.joined(separator: " · ")
        d.detail = Presentation.utcStamp(volume.nominalTime)
        if let message = hailMessage(product, loaded: loaded, inputs: inputs) {
            d.message = message
            return d
        }
        guard let inputs else { return d }
        d.colourNote = Self.hailSourceNote(inputs, product: product)
        d.colourNoteShort = Self.hailShortNotes(inputs, product: product)
        d.detail += " · " + (d.colourNote ?? "")
        guard let frame = hailFrame(i) else {
            d.message = "Computing " + product.title + "…"
            return d
        }
        if let failure = frame.failure {
            d.message = product.title + ": " + failure
            return d
        }
        guard let layer = product == .poh ? frame.poh : frame.mesh else {
            d.message = product.title + ": nothing computed"
            return d
        }
        d.productGrids = [layer]
        return d
    }

    // MARK: Probe

    /// The hail map's column under the cursor in viewport `i`: a probe line, and the column's listing.
    func hailProbe(_ i: Int, cursor: Cursor4D) -> (line: (value: String, context: String, hasValue: Bool), listing: [String])? {
        guard case .hail(let p) = viewports[safe: i]?.content, let loaded = loaded(i) else { return nil }
        guard let frame = hailFrame(i) else {
            return (("—", derived[safe: i]?.message ?? "computing", false), [])
        }
        guard let (column, distance) = hailMaps.column(frame, at: cursor.point, volume: loaded.volume) else {
            return (("—", "outside the map", false), [])
        }
        let listing = Self.hailColumnListing(column, distance: distance, inputs: frame.inputs)
        func pct(_ v: Float) -> String { String(format: "%.0f", v * 100) }
        switch p.product {
        case .poh:
            guard let poh = column.probabilityOfHail?.first, poh.isFinite else { return (("—", "no POH here (outside coverage)", false), listing) }
            var context: [String] = []
            if let lo = column.pohLow?.first, let hi = column.pohHigh?.first, lo.isFinite, hi.isFinite { context.append(pct(lo) + "–" + pct(hi) + " %") }
            if let r = column.pohReliability?.first, r.isFinite { context.append(String(format: "reliability %.2f", r)) }
            if let h45 = column.echoTop(threshold: 45)?.interpolated.first, h45.isFinite { context.append(String(format: "H45 %.2f km", h45 / 1000)) }
            if let h0 = column.freezingLevels?.first, h0.isFinite { context.append(String(format: "H0 %.2f km", h0 / 1000)) }
            return ((pct(poh) + " %", context.joined(separator: " · "), poh > 0), listing)
        case .mesh:
            guard let hail = column.hail, let mesh = hail.mesh.first, mesh.isFinite else {
                return (("—", column.hail == nil ? "no −20 °C level" : "no MESH here (fewer than two tilts, or outside coverage)", false), listing)
            }
            var context = [Self.meshRange(hail, 0) + " mm"]
            if let r = hail.meshReliability.first, r.isFinite { context.append(String(format: "reliability %.2f", r)) }
            if let posh = hail.posh.first, posh.isFinite { context.append("POSH " + pct(posh) + " %") }
            return ((String(format: "%.0f mm", mesh), context.joined(separator: " · "), mesh >= 1), listing)
        }
    }

    /// "25–open": the MESH values the beams allow at point `p` (mm).
    static func meshRange(_ hail: ColumnProducts.HailIndices, _ p: Int) -> String {
        let lo = SevereHail.mesh(shi: Double(hail.shiLow[p]))
        let hi = hail.shiHigh[p].isInfinite ? "open" : String(format: "%.0f", SevereHail.mesh(shi: Double(hail.shiHigh[p])))
        return String(format: "%.0f–", lo) + hi
    }

    /// Every hail number of one column (a one-point `ColumnProducts.Result`), for the probe panel and `--cursor`.
    static func hailColumnListing(_ c: ColumnProducts.Result, distance: Double, inputs: HailMapInputs) -> [String] {
        func km(_ v: Float) -> String { String(format: "%.2f km", v / 1000) }
        func pct(_ v: Float) -> String { String(format: "%.0f %%", v * 100) }
        var lines = [String(format: "Hail column (1 km grid point %.0f km from the radar, %@)", distance / 1000, inputs.quantity.name)]
        if let poh = c.probabilityOfHail?.first, poh.isFinite {
            var s = "POH  " + pct(poh)
            if let lo = c.pohLow?.first, let hi = c.pohHigh?.first, lo.isFinite, hi.isFinite {
                s += String(format: " (beams allow %.0f–%.0f)", lo * 100, hi * 100)
            }
            if let r = c.pohReliability?.first, r.isFinite { s += String(format: " · reliability %.2f", r) + (r < 0.5 ? " (dimmed)" : "") }
            lines.append(s)
        } else {
            lines.append("POH  — (outside coverage or no freezing level here)")
        }
        if let e = c.echoTop(threshold: 45), let h = e.interpolated.first {
            var s = h.isFinite ? "H45  " + km(h) : "H45  — (no 45 dBZ echo)"
            if let lo = e.bracketLow.first, let hi = e.bracketHigh.first, lo.isFinite || hi.isFinite, !lo.isNaN, !hi.isNaN {
                s += " (beams allow " + (lo.isFinite ? String(format: "%.2f", lo / 1000) : "below") + "–"
                    + (hi.isFinite ? String(format: "%.2f km", hi / 1000) : "open") + ")"
            }
            if let x = e.extrapolated.first, x.isFinite { s += String(format: "; open top, FMI extrapolation %.2f km", x / 1000) }
            lines.append(s)
        }
        if let h0 = c.freezingLevels?.first, h0.isFinite {
            lines.append("H0   " + km(h0) + " (" + ([inputs.freezingLabel].compactMap { $0 } + (inputs.freezingField != nil ? ["per column"] : []))
                .joined(separator: ", ") + ")")
        }
        guard let h = c.hail else {
            lines.append("MESH — needs the −20 °C level")
            return lines
        }
        if let mesh = h.mesh.first, mesh.isFinite {
            var s = String(format: "MESH %.0f mm (beams allow %@ mm)", mesh, meshRange(h, 0))
            if let r = h.meshReliability.first, r.isFinite { s += String(format: " · reliability %.2f", r) + (r < 0.5 ? " (dimmed)" : "") }
            lines.append(s)
            if let posh = h.posh.first, posh.isFinite { lines.append("POSH " + pct(posh) + String(format: " · SHI %.0f J/m/s", h.shi[0])) }
        } else {
            lines.append("MESH — (fewer than two tilts measured, or outside coverage)")
        }
        if let m20 = h.minus20Levels.first, m20.isFinite {
            var s = "H−20 " + km(m20)
            if let z = h.reflectivityAtMinus20.first { s += z.isNaN ? " · Z there not measured" : (z.isFinite ? String(format: " · Z there %.0f dBZ", z) : " · no echo there") }
            if let t = h.top50AboveMinus20.first, t.isFinite { s += String(format: " · H50 − H−20 %+.1f km", t / 1000) }
            lines.append(s)
        }
        let phrases = HailSampling(rawValue: h.sampling.first ?? 0).phrases
        if !phrases.isEmpty { lines.append("Sampling: " + phrases.joined(separator: "; ")) }
        lines.append("MESH, POSH: Witt et al. (1998), " + hailCalibration)
        return lines
    }

    // MARK: Credit

    /// The levels the shown hail maps used, for the credit line of the window and exported images ("POH: 0 °C …").
    var hailCredits: [String] {
        var out: [String] = []
        for i in hailViewports {
            guard case .hail(let p) = viewports[i].content, let loaded = loaded(i) else { continue }
            for text in hailCredits(key: loaded.key, volume: loaded.volume, product: p.product) where !out.contains(text) { out.append(text) }
        }
        return out
    }

    /// "MESH: 0/−20 °C 2.98/6.06 km (ERA5 0.25° 14:55Z, per column) · US S-band calibration", and ERA5's licence notice
    /// when the levels are ERA5's and the isotherm overlay does not credit it already.
    func hailCredits(key: String, volume: RadarVolume, product: HailProduct) -> [String] {
        guard let inputs = hailInputs(key: key, volume: volume), inputs.freezingLevel != nil else { return [] }
        var out = [product.title + ": " + Self.hailSourceNote(inputs, product: product)]
        let model = inputs.freezingOrigin == .model || (product == .mesh && inputs.minus20Label != nil && inputs.freezingOrigin != .sounding)
        if model, environmentCredits.isEmpty, let data = environmentCase?.data, data.sourceID == ERA5Source.sourceID {
            // Two parts, so a narrow image's credit line breaks between them.
            out += Self.environmentCredit(data).replacingOccurrences(of: "Isotherms: ", with: "Hail map levels: ")
                .components(separatedBy: "; ")
        }
        return out
    }
}
