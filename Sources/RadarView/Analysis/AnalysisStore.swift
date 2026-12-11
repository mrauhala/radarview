import Foundation
import RadarCore
import RadarModel
import RadarRender
import Synchronization

/// Serialisable analysis state (part of the viewer's view and tool state).
nonisolated struct AnalysisSettings: Codable, Hashable, Sendable {
    /// Velocity shown dealiased (VRADDH) rather than raw (VRADH).
    var dealiased = true
    var motion: StormMotion = .vad
    /// Cell outlines and tracks on plan views.
    var cellsShown = false
    var cellThreshold = 35.0
    /// Segment every volume on the sweeps common to all (trends compare like with like).
    var likeWithLike = true
    /// Plan views stay centred on the selected cell while the loop plays.
    var followCell = false
    var selectedTrack: Int?
    var cellPanel = false
    var vadPanel = false
    var qvpPanel = false
    var calipers: [CaliperRequest] = []
    /// Dealiasing chained to the previous volume of the radar (`AnalysisStore`: temporal continuity).
    var chainVolumes = true
    /// Low-confidence dealiased gates (VCONF < 50) dimmed in VRADDH and SRV plan views.
    var dimLowConfidence = false
    var dealiasPanel = false
    var shearMask: ShearConfidenceMask = .automatic
    /// LLSD kernel: standard (2.5 × 0.75 km after a 3×3 median) or fine (1.0 × 0.5 km, no median).
    var shearKernel: ShearKernel = .standard
    /// Velocity colour range: nil = adaptive (`VelocityRange`: 99th percentile of the echo's |V|, ±8…±100 m/s).
    /// The user's window/level range of the velocity group overrides both.
    var adaptiveVelocityRange = true
    /// Dealiasing first guess from the environment's wind profile (off by default; see `EnvironmentFirstGuess`).
    var dealiasFirstGuess: EnvironmentFirstGuess = .off

    init() {}

    /// Settings saved by an older version lack the newer keys: those take their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AnalysisSettings()
        dealiased = try c.decodeIfPresent(Bool.self, forKey: .dealiased) ?? d.dealiased
        motion = try c.decodeIfPresent(StormMotion.self, forKey: .motion) ?? d.motion
        cellsShown = try c.decodeIfPresent(Bool.self, forKey: .cellsShown) ?? d.cellsShown
        cellThreshold = try c.decodeIfPresent(Double.self, forKey: .cellThreshold) ?? d.cellThreshold
        likeWithLike = try c.decodeIfPresent(Bool.self, forKey: .likeWithLike) ?? d.likeWithLike
        followCell = try c.decodeIfPresent(Bool.self, forKey: .followCell) ?? d.followCell
        selectedTrack = try c.decodeIfPresent(Int.self, forKey: .selectedTrack)
        cellPanel = try c.decodeIfPresent(Bool.self, forKey: .cellPanel) ?? d.cellPanel
        vadPanel = try c.decodeIfPresent(Bool.self, forKey: .vadPanel) ?? d.vadPanel
        qvpPanel = try c.decodeIfPresent(Bool.self, forKey: .qvpPanel) ?? d.qvpPanel
        calipers = try c.decodeIfPresent([CaliperRequest].self, forKey: .calipers) ?? d.calipers
        chainVolumes = try c.decodeIfPresent(Bool.self, forKey: .chainVolumes) ?? d.chainVolumes
        dimLowConfidence = try c.decodeIfPresent(Bool.self, forKey: .dimLowConfidence) ?? d.dimLowConfidence
        dealiasPanel = try c.decodeIfPresent(Bool.self, forKey: .dealiasPanel) ?? d.dealiasPanel
        shearMask = try c.decodeIfPresent(ShearConfidenceMask.self, forKey: .shearMask) ?? d.shearMask
        shearKernel = try c.decodeIfPresent(ShearKernel.self, forKey: .shearKernel) ?? d.shearKernel
        adaptiveVelocityRange = try c.decodeIfPresent(Bool.self, forKey: .adaptiveVelocityRange) ?? d.adaptiveVelocityRange
        dealiasFirstGuess = try c.decodeIfPresent(EnvironmentFirstGuess.self, forKey: .dealiasFirstGuess) ?? d.dealiasFirstGuess
    }
}

/// A couplet measurement the user asked for: near a point (auto-find) or between two gates.
nonisolated struct CaliperRequest: Codable, Hashable, Sendable {
    var volumeKey: String
    var sweepIndex: Int
    var from: LatLon
    /// nil: find the couplet within `CoupletCaliper.Options.searchRadius` of `from`.
    var to: LatLon?
    /// The velocity measured: the one the viewport shows (nil: dealiased if present, else VRADH).
    var quantity: Quantity? = nil
}

/// Key of the cached cell annotations of one frame.
struct CellAnnotationKey: Hashable {
    var frame: Int
    var selectedTrack: Int?
}

/// The dealiaser's verdict on one picked gate: its fold number (VFOLD) and confidence (VCONF, 0…100); nil where
/// the volume has no such field (raw velocity, a trusted provider VRADDH).
nonisolated struct CaliperGateCheck: Sendable, Hashable {
    var fold: Int?
    var confidence: Double?
}

/// A measured couplet with its caveats.
nonisolated struct CaliperResult: Sendable {
    var request: CaliperRequest
    var measurement: CoupletCaliper.Measurement?
    var warnings: [String]
    var outbound = CaliperGateCheck()
    var inbound = CaliperGateCheck()

    /// Rotation (cyclonic or anticyclonic), not convergence or divergence along the beam.
    var isRotational: Bool { measurement.map { $0.sense == .cyclonic || $0.sense == .anticyclonic } ?? false }
}

/// Derived moments of every loaded volume, computed in the background, one volume at a time (the shown one
/// first), and cached per volume (the SRV per storm motion, LLSD per confidence-mask mode); the cells of the
/// loaded series; the couplet measurements. Nothing here runs on the frame path: results are installed into the
/// model as volumes with more planes (`GPUVolume.augmenting`), and the scene is rebuilt once per result.
///
/// **Chained dealiasing** (`AnalysisSettings.chainVolumes`, on by default). The dealiaser takes the previous
/// volume's dealiased velocity as a reference for its low-Nyquist sweeps (`VelocityDealiaser.dealias(previous:)`).
/// Rule, so that a volume's result depends on the loaded series and not on the order of work:
/// - A *run* is the time-ordered volumes of one radar with gaps of at most 15 min (`maximumPreviousAge`); a
///   volume's *predecessor* is the run's volume just before it (same radar, earlier, ≤ 15 min; equal times:
///   the larger key).
/// - A volume's dealiasing is *final* when it was computed with its predecessor's final result as `previous:` —
///   or without one when it has no predecessor (the first of a run). So every run is chained forward from its
///   first volume.
/// - Work order: the shown volume first, then outwards in time. A volume whose predecessor is not final yet is
///   dealiased *provisionally* without it (shown at once, tagged "provisional") and recomputed lazily as soon as
///   the predecessor is final; a volume whose predecessor is final is computed final directly. Nothing waits on
///   the chain: every frame gets a result in one pass, the chain catches up behind it.
/// - A recomputed predecessor (replaced live volume, a volume loaded into a gap) makes its successors stale and
///   they are recomputed; dropping older volumes does not (a result chained from a volume no longer loaded
///   stays final: live mode drops the oldest volumes while it adds new ones at the end, which simply chain from
///   the previous newest).
///
/// **Cancellation.** Work nobody will read stops: the running analysis when its volume is removed or replaced
/// (`sync`, also `ViewerModel.removeAll` when the session is cleared), the running cell analysis when one of its
/// volumes is removed, and both when the store is released with its model (`deinit`; the background tasks hold
/// the store weakly). The long loops check at a coarse grain (per sweep and pass, `VelocityDealiaser`), so the
/// checks cost nothing and a cancelled computation ends within about one sweep's work.
final class AnalysisStore {
    struct Entry {
        /// The volume as loaded, and its analysis made from it.
        var base: GPUVolume
        var key: String
        var site: String
        var time: Date
        var analysis: VolumeAnalysis?
        var augmented: GPUVolume?
        /// The storm motion SRV was computed with.
        var motion: StormMotion?
        /// Bumped whenever this volume's dealiased velocity is (re)computed; successors chained from an older
        /// generation are stale.
        var generation = 0
    }

    /// What `compute` does for one volume.
    nonisolated enum Job: Equatable, Sendable {
        /// Everything, the dealiasing chained to `previous` (nil: none) — final.
        case full(previous: String?)
        /// Everything, dealiased without the previous volume because it is not final yet.
        case provisional
        /// SRV and LLSD only (the storm motion or the shear mask changed).
        case products
    }

    var settings = AnalysisSettings()
    private(set) var entries: [String: Entry] = [:]
    /// Keys in the order of the loaded volumes, and the shown one (work starts there).
    private var order: [String] = []
    private var priority: String?
    private var busy: String?
    /// The volume being analysed in the background, the flag that stops it and its task.
    private var running: (base: GPUVolume, flag: CancellationFlag, task: Task<Void, Never>)?
    /// Calls waiting for the analysis (`MCPToolbox.waitForAnalysis`): while any waits, the work runs at user-initiated
    /// priority — a caller is blocked on it, and at utility priority a busy machine starves it for minutes.
    private var waiting = 0
    /// The computations in flight, set when the store is released (`deinit`).
    nonisolated let work = AnalysisWork()
    /// Volumes whose GPU upload of the derived planes failed (not retried until the volume is replaced).
    private var failed: Set<String> = []
    private var generations = 0
    /// Offscreen renders: nothing starts in the background; `runAllNow` does the work on the calling thread.
    var synchronous = false
    private let context: RenderContext
    /// The augmented volume of `key` is ready (main thread).
    var onVolume: ((String, GPUVolume) -> Void)?
    /// New cells or tracks.
    var onCells: (() -> Void)?

    // Cells
    private(set) var cells: CellAnalysis? {
        didSet { cellAnnotations.removeAll() }
    }
    /// Plan-view annotations of the cells by (frame, selected track): built once, not every frame.
    var cellAnnotations: [CellAnnotationKey: [MapAnnotation]] = [:]
    private var cellCache: [String: CellFrame] = [:]
    private var cellsBusy = false
    /// The volumes and signature of the cell analysis running in the background and the flag that stops it.
    private var cellsRunning: (keys: Set<String>, signature: String, flag: CancellationFlag)?
    private var cellInputs: (signature: String, volumes: [(key: String, volume: RadarVolume)])?
    private var cellSignature = ""
    /// Tests only: awaited by each cell run before it computes, so a test can change the series while a run is known
    /// to have started and not finished.
    var cellsRunGate: (@Sendable () async -> Void)?

    /// The user's freezing level (m MSL) for POH: for this session only (a freezing level is a fact of one day;
    /// it is not saved with the settings). Nil: the environment's, else each volume's bright-band estimate.
    var userFreezingLevel: Double?

    /// The environment of each volume (`EnvironmentStore`, per volume key): storm motions and wind profile for the
    /// analysis, and the freezing-level candidates.
    var environment: [String: VolumeEnvironmentInputs] = [:]
    var environmentFreezing: [String: VolumeFreezingInputs] = [:]
    /// The user picked the nearest sounding's freezing level over the model's.
    var preferSoundingFreezingLevel = false

    /// The freezing level of `key` by the precedence rule (`FreezingLevel.choose`): the user's, else the model's
    /// at the radar (or the nearest sounding's when picked), else a confident bright-band estimate; the others as
    /// cross-checks. Nil when there is none (POH undefined).
    func freezingChoice(_ key: String?) -> FreezingLevelChoice? {
        let inputs = key.flatMap { environmentFreezing[$0] }
        return FreezingLevel.choose(user: userFreezingLevel, model: inputs?.model, sounding: inputs?.sounding,
                                    preferSounding: preferSoundingFreezingLevel, brightBand: analysis(key)?.freezingLevel)
    }

    /// The freezing level POH uses for `key` (m MSL; `freezingChoice`), nil when there is none.
    func freezingLevel(_ key: String?) -> Double? {
        freezingChoice(key)?.height
    }

    /// The 0 °C surface over the area when the model's value is the one used (POH takes it at each column).
    func freezingField(_ key: String?) -> IsothermSurface? {
        guard let choice = freezingChoice(key), choice.used.origin == .model else { return nil }
        return key.flatMap { environmentFreezing[$0]?.field }
    }

    /// The −20 °C height for the hail indices of `key` (m MSL at the radar, with its surface when sloping): the
    /// nearest sounding's when the freezing level is taken from it, else the model's (also under a user's or a
    /// bright-band freezing level, which have no −20 °C partner); nil without an environment, or without a
    /// freezing level (the indices need both).
    func minus20(_ key: String?) -> (candidate: FreezingLevelCandidate, field: IsothermSurface?)? {
        guard let choice = freezingChoice(key), let inputs = key.flatMap({ environmentFreezing[$0] }) else { return nil }
        if choice.used.origin == .sounding { return inputs.minus20Sounding.map { ($0, nil) } }
        return inputs.minus20Model.map { ($0, inputs.minus20Field) }
    }

    // Couplet caliper
    private(set) var calipers: [CaliperResult] = []
    /// ⇧R was pressed: the next click or drag on a velocity PPI measures.
    var caliperArmed = false

    init(context: RenderContext) {
        self.context = context
    }

    deinit {
        work.cancelAll()
    }

    // MARK: Volumes

    /// The loaded volumes changed: analyse new ones (`priority` first), forget removed ones.
    func sync(_ volumes: [LoadedVolume], priority: String?) {
        let keys = Set(volumes.map(\.key))
        entries = entries.filter { keys.contains($0.key) }
        for v in volumes {
            if let e = entries[v.key], e.base === v.gpu || e.augmented === v.gpu { continue }
            generations += 1
            failed.remove(v.key)
            entries[v.key] = Entry(base: v.gpu, key: v.key, site: Self.siteID(v.volume), time: v.time, generation: generations)
        }
        order = volumes.map(\.key)
        self.priority = priority
        // The volume being analysed was removed or replaced: its result would be discarded, so stop it now.
        if let busy, let running, entries[busy]?.base !== running.base { running.flag.set() }
        if let cellsRunning, !cellsRunning.keys.isSubset(of: keys) { cellsRunning.flag.set() }
        pump()
    }

    func analysis(_ key: String?) -> VolumeAnalysis? { key.flatMap { entries[$0]?.analysis } }

    /// Whether `key`'s shear products were made with the current LLSD settings (mask and kernel): after a change
    /// the old products stay shown until the recomputation replaces them.
    func shearCurrent(_ key: String) -> Bool {
        analysis(key).map { $0.shearMask == settings.shearMask && $0.shearKernel == settings.shearKernel } ?? false
    }

    /// Volumes still waiting for their derived moments, or for the final (chained) dealiasing.
    var pendingCount: Int {
        let planner = chainPlanner
        let finals = planner.finality()
        return entries.keys.count { $0 != busy && !failed.contains($0) && planner.job(for: $0, finals: finals) != nil } + (busy != nil ? 1 : 0)
    }

    /// A new storm motion: SRV is recomputed for every analysed volume (cheap), the shown one first. One set by hand
    /// (`fixed`) belongs to the event loaded now (`motionScope`).
    func setMotion(_ motion: StormMotion, priority: String?, volumes: [LoadedVolume]) {
        settings.motion = motion
        if case .fixed = motion { motionScope = loadedScope } else { motionScope = nil }
        self.priority = priority ?? self.priority
        pump()
    }

    /// The event a storm motion set by hand belongs to: the radars and span loaded when it was set, joined by the same
    /// event opened again (`keepsManualMotion`). Nil when nothing was loaded then, or when the motion came back with the
    /// settings of an earlier session: no event is known to be its own.
    private(set) var motionScope: EventScope?

    /// The radars and time span of the loaded volumes; nil when none is loaded.
    var loadedScope: EventScope? {
        guard let first = entries.values.first else { return nil }
        let times = entries.values.map(\.time)
        return EventScope(sites: entries.values.map(\.site), start: times.min() ?? first.time, end: times.max() ?? first.time)
    }

    /// An event is being opened (`ViewerModel.stormMotionForEvent`): whether a storm motion set by hand may stay. It
    /// stays only for the same event (`EventScope.sameEvent`), which then joins its scope; true when no motion was set
    /// by hand.
    func keepsManualMotion(for event: EventScope) -> Bool {
        guard case .fixed = settings.motion else { return true }
        guard let scope = motionScope, scope.sameEvent(as: event) else { return false }
        motionScope = scope.union(event)
        return true
    }

    /// New environment inputs (or the first-guess setting changed): SRV made from the environment and dealiasing
    /// with its first guess are recomputed where they depend on it, the shown one first.
    func environmentChanged(priority: String?) {
        self.priority = priority ?? self.priority
        pump()
    }

    /// Whether the analysis of `key` is current with the environment: SRV from the environment made with the
    /// present inputs, the dealiasing first guess as the setting wants it.
    private func environmentCurrent(_ e: Entry) -> (products: Bool, dealias: Bool) {
        guard let a = e.analysis else { return (false, false) }
        let inputs = environment[e.key]
        let modelMotion: Bool
        switch settings.motion {
        case .model: modelMotion = true
        case .vad: modelMotion = !(a.meanWind?.deepEnough ?? false)
        case .fixed: modelMotion = false
        }
        let products = !modelMotion || a.environmentStamp == (inputs?.motions == nil ? nil : inputs?.stamp)
        let wanted: Int? = settings.dealiasFirstGuess != .off && inputs?.windProfile != nil ? inputs?.stamp : nil
        return (products, a.dealiasFirstGuessStamp == wanted && (wanted == nil || a.dealiasFirstGuessMode == settings.dealiasFirstGuess))
    }

    /// Chaining on or off, or a new LLSD mask mode: affected volumes are recomputed, the shown one first.
    func settingsChanged(priority: String?) {
        self.priority = priority ?? self.priority
        pump()
    }

    // MARK: Chain

    /// The chaining rule over the current entries.
    var chainPlanner: DealiasChainPlanner {
        DealiasChainPlanner(nodes: entries.mapValues { e in
            let current = environmentCurrent(e)
            return DealiasChainPlanner.Node(key: e.key, site: e.site, time: e.time, generation: e.generation, chain: e.analysis?.chain,
                                            productsCurrent: e.analysis.map {
                                                e.motion == settings.motion && $0.shearMask == settings.shearMask && $0.shearKernel == settings.shearKernel
                                            } ?? false
                                                && current.products,
                                            dealiasCurrent: e.analysis == nil || current.dealias)
        }, chaining: settings.chainVolumes)
    }

    /// The volume just before `key` in its run (see the type's documentation), when chaining is on.
    func predecessor(of key: String) -> String? { chainPlanner.predecessor(of: key) }

    /// Whether each analysed volume's dealiasing is final under the current settings and series.
    func finality() -> [String: Bool] { chainPlanner.finality() }

    /// The work `key` needs now; nil when it is up to date or must wait for its predecessor.
    func job(for key: String, finals: [String: Bool]) -> Job? { chainPlanner.job(for: key, finals: finals) }

    /// The final, provisional or pending state of `key`'s dealiasing, for the title strip and the details panel.
    enum ChainState: Equatable {
        case unchained
        case first
        case chained(previous: Date)
        case provisional(waitingFor: Date?)
    }

    func chainState(_ key: String?) -> ChainState? {
        guard let key, let e = entries[key], let a = e.analysis else { return nil }
        guard settings.chainVolumes else { return .unchained }
        let planner = chainPlanner
        if planner.finality()[key] == true {
            if let t = a.chain.previousTime, a.chain.previousKey != nil { return .chained(previous: t) }
            return .first
        }
        return .provisional(waitingFor: planner.predecessor(of: key).flatMap { entries[$0]?.time })
    }

    /// The next job: the shown volume first, then outwards in time (ties: the earlier first).
    private func nextJob() -> (String, Job)? {
        let planner = chainPlanner
        let finals = planner.finality()
        let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let centre = priority.flatMap { position[$0] } ?? 0
        let candidates = entries.keys.filter { $0 != busy && !failed.contains($0) }.sorted {
            let a = abs((position[$0] ?? 0) - centre), b = abs((position[$1] ?? 0) - centre)
            return a != b ? a < b : (position[$0] ?? 0) < (position[$1] ?? 0)
        }
        for key in candidates {
            if let job = planner.job(for: key, finals: finals) { return (key, job) }
        }
        return nil
    }

    /// Inputs of `job` on `key`, taken on the main thread.
    private func inputs(_ key: String, _ job: Job) -> (Entry, previous: (key: String, volume: RadarVolume, time: Date, generation: Int)?)? {
        guard let entry = entries[key] else { return nil }
        guard case .full(let p?) = job, let pe = entries[p], let pa = pe.analysis else { return (entry, nil) }
        return (entry, (p, pa.applied(to: pe.base.volume), pe.time, pe.generation))
    }

    private func pump() {
        guard busy == nil, !synchronous, let (key, job) = nextJob(), let (entry, previous) = inputs(key, job) else { return }
        busy = key
        let base = entry.base, prior = job == .products ? entry.analysis : nil
        let motion = settings.motion, mask = settings.shearMask, kernel = settings.shearKernel, context = context
        let provisional = job == .provisional, inputs = environment[key], guess = settings.dealiasFirstGuess
        let flag = CancellationFlag(), work = work
        work.begin(flag)
        // The store weakly: released with its model, it cancels the work (`deinit`) and nothing more is queued.
        let task = Task.detached(priority: waiting > 0 ? .userInitiated : .utility) { [weak self] in
            let result = Self.compute(base: base, products: prior, motion: motion, shearMask: mask, shearKernel: kernel,
                                      previous: previous.map { ($0.volume, $0.key, $0.time, $0.generation) },
                                      provisional: provisional, context: context, environment: inputs, firstGuess: guess,
                                      isCancelled: { flag.isSet })
            let cancelled = flag.isSet
            work.returned(flag)
            await self?.finish(key, base: base, job: job, motion: motion, result: cancelled ? nil : result, cancelled: cancelled)
            // After `finish` (which starts the next job): `work` is idle only when nothing runs or is about to.
            work.end(flag)
        }
        running = (base, flag, task)
    }

    /// A call waits for the analysis (`MCPToolbox.waitForAnalysis`; balanced by `endWaiting`): the running work is
    /// raised to user-initiated priority, and so is the next until no call waits.
    func beginWaiting() {
        waiting += 1
        running?.task.escalatePriority(to: .userInitiated)
    }

    func endWaiting() {
        waiting = max(0, waiting - 1)
    }

    private func finish(_ key: String, base: GPUVolume, job: Job, motion: StormMotion, result: (VolumeAnalysis, GPUVolume)?,
                        cancelled: Bool = false) {
        busy = nil
        running = nil
        defer { pump() }
        guard var entry = entries[key], entry.base === base else { return }
        guard let (analysis, augmented) = result else {
            // A cancelled computation's volume is gone (replaced or removed): nothing failed.
            if !cancelled { failed.insert(key) }
            return
        }
        entry.analysis = analysis
        entry.augmented = augmented
        entry.motion = motion
        if job != .products {
            generations += 1
            entry.generation = generations
        }
        entries[key] = entry
        onVolume?(key, augmented)
    }

    /// Full analysis (dealiased with `previous` when given), or SRV and LLSD only (`products`: the earlier
    /// analysis, when the storm motion or the shear mask changed), and the augmented volume.
    nonisolated static func compute(base: GPUVolume, products: VolumeAnalysis?, motion: StormMotion,
                                    shearMask: ShearConfidenceMask, shearKernel: ShearKernel = .standard,
                                    previous: (volume: RadarVolume, key: String, time: Date, generation: Int)?,
                                    provisional: Bool, context: RenderContext, environment: VolumeEnvironmentInputs? = nil,
                                    firstGuess: EnvironmentFirstGuess = .off,
                                    isCancelled: @escaping @Sendable () -> Bool = { false }) -> (VolumeAnalysis, GPUVolume)? {
        var analysis: VolumeAnalysis
        if var a = products {
            let applied = a.applied(to: base.volume)
            let (vector, title, fromEnvironment) = VolumeAnalyzer.stormMotion(motion, meanWind: a.meanWind, environment: environment?.motions)
            let srv = VolumeAnalyzer.stormRelative(applied, motion: vector)
            for i in a.derived.indices { a.derived[i][.stormRelativeVelocity] = srv.moments[i] }
            a.motion = vector
            a.motionTitle = title
            a.motionFromEnvironment = fromEnvironment
            a.environmentStamp = environment?.motions == nil ? nil : environment?.stamp
            a.timings.stormRelative = srv.milliseconds
            if a.shearMask != shearMask || a.shearKernel != shearKernel {
                let shear = VolumeAnalyzer.shear(applied, shearMask: shearMask, kernel: shearKernel, isCancelled: isCancelled)
                for i in a.derived.indices {
                    a.derived[i][.azimuthalShear] = shear.moments[i]?[.azimuthalShear]
                    a.derived[i][.radialShear] = shear.moments[i]?[.radialShear]
                }
                a.shear = shear.info
                a.shearMask = shearMask
                a.shearKernel = shearKernel
                a.timings.shear = shear.milliseconds
            }
            analysis = a
        } else {
            analysis = VolumeAnalyzer.analyze(base.volume, motion: motion, previous: previous?.volume, shearMask: shearMask,
                                              shearKernel: shearKernel, environment: environment, dealiasFirstGuess: firstGuess,
                                              isCancelled: isCancelled)
            analysis.chain = DealiasChainLink(previousKey: previous?.key, previousTime: previous?.time,
                                              previousGeneration: previous?.generation ?? 0, provisional: provisional)
        }
        guard !isCancelled() else { return nil }
        let t = ContinuousClock.now
        guard let gpu = try? GPUVolume.augmenting(base, with: analysis.applied(to: base.volume), context: context) else { return nil }
        analysis.timings.augment = t.duration(to: .now).milliseconds
        return (analysis, gpu)
    }

    /// Offscreen renders: analyses everything now, on this thread (the chain in full: provisional results are
    /// recomputed final before this returns).
    func runAllNow() {
        while let (key, job) = nextJob(), let (entry, previous) = inputs(key, job) {
            let motion = settings.motion
            let result = Self.compute(base: entry.base, products: job == .products ? entry.analysis : nil, motion: motion,
                                      shearMask: settings.shearMask, shearKernel: settings.shearKernel,
                                      previous: previous.map { ($0.volume, $0.key, $0.time, $0.generation) },
                                      provisional: job == .provisional, context: context, environment: environment[key],
                                      firstGuess: settings.dealiasFirstGuess)
            busy = key
            finish(key, base: entry.base, job: job, motion: motion, result: result)
        }
    }

    // MARK: Cells

    /// Nothing waiting or running: every volume's derived moments are final and the cells are up to date.
    var isIdle: Bool { pendingCount == 0 && !cellsBusy && cellInputs == nil }
    /// Whether cells are wanted at all (overlay or panel shown).
    var cellsWanted: Bool { settings.cellsShown || settings.cellPanel }

    /// Re-segments and re-tracks when the series, the site, the threshold or like-with-like changed (frames in
    /// the cache are reused).
    func updateCells(_ volumes: [LoadedVolume], site: String?) {
        guard cellsWanted else { return }
        let series = volumes.filter { v in site == nil || Self.siteID(v.volume) == site }
        let signature = cellsSignature(series)
        // A run for another series (or threshold, mode, freezing level) would publish cells nobody shows: stop it (the
        // frames it finished stay cached). A run for this one is left to finish, not queued again.
        if let running = cellsRunning {
            if running.signature != signature {
                running.flag.set()
            } else if !running.flag.isSet {
                cellInputs = nil
                return
            }
        }
        guard signature != cellSignature || cells == nil else {
            cellInputs = nil
            return
        }
        cellInputs = (signature, series.map { ($0.key, $0.volume) })
        pumpCells()
    }

    static func siteID(_ volume: RadarVolume) -> String { volume.site.id.isEmpty ? volume.site.name : volume.site.id }

    private func pumpCells() {
        guard !cellsBusy, !synchronous, let inputs = cellInputs else { return }
        cellInputs = nil
        cellsBusy = true
        let threshold = settings.cellThreshold, like = settings.likeWithLike, cache = cellCache
        let volumes = inputs.volumes
        let levels = freezingLevels(volumes.map(\.key)), fields = freezingFields(volumes.map(\.key))
        let minus20 = minus20Levels(volumes.map(\.key))
        let flag = CancellationFlag(), work = work, gate = cellsRunGate
        cellsRunning = (Set(volumes.map(\.key)), inputs.signature, flag)
        work.begin(flag)
        Task.detached(priority: .utility) { [weak self] in
            await gate?()
            let result = CellAnalyzer.run(volumes: volumes, threshold: threshold, likeWithLike: like, freezingLevels: levels,
                                          freezingFields: fields, minus20: minus20, cache: cache, isCancelled: { flag.isSet })
            await self?.finishCells(result, signature: inputs.signature, flag: flag)
            // After `finishCells`, which decides on the flag whether the result is discarded: counted as cancelled then.
            work.returned(flag)
            work.end(flag)
        }
    }

    private func finishCells(_ result: (analysis: CellAnalysis, computed: [String: CellFrame]), signature: String,
                             flag: CancellationFlag) {
        cellsBusy = false
        cellsRunning = nil
        // The frames finished before a cancellation are valid: they stay cached; the rest is discarded.
        cellCache.merge(result.computed) { _, new in new }
        // Stopped, or its series changed after the run returned and before its result got here: discarded either way.
        guard !flag.isSet else {
            pumpCells()
            return
        }
        // Keep the cache to the frames of loaded volumes.
        let keys = Set(result.analysis.frames.map(\.key))
        if cellCache.count > 400 { cellCache = cellCache.filter { keys.contains(String($0.key.split(separator: "|").first ?? "")) } }
        cells = result.analysis
        cellSignature = signature
        onCells?()
        pumpCells()
    }

    /// Offscreen renders: segments and tracks now.
    func runCellsNow(_ volumes: [LoadedVolume], site: String?) {
        let series = volumes.filter { v in site == nil || Self.siteID(v.volume) == site }
        let result = CellAnalyzer.run(volumes: series.map { ($0.key, $0.volume) }, threshold: settings.cellThreshold,
                                      likeWithLike: settings.likeWithLike, freezingLevels: freezingLevels(series.map(\.key)),
                                      freezingFields: freezingFields(series.map(\.key)), minus20: minus20Levels(series.map(\.key)),
                                      cache: cellCache)
        cellCache.merge(result.computed) { _, new in new }
        cells = result.analysis
        cellSignature = cellsSignature(series)
    }

    private func freezingLevels(_ keys: [String]) -> [String: Double] {
        var out: [String: Double] = [:]
        for key in keys { out[key] = freezingLevel(key) }
        return out
    }

    private func freezingFields(_ keys: [String]) -> [String: IsothermSurface] {
        var out: [String: IsothermSurface] = [:]
        for key in keys { out[key] = freezingField(key) }
        return out
    }

    private func minus20Levels(_ keys: [String]) -> [String: CellAnalyzer.Minus20] {
        var out: [String: CellAnalyzer.Minus20] = [:]
        for key in keys { if let m = minus20(key) { out[key] = CellAnalyzer.Minus20(height: m.candidate.height, field: m.field) } }
        return out
    }

    /// Threshold, mode and the volumes with their content (a replaced live volume re-segments) and freezing level
    /// (POH changes with it).
    private func cellsSignature(_ series: [LoadedVolume]) -> String {
        "\(settings.cellThreshold)|\(settings.likeWithLike)|"
            + series.map { "\($0.key)#\(CellAnalyzer.fingerprint($0.volume))@\(freezingLevel($0.key).map { String(Int($0)) } ?? "-")"
                + CellAnalyzer.fieldTag(freezingField($0.key))
                + (minus20($0.key).map { "m\(Int($0.candidate.height))" + CellAnalyzer.fieldTag($0.field) } ?? "") }
                .joined(separator: ";")
    }

    func invalidateCells() {
        cellSignature = ""
    }

    // MARK: Couplet caliper

    /// Measures a couplet on `sweepIndex` of `volume` (an analysed volume: its VRADDH is used).
    @discardableResult
    func addCaliper(_ request: CaliperRequest, volume: RadarVolume) -> CaliperResult {
        let result = Self.measure(request, volume: volume)
        calipers.append(result)
        settings.calipers = calipers.map(\.request)
        return result
    }

    func clearCalipers() {
        calipers.removeAll()
        settings.calipers = []
    }

    /// Re-measures the saved requests whose volumes are loaded (after restoring settings or new analysis).
    func remeasureCalipers(volume: (String) -> RadarVolume?) {
        calipers = settings.calipers.compactMap { r in volume(r.volumeKey).map { Self.measure(r, volume: $0) } }
    }

    nonisolated static func measure(_ r: CaliperRequest, volume: RadarVolume) -> CaliperResult {
        var options = CoupletCaliper.Options()
        if let q = r.quantity, volume.sweeps.indices.contains(r.sweepIndex), volume.sweeps[r.sweepIndex].moments[q] != nil {
            options.velocityQuantity = q
        }
        let measurement: CoupletCaliper.Measurement?
        if let to = r.to {
            measurement = CoupletCaliper.measure(volume: volume, sweepIndex: r.sweepIndex, from: r.from, to: to, options: options)
        } else {
            measurement = CoupletCaliper.find(volume: volume, sweepIndex: r.sweepIndex, centre: r.from, options: options)
        }
        var warnings: [String] = []
        if volume.sweeps.indices.contains(r.sweepIndex) {
            let sweep = volume.sweeps[r.sweepIndex]
            let dualPRF = (sweep.highPRF ?? 0) > 0 && (sweep.lowPRF ?? 0) > 0 && sweep.highPRF != sweep.lowPRF
            if dualPRF && sweep.rangeStep <= 130 {
                warnings.append("125 m dual-PRF sweep: noisy (read 25–56 m/s where low-PRF gave 15–22)")
            }
            // Raw measured velocity only: VRADDH and our derived fields (SRV from the dealiased velocity) are unfolded.
            if let m = measurement, m.velocityQuantity != .dealiasedVelocity,
               sweep.moments[m.velocityQuantity]?.sourceEncoding.dataType != "derived",
               (sweep.nyquistVelocity ?? 99) < 25 {
                warnings.append("raw velocity (not dealiased): aliasing may corrupt ΔV")
            }
        }
        if let m = measurement, m.groundRange < 20_000 {
            warnings.append("within 20 km of the radar: few gates across, beam near the ground clutter")
        }
        var result = CaliperResult(request: r, measurement: measurement, warnings: warnings)
        if let m = measurement, volume.sweeps.indices.contains(r.sweepIndex) {
            let sweep = volume.sweeps[r.sweepIndex]
            func check(_ g: CoupletCaliper.GatePick) -> CaliperGateCheck {
                func value(_ q: Quantity) -> Double? {
                    guard let moment = sweep.moments[q], g.ray < moment.plane.rays, g.bin < moment.plane.bins else { return nil }
                    return moment.encoding.value(moment.plane[g.ray, g.bin])
                }
                return CaliperGateCheck(fold: value(.velocityFoldNumber).map { Int($0.rounded()) }, confidence: value(.dealiasingConfidence))
            }
            // The extremes of a dealiased (or storm-relative, from dealiased) field: the dealiaser's view of them.
            if m.velocityQuantity != .vradh {
                result.outbound = check(m.outbound)
                result.inbound = check(m.inbound)
                let low = [result.outbound.confidence, result.inbound.confidence].compactMap { $0 }.filter { $0 < 50 }
                if !low.isEmpty {
                    result.warnings.insert("an extreme gate has low dealiasing confidence (\(low.map { String(format: "%.0f", $0) }.joined(separator: ", ")) %): "
                                           + "it may be off by 2·NI", at: 0)
                }
            }
            // Dual-PRF: an extreme one unfolding step off the median around it may be an error the correction missed.
            for (name, g) in [("outbound", m.outbound), ("inbound", m.inbound)] {
                guard let c = CoupletCaliper.peakCheck(volume: volume, sweepIndex: r.sweepIndex, gate: g, quantity: m.velocityQuantity),
                      let step = c.dualPRFStep else { continue }
                result.warnings.insert(String(format: "%@ %+.1f m/s is %+.1f off the median around it: maybe a dual-PRF error (step %+.1f); "
                                              + "check other sweeps and volumes", name, g.velocity, c.deviation, step), at: 0)
            }
            if !result.isRotational {
                result.warnings.insert("\(m.sense.rawValue) (extremes along the beam): not rotation, Vrot does not apply", at: 0)
            }
            // The search picks its extremes among gates with echo (`CoupletCaliper.find`): a stronger gate it left out.
            for (name, n) in [("outbound", m.outboundNoise), ("inbound", m.inboundNoise)] {
                guard let n else { continue }
                result.warnings.append(String(format: "noise gate of %+.1f m/s left out (%@): the %@ extreme is the strongest gate in echo",
                                              n.gate.velocity, n.reason, name))
            }
        }
        return result
    }
}

/// The background computations of one `AnalysisStore` in flight, each with its cancellation flag. Sendable and apart
/// from the store, so that the store's release can stop them (`cancelAll` from `deinit`) and a test can wait, event
/// by event, for them to start and to end.
nonisolated final class AnalysisWork: Sendable {
    private struct State {
        var flags: [ObjectIdentifier: CancellationFlag] = [:]
        var started = 0
        var cancelled = 0
        var startWaiters: [CheckedContinuation<Void, Never>] = []
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    init() {}

    /// Computations running now.
    var running: Int { state.withLock { $0.flags.count } }
    /// Computations started so far.
    var started: Int { state.withLock { $0.started } }
    /// Computations that ended cancelled (their result discarded) so far.
    var cancelled: Int { state.withLock { $0.cancelled } }

    func begin(_ flag: CancellationFlag) {
        let waiters = state.withLock { s in
            s.flags[ObjectIdentifier(flag)] = flag
            s.started += 1
            defer { s.startWaiters = [] }
            return s.startWaiters
        }
        for w in waiters { w.resume() }
    }

    /// The computation returned; counted as cancelled when its flag is set. Called before the result is installed or
    /// discarded (volume analysis), or after, where the store decides on the flag then (cells).
    func returned(_ flag: CancellationFlag) {
        if flag.isSet { state.withLock { $0.cancelled += 1 } }
    }

    /// The computation and its bookkeeping are over (after the store has started the next one, if any).
    func end(_ flag: CancellationFlag) {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.flags[ObjectIdentifier(flag)] = nil
            guard s.flags.isEmpty else { return [] }
            defer { s.idleWaiters = [] }
            return s.idleWaiters
        }
        for w in waiters { w.resume() }
    }

    func cancelAll() {
        state.withLock { s in for f in s.flags.values { f.set() } }
    }

    /// Returns once `count` computations have started (at once if they have).
    func started(atLeast count: Int) async {
        while started < count {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { s in
                    if s.started >= count { return true }
                    s.startWaiters.append(c)
                    return false
                }
                if ready { c.resume() }
            }
        }
    }

    /// Returns once nothing runs (at once if nothing does).
    func idle() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { s in
                if s.flags.isEmpty { return true }
                s.idleWaiters.append(c)
                return false
            }
            if ready { c.resume() }
        }
    }
}

/// The radars and time span of an event (or of the loaded volumes), for the storm motion set by hand
/// (`AnalysisStore.motionScope`).
nonisolated struct EventScope: Hashable, Sendable {
    /// Radar ids, lower case; empty: not known (local files).
    var sites: Set<String>
    var start: Date
    var end: Date

    init(sites: some Sequence<String>, start: Date, end: Date) {
        self.sites = Set(sites.map { $0.lowercased() })
        self.start = min(start, end)
        self.end = max(start, end)
    }

    /// The same event: at least one radar in common (radars unknown on either side do not count against it) and spans
    /// that overlap (touching counts). A different radar set with no radar in common, or the same radar at another time,
    /// is another event: a storm motion is a property of one storm.
    func sameEvent(as other: EventScope) -> Bool {
        (sites.isEmpty || other.sites.isEmpty || !sites.isDisjoint(with: other.sites)) && start <= other.end && other.start <= end
    }

    func union(_ other: EventScope) -> EventScope {
        EventScope(sites: sites.union(other.sites), start: min(start, other.start), end: max(end, other.end))
    }
}
