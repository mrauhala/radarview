import Foundation
import RadarCore
import RadarModel
import RadarRender

/// One row of the cell table.
struct CellRow: Equatable {
    var trackID: Int
    /// Position in the severity order (1 = most severe).
    var rank = 0
    var cellIndex: Int
    var score: Double
    var maxReflectivity: Double
    /// m MSL.
    var maxHeight: Double
    var echoTop45: Double?
    var echoTop45Open: Bool
    var vil: Double
    var vilDensity: Double
    var probabilityOfHail: Double?
    /// 1 − the spread of the POH values the beams allow (`StormCell.pohReliability`).
    var pohReliability: Double? = nil
    /// Witt et al. (1998) MESH (mm) and the range the beams allow (upper +∞: open, a lower bound).
    var mesh: Double? = nil
    var meshRange: ClosedRange<Double>? = nil
    /// FMI's hail index (`StormCell.hhi`) and the range the beams allow.
    var hhi: Double? = nil
    var hhiRange: ClosedRange<Double>? = nil
    /// FMI's THI there (`StormCell.thi`), the 0 °C height it used, and FMI's open-top estimate (`StormCell.openTop45`).
    var thi: Double? = nil
    var thiRange: ClosedRange<Double>? = nil
    var hhiFreezingLevel: Double? = nil
    var openTop45: OpenTop45Estimate? = nil
    /// Point targets left out of `maxReflectivity` (`StormCell.maxLeftOut`).
    var maxLeftOut: [String] = []
    /// From a couplet measurement on this cell in this volume.
    var rotationalVelocity: Double?
    var motion: WindVector?
    var centroid: GeoPoint
}

/// The selected cell's history for the trend panel.
struct CellTrend {
    var trackID: Int
    var points: [CellTracker.Point]
    var currentTime: Date?
    var likeWithLike: Bool
    /// Elevations of the like-with-like sweep set, empty when off.
    var commonElevations: [Double]
    var threshold: Double
}

extension ViewerModel {
    static let derivedTag = RGBA8(hex: 0x3d6fb8)
    static let warningTag = RGBA8(hex: 0xb8322a)
    static let cautionTag = RGBA8(hex: 0x9a6a12)
    static let noteTag = RGBA8(hex: 0x5a5e68)

    // MARK: Hooks from the model

    /// Volumes were added, replaced or removed: queue their analysis and the cells.
    func volumesChangedForAnalysis() {
        analysis.sync(volumes, priority: current?.key)
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
    }

    /// The derived moments of `key` are in (see `installAnalysed`).
    func analysisInstalled(_ key: String) {
        if analysis.settings.calipers.contains(where: { $0.volumeKey == key }) {
            analysis.remeasureCalipers { k in self.volumes.first { $0.key == k }?.volume }
        }
        // A new freezing-level estimate changes POH.
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        // A rotation track's window holds the radar's earlier volumes too: their shear completes the track.
        guard viewports.contains(where: { $0.volumeKey == key }) || rotationWindowsContain(key) else {
            notify(.info)
            return
        }
        for j in viewports.indices where viewports[j].volumeKey == key { resolve(j, like: currentSweep(j)) }
        rebuildDerived()
        notify([.scene, .info])
    }

    func cellsChanged() {
        notify([.scene, .info])
    }

    func saveAnalysisSettings() {
        if persists { Preferences.analysisSettings = analysis.settings }
    }

    // MARK: Velocity: dealiased by default

    /// A quantity chain as shown: velocity chains put the dealiased VRADDH first (or last, in raw mode).
    /// A fallback chain (the V key's, a protocol's) puts our VRADDH first in dealiased mode and last in raw
    /// mode; a single quantity picked by name is honoured as it is.
    func effectiveChain(_ chain: [Quantity]) -> [Quantity] {
        guard chain.count > 1, chain.contains(.vradh) || chain.contains(.dealiasedVelocity) else { return chain }
        let rest = chain.filter { $0 != .dealiasedVelocity }
        return analysis.settings.dealiased ? [.dealiasedVelocity] + rest : rest + [.dealiasedVelocity]
    }

    /// ⇧V: dealiased ↔ raw velocity in every viewport showing velocity (and the 3D colouring).
    func toggleDealiased() {
        // The focused view decides when it shows velocity (raw picked by name while the mode is dealiased flips to
        // dealiased, not to raw again); otherwise the mode flips.
        switch viewports[safe: focused]?.quantity {
        case .vradh?: analysis.settings.dealiased = true
        case .dealiasedVelocity?: analysis.settings.dealiased = false
        default: analysis.settings.dealiased.toggle()
        }
        saveAnalysisSettings()
        let dealiased = analysis.settings.dealiased
        for i in viewports.indices {
            // A velocity picked by name flips to its counterpart; a chain re-resolves in the new mode.
            if viewports[i].quantities == [.vradh] || viewports[i].quantities == [.dealiasedVelocity] {
                viewports[i].quantities = [dealiased ? .dealiasedVelocity : .vradh]
            } else if !viewports[i].quantities.contains(.vradh) && !viewports[i].quantities.contains(.dealiasedVelocity) {
                continue
            }
            resolve(i, like: currentSweep(i))
        }
        rebuildDerived()
        notify(.all)
        let pending = analysis.pendingCount
        note(analysis.settings.dealiased
             ? "Velocity: dealiased VRADDH" + (pending > 0 ? " (\(pending) volumes still being dealiased)" : "")
             : "Velocity: raw VRADH (as measured, aliased)")
    }

    /// The fusion quantity of a 3D view with the velocity mode applied.
    func effectiveFusion(_ q: Quantity, available: Set<Quantity>) -> Quantity {
        guard q == .vradh || q == .dealiasedVelocity else { return q }
        return HangingProtocol.firstAvailable(effectiveChain([.vradh, .dealiasedVelocity]), in: available) ?? q
    }

    // MARK: Derived quantities

    /// S, ⇧F, ⇧A, ⇧D, ⇧T: a derived quantity in the focused viewport (shown when computed).
    func showDerived(_ name: String) {
        let q = Quantity(name)
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if let volume = loaded(i)?.volume, volume.quantities.contains(q) {
            selectQuantity([q], viewport: i)
        } else if loaded(i) != nil, analysis.analysis(viewports[i].volumeKey) == nil {
            viewports[i].quantities = [q]
            viewports[i].quantity = nil
            rebuildDerived()
            notify(.all)
            note("\(name): computing (\(analysis.pendingCount) volumes queued)")
        } else if q == .stormRelativeVelocity, let message = stormRelativeMessage(i) {
            // Shown in the view as well: the chain keeps SRV so it appears once a motion is set.
            viewports[i].quantities = [q]
            viewports[i].quantity = nil
            rebuildDerived()
            notify(.all)
            note(message)
        } else {
            note("\(name) cannot be derived for this volume (\(Self.derivedNeeds(name)))")
        }
    }

    /// Why viewport `i` has no SRV when the reason is the storm motion (none set, and the VAD mean is missing or
    /// too shallow to stand in), with how to set one; nil otherwise.
    func stormRelativeMessage(_ i: Int) -> String? {
        guard let key = viewports[safe: i]?.volumeKey, let a = analysis.analysis(key), a.motion == nil,
              let volume = loaded(i)?.volume, volume.sweeps.contains(where: { VelocityInput.choose($0) != nil }) else { return nil }
        return "No storm motion for SRV. " + a.motionTitle.replacingOccurrences(of: "none: ", with: "")
    }

    static func derivedNeeds(_ name: String) -> String {
        switch name {
        case "THMDBZH": "needs TH and DBZH"
        case "SRV": "needs velocity and a storm motion"
        default: "needs radial velocity"
        }
    }

    static func isDerived(_ moment: Moment?) -> Bool { moment?.sourceEncoding.dataType == "derived" }

    /// "LLSD 2.4 × 1.5 km at 45 km" ("LLSD fine 2.4 × 1.0 km at 45 km" with the fine kernel): the ground the shear kernel
    /// covers at the view centre's range (the standard one after a 3×3 median), so a weak ASHR over a couplet smaller than
    /// that reads as what it is.
    nonisolated static func shearKernelNote(_ quantity: Quantity, volume: RadarVolume, sweepIndex: Int, at centre: GeoPoint?,
                                            kernel: ShearKernel = .standard) -> String? {
        guard quantity == .azimuthalShear || quantity == .radialShear, volume.sweeps.indices.contains(sweepIndex), let centre else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        let range = max(5000, LatLon(volume.site).distanceAndAzimuth(to: LatLon(latitude: centre.latitude, longitude: centre.longitude)).distance)
        let k = LLSDShear.kernel(range: range, rayWidth: 360 / Double(max(sweep.rayCount, 1)), rangeStep: sweep.rangeStep,
                                 options: kernel.options)
        return String(format: "LLSD %@%.1f × %.1f km at %.0f km", kernel == .fine ? "fine " : "", k.across / 1000, k.along / 1000,
                      range / 1000)
    }

    /// The LLSD kernel the volume `key`'s shear was computed with (the setting while it is being recomputed).
    func shearKernel(_ key: String) -> ShearKernel { analysis.analysis(key)?.shearKernel ?? analysis.settings.shearKernel }

    /// Title-strip pills and detail text for `quantity` on `sweepIndex` of the volume `key`.
    func analysisTags(key: String, volume: RadarVolume, sweepIndex: Int?, quantity: Quantity) -> (tags: [TitleBadge], detail: [String]) {
        var tags: [TitleBadge] = []
        var detail: [String] = []
        let a = analysis.analysis(key)
        let moment = sweepIndex.flatMap { volume.sweeps[safe: $0]?.moments[quantity] }
            ?? volume.sweeps.lazy.compactMap { $0.moments[quantity] }.first
        if Self.isDerived(moment) { tags.append(TitleBadge(text: "derived", color: Self.derivedTag)) }
        switch quantity {
        case .dealiasedVelocity, .velocityFoldNumber, .dealiasingConfidence, .stormRelativeVelocity:
            if let s = sweepIndex, let info = a?.dealias[s] {
                switch info.origin {
                case .providerKept:
                    if quantity == .dealiasedVelocity { tags.append(TitleBadge(text: "provider VRADDH", color: Self.noteTag)) }
                case .providerReplaced, .here:
                    tags.append(Self.gradeTag(info))
                    if info.origin == .providerReplaced { detail.append("provider VRADDH rejected") }
                    detail.append(String(format: "conf %.0f %%", 100 * info.meanConfidence))
                    if info.refined, let r = info.coincidentReferenceSweep ?? info.verticalReferenceSweep,
                       let e = volume.sweeps[safe: r]?.elevation {
                        detail.append("refined vs \(Presentation.elevation(e))")
                    }
                    if quantity == .velocityFoldNumber || quantity == .dealiasedVelocity, info.validGates > 0 {
                        detail.append(String(format: "%.0f %% unfolded", 100 * Double(info.unfoldedGates) / Double(info.validGates)))
                    }
                }
                if let tag = chainTag(key) { tags.append(tag) }
                if quantity == .stormRelativeVelocity, let a { detail.append("motion " + a.motionTitle) }
                if dimsLowConfidence(quantity, volume: volume, sweepIndex: s) { detail.append(Self.lowConfidenceNote) }
            } else if let s = sweepIndex, let reason = a?.skippedSweeps[s] {
                tags.append(TitleBadge(text: "not dealiased: " + reason, color: Self.warningTag))
            } else if sweepIndex == nil, let a, let worst = a.dealias.values.filter({ $0.origin != .providerKept }).map(\.grade).max(),
                      worst > .good {
                tags.append(TitleBadge(text: "dealias: some sweeps \(worst.title)", color: worst == .poor ? Self.warningTag : Self.cautionTag))
            } else if quantity == .dealiasedVelocity, let moment, !Self.isDerived(moment),
                      !VelocityInput.trusted(moment, nyquist: sweepIndex.flatMap { volume.sweeps[safe: $0]?.nyquistVelocity }) {
                tags.append(TitleBadge(text: "provider VRADDH: NOT dealiased", color: Self.warningTag))
            } else if quantity == .stormRelativeVelocity, let a {
                detail.append("motion " + a.motionTitle)
            }
        case .vradh:
            if a == nil, analysis.pendingCount > 0 {
                tags.append(TitleBadge(text: "dealiasing…", color: Self.noteTag))
            } else if a != nil {
                tags.append(TitleBadge(text: "raw (⇧V: dealiased)", color: Self.noteTag))
            }
            if let s = sweepIndex, let ni = volume.sweeps[safe: s]?.nyquistVelocity {
                detail.append(String(format: "aliased beyond ±%.1f m/s", ni))
            }
        case .azimuthalShear, .radialShear:
            if let s = sweepIndex, let info = a?.shear[s] {
                if !info.dealiased { tags.append(TitleBadge(text: "from raw velocity", color: Self.warningTag)) }
                if info.confidenceMask {
                    detail.append("\(info.lowConfidenceGates) low-confidence gates left out")
                } else if info.dealiased {
                    detail.append("confidence mask off")
                }
                if info.repairedGates > 0 { detail.append("\(info.repairedGates) gates fold-repaired") }
            }
        default:
            break
        }
        return (tags, detail)
    }

    /// The graded dealiasing pill: good (grey), FAIR (amber), POOR (red), with the confidence or the main reason.
    static func gradeTag(_ info: SweepDealiasInfo) -> TitleBadge {
        let grade = info.grade
        switch grade {
        case .good:
            return TitleBadge(text: String(format: "dealias good %.0f %%", 100 * info.meanConfidence), color: noteTag)
        case .fair, .poor:
            let reason = info.gradeReasons.first.map { " · " + $0 } ?? ""
            return TitleBadge(text: "dealias \(grade.title)" + reason, color: grade == .poor ? warningTag : cautionTag)
        }
    }

    /// "provisional" while the volume's dealiasing waits for its predecessor's (see `AnalysisStore`).
    func chainTag(_ key: String?) -> TitleBadge? {
        guard case .provisional? = analysis.chainState(key) else { return nil }
        return TitleBadge(text: "provisional: previous volume not done", color: Self.noteTag)
    }

    /// The dealiasing details of `key`'s volume, one line each (the details panel; `--render-png` prints them).
    func dealiasDetails(_ key: String?) -> [String] {
        guard let key, let volume = volumes.first(where: { $0.key == key })?.volume else { return ["No volume"] }
        guard let a = analysis.analysis(key) else { return ["Dealiasing: waiting (\(analysis.pendingCount) volumes queued)"] }
        var lines: [String] = []
        let chain: String
        switch analysis.chainState(key) {
        case .unchained?: chain = "not chained (each volume on its own)"
        case .first?: chain = a.chain.previousKey == nil ? "first of its run: no previous volume within 15 min"
                                                         : "chained from a volume no longer loaded"
        case .chained(let t)?: chain = "chained from \(Presentation.utcTime(t)) (previous volume's VRADDH where VCONF ≥ 50)"
        case .provisional(let t)?: chain = "PROVISIONAL: without the previous volume" + (t.map { " (\(Presentation.utcTime($0)) not done yet)" } ?? "")
        case nil: chain = "—"
        }
        lines.append("Dealiasing \(Presentation.utcDateTime(volume.nominalTime)) · input \(a.dealiasInput?.name ?? "—") · \(chain)")
        if let source = a.dealiasFirstGuess, let mode = a.dealiasFirstGuessMode {
            lines.append("  first guess: model wind of " + source + " projected on the beams (" + mode.title + ")")
        } else if a.dealiasFirstGuessStamp != nil {
            lines.append("  first guess: none (" + (a.dealiasInput == nil ? "no radial velocity to dealias" : "the model wind has no levels") + ")")
        } else if analysis.settings.dealiasFirstGuess != .off {
            lines.append("  first guess: none (no environment wind for this volume; ⌥⇧E fetches one)")
        }
        for (i, info) in a.dealias.sorted(by: { $0.key < $1.key }) {
            guard let sweep = volume.sweeps[safe: i] else { continue }
            var parts = [String(format: "%2d %@ NI %4.1f", i, Presentation.elevation(sweep.elevation), info.nyquist)]
            if info.origin == .providerKept {
                lines.append(parts[0] + "  provider VRADDH kept (trusted)")
                continue
            }
            parts.append(info.grade.title.uppercased())
            parts.append(String(format: "conf %.0f %%, %.1f %% unresolved, %.1f %% unfolded", 100 * info.meanConfidence,
                                100 * info.unresolvedFraction,
                                info.validGates > 0 ? 100 * Double(info.unfoldedGates) / Double(info.validGates) : 0))
            let elevation: (Int?) -> String = { $0.flatMap { volume.sweeps[safe: $0] }.map { Presentation.elevation($0.elevation) } ?? "?" }
            let withNyquist: (Int?) -> String = { i in
                elevation(i) + (i.flatMap { volume.sweeps[safe: $0]?.nyquistVelocity }.map { String(format: " (NI %.1f)", $0) } ?? "")
            }
            switch info.refinementStatus {
            case .refined: parts.append("refined vs coincident \(withNyquist(info.coincidentReferenceSweep ?? info.referenceSweep))")
            case .notNeeded: parts.append("high NI: reference itself")
            case .noCoincidentReference: parts.append("no coincident high-NI sweep")
            case .referenceRejected: parts.append("coincident \(elevation(info.rejectedReferenceSweep)) REJECTED")
            case .singleSweep: parts.append("single sweep")
            }
            if let v = info.verticalReferenceSweep { parts.append("other elevation \(elevation(v))") }
            if info.previousVolumeUsed { parts.append("previous volume") }
            if info.dualPRFCorrected > 0 { parts.append("\(info.dualPRFCorrected) dual-PRF corrected") }
            if info.fillRaysIgnored > 0 { parts.append("\(info.fillRaysIgnored) fill rays ignored") }
            lines.append(parts.joined(separator: " · "))
            if let r = info.referenceSweep, r != info.coincidentReferenceSweep, info.lowNyquist {
                // Component anchoring takes the nearest finalised elevation whatever its NI; the coincident
                // refinement above then corrects the regions (Paula 14:05 0.7°: anchored to 0.5°, refined vs 0.4°).
                lines.append("     components anchored to \(withNyquist(r)): nearest elevation already dealiased")
            }
            if info.contradictedLargeFolds > 0 {
                lines.append("     \(info.contradictedLargeFolds) gates unfolded by ≥ 3 left out: the other elevations within 0.5° disagree")
            }
            if let note = info.refinementNote { lines.append("     " + note) }
            if let q = info.inputQuality, !q.problems.isEmpty { lines.append("     input: " + q.summary) }
            if info.grade > .good { lines.append("     " + info.grade.title + ": " + info.gradeReasons.joined(separator: "; ")) }
        }
        for (i, reason) in a.skippedSweeps.sorted(by: { $0.key < $1.key }) {
            let e = volume.sweeps[safe: i].map { Presentation.elevation($0.elevation) } ?? "?"
            lines.append(String(format: "%2d %@ not dealiased: %@", i, e, reason))
        }
        let shear = a.shear.sorted { $0.key < $1.key }
        if !shear.isEmpty {
            lines.append("LLSD shear · confidence mask \(a.shearMask.title) · kernel \(a.shearKernel.title)")
            for (i, info) in shear {
                let e = volume.sweeps[safe: i].map { Presentation.elevation($0.elevation) } ?? "?"
                lines.append(String(format: "%2d %@ %@: %@, %d low-confidence gates left out, %d fold-repaired", i, e,
                                    info.velocityQuantity.name, info.confidenceMask ? "mask on" : "mask off",
                                    info.lowConfidenceGates, info.repairedGates))
            }
        }
        return lines
    }

    /// The dealiasing panel (the window's and `--dealias-panel`'s): `dealiasDetails` of `key`, the freezing level for
    /// POH and where POH's echo top comes from.
    func dealiasPanelLines(_ key: String?) -> [PanelLine] {
        PanelLine.dealias(dealiasDetails(key)) + [
            PanelLine(""),
            PanelLine("Freezing level for POH: " + freezingLevelTitle(key)),
            PanelLine("POH and VILD from the " + ColumnProducts.hailEchoTopReferenceShort + "; ET45 is the beam top"),
        ]
    }

    // MARK: Dealiasing options

    /// The PPI dimming of low-confidence gates (VCONF < 50 %, the dealiaser's "unresolved"), when on and `quantity`
    /// is the dealiased or storm-relative velocity (SRV is VRADDH minus a uniform motion: same gates, same folds).
    /// The same dimming carries into every view of these quantities: sections, CAPPI, MAX, 3D (and the 3D
    /// isosurfaces' velocity colouring), composites and the gate loupe.
    func lowConfidenceDim(_ quantity: Quantity) -> PPIDim? {
        guard analysis.settings.dimLowConfidence, quantity == .dealiasedVelocity || quantity == .stormRelativeVelocity else { return nil }
        return PPIDim(quantity: .dealiasingConfidence, below: 100 * VelocityDealiaser.Options().unresolvedConfidence)
    }

    /// The legend note of a view whose low-confidence gates are dimmed (title detail, image captions).
    static let lowConfidenceNote = "conf < 50 % dimmed"

    /// Viewports showing a quantity the low-confidence dimming is for (VRADDH, SRV; the 3D isosurfaces coloured by
    /// one), whether or not it is on.
    func lowConfidenceCandidates() -> [Int] {
        viewports.indices.filter { i in
            let q = viewports[i].quantity
            let kind = viewports[i].content.kind
            let velocity = (q == .dealiasedVelocity || q == .stormRelativeVelocity) && kind != .echoTop && kind != .vil
            return velocity || derived[safe: i]?.lowConfidenceDimmed == true
        }
    }

    /// What an exported image says about the dimming (caption line, `--render-png` output, MCP results): dimmed or
    /// not, and where: with several viewports, the letters of those it is about (a layout of DBZH beside VRADDH says
    /// "… not dimmed in B", not a bare "not dimmed" that reads as being about the reflectivity). nil when no viewport
    /// shows a quantity it is for.
    func lowConfidenceSummary() -> String? {
        let candidates = lowConfidenceCandidates()
        guard !candidates.isEmpty else { return nil }
        let dimmed = candidates.filter { derived[safe: $0]?.lowConfidenceDimmed == true }
        return Self.lowConfidenceStatement(views: candidates.map { viewportLetter($0) }, dimmed: dimmed.map { viewportLetter($0) },
                                           dimming: analysis.settings.dimLowConfidence, oneView: viewports.count == 1)
    }

    /// The dimming statement for the velocity views `views` (their letters), `dimmed` those that dim: with more than
    /// one view on screen it names the views it is about, so it never reads as being about a view of another quantity.
    static func lowConfidenceStatement(views: [String], dimmed: [String], dimming: Bool, oneView: Bool) -> String {
        let what = "Low-confidence dealiased gates (VCONF < 50 %)"
        func letters(_ s: [String]) -> String { s.joined(separator: ", ") }
        let place = oneView ? "" : " in " + letters(views)
        guard dimming else { return what + " not dimmed" + place }
        let other = views.filter { !dimmed.contains($0) }
        if other.isEmpty { return what + " dimmed" + place }
        let missing = "no confidence for its gates"
        if dimmed.isEmpty { return what + " not dimmed" + place + " (" + missing + ")" }
        return what + " dimmed in " + letters(dimmed) + "; not in " + letters(other) + " (" + missing + ")"
    }

    /// The viewport an exported image's credit goes in when it leads with the dimming statement: the first map view
    /// that statement is about, so it is never drawn on a view showing another quantity. nil: the renderer's default
    /// (the first map view).
    func lowConfidenceCreditViewport() -> Int? {
        guard lowConfidenceSummary() != nil else { return nil }
        return lowConfidenceCandidates().first { viewports[$0].content.kind.isPlanView }
    }

    /// Whether a view of `quantity` in `volume` (one sweep, or any sweep carrying it) dims anything: dimming on, a
    /// velocity-family quantity and its confidence (VCONF) on the same sweep. Says nothing when the confidence is
    /// missing, so a view never claims dimming it does not do.
    func dimsLowConfidence(_ quantity: Quantity, volume: RadarVolume, sweepIndex: Int? = nil) -> Bool {
        guard let dim = lowConfidenceDim(quantity) else { return false }
        if let s = sweepIndex {
            guard let sweep = volume.sweeps[safe: s] else { return false }
            return sweep.moments[quantity] != nil && sweep.moments[dim.quantity] != nil
        }
        return volume.sweeps.contains { $0.moments[quantity] != nil && $0.moments[dim.quantity] != nil }
    }

    /// Chained dealiasing on / off: affected volumes are recomputed.
    func toggleChain() {
        analysis.settings.chainVolumes.toggle()
        saveAnalysisSettings()
        analysis.settingsChanged(priority: current?.key)
        note(analysis.settings.chainVolumes ? "Dealiasing chained to the previous volume (recomputing \(analysis.pendingCount))"
             : "Dealiasing each volume on its own (recomputing \(analysis.pendingCount))")
        rebuildDerived()
        notify([.scene, .info])
    }

    func toggleDimLowConfidence() {
        analysis.settings.dimLowConfidence.toggle()
        saveAnalysisSettings()
        note(analysis.settings.dimLowConfidence ? "Low-confidence dealiased gates (VCONF < 50 %) dimmed in VRADDH and SRV"
             : "Low-confidence gates not dimmed")
        rebuildDerived()
        notify([.scene, .info])
    }

    func toggleDealiasPanel() {
        analysis.settings.dealiasPanel.toggle()
        saveAnalysisSettings()
        notify(.info)
    }

    /// LLSD confidence mask: auto → on → off.
    func cycleShearMask() {
        analysis.settings.shearMask = analysis.settings.shearMask.next
        saveAnalysisSettings()
        analysis.settingsChanged(priority: current?.key)
        note("LLSD confidence mask: \(analysis.settings.shearMask.title) — ASHR and RSHR are recomputed")
        rebuildDerived()
        notify([.scene, .info])
    }

    /// LLSD kernel: standard ↔ fine.
    func cycleShearKernel() {
        analysis.settings.shearKernel = analysis.settings.shearKernel.next
        saveAnalysisSettings()
        analysis.settingsChanged(priority: current?.key)
        note("LLSD kernel: \(analysis.settings.shearKernel.title) — ASHR and RSHR are recomputed")
        rebuildDerived()
        notify([.scene, .info])
    }

    /// Adaptive velocity colour range (`VelocityRange`, ±8…±100 m/s from the dealiased field) on / off (off: ±max(NI, 32)).
    func toggleAdaptiveVelocityRange() {
        analysis.settings.adaptiveVelocityRange.toggle()
        saveAnalysisSettings()
        note(analysis.settings.adaptiveVelocityRange ? "Velocity colours: adaptive range of the dealiased field"
             : "Velocity colours: fixed ±max(NI, 32) m/s")
        rebuildDerived()
        notify([.scene, .info])
    }

    /// The viewport message while a derived quantity is still being computed.
    func pendingDerivedMessage(_ i: Int) -> String? {
        guard let first = viewports[safe: i]?.quantities.first, VolumeAnalyzer.derivedQuantities.contains(first),
              let key = viewports[i].volumeKey else { return nil }
        guard analysis.analysis(key) != nil else { return "\(first.name) is being computed (\(analysis.pendingCount) volumes queued)" }
        return first == .stormRelativeVelocity ? stormRelativeMessage(i) : nil
    }

    // MARK: Freezing level

    var userFreezingLevel: Double? { analysis.userFreezingLevel }

    /// The user's freezing level (m MSL) for this session, or nil for each volume's bright-band estimate.
    func setFreezingLevel(_ height: Double?) {
        analysis.userFreezingLevel = height
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        note("Freezing level for POH: " + freezingLevelTitle() + (analysis.cellsWanted ? " — cells recomputed" : ""))
        rebuildDerived()
        notify([.scene, .info])
    }

    /// By the precedence rule (`AnalysisStore.freezingChoice`): "2.8 km (yours)", "2.92 km MSL (ERA5 0.25° 15:00Z,
    /// ±0.2 km typical, worse near storms)", "2.6 km: bright band 14:55, confidence 72 %", "none — <reason>: POH undefined".
    func freezingLevelTitle(_ key: String? = nil) -> String {
        let key = key ?? current?.key
        if let user = analysis.userFreezingLevel { return Presentation.altitude(user) + " (yours)" }
        if let choice = analysis.freezingChoice(key), choice.used.origin == .model || choice.used.origin == .sounding {
            let u = choice.used
            var parts = [u.label]
            if let e = u.typicalError { parts.append(String(format: "±%.1f km typical", max(0.1, e / 1000))) }
            if let c = u.caveat { parts.append(c) }
            if analysis.freezingField(key) != nil { parts.append("per column from the model's sloping surface") }
            return String(format: "%.2f km MSL (", u.height / 1000) + parts.joined(separator: ", ") + ")"
        }
        let fetch = environmentCase?.data == nil ? "; fetch an environment (⌥⇧E) or enter one (⌥⇧Z)" : ""
        guard let e = analysis.analysis(key)?.freezingLevel else {
            return analysis.analysis(key) == nil ? "estimate pending" : "none (no RHOHV): POH undefined" + fetch
        }
        let confidence = String(format: "confidence %.0f %%", 100 * e.confidence)
        switch e.kind {
        case .brightBand:
            let h = e.height.map { Presentation.altitude($0) } ?? "?"
            return FreezingLevel.level(user: nil, estimate: e) != nil
                ? "\(h): bright band, \(confidence)"
                : "none: bright band at \(h) too uncertain (\(confidence)); POH undefined"
        case .belowProfile:
            return "none: " + e.reason + " (" + confidence + "); POH undefined" + fetch
        case .notFound:
            return "none: " + e.reason + "; POH undefined" + fetch
        }
    }

    /// The heights the cell panel's hail columns use, for its title (window and `--cell-panel`): the freezing level
    /// for POH and HHI (with FMI's caveat at such a height for a Finnish radar) and the −20 °C height for MESH.
    func cellPanelLevels() -> String {
        let key = current?.key
        var text = "Freezing level for POH: " + freezingLevelTitle(key)
        if let v = current?.volume, FMIHailIndex.applies(siteID: v.site.id), let h0 = analysis.freezingLevel(key),
           FMIHailIndex.freezingLevelCaveat(h0) != nil {
            let offset = FMIHailIndex.thiOffset(freezingLevel: h0)
            text += (h0 >= FMIHailIndex.warmFreezingLevel ? " · warm: POH/HHI overestimated hail at such 0 °C in Finland"
                : " · cold: POH/HHI underestimated hail at such 0 °C in Finland")
                + (offset == 0 ? "" : String(format: " (THI = HHI %+.0f)", offset))
        }
        if let m20 = analysis.minus20(key) {
            text += String(format: " · −20 °C for MESH %.2f km MSL", m20.candidate.height / 1000) + (m20.field != nil ? " (per column)" : "")
        }
        return text
    }

    /// The freezing level for viewport `i`'s volume (user, else confident estimate), m MSL.
    func freezingLevel(viewport i: Int) -> Double? {
        analysis.freezingLevel(viewports[safe: i]?.volumeKey ?? current?.key)
    }

    // MARK: Storm motion

    func setStormMotion(_ motion: StormMotion) {
        analysis.setMotion(motion, priority: current?.key, volumes: volumes)
        saveAnalysisSettings()
        note("Storm motion: \(motion.title) — SRV is recomputed")
        rebuildDerived()
        notify([.scene, .info])
    }

    /// An event is being opened (open_event, Open Event…, a saved event): a storm motion set by hand for another event
    /// (`EventScope.sameEvent`: no radar in common, or a span that does not overlap) is cleared back to automatic (each
    /// volume's VAD mean wind), so that it cannot silently shape SRV and the couplet search (high-Nyquist moved_km) of a
    /// different radar and date. A saved event with a stored motion restores its own afterwards (its view). Returns
    /// what was cleared ("storm motion 229°/19 m/s from the previous event cleared"), nil when nothing was.
    @discardableResult
    func stormMotionForEvent(_ event: EventScope) -> String? {
        guard case .fixed(let u, let v, let label) = analysis.settings.motion, !analysis.keepsManualMotion(for: event) else { return nil }
        let w = WindVector(u: u, v: v)
        let speed = abs(w.speed - w.speed.rounded()) < 0.05 ? String(format: "%.0f", w.speed) : String(format: "%.1f", w.speed)
        let text = String(format: "storm motion %.0f°/", w.directionFrom) + speed + " m/s"
            + (label.isEmpty ? "" : " (\(label))") + " from the previous event cleared"
        setStormMotion(.vad)
        note("Opening another event: " + text + "; back to each volume's VAD mean wind", duration: 8)
        return text
    }

    /// ⇧M: the tracked motion of the cell under the cursor.
    func stormMotionFromCell() {
        guard let (row, _) = cellUnderCursor() else {
            note("No tracked cell under the cursor (⇧C shows cells)")
            return
        }
        guard let motion = row.motion else {
            note("Cell \(row.trackID) has no motion yet (it needs two volumes)")
            return
        }
        setStormMotion(.fixed(u: motion.u, v: motion.v, label: "cell \(row.trackID)"))
    }

    /// ⌥⇧M: each volume's VAD mean wind.
    func stormMotionFromVAD() { setStormMotion(.vad) }

    // MARK: Cells

    func toggleCells() {
        analysis.settings.cellsShown.toggle()
        saveAnalysisSettings()
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        notify([.scene, .info])
        note(analysis.settings.cellsShown ? "Cells ≥ \(Int(analysis.settings.cellThreshold)) dBZ: outlines and tracks" : "Cells hidden")
    }

    func cycleCellThreshold() {
        let t = CellAnalyzer.thresholds
        let k = t.firstIndex(of: analysis.settings.cellThreshold) ?? 0
        setCellThreshold(t[(k + 1) % t.count])
    }

    func setCellThreshold(_ value: Double) {
        analysis.settings.cellThreshold = value
        saveAnalysisSettings()
        if !analysis.cellsWanted { analysis.settings.cellsShown = true }
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        note("Cell threshold \(Int(value)) dBZ")
        notify([.scene, .info])
    }

    func toggleCellPanel() {
        analysis.settings.cellPanel.toggle()
        saveAnalysisSettings()
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        notify(.info)
    }

    func toggleLikeWithLike() {
        analysis.settings.likeWithLike.toggle()
        saveAnalysisSettings()
        analysis.updateCells(volumes, site: current.map { AnalysisStore.siteID($0.volume) })
        note(analysis.settings.likeWithLike ? "Trends: like with like (sweeps common to all volumes)" : "Trends: every sweep of each volume")
        notify(.info)
    }

    func toggleFollowCell() {
        analysis.settings.followCell.toggle()
        saveAnalysisSettings()
        if analysis.settings.followCell, analysis.settings.selectedTrack == nil {
            note("Follow cell: select a cell in the table (⌥⇧C) first")
        } else {
            note(analysis.settings.followCell ? "Following cell \(analysis.settings.selectedTrack ?? 0)" : "Follow cell off")
        }
        followSelectedCell()
        notify(.all)
    }

    /// The cell frame of viewport `i`'s volume.
    func cellFrame(_ i: Int) -> (analysis: CellAnalysis, frame: Int)? {
        guard let cells = analysis.cells, let key = viewports[safe: i]?.volumeKey, let f = cells.frameIndex(key: key) else { return nil }
        return (cells, f)
    }

    /// The cells of the focused viewport's volume, highest VIL first (`CellSegmentation.ranksBefore`).
    func cellRows() -> [CellRow] {
        guard let (cells, f) = cellFrame(focused) else { return [] }
        let frame = cells.frames[f]
        let key = frame.key
        let site = cellSite(cells, frame: f)
        let rows: [CellRow] = frame.cells.enumerated().map { c, cell in
            let id = cells.trackID(frame: f, cell: c) ?? -1
            let point = cells.track(id: id)?.points.first { $0.frame == f }
            let vrot = analysis.calipers.compactMap { r -> Double? in
                guard r.request.volumeKey == key, r.isRotational, let m = r.measurement else { return nil }
                let mid = LatLon(latitude: (m.outbound.position.latitude + m.inbound.position.latitude) / 2,
                                 longitude: (m.outbound.position.longitude + m.inbound.position.longitude) / 2)
                let p = site.planeCoordinates(of: mid)
                let inside = cell.footprint.contains(CellMask.footprintKey(x: p.x, y: p.y))
                return inside ? m.rotationalVelocity : nil
            }.max()
            return CellRow(trackID: id, cellIndex: c, score: cell.severityScore, maxReflectivity: cell.maxReflectivity,
                           maxHeight: cell.maxLocation.height, echoTop45: cell.echoTops[45].flatMap { $0.isFinite ? $0 : nil },
                           echoTop45Open: cell.echoTopsOpen[45] ?? false, vil: cell.vil, vilDensity: cell.vilDensity,
                           probabilityOfHail: cell.probabilityOfHail, pohReliability: cell.pohReliability, mesh: cell.hail?.mesh,
                           meshRange: cell.hail?.meshRange, hhi: cell.hhi, hhiRange: cell.hhiRange, thi: cell.thi,
                           thiRange: cell.thiRange, hhiFreezingLevel: cell.hhiFreezingLevel, openTop45: cell.openTop45,
                           maxLeftOut: cell.maxLeftOut + (cell.maxLeftOutCount > cell.maxLeftOut.count
                                                          ? ["and \(cell.maxLeftOutCount - cell.maxLeftOut.count) more"] : []),
                           rotationalVelocity: vrot,
                           motion: point?.motion ?? cells.track(id: id)?.motion,
                           centroid: GeoPoint(latitude: cell.centroid.position.latitude, longitude: cell.centroid.position.longitude))
        }
        // VIL first, deterministic ties (`CellSegmentation.ranksBefore`): the table header says so.
        var sorted = rows.sorted { CellSegmentation.ranksBefore(frame.cells[$0.cellIndex], frame.cells[$1.cellIndex]) }
        for k in sorted.indices { sorted[k].rank = k + 1 }
        return sorted
    }

    /// The plane origin of the frames' radar.
    private func cellSite(_ cells: CellAnalysis, frame f: Int) -> LatLon {
        if let v = volumes.first(where: { $0.key == cells.frames[f].key }) { return LatLon(v.volume.site) }
        return cells.frames[f].cells.first?.centroid.position ?? LatLon(latitude: 0, longitude: 0)
    }

    /// The selected cell's trend.
    func selectedTrend() -> CellTrend? {
        guard let cells = analysis.cells, let id = analysis.settings.selectedTrack, let track = cells.track(id: id) else { return nil }
        return CellTrend(trackID: id, points: track.points, currentTime: current?.time, likeWithLike: cells.likeWithLike,
                         commonElevations: cells.commonElevations, threshold: cells.threshold)
    }

    /// Table click: select the cell's track, centre the plan views on it and frame the 3D region around it.
    func selectTrack(_ id: Int?) {
        analysis.settings.selectedTrack = id
        saveAnalysisSettings()
        guard let id, let (cells, f) = cellFrame(focused), let c = cells.cellIndex(track: id, frame: f) else {
            notify([.scene, .info])
            return
        }
        let cell = cells.frames[f].cells[c]
        let centre = GeoPoint(latitude: cell.centroid.position.latitude, longitude: cell.centroid.position.longitude)
        if let i = viewports.indices.first(where: { viewports[$0].content.isPlanView }), let camera = viewports[i].camera {
            setCamera(Camera(centre: centre, metresPerPixel: camera.metresPerPixel), viewport: i)
        }
        if let i = target3D, let site = site3D(i), var p = volume3DParameters(i) {
            let radius = (cell.footprintArea / .pi).squareRoot() * 1000
            let top = max(12_000, (cell.echoTops[18].flatMap { $0.isFinite ? $0 : nil } ?? 10_000) + 3_000)
            p.region = .around(Volume3DGeometry.local(centre, site: site), halfSize: max(15_000, 2.5 * radius), top: min(20_000, top))
            p.camera = nil
            p.exaggeration = nil
            p.clipPlane = nil
            p.clipEnabled = false
            updateContent(.volume3D(p), viewport: i)
        }
        rebuildDerived()
        notify(.all)
        note(String(format: "Cell %d: %.0f dBZ, VIL %.0f kg/m²", id, cell.maxReflectivity, cell.vil))
    }

    /// Follow mode: plan views stay centred on the selected cell (called when the time changes).
    func followSelectedCell() {
        guard analysis.settings.followCell, let id = analysis.settings.selectedTrack, let (cells, f) = cellFrame(focused),
              let c = cells.cellIndex(track: id, frame: f) else { return }
        let p = cells.frames[f].cells[c].centroid.position
        let centre = GeoPoint(latitude: p.latitude, longitude: p.longitude)
        for j in viewports.indices where viewports[j].content.isPlanView {
            if let camera = viewports[j].camera { viewports[j].camera = Camera(centre: centre, metresPerPixel: camera.metresPerPixel) }
        }
    }

    /// The cell under the pinned (else hovered) cursor in the focused viewport's volume, and its centroid distance.
    func cellUnderCursor() -> (CellRow, Double)? {
        guard let point = (pinned ?? hover)?.cursor.point, let (cells, f) = cellFrame(focused) else { return nil }
        let site = cellSite(cells, frame: f)
        let ll = LatLon(latitude: point.latitude, longitude: point.longitude)
        let p = site.planeCoordinates(of: ll)
        let key = CellMask.footprintKey(x: p.x, y: p.y)
        let rows = cellRows()
        if let hit = rows.first(where: { cells.frames[f].cells[$0.cellIndex].footprint.contains(key) }) { return (hit, 0) }
        let near = rows.map { r -> (CellRow, Double) in
            let c = cells.frames[f].cells[r.cellIndex].centroid
            return (r, ((c.x - p.x) * (c.x - p.x) + (c.y - p.y) * (c.y - p.y)).squareRoot())
        }.min { $0.1 < $1.1 }
        return near.flatMap { $0.1 < 10_000 ? $0 : nil }
    }

    // MARK: Couplet caliper

    func armCaliper() {
        analysis.caliperArmed.toggle()
        note(analysis.caliperArmed ? "Couplet caliper: click near a couplet, or drag from one extreme to the other, on a velocity PPI (Esc cancels)"
             : "Couplet caliper off")
    }

    func clearCalipers() {
        analysis.clearCalipers()
        saveAnalysisSettings()
        notify([.scene, .info])
        note("Couplet measurements removed")
    }

    /// The tool is armed and viewport `i` shows a velocity PPI.
    func caliperApplies(_ i: Int) -> Bool {
        guard analysis.caliperArmed, viewports[safe: i]?.content.kind == .ppi, let q = viewports[i].quantity else { return false }
        return QuantityFamily(q) == .velocity || QuantityFamily(q) == .shear
    }

    /// Measures at a click (auto-find) or between two points of a drag, on viewport `i`'s sweep.
    func measureCaliper(viewport i: Int, from a: GeoPoint, to b: GeoPoint?) {
        guard let loaded = loaded(i), let s = viewports[i].sweepIndex else { return }
        // The velocity shown (raw, dealiased or storm-relative); other quantities: the default (dealiased).
        let shown = viewports[i].quantity.flatMap { QuantityFamily($0) == .velocity ? $0 : nil }
        let request = CaliperRequest(volumeKey: loaded.key, sweepIndex: s, from: LatLon(latitude: a.latitude, longitude: a.longitude),
                                     to: b.map { LatLon(latitude: $0.latitude, longitude: $0.longitude) }, quantity: shown)
        let result = analysis.addCaliper(request, volume: loaded.volume)
        analysis.caliperArmed = false
        saveAnalysisSettings()
        if let m = result.measurement {
            let head = result.isRotational
                ? String(format: "Vrot %.1f m/s, ΔV %.1f m/s", m.rotationalVelocity, m.deltaV)
                : String(format: "%@, not rotation: ΔV %.1f m/s", m.sense.rawValue.capitalized, m.deltaV)
            note(head + String(format: " over %.1f km at %.0f km range", m.separation / 1000, m.groundRange / 1000)
                 + (result.warnings.isEmpty ? "" : " — " + result.warnings[0]))
        } else {
            note(b == nil ? "No couplet within 4 km of the click" : "No velocity at both ends of the drag", isError: true)
        }
        notify([.scene, .info])
    }

    /// The caliper's readout panel: how far (points) it stays from the gate pair, so it covers neither the pair nor
    /// the couplet's field around it, and the width (points) its lines are wrapped to.
    static let caliperClearance = 28.0
    static let caliperPanelWidth = 250.0

    static func caliperLines(_ r: CaliperResult) -> [String] {
        guard let m = r.measurement else { return ["No couplet found"] }
        // Rotation: Vrot. Extremes along the beam: convergence or divergence, for which Vrot means nothing.
        let head = r.isRotational
            ? String(format: "Vrot %.1f m/s · ΔV %.1f m/s", m.rotationalVelocity, m.deltaV)
            : String(format: "%@ — not rotation · ΔV %.1f m/s", m.sense.rawValue.uppercased(), m.deltaV)
        func gate(_ name: String, _ g: CoupletCaliper.GatePick, _ c: CaliperGateCheck) -> String {
            var text = String(format: "%@ %+.1f m/s", name, g.velocity)
            if let fold = c.fold { text += String(format: " · fold %+d", fold) }
            if let conf = c.confidence { text += String(format: " · conf %.0f %%", conf) }
            return text
        }
        var lines = [
            head,
            String(format: "separation %.2f km · shear %.1f m/s/km", m.separation / 1000, m.shear * 1000),
            String(format: "range %.1f km · beam centre %.2f km MSL", m.groundRange / 1000, m.beamHeight / 1000),
            "\(m.sense.rawValue)" + (m.gateToGate ? " · gate-to-gate" : "") + " · \(m.velocityQuantity.name) \(Presentation.elevation(m.elevation))",
        ]
        if r.outbound != CaliperGateCheck() || r.inbound != CaliperGateCheck() {
            lines.append(gate("out", m.outbound, r.outbound))
            lines.append(gate("in", m.inbound, r.inbound))
        }
        lines += r.warnings.map { "! " + $0 }
        return lines
    }

    // MARK: Annotations

    /// Cell outlines and tracks, and couplet calipers, for plan viewport `i`.
    func analysisAnnotations(_ i: Int) -> [MapAnnotation] {
        guard viewports[safe: i]?.content.isPlanView == true else { return [] }
        var result: [MapAnnotation] = []
        let selected = analysis.settings.selectedTrack
        if analysis.settings.cellsShown, let (cells, f) = cellFrame(i) {
            let key = CellAnnotationKey(frame: f, selectedTrack: selected)
            if let cached = analysis.cellAnnotations[key] {
                result += cached
            } else {
                let built = Self.cellAnnotations(cells, frame: f, selected: selected)
                analysis.cellAnnotations[key] = built
                result += built
            }
        }
        if viewports[i].content.kind == .ppi, let key = viewports[i].volumeKey, let s = viewports[i].sweepIndex {
            let measured = viewports[i].quantity.map(Self.showsCaliper) ?? false
            for r in analysis.calipers where r.request.volumeKey == key && r.request.sweepIndex == s {
                // A reflectivity or dual-pol view of the same sweep (a 2×2): only a small mark where it was measured.
                guard measured else {
                    let points = r.measurement.map { [$0.outbound.position, $0.inbound.position] } ?? [r.request.from]
                    let mid = GeoPoint(latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                                       longitude: points.map(\.longitude).reduce(0, +) / Double(points.count))
                    result.append(MapAnnotation(color: RGBA8(hex: 0xffffff, alpha: 200), width: 0, markers: [mid], markerSize: 2.5))
                    continue
                }
                let lines = Self.caliperLines(r)
                guard let m = r.measurement else {
                    let p = GeoPoint(latitude: r.request.from.latitude, longitude: r.request.from.longitude)
                    result.append(MapAnnotation(color: RGBA8(hex: 0xffffff), width: 0, markers: [p], label: lines, labelPoint: p,
                                                labelPanel: true))
                    continue
                }
                let out = GeoPoint(latitude: m.outbound.position.latitude, longitude: m.outbound.position.longitude)
                let inb = GeoPoint(latitude: m.inbound.position.latitude, longitude: m.inbound.position.longitude)
                result.append(MapAnnotation(points: [inb, out], color: RGBA8(hex: 0xffffff), width: 1.6))
                result.append(MapAnnotation(color: RGBA8(hex: 0xff6a4a), width: 0, markers: [out], markerSize: 3.5))
                result.append(MapAnnotation(color: RGBA8(hex: 0x5fd0ff), width: 0, markers: [inb], markerSize: 3.5))
                let mid = GeoPoint(latitude: (out.latitude + inb.latitude) / 2, longitude: (out.longitude + inb.longitude) / 2)
                var readout = MapAnnotation(color: r.warnings.isEmpty ? RGBA8(hex: 0xffffff) : RGBA8(hex: 0xffc04a), width: 0,
                                            label: lines, labelPoint: mid, labelPanel: true)
                // Beside the gate pair and the couplet around it, never over them; compact (long lines wrapped).
                readout.labelAvoid = [out, inb]
                readout.labelClearance = Self.caliperClearance
                readout.labelWrapWidth = Self.caliperPanelWidth
                result.append(readout)
            }
        }
        return result
    }

    /// Whether a view of `quantity` draws the caliper in full (velocity and its derived fields); other views of the
    /// measured sweep get a small mark.
    nonisolated static func showsCaliper(_ quantity: Quantity) -> Bool {
        [.velocity, .shear, .foldNumber, .confidence].contains(QuantityFamily(quantity))
    }

    /// Outlines, tracks so far and labels of the cells of frame `f`.
    private static func cellAnnotations(_ cells: CellAnalysis, frame f: Int, selected: Int?) -> [MapAnnotation] {
        var result: [MapAnnotation] = []
        let frame = cells.frames[f]
        let tracks = Dictionary(cells.tracking.tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let highlight = RGBA8(hex: 0xffd84a), plain = RGBA8(hex: 0xf4f4f4, alpha: 215)
        // Labels for the highest-ranked cells only (a 40 dBZ threshold finds dozens of small ones).
        let labelled = Set(frame.cells.indices.sorted { CellSegmentation.ranksBefore(frame.cells[$0], frame.cells[$1]) }.prefix(12))
        for (c, cell) in frame.cells.enumerated() {
            let id = cells.trackID(frame: f, cell: c)
            let isSelected = id != nil && id == selected
            let colour = isSelected ? highlight : plain
            for ring in frame.outlines[safe: c] ?? [] {
                result.append(MapAnnotation(points: ring, closed: true, color: colour, width: isSelected ? 2.4 : 1.3))
            }
            // The track so far: centroids of the earlier frames.
            if let id, let track = tracks[id] {
                let past = track.points.filter { $0.frame <= f }
                    .map { GeoPoint(latitude: $0.centroid.position.latitude, longitude: $0.centroid.position.longitude) }
                if past.count >= 2 {
                    result.append(MapAnnotation(points: past, color: colour.withAlpha(isSelected ? 255 : 190), width: isSelected ? 1.8 : 1.1,
                                                markers: Array(past.dropLast()), markerSize: isSelected ? 2 : 1.5))
                }
            }
            guard labelled.contains(c) || isSelected else { continue }
            let top = cell.maxLocation.position
            let label = id.map { "\($0)" } ?? "?"
            result.append(MapAnnotation(color: colour, width: 0,
                                        label: isSelected ? [label + String(format: " · %.0f dBZ · VIL %.0f", cell.maxReflectivity, cell.vil)] : [label],
                                        labelPoint: GeoPoint(latitude: top.latitude, longitude: top.longitude), labelAbove: true))
        }
        return result
    }

    // MARK: VAD

    /// VAD profiles of the loaded volumes of the focused volume's radar, oldest first, and the focused one.
    func vadSeries() -> (profiles: [(time: Date, profile: VADProfiler.Profile)], current: Date?, siteHeight: Double) {
        guard let current else { return ([], nil, 0) }
        let site = AnalysisStore.siteID(current.volume)
        let profiles = volumes.filter { AnalysisStore.siteID($0.volume) == site }.compactMap { v in
            analysis.analysis(v.key)?.vad.map { (v.time, $0) }
        }
        return (profiles, current.time, current.volume.site.height)
    }
}
