import Foundation
import RadarCore
import RadarModel
import RadarRender

/// What a rotation-track view holds: the volumes of its window and what became of each, and the accumulation.
struct RotationTrackState {
    /// The shown radar's loaded volumes from its first up to the shown one, in time order (the window).
    var window: [LoadedVolume]
    /// The frames accumulated, in time order.
    var frames: [RotationTrackFrame]
    /// Volumes of the window still waiting for their shear analysis or their frame.
    var pending: Int
    /// Volumes of the window left out, and why ("no velocity", "not analysed", "over the memory budget").
    var leftOut: [(time: Date, reason: String)]
    var track: RotationTrack.Accumulation?
    var layer: ProductGridLayer?
    /// The shown volume's own frame, when computed.
    var current: RotationTrackFrame?

    /// Frames whose shear was not all from dealiased velocity.
    var notDealiased: Int { frames.count { !$0.frame.dealiased } }
}

/// Rotation tracks (`ViewportContent.rotationTrack`): the largest LLSD azimuthal shear in the 0–2 or 3–6 km layer per
/// 1 km grid point, maximised over the shown radar's loaded volumes from the first one up to the shown one (`RotationTrack`
/// in RadarCore, `RotationTrackStore`). Stepping on grows the track; the last time of a loop shows the whole loop.
/// Each volume is read from the shear the analysis made (dealiased velocity, the app's LLSD kernel and confidence mask),
/// so a volume's frame waits for its analysis.
extension ViewerModel {
    // MARK: Showing

    /// ⌥⇧R: 0–2 km → 3–6 km → back to what the focused plan view showed.
    func cycleRotationTrack() {
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if case .rotationTrack(var p) = viewports[i].content {
            if let next = p.layer.next {
                p.layer = next
                setContent(.rotationTrack(p), viewport: i)
            } else {
                toggleProduct(.rotationTrack)
            }
            return
        }
        toggleProduct(.rotationTrack, content: .rotationTrack(RotationTrackParameters()))
    }

    /// View ▸ Rotation Track 0–2 km / 3–6 km: that layer in the focused plan view; again: back.
    func toggleRotationTrack(_ layer: RotationTrackLayer) {
        let i = focused
        guard viewports.indices.contains(i) else { return }
        if case .rotationTrack(var p) = viewports[i].content {
            if p.layer == layer {
                toggleProduct(.rotationTrack)
            } else {
                p.layer = layer
                setContent(.rotationTrack(p), viewport: i)
            }
            return
        }
        toggleProduct(.rotationTrack, content: .rotationTrack(RotationTrackParameters(layer: layer)))
    }

    /// View ▸ Anticyclonic Rotation Track: cyclonic ↔ anticyclonic in the focused rotation-track view.
    func toggleRotationSense() {
        let i = focused
        guard case .rotationTrack(var p) = viewports[safe: i]?.content else {
            note("Cyclonic or anticyclonic applies to a rotation track: show one first (⌥⇧R)")
            return
        }
        p.sense = p.sense == .cyclonic ? .anticyclonic : .cyclonic
        updateContent(.rotationTrack(p), viewport: i)
    }

    /// A rotation track in viewport `i` (the view document, `--plan rotation`).
    func showRotationTrack(_ parameters: RotationTrackParameters, viewport i: Int) {
        guard viewports.indices.contains(i) else { return }
        if viewports[i].content == .rotationTrack(parameters) { return }
        if viewports[i].content.kind == .rotationTrack {
            updateContent(.rotationTrack(parameters), viewport: i)
            return
        }
        viewports[i].savedContent = nil
        setContent(.rotationTrack(parameters), viewport: i)
    }

    // MARK: Inputs

    /// What a volume can give a rotation track now.
    enum RotationInput {
        case ready(RotationTrackStore.Job)
        /// Its shear analysis is still to come (or to be redone with the current LLSD settings).
        case pending
        /// Never: no velocity, or the analysis gave no shear.
        case unavailable(String)
    }

    /// Changes when the volume's shear changes (new ASHR planes, a new dealiasing generation) or a live volume grows.
    nonisolated static func shearFingerprint(_ volume: RadarVolume) -> String {
        var hasher = Hasher()
        for sweep in volume.sweeps {
            hasher.combine(sweep.moments[.azimuthalShear].map { Int(bitPattern: $0.plane.baseAddress) } ?? 0)
            hasher.combine(sweep.moments[.dbzh].map { Int(bitPattern: $0.plane.baseAddress) } ?? 0)
        }
        return "\(volume.sweeps.count).\(UInt(bitPattern: hasher.finalize()))"
    }

    func rotationInput(_ loaded: LoadedVolume) -> RotationInput {
        let volume = loaded.volume
        let carries = volume.sweeps.contains { $0.moments[.azimuthalShear] != nil }
        guard carries || volume.sweeps.contains(where: { VelocityInput.choose($0) != nil }) else { return .unavailable("no velocity") }
        let a = analysis.analysis(loaded.key)
        // The analysis' shear, current with the LLSD settings (or the last there will be: nothing queued).
        guard let a, analysis.shearCurrent(loaded.key) || analysis.pendingCount == 0 else {
            return analysis.pendingCount > 0 ? .pending : .unavailable("not analysed")
        }
        guard carries else { return .unavailable("no shear (velocity not analysed)") }
        let generation = analysis.entries[loaded.key]?.generation ?? 0
        let signature = "\(loaded.key)|\(Self.shearFingerprint(volume))|g\(generation)|\(a.shearMask)|\(a.shearKernel.rawValue)"
        return .ready(RotationTrackStore.Job(key: loaded.key, volume: volume, dealiased: a.shear.mapValues(\.dealiased),
                                             signature: signature))
    }

    func rotationJob(_ loaded: LoadedVolume) -> RotationTrackStore.Job? {
        if case .ready(let job) = rotationInput(loaded) { return job }
        return nil
    }

    /// The viewports showing a rotation track of one radar.
    var rotationViewports: [Int] {
        viewports.indices.filter { viewports[$0].content.kind == .rotationTrack && !viewports[$0].composite }
    }

    /// Viewport `i`'s window: its radar's loaded volumes from the first one up to the one shown, in time order.
    func rotationWindow(_ i: Int) -> [LoadedVolume] {
        guard let shown = loaded(i) else { return [] }
        return volumes.filter { $0.siteID == shown.siteID && $0.time <= shown.time }.sorted { $0.time < $1.time }
    }

    /// The volumes of every rotation-track window (for a render waiting for their analysis).
    var rotationWindowKeys: [String] {
        var keys: [String] = []
        for i in rotationViewports { for v in rotationWindow(i) where !keys.contains(v.key) { keys.append(v.key) } }
        return keys
    }

    /// Asks for the frames the rotation-track views need: each window from the shown volume back to the first, then the
    /// radar's later volumes (stepping on grows the track), as many as the budget holds. Nothing without such a view.
    func scheduleRotationTracks() {
        let shown = rotationViewports
        rotationTracks.retain(Set(volumes.map(\.key)))
        rotationTracks.retainAccumulations(sites: Set(volumes.map(\.siteID)))
        guard !shown.isEmpty else {
            if !rotationTracks.isIdle { rotationTracks.want([]) }
            rotationTracks.overBudget = []
            return
        }
        var jobs: [RotationTrackStore.Job] = []
        var seen = Set<String>(), over = Set<String>()
        var bytes = 0
        func add(_ v: LoadedVolume, window: Bool) {
            guard !seen.contains(v.key), let job = rotationJob(v) else { return }
            seen.insert(v.key)
            let size = RotationTrackStore.estimatedBytes(v.volume)
            guard bytes + size <= RotationTrackStore.budget else {
                if window { over.insert(v.key) }
                return
            }
            bytes += size
            jobs.append(job)
        }
        let lines = shown.compactMap { i -> (line: [LoadedVolume], k: Int)? in
            guard let v = loaded(i) else { return nil }
            let line = volumes.filter { $0.siteID == v.siteID }.sorted { $0.time < $1.time }
            return line.firstIndex { $0.key == v.key }.map { (line, $0) }
        }
        for (line, k) in lines { for j in stride(from: k, through: 0, by: -1) { add(line[j], window: true) } }
        for (line, k) in lines { for j in line.indices where j > k { add(line[j], window: false) } }
        rotationTracks.overBudget = over
        rotationTracks.want(jobs)
    }

    /// Every rotation-track window has all its frames, or a volume cannot have one: snapshots and renders wait for
    /// this (after the windows' analysis), not for the volumes computed ahead.
    var rotationTracksSettled: Bool {
        rotationViewports.allSatisfy { i in
            rotationWindow(i).allSatisfy { v in
                switch rotationInput(v) {
                case .pending: false
                case .unavailable: true
                case .ready(let job): rotationTracks.frame(v.key, signature: job.signature) != nil || rotationTracks.overBudget.contains(v.key)
                }
            }
        }
    }

    /// A volume of some view's window changed (its analysis or its frame came in): those views are redrawn.
    func rotationWindowsContain(_ key: String) -> Bool {
        rotationViewports.contains { i in rotationWindow(i).contains { $0.key == key } }
    }

    /// A frame came in.
    func rotationFrameArrived(_ key: String) {
        guard rotationWindowsContain(key) else { return }
        rebuildDerived()
        notify([.scene, .info])
    }

    /// Viewport `i`'s window, its frames and their accumulation for the shown layer and sense.
    func rotationTrackState(_ i: Int) -> RotationTrackState? {
        guard case .rotationTrack(let p) = viewports[safe: i]?.content, let shown = loaded(i) else { return nil }
        let window = rotationWindow(i)
        var frames: [RotationTrackFrame] = [], leftOut: [(time: Date, reason: String)] = []
        var pending = 0
        for v in window {
            switch rotationInput(v) {
            case .pending: pending += 1
            case .unavailable(let why): leftOut.append((v.time, why))
            case .ready(let job):
                if let f = rotationTracks.frame(v.key, signature: job.signature) {
                    frames.append(f)
                } else if rotationTracks.overBudget.contains(v.key) {
                    leftOut.append((v.time, "over the memory budget"))
                } else {
                    pending += 1
                }
            }
        }
        let layer = Self.coreLayer(p.layer)
        // Per viewport too: two views of one radar at different times keep their own windows.
        let id = RotationTrackStore.accumulationID(site: shown.siteID, layer: layer) + "|\(i)"
        let track = rotationTracks.accumulation(id, layer: layer, frames: frames)
        let grid = track == nil ? nil : rotationTracks.gridLayer(id, sense: p.sense)
        let current = frames.first { $0.key == shown.key }
        return RotationTrackState(window: window, frames: frames, pending: pending, leftOut: leftOut, track: track, layer: grid,
                                  current: current)
    }

    nonisolated static func coreLayer(_ layer: RotationTrackLayer) -> RotationTrack.Layer {
        RotationTrack.Layer(bottom: layer.bounds.bottom, top: layer.bounds.top)
    }

    nonisolated static func coreSense(_ sense: RotationSense) -> RotationTrack.Sense {
        sense == .cyclonic ? .cyclonic : .anticyclonic
    }

    // MARK: Title, legend, messages

    /// "14:30–15:30Z, 13 volumes"; "14:30Z, 1 volume"; across midnight with the dates ("2009-06-28 23:30Z–2009-06-29 00:30Z").
    static func rotationWindowText(_ state: RotationTrackState) -> String {
        guard let first = state.window.first?.time, let last = state.window.last?.time else { return "no volumes" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let span = first == last ? clock(first)
            : calendar.isDate(first, inSameDayAs: last) ? String(clock(first).dropLast()) + "–" + clock(last)
            : Presentation.utcDateTime(first) + "–" + Presentation.utcDateTime(last)
        let n = state.frames.count, m = state.window.count
        return span + ", " + (n == m ? "\(n) volume" + (n == 1 ? "" : "s") : "\(n) of \(m) volumes")
    }

    /// "14:30Z".
    static func clock(_ t: Date) -> String {
        let s = Presentation.utcTime(t)
        return String(s.prefix(5)) + "Z"
    }

    /// The caption of the inputs: "ASHR ≥ 20 dBZ · dealiased velocity" (or how many volumes were not dealiased).
    static func rotationInputNote(_ state: RotationTrackState) -> String {
        let mask = RotationTrackStore.options.reflectivityMask.map { String(format: "echo ≥ %.0f dBZ", $0) } ?? "no echo mask"
        let input = state.notDealiased == 0 ? "dealiased velocity"
            : "velocity not dealiased in \(state.notDealiased) of \(state.frames.count) volumes"
        return mask + " · " + input
    }

    /// Viewport `i` showing a rotation track: the accumulated product grid, else why not (or that it is computing).
    func makeRotationTrackDerived(_ i: Int, _ base: ViewportDerived, loaded: LoadedVolume, parameters p: RotationTrackParameters,
                                  prefix: String) -> ViewportDerived {
        var d = base
        let volume = loaded.volume
        let scale = p.sense == .cyclonic ? VolumeColorScales.rotationCyclonic : VolumeColorScales.rotationAnticyclonic
        d.scale = scale
        d.defaultScale = scale
        d.dataTime = volume.nominalTime
        d.layer = nil
        d.volumeLayer = nil
        let what = Presentation.contentTitle(viewports[i].content)
        let site = Presentation.siteLabel(volume)
        guard !viewports[i].composite else {
            d.title = prefix + ["Composite", what].joined(separator: " · ")
            d.message = "A rotation track shows one radar: turn the composite off"
            return d
        }
        d.title = prefix + [site, "ASHR", what].joined(separator: " · ")
        guard let state = rotationTrackState(i) else { return d }
        let window = Self.rotationWindowText(state)
        let inputs = Self.rotationInputNote(state)
        let progress = state.pending > 0 ? " (\(state.pending) to come)" : ""
        d.colourNote = "max " + window + progress + " · " + inputs
        d.colourNoteShort = ["max " + window + progress, window]
        d.detail = Presentation.utcStamp(volume.nominalTime) + " · " + (d.colourNote ?? "")
        guard let layer = state.layer else {
            if state.pending > 0 {
                let waiting = state.window.count { v in if case .pending = rotationInput(v) { true } else { false } }
                d.message = waiting > 0
                    ? "Rotation track: waiting for the shear analysis of \(waiting) of \(state.window.count) volumes"
                    : "Computing the rotation track (\(state.pending) of \(state.window.count) volumes)…"
            } else {
                let reasons = Array(Set(state.leftOut.map(\.reason))).sorted().joined(separator: "; ")
                d.message = "No rotation track: " + (reasons.isEmpty ? "no volumes" : reasons)
            }
            return d
        }
        d.productGrids = [layer]
        return d
    }

    // MARK: Probe

    /// The rotation track under the cursor in viewport `i`: a probe line (the accumulated value and when it was reached,
    /// the shown volume's own), and the point's listing.
    func rotationProbe(_ i: Int, cursor: Cursor4D) -> (line: (value: String, context: String, hasValue: Bool), listing: [String])? {
        guard case .rotationTrack(let p) = viewports[safe: i]?.content, let loaded = loaded(i) else { return nil }
        guard let state = rotationTrackState(i), let track = state.track, let layer = state.layer else {
            return (("—", derived[safe: i]?.message ?? "computing", false), [])
        }
        guard let point = layer.grid.index(at: cursor.point) else { return (("—", "outside the track's grid", false), []) }
        let sense = Self.coreSense(p.sense)
        let listing = Self.rotationListing(track, point: point, state: state, sense: sense, layer: p.layer)
        func number(_ v: Float) -> String { String(format: "%.1f m/s/km", v) }
        switch track.coverage(at: point) {
        case .notSampled:
            return (("—", "not sampled (no beam in " + p.layer.title + " here, or no velocity)", false), listing)
        case .sampled:
            return (("—", "sampled, no shear value (" + Self.rotationInputNote(state) + ")", false), listing)
        case .shear:
            let v = track.value(sense, at: point)
            var context: [String] = []
            if let t = track.time(sense, at: point) { context.append("max at " + Self.clock(t)) }
            context.append("this volume " + Self.currentValueText(state.current, point: point, grid: track.grid, sense: sense, layer: p.layer))
            return ((number(v), context.joined(separator: " · "), true), listing)
        }
    }

    /// The shown volume's value at accumulation point `point` (its frame may lie on a smaller grid).
    static func currentValueText(_ frame: RotationTrackFrame?, point: Int, grid: GroundGrid, sense: RotationTrack.Sense,
                                 layer: RotationTrackLayer) -> String {
        guard let frame, let l = frame.frame.layer(coreLayer(layer)) else { return "not computed" }
        let x = grid.x(column: point % grid.nx), y = grid.y(row: point / grid.nx)
        guard let q = frame.frame.grid.index(x: x, y: y) else { return "not sampled" }
        switch l.coverage(at: q) {
        case .notSampled: return "not sampled"
        case .sampled: return "sampled, no shear value"
        case .shear: return String(format: "%.1f", l.value(sense, at: q))
        }
    }

    /// Every number of the track at one grid point, for the probe panel.
    static func rotationListing(_ track: RotationTrack.Accumulation, point p: Int, state: RotationTrackState, sense: RotationTrack.Sense,
                                layer: RotationTrackLayer) -> [String] {
        let x = track.grid.x(column: p % track.grid.nx), y = track.grid.y(row: p / track.grid.nx)
        var lines = [String(format: "Rotation track %@ (1 km grid point %.0f km from the radar)", layer.title, (x * x + y * y).squareRoot() / 1000)]
        lines.append("Window " + rotationWindowText(state) + (state.pending > 0 ? " (\(state.pending) to come)" : ""))
        switch track.coverage(at: p) {
        case .notSampled:
            lines.append("Not sampled: no beam centre in the layer here with velocity measured, in any volume")
        case .sampled:
            lines.append("Sampled in \(track.sampledFrames[p]) volumes, no shear value passing the mask")
        case .shear:
            for s in [RotationTrack.Sense.cyclonic, .anticyclonic] {
                let v = track.value(s, at: p)
                guard v.isFinite else { continue }
                lines.append(String(format: "Max %@ %.1f m/s/km", s == .cyclonic ? "cyclonic" : "anticyclonic", v)
                             + (track.time(s, at: p).map { " at " + clock($0) } ?? ""))
            }
            lines.append("Sampled in \(track.sampledFrames[p]) of \(state.frames.count) volumes")
        }
        lines.append("This volume: " + currentValueText(state.current, point: p, grid: track.grid, sense: sense, layer: layer))
        lines.append("Heights above the antenna; " + rotationInputNote(state))
        for (t, why) in state.leftOut.prefix(3) { lines.append("Left out: " + clock(t) + " (" + why + ")") }
        return lines
    }

    // MARK: Credit

    /// The window and inputs of the shown rotation tracks, for the credit line of the window and exported images.
    var rotationCredits: [String] {
        var out: [String] = []
        for i in rotationViewports {
            guard case .rotationTrack(let p) = viewports[i].content, let state = rotationTrackState(i), state.track != nil else { continue }
            let text = "Rotation track " + p.layer.title + ": LLSD ASHR max " + Self.rotationWindowText(state) + " · " + Self.rotationInputNote(state)
            if !out.contains(text) { out.append(text) }
        }
        return out
    }
}

extension ViewerModel {
    /// "rotation track 0–2 km: 13 of 13 volumes 14:30–15:30Z; max 14.2 m/s/km at 63.123 N 27.456 E (61 km) 14:55Z; 3 swaths
    /// ≥ 4" (`--render-png`'s viewport lines).
    func rotationSummary(_ i: Int) -> String? {
        guard case .rotationTrack(let p) = viewports[safe: i]?.content, let state = rotationTrackState(i), let track = state.track,
              let loaded = loaded(i) else { return nil }
        let sense = Self.coreSense(p.sense)
        var parts = ["rotation track " + p.layer.title + ": " + Self.rotationWindowText(state)]
        if let peak = track.peak(sense) {
            let at = LatLon(loaded.volume.site).point(x: peak.x, y: peak.y)
            parts.append(String(format: "max %.1f m/s/km at %.3f %@ %.3f %@ (%.0f km) ", peak.value, abs(at.latitude), at.latitude < 0 ? "S" : "N",
                                abs(at.longitude), at.longitude < 0 ? "W" : "E", (peak.x * peak.x + peak.y * peak.y).squareRoot() / 1000)
                         + Self.clock(peak.time))
        }
        let threshold = VolumeColorScales.rotationRange.lowerBound
        let swaths = track.swaths(sense, threshold: threshold)
        parts.append(String(format: "%d swath%@ ≥ %g", swaths.count, swaths.count == 1 ? "" : "s", threshold))
        if state.notDealiased > 0 { parts.append("\(state.notDealiased) volumes not dealiased") }
        return parts.joined(separator: "; ")
    }
}
