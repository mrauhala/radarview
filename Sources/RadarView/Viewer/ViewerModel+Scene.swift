import CoreGraphics
import Foundation
import RadarModel
import RadarRender

/// One line of the probe panel's per-viewport summary.
struct ProbeLine {
    var letter: String
    var quantity: String
    var value: String
    var context: String
    var isSource: Bool
    var hasValue: Bool
}

/// What the probe panel shows: the cursor, a line per viewport (with several), and the full gate listing.
struct ProbeReport {
    var cursor: Cursor4D
    var pinned: Bool
    var lines: [ProbeLine]
    var sample: GateSample?
    var sampleLetter: String?
    /// A hail map's column under the cursor, every number of it (`ViewerModel.hailColumnListing`), and its viewport.
    var column: [String] = []
    var columnLetter: String? = nil
    /// The surface station under the cursor (`ViewerModel.stationProbeLines`), and its viewport.
    var station: [String] = []
    var stationLetter: String? = nil
    /// PPI viewports showing values in the same unit at the cursor (two sweeps or two moments compared): each one's
    /// value minus the first one's ("B − A  +3.2 m/s · VRADDH 1.5° − 0.5° · beam centres 2.10 and 0.81 km ASL").
    var differences: [String] = []
}

extension ViewerModel {
    /// The shorter forms of a view's title detail, longest first (the renderer takes the first that fits beside the
    /// title and the pills): the data time with the velocity colour range and the low-confidence dimming (they say how
    /// to read the colours), then with the dimming note alone (the colour bar still shows the range), then the time.
    static func titleDetailForms(time t: Date, colourNote: String?, dimmed: Bool) -> [String] {
        let dim = dimmed ? lowConfidenceNote : nil
        var notes: [String] = []
        for kept in [[colourNote, dim], [dim]] {
            let text = kept.compactMap { $0 }.joined(separator: " · ")
            if !text.isEmpty, !notes.contains(text) { notes.append(text) }
        }
        return notes.flatMap { [Presentation.utcStamp(t) + " · " + $0, Presentation.utcCompactStamp(t) + " · " + $0] }
            + [Presentation.utcStamp(t), Presentation.utcCompactStamp(t)]
    }
}

extension ViewerModel {
    /// Colours of localizer traces, by source viewport.
    static let localizerColors: [RGBA8] = [
        RGBA8(hex: 0x7fd4ff, alpha: 235), RGBA8(hex: 0xffb86b, alpha: 235),
        RGBA8(hex: 0xb8f28a, alpha: 235), RGBA8(hex: 0xf28ad8, alpha: 235),
    ]

    // MARK: Derived state

    /// Recomputes what every viewport shows (layer, scale, title, badge, message).
    func rebuildDerived(now: Date = Date()) {
        scheduleHailMaps()
        scheduleRotationTracks()
        derived = viewports.indices.map { makeDerived($0, now: now) }
        // 3D views whose data-driven defaults changed with the data (composites need their derived layer first).
        for i in refresh3DDefaults() { derived[i] = makeDerived(i, now: now) }
    }

    /// Only viewport `i` (its content changed, e.g. while a section is dragged).
    func rebuildDerived(_ i: Int) {
        guard derived.indices.contains(i), viewports.indices.contains(i) else { return rebuildDerived() }
        if viewports[i].content.kind == .hail { scheduleHailMaps() }
        if viewports[i].content.kind == .rotationTrack { scheduleRotationTracks() }
        derived[i] = makeDerived(i, now: Date())
        for j in refresh3DDefaults() { derived[j] = makeDerived(j, now: Date()) }
    }

    /// Timer: titles and age badges as time passes.
    func refreshTitles() {
        let now = Date()
        var changed = false
        for i in viewports.indices {
            let d = makeDerived(i, now: now)
            if d.title != derived[safe: i]?.title || d.detail != derived[safe: i]?.detail || d.badge != derived[safe: i]?.badge {
                derived[i] = d
                changed = true
            }
        }
        if changed { notify([.scene, .info]) }
    }

    private func makeDerived(_ i: Int, now: Date) -> ViewportDerived {
        var d = ViewportDerived()
        let state = viewports[i]
        let prefix = viewports.count > 1 ? viewportLetter(i) + "  " : ""
        let what = Presentation.contentTitle(state.content, quantity: state.quantity)
        guard let loaded = loaded(i) else {
            d.title = prefix + what
            return d
        }
        let volume = loaded.volume
        let site = Presentation.siteLabel(volume)
        if case .rotationTrack(let p) = state.content {
            // From the analysis' shear whatever the viewport's quantity (the reflectivity mask reads DBZH itself).
            d = makeRotationTrackDerived(i, d, loaded: loaded, parameters: p, prefix: prefix)
            d.badge = Presentation.recentAgeBadge(from: volume.nominalTime, now: now)
            return d
        }
        if state.content.kind == .hodograph {
            // A chart of the volume's wind profile (`hodographChart`): no quantity, no colour scale.
            d.title = prefix + [site, what].joined(separator: " · ")
            d.detail = Presentation.utcStamp(volume.nominalTime)
            d.dataTime = volume.nominalTime
            d.badge = Presentation.recentAgeBadge(from: volume.nominalTime, now: now)
            return d
        }
        guard let quantity = state.quantity else {
            d.title = prefix + [site, state.quantities.first?.name ?? "", what].joined(separator: " · ")
            d.message = pendingDerivedMessage(i) ?? "\(Presentation.chainDescription(state.quantities)) not in this volume"
            d.dataTime = volume.nominalTime
            d.badge = Presentation.recentAgeBadge(from: volume.nominalTime, now: now)
            return d
        }
        let scaleSweep = state.sweepIndex ?? volume.sweepIndices(with: quantity).first ?? 0
        // While a loop plays or renders, the frames share one adaptive velocity range.
        let loopLimit = QuantityFamily(quantity) == .velocity ? loopVelocityLimit(i) : nil
        let base = Presentation.scale(for: quantity, in: loaded.gpu, sweepIndex: scaleSweep, palettes: palettes,
                                      adaptiveVelocity: analysis.settings.adaptiveVelocityRange, loopLimit: loopLimit)
        var scale = base
        if let range = rangeOverrides[ScaleGroup(quantity)], WindowLevel.isAdjustable(base) {
            scale = base.withRange(range)
        } else if case .volume3D(let p) = state.content, let range = p.transferPreset(for: quantity).range,
                  QuantityFamily(quantity) == .reflectivity, WindowLevel.isAdjustable(base) {
            // A 3D preset with its own colour range (Winter / shallow: Snow), chosen from the data or pinned.
            scale = base.withRange(range)
        }
        d.scale = scale
        d.defaultScale = base
        if case .hail(let p) = state.content {
            d = makeHailDerived(i, d, loaded: loaded, product: p.product, prefix: prefix)
            d.badge = Presentation.recentAgeBadge(from: volume.nominalTime, now: now)
            return d
        }
        if state.composite {
            return makeCompositeDerived(i, d, loaded: loaded, quantity: quantity, scale: scale, prefix: prefix, now: now)
        }
        switch state.content {
        case .ppi:
            guard let s = state.sweepIndex, loaded.gpu.sweeps[safe: s]?.planes[quantity] != nil else {
                d.title = prefix + [site, quantity.name].joined(separator: " · ")
                d.message = "No PPI sweep carries \(quantity.name)"
                d.dataTime = volume.nominalTime
                d.badge = Presentation.recentAgeBadge(from: volume.nominalTime, now: now)
                return d
            }
            d.layer = PPILayer(volume: loaded.gpu, sweepIndex: s, quantity: quantity, scale: scale, smoothing: smoothing,
                               dim: lowConfidenceDim(quantity))
            let text = Presentation.title(volume: volume, sweepIndex: s, quantity: quantity)
            let analysed = analysisTags(key: loaded.key, volume: volume, sweepIndex: s, quantity: quantity)
            let range = Presentation.velocityRangeNote(quantity, sweep: volume.sweeps[safe: s], scale: scale,
                                                       overridden: rangeOverrides[ScaleGroup(quantity)] != nil,
                                                       adaptive: analysis.settings.adaptiveVelocityRange, loop: loopLimit != nil)
            // Shear: the kernel's size at the view centre's range, in the title (also the caption's and the results').
            let kernel = Self.shearKernelNote(quantity, volume: volume, sweepIndex: s, at: state.camera?.centre, kernel: shearKernel(loaded.key))
            d.title = prefix + text.title + (kernel.map { " · " + $0 } ?? "")
            d.colourNote = range
            d.detail = ([text.detail] + analysed.detail + [range].compactMap { $0 }).filter { !$0.isEmpty }.joined(separator: " · ")
            d.tags = analysed.tags
            d.lowConfidenceDimmed = dimsLowConfidence(quantity, volume: volume, sweepIndex: s)
            d.dataTime = volume.sweeps[s].startTime ?? volume.nominalTime
        default:
            // Echo top and VIL have their own scales (km, kg/m²), not the quantity's.
            switch state.content {
            case .echoTop(let p):
                scale = p.output == .uncertainty ? VolumeColorScales.echoTopUncertainty : VolumeColorScales.echoTop
                d.scale = scale
                d.defaultScale = scale
            case .vil:
                scale = VolumeColorScales.vil
                d.scale = scale
                d.defaultScale = scale
            default: break
            }
            // Echo top and VIL are reflectivity products: nothing to dim.
            let dims = state.content.kind != .echoTop && state.content.kind != .vil
                && dimsLowConfidence(quantity, volume: volume)
            d.volumeLayer = VolumeLayer(volume: loaded.gpu, quantity: quantity, scale: scale, smoothing: smoothing,
                                        dim: dims ? lowConfidenceDim(quantity) : nil)
            var dimmedNote = dims
            d.title = prefix + [site, quantity.name, what].joined(separator: " · ")
            if case .volume3D(let p) = state.content {
                d.title = prefix + [site, quantity.name, title3D(p, quantity: quantity, exaggeration: geometry3D(i)?.exaggeration)]
                    .joined(separator: " · ")
                // While a loop plays, the next time steps' bricks are prepared after each frame.
                let line = timeline
                if isPlaying, let index = line.firstIndex(where: { $0.key == loaded.key }) {
                    let loop = Array(loopIndices)
                    if let k = loop.firstIndex(of: index), loop.count > 1 {
                        d.volumeLayer?.upcoming = (1...min(2, loop.count - 1)).map { line[loop[(k + $0) % loop.count]].gpu }
                    }
                }
                if QuantityFamily(quantity) != .reflectivity, p.transferPreset(for: quantity).echoMask != nil,
                   let mq = [Quantity.dbzh, Quantity("DBZHC"), .th].first(where: { loaded.volume.quantities.contains($0) }) {
                    d.maskLayer = VolumeLayer(volume: loaded.gpu, quantity: mq, scale: ColorScales.reflectivity)
                }
                if case .quantity(let chosen) = p.fusion, case let fq = effectiveFusion(chosen, available: loaded.volume.quantities),
                   loaded.volume.quantities.contains(fq) {
                    // The colouring samples the high-Nyquist sweeps for velocity (see Volume3DContentEncoder), so
                    // its scale spans their Nyquist interval.
                    let carrying = volume.sweepIndices(with: fq)
                    let fs = carrying.max { (volume.sweeps[$0].nyquistVelocity ?? 0) < (volume.sweeps[$1].nyquistVelocity ?? 0) }
                        ?? carrying.first ?? 0
                    var fscale = Presentation.scale(for: fq, in: loaded.gpu, sweepIndex: fs, palettes: palettes)
                    if let range = rangeOverrides[ScaleGroup(fq)], WindowLevel.isAdjustable(fscale) {
                        fscale = fscale.withRange(range)
                    } else if QuantityFamily(fq) == .velocity, WindowLevel.isAdjustable(fscale), fscale.range.upperBound > 32 {
                        // Storm-scale contrast on the surfaces: ±32 m/s unless the user set a range.
                        fscale = fscale.withRange(-32...32)
                    }
                    let fusionDims = p.mode == .isosurface && dimsLowConfidence(fq, volume: volume)
                    d.fusionLayer = VolumeLayer(volume: loaded.gpu, quantity: fq, scale: fscale,
                                                dim: fusionDims ? lowConfidenceDim(fq) : nil)
                    dimmedNote = dimmedNote || fusionDims
                }
            }
            d.detail = Presentation.utcStamp(volume.nominalTime) + (dimmedNote ? " · " + Self.lowConfidenceNote : "")
            d.lowConfidenceDimmed = dimmedNote
            d.tags = analysisTags(key: loaded.key, volume: volume, sweepIndex: nil, quantity: quantity).tags
            d.dataTime = volume.nominalTime
            let selection = state.content.kind == .volume3D ? SweepSelection.all : state.content.sweepSelection
            if context.volumeSamplers.sampler(loaded.gpu, quantity: quantity, selection: selection) == nil {
                d.message = Self.noVolumeSweepsMessage(volume, quantity: quantity, selection: selection)
            }
        }
        d.badge = d.dataTime.flatMap { Presentation.recentAgeBadge(from: $0, now: now) }
        // MARK: Live (M4)
        LiveAnnotations.decorate(&d, loaded: loaded, sweepIndex: state.sweepIndex, content: state.content,
                                 quantity: state.quantity, now: now)
        return d
    }

    /// Why a view across sweeps (section, CAPPI, MAX, echo top, VIL, 3D) has nothing to draw: no sweep carries the
    /// quantity, or those that do are left out — terrain-following (the elevation varies by azimuth, so no cone
    /// describes them), vertically pointing, or outside the chosen sweep set.
    static func noVolumeSweepsMessage(_ volume: RadarVolume, quantity: Quantity, selection: SweepSelection) -> String {
        let carrying = volume.sweepIndices(with: quantity)
        guard !carrying.isEmpty else { return "No sweeps carry \(quantity.name)" }
        let terrain = carrying.filter { volume.sweeps[$0].isTerrainFollowing }
        let birdbath = carrying.filter { abs(volume.sweeps[$0].elevation) >= VolumeSweepTable.maxElevation }
        if terrain.count + birdbath.count >= carrying.count {
            var why: [String] = []
            if !terrain.isEmpty {
                why.append(terrain.count == 1 ? "its sweep is terrain-following (the elevation varies by azimuth)"
                           : "its \(terrain.count) sweeps are terrain-following (the elevation varies by azimuth)")
            }
            if !birdbath.isEmpty { why.append("vertically pointing sweeps are left out") }
            return "\(quantity.name) cannot be shown across sweeps: " + why.joined(separator: "; ") + " — see it in a PPI"
        }
        return selection == .all ? "No usable sweeps carry \(quantity.name)"
            : "No \(selection.title) sweeps carry \(quantity.name) (G: sweep set)"
    }

    /// A composite viewport: every visible radar's volume nearest its time, combined natively (see CompositeLayer).
    private func makeCompositeDerived(_ i: Int, _ base: ViewportDerived, loaded: LoadedVolume, quantity: Quantity, scale: ColorScale,
                                      prefix: String, now: Date) -> ViewportDerived {
        var d = base
        let content = viewports[i].content
        var valueScale = scale
        switch content {
        case .echoTop(let p): valueScale = p.output == .uncertainty ? VolumeColorScales.echoTopUncertainty : VolumeColorScales.echoTop
        case .vil: valueScale = VolumeColorScales.vil
        default: break
        }
        // 3D shows values (provenance: the probe).
        let diagnostic: CompositeDiagnostic? = content.kind == .volume3D ? .value : nil
        d.dataTime = loaded.time
        d.badge = Presentation.recentAgeBadge(from: loaded.time, now: now)
        let what = content.kind == .ppi ? "lowest sweep" : Presentation.contentTitle(content, quantity: quantity)
        guard let (layer, excluded) = compositeLayer(i, quantity: quantity, valueScale: valueScale, diagnostic: diagnostic) else {
            d.title = prefix + ["Composite", quantity.name, what].joined(separator: " · ")
            d.message = "No radar has \(quantity.name) within ±\(Int(compositeSettings.tolerance / 60)) min"
            return d
        }
        d.composite = layer
        d.scale = layer.scale
        d.defaultScale = layer.diagnostic == .value ? valueScale : layer.scale
        let text = compositeTitle(layer, excluded: excluded, quantity: quantity, pointProduct: content.kind != .echoTop && content.kind != .vil)
        var parts = [text.name, quantity.name]
        if case .volume3D(let p) = content {
            parts.append(title3D(p, quantity: quantity, exaggeration: geometry3D(i)?.exaggeration))
        } else {
            parts.append(what)
        }
        parts.append(text.method)
        if layer.diagnostic != .value {
            var shown = layer.diagnostic.title
            if case .difference(let a, let b) = layer.diagnostic { shown += " \(radars[safe: a]?.id ?? "?") − \(radars[safe: b]?.id ?? "?")" }
            parts.append(shown)
        }
        d.title = prefix + parts.joined(separator: " · ")
        d.detail = Presentation.utcStamp(loaded.time) + " · " + text.offsets + (layer.dim != nil ? " · " + Self.lowConfidenceNote : "")
        d.lowConfidenceDimmed = layer.dim != nil
        if content.kind != .volume3D, content.kind != .ppi,
           context.compositeSamplers.sampler(layer, selection: content.sweepSelection, context: context) == nil {
            d.message = "No \(content.sweepSelection.title) sweeps carry \(quantity.name)"
        }
        return d
    }

    // MARK: Scene

    /// Viewport `i` as the renderer draws it (without the other viewports' localizers).
    func viewport(_ i: Int) -> Viewport {
        let state = viewports[i]
        let d = derived[safe: i] ?? ViewportDerived()
        var overlays = OverlayOptions()
        let plan = state.content.isPlanView
        overlays.basemap = plan
        overlays.placeLabels = plan
        overlays.rangeRings = showRings && plan
        overlays.spokes = showSpokes && plan
        overlays.siteMarker = plan
        overlays.colorBar = d.scale != nil
        let camera = state.camera ?? Camera(centre: GeoPoint(latitude: 60, longitude: 25), metresPerPixel: 500)
        var viewport = Viewport(rect: rect(i), camera: camera, content: state.content,
                                layers: d.layer.map { [$0] } ?? [], volumeLayers: [d.volumeLayer, d.fusionLayer, d.maskLayer].compactMap { $0 },
                                overlays: overlays, title: d.title, titleDetail: d.detail, badge: d.badge,
                                message: d.message, isFocused: i == focused)
        // Shorter forms of the detail for a narrow strip: the data time alone, then compact (the date of older data
        // stays; the renderer drops tags or shortens the title before it drops the last form).
        if let t = d.dataTime {
            // Short notes of a product view (the hail map's levels) come after the forms that keep the colour and
            // dimming notes and before the bare time.
            var forms = Self.titleDetailForms(time: t, colourNote: d.colourNote, dimmed: d.lowConfidenceDimmed)
            let short = d.colourNoteShort.map { Presentation.utcCompactStamp(t) + " · " + $0 }
            forms.insert(contentsOf: short, at: max(0, forms.count - 2))
            viewport.titleDetailAlternatives = forms.filter { $0 != d.detail }
        }
        if let loupe, loupe.viewport == i { viewport.loupe = loupe.loupe }
        if state.content.kind == .volume3D, d.message == nil { viewport.hint = empty3DHint(i) }
        viewport.tags = d.tags
        viewport.annotations = analysisAnnotations(i)
        viewport.composite = d.composite
        viewport.productGrids = d.productGrids
        viewport.chart = hodographChart(i)
        if plan, compositeSettings.dualDoppler { viewport.annotations += dualDopplerAnnotations() }
        // MARK: MCP (M7) — the caller's annotations and the place-label switch (density itself is the renderer's).
        if plan {
            viewport.annotations += userMapAnnotations
            if placeLabels == .off { viewport.overlays.placeLabels = false }
            viewport.overlays.placeLabelDensity = placeLabels == .dense ? .dense : .normal
            viewport.lightning = lightningLayer(i)
            viewport.stations = stationLayer(i, map: viewport.mapRect, camera: viewport.camera)
            viewport.annotations += stationFrontAnnotations(i)
        }
        return viewport
    }

    /// The scene of the current state. Rebuilt on change, not per frame.
    func makeScene() -> Scene {
        guard !volumes.isEmpty, drawableSize.x >= 1, drawableSize.y >= 1 else { return Scene() }
        var result = viewports.indices.map { viewport($0) }
        if result.count > 1 {
            let traces = viewports.indices.map { localizers(from: $0) }
            for i in result.indices {
                result[i].localizers = traces.enumerated().filter { $0.offset != i }.flatMap(\.element)
                    .filter { $0.isDrawn(in: result[i].content.kind) }
            }
        }
        // Environment isotherms (0/−10/−20 °C) in sections (sloping where the model's grid was fetched) and 3D.
        if environment.preferences.isotherms {
            for i in result.indices {
                result[i].localizers += isothermLocalizers(i)
                result[i].isotherms = sectionIsotherms(i)
            }
        }
        var cursor: SceneCursor?
        if let pinned {
            cursor = SceneCursor(cursor: pinned.cursor, pinned: true, sourceViewport: pinned.viewport)
        } else if let hover {
            cursor = SceneCursor(cursor: hover.cursor, pinned: false, sourceViewport: hover.viewport)
        }
        return Scene(viewports: result, cursor: cursor, dividers: layout.dividers(in: bounds, gap: dividerWidth), motion: motion)
    }

    /// The traces of viewport `j`'s plane for the others.
    func localizers(from j: Int) -> [Localizer] {
        let state = viewports[j]
        let site = loaded(j)?.volume.site
        // A terrain-following sweep has no single beam cone: no reference line for it in the sections.
        let elevation = derived[safe: j]?.layer?.sweep.flatMap { $0.isTerrainFollowing ? nil : $0.elevation }
        let letter = viewportLetter(j)
        let color = Self.localizerColors[j % Self.localizerColors.count]
        var traces = state.content.localizerTraces(site: site, elevation: elevation)
        if state.content.kind == .volume3D {
            let outline = regionOutline(j)
            if outline.count >= 2 { traces.append(.regionOutline(outline)) }
        }
        return traces.map { trace in
            let label: String
            switch trace {
            case .sweepCone(_, let e): label = "\(letter) \(Presentation.elevation(e))"
            case .height(let h): label = "\(letter) " + String(format: "%.1f km", h / 1000)
            case .groundTrack: label = "\(letter)"
            case .slabEdge: label = ""
            case .regionOutline: label = "\(letter) 3D"
            }
            return Localizer(trace: trace, color: color, label: label, sourceViewport: j)
        }
    }

    // MARK: Probe

    /// The probe at the pinned cursor or the cursor under the pointer.
    func probe() -> ProbeReport? {
        guard let (cursor, source) = pinned ?? hover else { return nil }
        let several = viewports.count > 1
        var lines: [ProbeLine] = []
        var samples: [Int: GateSample] = [:]
        var numbers: [(viewport: Int, value: GateValue, sample: GateSample, layer: PPILayer)] = []
        var column: (letter: Int, lines: [String])?
        // A hodograph has no value at a point.
        for i in viewports.indices where viewports[i].content.kind != .hodograph {
            let letter = viewportLetter(i)
            let d = derived[safe: i] ?? ViewportDerived()
            if case .rotationTrack(let p) = viewports[i].content, !viewports[i].composite, let probe = rotationProbe(i, cursor: cursor) {
                lines.append(ProbeLine(letter: several ? letter : "", quantity: "ASHR " + p.layer.title, value: probe.line.value,
                                       context: probe.line.context, isSource: i == source && several, hasValue: probe.line.hasValue))
                if !probe.listing.isEmpty, column == nil || i == source { column = (i, probe.listing) }
            } else if case .hail(let p) = viewports[i].content, !viewports[i].composite, let probe = hailProbe(i, cursor: cursor) {
                lines.append(ProbeLine(letter: several ? letter : "", quantity: p.product.title, value: probe.line.value,
                                       context: probe.line.context, isSource: i == source && several, hasValue: probe.line.hasValue))
                // The column listing of the source view, else the first hail view.
                if !probe.listing.isEmpty, column == nil || i == source { column = (i, probe.listing) }
            } else if d.composite != nil, let line = compositeProbe(i, cursor: cursor) {
                lines.append(ProbeLine(letter: several ? letter : "", quantity: d.composite?.quantity?.name ?? "",
                                       value: line.value, context: line.context, isSource: i == source && several,
                                       hasValue: line.hasValue))
            } else if d.volumeLayer != nil, let line = volumeProbe(i, cursor: cursor) {
                lines.append(ProbeLine(letter: several ? letter : "", quantity: d.volumeLayer?.quantity.name ?? "",
                                       value: line.value, context: line.context, isSource: i == source && several,
                                       hasValue: line.hasValue))
            } else if let layer = d.layer, let gpuSweep = layer.volume.sweeps[safe: layer.sweepIndex],
               let sample = PolarSampler.sample(volume: layer.volume.volume, sweepIndex: layer.sweepIndex, lut: gpuSweep.lut,
                                                at: cursor.point, primary: layer.quantity) {
                samples[i] = sample
                guard several else { continue }
                let value = sample.values.first { $0.quantity == layer.quantity }
                if let value, value.state == .value, value.value != nil { numbers.append((i, value, sample, layer)) }
                let elevation = layer.sweep.map { Presentation.elevation($0.elevation) } ?? ""
                // The dealias grade too: a narrow viewport's title strip drops its pill first.
                let grade = d.tags.first { $0.text.hasPrefix("dealias ") }
                    .map { " · " + ($0.text.components(separatedBy: " · ").first ?? $0.text) } ?? ""
                lines.append(ProbeLine(letter: letter, quantity: layer.quantity.name,
                                       value: value.map(Presentation.gateText) ?? Presentation.stateText(sample.state),
                                       context: elevation + grade, isSource: i == source, hasValue: value?.state == .value))
            } else if several {
                let name = viewports[i].quantity?.name ?? viewports[i].quantities.first?.name ?? ""
                let pending = viewports[i].content.kind == .ppi ? (d.message ?? "—") : "view pending"
                lines.append(ProbeLine(letter: letter, quantity: name, value: "—",
                                       context: Presentation.contentTitle(viewports[i].content) + " · " + pending,
                                       isSource: i == source, hasValue: false))
            }
        }
        let order = [source, focused] + Array(viewports.indices)
        let chosen = order.first { samples[$0] != nil }
        var report = ProbeReport(cursor: cursor, pinned: pinned != nil, lines: lines, sample: chosen.flatMap { samples[$0] },
                                 sampleLetter: several ? chosen.map(viewportLetter) : nil, column: column?.lines ?? [],
                                 columnLetter: several ? column.map { viewportLetter($0.letter) } : nil)
        if let (plot, i) = stationUnderCursor() {
            report.station = stationProbeLines(plot)
            report.stationLetter = several ? viewportLetter(i) : nil
        }
        report.differences = probeDifferences(numbers)
        return report
    }

    /// Differences between PPI viewports' values at the cursor, each against the first with a value in the same unit:
    /// two sweeps (elevations) or two moments of one radar compared side by side. Categories (hydrometeor classes,
    /// fold numbers) have none. The beams' heights, and the times when they differ, say what is being compared
    /// (`GateDifference`, which the MCP `probe` tool uses too).
    func probeDifferences(_ numbers: [(viewport: Int, value: GateValue, sample: GateSample, layer: PPILayer)]) -> [String] {
        func side(_ n: (viewport: Int, value: GateValue, sample: GateSample, layer: PPILayer)) -> GateDifference.Side {
            // Each sweep's own time (a volume's sweeps are minutes apart; unlinked viewports may show other volumes).
            GateDifference.Side(quantity: n.value.quantity, state: n.value.state, value: n.value.value,
                                elevation: n.layer.sweep?.elevation, beamCentre: n.sample.beamCentreHeight,
                                beamBottom: n.sample.beamBottomHeight, beamTop: n.sample.beamTopHeight,
                                time: n.layer.sweep?.startTime ?? n.layer.volume.volume.nominalTime,
                                site: n.layer.volume.volume.site.id)
        }
        guard let first = numbers.first, GateDifference.units(first.value.quantity) != nil else { return [] }
        return numbers.dropFirst().compactMap { other in
            GateDifference(a: side(first), b: side(other)).parts.map {
                "\(viewportLetter(other.viewport)) − \(viewportLetter(first.viewport))  " + $0.joined(separator: " · ")
            }
        }
    }

    /// Sweeps of the focused viewport's volume for Data ▸ Elevation: PPI sweeps of its quantity and the
    /// birdbath scans (listed, not drawn).
    func elevationEntries() -> [(sweep: Int, title: String, isBirdbath: Bool, isCurrent: Bool)] {
        guard let volume = current?.volume else { return [] }
        let order = elevationOrder(focused)
        let shown = viewports[safe: focused]?.sweepIndex
        // NEXRAD: the steps, plus the split cuts and SAILS/MRLE repeats they stand for (selectable, labelled).
        let listed = SweepMatching.isNEXRAD(volume)
            ? viewports[safe: focused]?.quantity.map { SweepMatching.allPPISweeps(volume, quantity: $0) } ?? order : order
        var n = 0
        var entries = listed.map { s in
            let sweep = volume.sweeps[s]
            let step = order.contains(s)
            if step { n += 1 }
            var title = (step ? "\(n)" : "  ") + "   \(Presentation.elevation(sweep.elevation))   \(Presentation.gate(sweep.rangeStep)) gates"
            if listed != order { title += "   \(Presentation.kilometres(sweep.maxRange)) km" }
            if let ni = sweep.nyquistVelocity { title += String(format: " · NI %.1f m/s", ni) }
            if let label = Presentation.supplementalLabel(sweep) { title += " · " + label }
            if listed != order, let start = sweep.startTime { title += " · " + Presentation.utcTime(start) }
            return (sweep: s, title: title, isBirdbath: false, isCurrent: s == shown)
        }
        for s in SweepMatching.birdbathSweeps(volume) {
            let sweep = volume.sweeps[s]
            entries.append((sweep: s, title: "\(Presentation.elevation(sweep.elevation)) birdbath scan (not a PPI)",
                            isBirdbath: true, isCurrent: false))
        }
        return entries
    }
}
