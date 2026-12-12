import AppKit
import Foundation
import RadarData
import RadarModel
import RadarRender

/// One viewport's own state. Everything it draws is derived from this and the loaded volumes.
struct ViewportState {
    var content: ViewportContent
    /// Quantities in order of preference: the first one the volume carries is shown.
    var quantities: [Quantity]
    /// The quantity shown; nil when the volume carries none of `quantities`.
    var quantity: Quantity?
    /// The sweep drawn (PPI content only).
    var sweepIndex: Int?
    /// Map camera (plan views).
    var camera: Camera?
    /// Key of the loaded volume shown (its time).
    var volumeKey: String?
    /// Vertical sections: the bearing kept when the line is re-centred on the cursor (MPR); nil = placed freely.
    var sectionBearing: Double?
    /// What E / L replaced (shown again when pressed a second time).
    var savedContent: (content: ViewportContent, quantities: [Quantity])?
    /// The radar shown (site id); nil = whichever radar the time step brings (one-radar sessions).
    var radar: String?
    /// The composite of the session's radars (its time is `volumeKey`'s).
    var composite = false

    init(content: ViewportContent = .ppi, quantities: [Quantity]) {
        self.content = content
        self.quantities = quantities
    }
}

/// What a viewport shows, derived from its state when that changes (never per frame or pointer move).
struct ViewportDerived {
    var layer: PPILayer?
    var volumeLayer: VolumeLayer?
    /// 3D: the quantity colouring the isosurfaces.
    var fusionLayer: VolumeLayer?
    /// 3D: the reflectivity that masks dual-pol presets.
    var maskLayer: VolumeLayer?
    /// The scale drawn (with any window/level range) and the quantity's default scale.
    var scale: ColorScale?
    var defaultScale: ColorScale?
    var title = ""
    var detail = ""
    var badge: TitleBadge?
    /// Further title pills: "derived", dealiasing warnings.
    var tags: [TitleBadge] = []
    var message: String?
    var dataTime: Date?
    /// The velocity colour range in effect ("colours ±16 m/s (adaptive)"), kept in the shorter title forms too.
    var colourNote: String?
    /// Shorter forms of `colourNote` for narrower strips, longest first (a hail map's levels without their sources).
    var colourNoteShort: [String] = []
    /// Low-confidence gates are dimmed in this view (dimming on, a velocity-family quantity, its VCONF present):
    /// the legend note "conf < 50 % dimmed", kept in the shorter title forms and reported with exported images.
    var lowConfidenceDimmed = false
    /// The composite drawn (multi-radar viewports).
    var composite: CompositeLayer?
    /// A hail map's grid (`HailMapStore`), drawn over the map.
    var productGrids: [ProductGridLayer] = []
}

/// The state of one viewer window: loaded volumes, the viewports and what each shows, links, the shared
/// cursor, colour ranges and the time loop. All mutations happen on the main thread and are cheap;
/// observers are told what changed.
final class ViewerModel {
    struct Change: OptionSet {
        let rawValue: Int
        /// The picture changed: rebuild the scene and request a frame.
        static let scene = Change(rawValue: 1)
        /// Text panels (probe, status, timeline, window title) changed.
        static let info = Change(rawValue: 2)
        /// The list of loaded volumes changed.
        static let list = Change(rawValue: 4)
        static let all: Change = [.scene, .info, .list]
    }

    let context: RenderContext
    var onChange: ((Change) -> Void)?
    /// Whether layout, links and lock are remembered (off for `--render-png`).
    let persists: Bool

    /// Loaded volumes, oldest first. All stay resident, so stepping and looping never wait for disk or decoding.
    private(set) var volumes: [LoadedVolume] = []

    // Viewports
    var layout: ViewportLayout = .single
    /// The ⌘1…⌘9 preset in effect (nil after a raw layout change).
    var protocolNumber: Int? = 1
    var viewports: [ViewportState] = [ViewportState(quantities: HangingProtocol.singlePPI.slots[0].quantities)]
    var derived: [ViewportDerived] = [ViewportDerived()]
    var focused = 0
    var links: ViewLinks = .all

    // Display options
    var smoothing = false
    var showRings = true
    var showSpokes = false
    var palettes: PaletteSet = .cvdSafe
    /// Window/level ranges per scale group (shared by every viewport showing that kind of quantity).
    var rangeOverrides: [ScaleGroup: ClosedRange<Double>] = [:]
    var coloursLocked = false
    var windowLevelDrag: WindowLevelDrag?
    // MARK: MCP (M7)
    /// The caller's map annotations (points, rays, rings, texts; `MCPAnnotations.swift`), drawn in every plan view.
    var userAnnotations: [MCPAnnotation] = []
    /// Place-name density in map views (`off` hides them; `dense` is for the renderer's rank cut-off).
    var placeLabels: MCPPlaceLabels = .normal
    /// `userAnnotations` as map lines and labels, made when the list changes (not on every scene build).
    var userAnnotationCache: (annotations: [MCPAnnotation], lines: [MapAnnotation])?
    /// The lightning overlay (see ViewerModel+Lightning).
    var lightning = LightningOverlayState()
    /// The surface station plots (see ViewerModel+Stations).
    var stations = StationOverlayState()
    /// The wind-shift front fitted to `stations.data`, per its generation (see ViewerModel+StationFront).
    var stationFrontCache: (generation: Int, front: BoundaryFront?)?
    /// The last observer placed from the keyboard (the form starts from it).
    var lastObserver = ObserverSpec(bearings: [], length: 50_000, radii: [10_000, 20_000, 30_000])

    // The shared 4D cursor
    var hover: (cursor: Cursor4D, viewport: Int)?
    var pinned: (cursor: Cursor4D, viewport: Int)?
    var loupe: (viewport: Int, loupe: GateLoupe)?

    // Volume views
    /// X was pressed: the next drag in a plan view draws the section.
    var sectionDrawArmed = false
    var sectionEdit: SectionEdit?
    var lastSectionViewport: Int?
    var sectionsFollowCursor = false
    /// Sections placed for a volume that only filled the empty views (`add(_:select: false)` arriving first), as
    /// placed: the first volume the views are then set to places them again unless they were moved meanwhile.
    var provisionalSections: [VerticalSectionParameters?]?
    /// The cameras the last automatic fit set and the radius it fitted. While the viewports still have exactly
    /// these cameras (nobody has panned or zoomed), a live volume that grows wider is fitted again.
    var autoFit: (cameras: [Camera?], radius: Double)?
    var interacting = false
    var interactionTimer: Timer?
    /// A 3D region being dragged on a plan view, and a 3D opacity-window drag.
    var regionEdit: RegionEdit?
    /// What MAX side panels showed under the cursors made over them (the probe reports the panel's value).
    var panelReadouts: [Cursor4D: (axis: MaxPanelAxis, sample: VolumeSample)] = [:]
    var opacityDrag: OpacityDrag?

    // Time loop
    var player = LoopPlayer()
    var loopRange = LoopRange()
    private(set) var isPlaying = false
    /// A loop being rendered (MCP render_animation): its frames share one velocity colour range, as while playing.
    var renderLoopKeys: [String]?
    private var playTimer: Timer?
    private var lastTick: CFTimeInterval = 0

    private(set) var statusMessage = ""
    private(set) var statusIsError = false
    private var noteTimer: Timer?
    private var ageTimer: Timer?

    /// Drawable size in pixels and the pixels per point (set by the view).
    var drawableSize = SIMD2<Double>(800, 600)
    var uiScale = 2.0

    /// Volumes kept per radar, and in all (several radars).
    static let maxLoaded = 36
    static let maxLoadedTotal = 144

    // Multi-radar session (see ViewerModel+Radars)
    /// The session's radars in the order they arrived, with their visibility and weight in composites.
    var radars: [SessionRadar] = []
    var compositeSettings = CompositeSettings()
    var dualDopplerCache: (key: [String], lines: [MapAnnotation])?

    /// Derived moments, cells and couplet measurements (see ViewerModel+Analysis).
    let analysis: AnalysisStore
    /// Model profiles and soundings per radar (see ViewerModel+Environment). Without persisted settings (offscreen
    /// renders, tests, headless MCP) nothing is fetched until asked.
    let environment: EnvironmentStore
    /// The POH and MESH maps of the loaded volumes (see ViewerModel+Hail).
    let hailMaps = HailMapStore()
    /// The rotation tracks' per-volume layers and their accumulations (see ViewerModel+RotationTrack).
    let rotationTracks = RotationTrackStore()

    init(context: RenderContext, persists: Bool = true) {
        self.context = context
        self.persists = persists
        analysis = AnalysisStore(context: context)
        var environmentPreferences = persists ? Preferences.environment : EnvironmentPreferences()
        if !persists { environmentPreferences.policy = .never }
        environment = EnvironmentStore(preferences: environmentPreferences)
        if persists {
            links = Preferences.links
            coloursLocked = Preferences.coloursLocked
            restoreLayout(Preferences.lastLayout)
            analysis.settings = Preferences.analysisSettings
            compositeSettings = Preferences.compositeSettings
        }
        analysis.onVolume = { [weak self] key, gpu in self?.installAnalysed(key, gpu: gpu) }
        analysis.onCells = { [weak self] in self?.cellsChanged() }
        hailMaps.onFrame = { [weak self] key in self?.hailMapArrived(key) }
        rotationTracks.onFrame = { [weak self] key in self?.rotationFrameArrived(key) }
        analysis.preferSoundingFreezingLevel = environment.preferences.preferSounding
        environment.onChange = { [weak self] site, changed in self?.environmentChanged(site: site, dataChanged: changed) }
        // The age badges count in 10 s steps under 5 minutes.
        ageTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTitles() }
        }
    }

    func notify(_ change: Change) {
        // Every change of the loaded list (add, replace, live updates, removal) reaches the analysis here.
        if change.contains(.list) {
            volumesChangedForAnalysis()
            refreshLightning()   // a no-op unless the overlay is on and the loaded span grew
            refreshStations()    // likewise
            refreshEnvironment()   // likewise: a new case (radar, span) is planned and fetched by the policy
        } else if change.contains(.info), let site = environmentSite, environment.cases[site] == nil {
            refreshEnvironment()   // another radar shown
        }
        onChange?(change)
    }

    // MARK: Volumes

    /// The loaded volume viewport `i` shows.
    func loaded(_ i: Int) -> LoadedVolume? {
        guard let key = viewports[safe: i]?.volumeKey else { return nil }
        return volumes.first { $0.key == key }
    }

    /// The focused viewport's volume.
    var current: LoadedVolume? { loaded(focused) }
    /// Position of the focused viewport's volume in `timeline`.
    var currentIndex: Int? {
        guard let key = viewports[safe: focused]?.volumeKey else { return nil }
        return timeline.firstIndex { $0.key == key }
    }

    /// Adds a volume (or replaces the one with the same key), keeping the list in time order. Viewports
    /// without a volume show it; with `select` the focused viewport (and the time-linked ones) move to it.
    func add(_ new: LoadedVolume, select: Bool) {
        if let existing = volumes.firstIndex(where: { $0.key == new.key }) {
            volumes[existing] = new
        } else {
            volumes.append(new)
        }
        volumes.sort { ($0.time, $0.key) < ($1.time, $1.key) }
        let shown = Set(viewports.compactMap(\.volumeKey))
        let site = new.siteID
        while volumes.count(where: { $0.siteID == site }) > Self.maxLoaded || volumes.count > Self.maxLoadedTotal {
            // Drop the oldest that is not on screen (of this radar while it has too many).
            let ofSite = volumes.count(where: { $0.siteID == site }) > Self.maxLoaded
            guard let drop = volumes.indices.first(where: {
                !shown.contains(volumes[$0].key) && volumes[$0].key != new.key && (!ofSite || volumes[$0].siteID == site)
            }) else { break }
            volumes.remove(at: drop)
        }
        let radarsChanged = syncRadars()
        pruneSamplers()
        if select || viewports.contains(where: { $0.volumeKey == nil }) {
            setTime(new.key, source: focused, onlyEmpty: !select)
        } else if shown.contains(new.key) || radarsChanged || viewports.contains(where: \.composite) {
            rebuildDerived()
            notify(.all)
        }
        notify(.list)
    }

    /// Analysis: volume `key` with its derived moments (the same sweeps and planes, plus the derived ones)
    /// replaces the loaded one. Viewports showing it re-resolve their quantity (dealiased velocity appears).
    func installAnalysed(_ key: String, gpu: GPUVolume) {
        guard let i = volumes.firstIndex(where: { $0.key == key }) else { return }
        let old = volumes[i]
        volumes[i] = LoadedVolume(key: old.key, reference: old.reference, gpu: gpu, timings: old.timings,
                                  attribution: old.attribution)
        volumes[i].parts = old.parts; volumes[i].live = old.live  // MARK: Live (M4)
        pruneSamplers()
        analysisInstalled(key)
    }

    func removeAll() {
        stopPlaying()
        volumes.removeAll()
        analysis.sync([], priority: nil)
        pruneSamplers()
        syncRadars()
        for i in viewports.indices {
            viewports[i].volumeKey = nil
            viewports[i].sweepIndex = nil
        }
        hover = nil
        pinned = nil
        loupe = nil
        rebuildDerived()
        notify(.all)
    }

    // MARK: Time

    /// Moves viewport `source` (and with linked time, every viewport) to volume `key`, keeping each
    /// viewport's quantity and, as far as possible, its elevation. `onlyEmpty`: only viewports without a volume.
    func setTime(_ key: String, source: Int, onlyEmpty: Bool = false) {
        guard volumes.contains(where: { $0.key == key }) else { return }
        let before = viewports.map(\.volumeKey)
        var after = onlyEmpty ? before : LinkLogic.times(before, source: source, key: key, links: links)
        for i in after.indices where after[i] == nil { after[i] = key }
        // Viewports of another radar show that radar's volume nearest in time.
        for i in after.indices where after[i] != before[i] { after[i] = matchedKey(after[i], viewport: i) }
        let firstData = before.allSatisfy { $0 == nil }
        let previousSite = loaded(focused)?.volume.site.id
        // The files of one command line load concurrently: sections placed for whichever finished first are placed
        // again for the volume shown, so the default section does not depend on the order they finished in.
        let provisional = onlyEmpty ? nil : provisionalSections
        if !onlyEmpty { provisionalSections = nil }
        var changed = false
        for i in viewports.indices where after[i] != before[i] {
            let reference = currentSweep(i)
            viewports[i].volumeKey = after[i]
            resolve(i, like: reference)
            changed = true
        }
        guard changed else { return }
        if firstData || viewports.contains(where: { $0.camera == nil }) || loaded(focused)?.volume.site.id != previousSite {
            resetView(notifying: false)
            placeSections()
            if firstData && onlyEmpty { provisionalSections = sectionViewports.map { sectionParameters($0) } }
        } else if let provisional, provisional == sectionViewports.map({ sectionParameters($0) }) {
            placeSections()
        } else {
            // Auto-height sections re-fit to the new volume.
            for i in sectionViewports where sectionParameters(i)?.autoHeight == true {
                if let p = sectionParameters(i), let top = autoTop(p, viewport: i) {
                    var q = p
                    q.top = top
                    viewports[i].content = .verticalSection(q)
                }
            }
        }
        followSelectedCell()
        rebuildDerived()
        notify(.all)
    }

    /// ←/→: the previous or next volume of the focused viewport's radar.
    func stepVolume(_ delta: Int) {
        stopPlaying()
        guard let index = currentIndex else { return }
        let next = index + delta
        let line = timeline
        guard line.indices.contains(next) else {
            note(delta > 0 ? "Newest loaded volume" : "Oldest loaded volume")
            return
        }
        setTime(line[next].key, source: focused)
    }

    /// Timeline scrubbing and ⇧-scroll (index into `timeline`).
    func showVolume(at index: Int) {
        let line = timeline
        guard line.indices.contains(index) else { return }
        setTime(line[index].key, source: focused)
    }

    func showVolume(key: String) {
        setTime(key, source: focused)
    }

    // MARK: Loop

    /// The volumes in the loop range (indices into `timeline`).
    var loopIndices: Range<Int> { loopRange.indices(count: timeline.count) }

    func togglePlay() {
        if isPlaying {
            stopPlaying()
            return
        }
        let range = loopIndices
        guard range.count > 1 else {
            note("Load more volumes to loop (File ▸ Load Last Hour)")
            return
        }
        let index = currentIndex ?? range.upperBound - 1
        player.start(at: range.contains(index) ? index - range.lowerBound : 0)
        if !range.contains(index) { showVolume(at: range.lowerBound) }
        isPlaying = true
        lastTick = CACurrentMediaTime()
        playTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // The loop's frames share one velocity colour range (`loopVelocityLimit`).
        rebuildDerived()
        notify([.scene, .info])
    }

    func stopPlaying() {
        playTimer?.invalidate()
        playTimer = nil
        if isPlaying {
            isPlaying = false
            rebuildDerived()
            notify([.scene, .info])
        }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let wall = min(0.25, now - lastTick)
        lastTick = now
        let range = loopIndices
        guard range.count > 1 else {
            stopPlaying()
            return
        }
        let line = timeline
        let times = line[range].map(\.time)
        let index = range.lowerBound + player.advance(by: wall, times: times)
        if line[index].key != viewports[focused].volumeKey {
            setTime(line[index].key, source: focused)
        }
    }

    func toggleRock() {
        player.mode = player.mode == .loop ? .rock : .loop
        note(player.mode == .rock ? "Rock: back and forth" : "Loop: oldest to newest")
    }

    func changeLoopSpeed(_ delta: Int) {
        let speeds = LoopPlayer.speeds
        let index = speeds.firstIndex { $0 >= player.speed } ?? speeds.count - 1
        player.speed = speeds[max(0, min(speeds.count - 1, index + delta))]
        note("Loop speed \(Presentation.loopSpeed(player.speed))")
    }

    func changeLoopLength(_ delta: Int) {
        let line = timeline
        guard line.count > 1 else {
            note("Load more volumes to loop")
            return
        }
        loopRange = loopRange.adjusted(by: delta, count: line.count)
        let range = loopIndices
        let span = line[range.upperBound - 1].time.timeIntervalSince(line[range.lowerBound].time)
        note("Loop: newest \(range.count) of \(line.count) volumes (\(Int((span / 60).rounded())) min)")
        if isPlaying, let index = currentIndex {
            player.start(at: range.contains(index) ? index - range.lowerBound : 0)
        }
    }

    // MARK: Status

    /// A transient note in the status bar.
    func note(_ message: String, isError: Bool = false, duration: TimeInterval = 3) {
        statusMessage = message
        statusIsError = isError
        noteTimer?.invalidate()
        noteTimer = Timer.scheduledTimer(withTimeInterval: isError ? max(duration, 8) : duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.statusMessage = ""
                self?.notify(.info)
            }
        }
        notify(.info)
    }
}

// MARK: Live (M4)

extension ViewerModel {
    /// Puts `new` in place of the volume with the same key (or adds it) without touching cameras, layout,
    /// links or the cursor: viewports showing it keep their quantity and their sweep slot (elevation, gate
    /// length, terrain-following), so a live volume can change under them sweep by sweep. `preferred` names the
    /// slot a viewport should return to once it carries the quantity again (dual-pol arriving after the first
    /// sweeps); meanwhile the nearest sweep that carries it is shown. With `follow`, the focused viewport (and
    /// the time-linked ones) move to it.
    func replaceVolume(_ new: LoadedVolume, follow: Bool, preferred: [Int: SweepSlot] = [:]) {
        var slots: [Int: SweepSlot] = preferred
        for i in viewports.indices where viewports[i].volumeKey == new.key && slots[i] == nil {
            if let sweep = currentSweep(i) { slots[i] = SweepSlot(sweep) }
        }
        if let index = volumes.firstIndex(where: { $0.key == new.key }) {
            volumes[index] = new
        } else {
            volumes.append(new)
        }
        volumes.sort { ($0.time, $0.key) < ($1.time, $1.key) }
        syncRadars()
        pruneSamplers()
        for i in viewports.indices where viewports[i].volumeKey == new.key {
            resolve(i, like: slots[i]?.likeSweep)
            guard let target = slots[i], viewports[i].content.kind == .ppi, let q = viewports[i].quantity else { continue }
            let sweeps = new.volume.sweeps
            if let slot = sweeps.indices.first(where: { target.matches(sweeps[$0]) && sweeps[$0].moments[q] != nil }) {
                viewports[i].sweepIndex = slot
            }
        }
        if follow, viewports[safe: focused]?.volumeKey != new.key || viewports.contains(where: { $0.volumeKey == nil }) {
            setTime(new.key, source: focused)
        }
        // A live volume starts with whichever sweep arrived first (it may be a short or vertical one): while the
        // view is still the automatic fit, fit again once the volume reaches further.
        if let fit = autoFit, fit.cameras == viewports.map(\.camera), let volume = current?.volume,
           Self.coverageRadius(of: volume) > fit.radius * 1.05 {
            resetView(notifying: false)
        }
        rebuildDerived()
        notify(.all)
    }

    /// Drops volumes from the timeline (live mode's retained-volume cap); never one a viewport shows.
    func removeVolumes(keys: [String]) {
        let shown = Set(viewports.compactMap(\.volumeKey))
        let drop = Set(keys).subtracting(shown)
        guard !drop.isEmpty else { return }
        volumes.removeAll { drop.contains($0.key) }
        syncRadars()
        pruneSamplers()
        notify([.list, .info])
    }
}
