import Foundation
import RadarCore
import RadarModel
import RadarRender
import Synchronization

/// Storm motion for storm-relative velocity.
nonisolated enum StormMotion: Codable, Hashable, Sendable {
    /// Each volume's VAD mean wind over 0–6 km above the radar, used only when the VAD levels reach
    /// `VADMeanWind.stormMotionDepth` (otherwise there is no default motion and SRV is not computed).
    case vad
    /// A fixed vector (manual entry, or the tracked motion of a cell), with where it came from.
    case fixed(u: Double, v: Double, label: String)
    /// From the environment (model profile at the radar, interpolated to each volume's time): Bunkers right or left
    /// mover, or the 0–6 km mean wind. None until an environment is loaded.
    case model(ModelMotionKind)

    var vector: WindVector? {
        if case .fixed(let u, let v, _) = self { return WindVector(u: u, v: v) }
        return nil
    }

    /// "VAD mean wind (0–6 km AGL)", "from 240° at 12 m/s (cell 3)", "Bunkers right mover (model)".
    var title: String {
        switch self {
        case .vad: return "VAD mean wind (0–6 km AGL)"
        case .fixed(let u, let v, let label):
            let w = WindVector(u: u, v: v)
            return String(format: "from %03.0f° at %.1f m/s", w.directionFrom, w.speed) + (label.isEmpty ? "" : " (\(label))")
        case .model(let kind): return kind.title
        }
    }
}

/// Storm motions from the environment's wind profile.
nonisolated enum ModelMotionKind: String, Codable, Hashable, Sendable, CaseIterable {
    case bunkersRight, bunkersLeft, meanWind06

    /// "Bunkers right mover (model)", "model mean wind 0–6 km".
    var title: String {
        switch self {
        case .bunkersRight: "Bunkers right mover (model)"
        case .bunkersLeft: "Bunkers left mover (model)"
        case .meanWind06: "model mean wind 0–6 km"
        }
    }
}

/// The storm motions of one volume's environment (model column at the radar at the volume time).
nonisolated struct ModelMotions: Sendable, Hashable {
    /// "ERA5 0.25°".
    var source: String
    var time: Date
    var right: WindVector?
    var left: WindVector?
    var meanWind06: WindVector?
    /// "Bunkers et al. (2000), 0–6 km".
    var method: String
    var bunkersReliability: EnvironmentReliability?
    var meanReliability: EnvironmentReliability?

    func vector(_ kind: ModelMotionKind) -> WindVector? {
        switch kind {
        case .bunkersRight: right
        case .bunkersLeft: left
        case .meanWind06: meanWind06
        }
    }

    /// "Bunkers right (ERA5 0.25° at the radar 15:05Z, effective layer; moderate): from 250° at 23.0 m/s" — short
    /// enough for a viewport's title strip.
    func title(_ kind: ModelMotionKind, vector w: WindVector) -> String {
        let what: String, reliability: EnvironmentReliability?
        switch kind {
        case .bunkersRight: (what, reliability) = ("Bunkers right", bunkersReliability)
        case .bunkersLeft: (what, reliability) = ("Bunkers left", bunkersReliability)
        case .meanWind06: (what, reliability) = ("model mean wind 0–6 km AGL", meanReliability)
        }
        // "Bunkers et al. (2014), effective layer" → "effective layer"; "… (2000), 0–6 km" → "0–6 km".
        let layer = method.components(separatedBy: "), ").last ?? method
        return what + " (" + source + " at the radar " + ModelMotions.hhmm(time) + "Z"
            + (kind == .meanWind06 ? "" : ", " + layer) + (reliability.map { "; " + $0.rawValue } ?? "") + ")"
            + String(format: ": from %03.0f° at %.1f m/s", w.directionFrom, w.speed)
    }

    static func hhmm(_ date: Date) -> String {
        let s = ((Int(date.timeIntervalSince1970.rounded()) % 86_400) + 86_400) % 86_400
        return String(format: "%02d:%02d", s / 3600, s % 3600 / 60)
    }
}

/// What the environment gives one volume's analysis: the model storm motions, the wind profile for the
/// dealiasing first guess, and a stamp that changes whenever these change (results made with another stamp are
/// recomputed when they depend on it).
nonisolated struct VolumeEnvironmentInputs: Sendable, Hashable {
    var stamp: Int
    var motions: ModelMotions?
    /// Heights MSL, the model column at the radar.
    var windProfile: WindProfile?
    /// "ERA5 0.25° at the radar, 15:05Z".
    var windSource: String
}

nonisolated extension StormMotion {
    /// How to give SRV a motion when there is none.
    static let howToSet = "set one with Analysis ▸ Storm Motion: Enter Storm Motion… (⌥M) or Tracked Cell Under the Cursor (⇧M)"
}

/// The VAD mean wind over the levels 0–6 km above the radar, weighted by the thickness each level represents
/// (trapezoids between levels: unevenly spaced levels do not over-weight where they are dense), with the layer
/// it covers. Heights are above the radar site (AGL).
nonisolated struct VADMeanWind: Sendable, Hashable {
    var wind: WindVector
    /// Lowest and highest level used, m above the radar.
    var bottom: Double
    var top: Double
    var levels: Int

    /// The VAD mean is the default storm motion only when its levels reach this high (m above the radar): a mean
    /// of the lowest kilometres is not a storm motion.
    static let stormMotionDepth = 4000.0
    static let layerTop = 6000.0

    var deepEnough: Bool { top >= Self.stormMotionDepth }

    /// "VAD mean 0.2–2.0 km AGL (10 levels)".
    var title: String {
        String(format: "VAD mean %.1f–%.1f km AGL (%d levels)", bottom / 1000, top / 1000, levels)
    }

    /// From `(height above the radar, wind)` levels; nil with fewer than 3 levels in 0–6 km.
    init?(levels all: [(height: Double, wind: WindVector)]) {
        let levels = all.filter { $0.height >= 0 && $0.height <= Self.layerTop && $0.wind.u.isFinite && $0.wind.v.isFinite }
            .sorted { $0.height < $1.height }
        guard levels.count >= 3, let first = levels.first, let last = levels.last else { return nil }
        let depth = last.height - first.height
        var u = 0.0, v = 0.0
        if depth > 1 {
            for (a, b) in zip(levels, levels.dropFirst()) {
                let dz = b.height - a.height
                u += dz * (a.wind.u + b.wind.u) / 2
                v += dz * (a.wind.v + b.wind.v) / 2
            }
            u /= depth
            v /= depth
        } else {
            u = levels.map(\.wind.u).reduce(0, +) / Double(levels.count)
            v = levels.map(\.wind.v).reduce(0, +) / Double(levels.count)
        }
        wind = WindVector(u: u, v: v)
        bottom = first.height
        top = last.height
        self.levels = levels.count
    }
}

/// How the dealiased velocity of one sweep came about, and how far to trust it.
nonisolated struct SweepDealiasInfo: Sendable, Hashable {
    enum Origin: Sendable, Hashable {
        /// Dealiased here (no provider VRADDH).
        case here
        /// The provider's VRADDH passed `VelocityInput.trusted` and is shown as it is.
        case providerKept
        /// The provider's VRADDH was rejected (not dealiased) and replaced by ours.
        case providerReplaced
    }

    /// How far the dealiased velocity of a sweep can be trusted (title-strip pill; `gradeReasons` says why).
    enum Grade: Int, Sendable, Hashable, Comparable {
        case good, fair, poor
        static func < (a: Grade, b: Grade) -> Bool { a.rawValue < b.rawValue }
        var title: String {
            switch self {
            case .good: "good"
            case .fair: "FAIR"
            case .poor: "POOR"
            }
        }
    }

    var nyquist: Double
    var origin: Origin
    /// `VelocityDealiaser.Statistics`: whether a coincident high-NI sweep refined this one, and if not, why.
    var refinementStatus: VelocityDealiaser.RefinementStatus = .singleSweep
    var refinementNote: String?
    /// The coincident sweep that failed validation (`refinementStatus == .referenceRejected`).
    var rejectedReferenceSweep: Int?
    /// The sweep vertical continuity anchored this one to (the nearest finalised elevation, whatever its NI), and the
    /// non-coincident high-NI sweep of the refinement.
    var referenceSweep: Int?
    var verticalReferenceSweep: Int?
    /// The coincident high-NI sweep the regions were refined against (`refined`); may differ from `referenceSweep`.
    var coincidentReferenceSweep: Int?
    var inputQuality: VelocityDealiaser.InputQuality?
    var inputProblems: [VelocityDealiaser.QualityProblem] { inputQuality?.problems ?? [] }
    /// The previous volume's dealiased sweep voted (low-NI sweeps of a chained volume).
    var previousVolumeUsed = false
    /// Mean per-gate confidence 0…1 (`VCONF` / 100) and gates below the dealiaser's `unresolvedConfidence`.
    var meanConfidence = 0.0
    var unresolvedGates = 0
    var unfoldedGates = 0
    /// Gates left out of VRADDH: unfolded by 3 or more intervals with confidence < 25 %; of those, the ones the
    /// neighbouring elevations contradicted (`VelocityDealiaser.Options.crossCheckLargeFolds`).
    var maskedLargeFolds = 0
    var contradictedLargeFolds = 0
    var validGates = 0
    var dualPRFCorrected = 0
    var fillRaysIgnored = 0
    var milliseconds = 0.0

    var refined: Bool { refinementStatus == .refined }
    /// A low-NI sweep checked against neither a coincident high-NI sweep nor the previous volume (the old single
    /// "UNRELIABLE" flag; the title strip shows `grade` instead — kept for the MCP tools).
    var unreliable: Bool { origin != .providerKept && lowNyquist && !refined && !previousVolumeUsed }
    var lowNyquist: Bool { nyquist < VelocityDealiaser.Options().referenceNyquist }
    var unresolvedFraction: Double { validGates > 0 ? Double(unresolvedGates) / Double(validGates) : 0 }

    /// The grade. Rule (the dealiaser's own evidence; the worst finding decides):
    /// - **poor**: mean confidence < 50 %, or > 25 % of the gates unresolved (confidence < 50), or a low-NI sweep
    ///   (< 25 m/s) with neither a coincident high-NI reference nor the previous volume to check it against — such
    ///   sweeps agreed with the truth on only 19–44 % of the gates on some FMI volumes;
    /// - **fair**: mean confidence < 75 %, or > 10 % unresolved, or a low-NI sweep not refined against a coincident
    ///   reference but checked against the previous volume (which judges only large regions), or input problems
    ///   (`InputQuality.problems`: saturation at ±NI, fill rays, dual-PRF residuals, ray-to-ray inconsistency);
    /// - **good** otherwise. A provider VRADDH that passed `VelocityInput.trusted` is not graded (good).
    var grade: Grade { gradeAndReasons.grade }
    /// What made the grade worse than good (worst first).
    var gradeReasons: [String] { gradeAndReasons.reasons }

    private var gradeAndReasons: (grade: Grade, reasons: [String]) {
        guard origin != .providerKept else { return (.good, []) }
        var poor: [String] = [], fair: [String] = []
        let confidence = 100 * meanConfidence
        if validGates > 0 {
            if confidence < 50 { poor.append(String(format: "mean confidence %.0f %%", confidence)) }
            else if confidence < 75 { fair.append(String(format: "mean confidence %.0f %%", confidence)) }
            if unresolvedFraction > 0.25 { poor.append(String(format: "%.0f %% unresolved", 100 * unresolvedFraction)) }
            else if unresolvedFraction > 0.10 { fair.append(String(format: "%.0f %% unresolved", 100 * unresolvedFraction)) }
        }
        if lowNyquist && !refined {
            let why = refinementStatus == .referenceRejected ? "coincident reference rejected" : "no coincident high-NI reference"
            if previousVolumeUsed { fair.append("low NI, " + why + "; previous volume used") }
            else { poor.append("low NI, " + why + ", no previous volume") }
        }
        if let q = inputQuality, !q.problems.isEmpty { fair.append("input: " + q.summary) }
        if validGates > 0, Double(maskedLargeFolds) > 0.005 * Double(validGates) {
            fair.append(String(format: "%.1f %% left out: ≥ 3 folds at confidence < 25 %%", 100 * Double(maskedLargeFolds) / Double(validGates)))
        }
        if !poor.isEmpty { return (.poor, poor + fair) }
        if !fair.isEmpty { return (.fair, fair) }
        return (.good, [])
    }

    init(nyquist: Double, origin: Origin) {
        self.nyquist = nyquist
        self.origin = origin
    }

    init(_ r: VelocityDealiaser.SweepResult, origin: Origin) {
        let s = r.statistics
        nyquist = r.nyquist
        self.origin = origin
        refinementStatus = s.refinementStatus
        refinementNote = s.refinementNote
        rejectedReferenceSweep = s.rejectedReferenceSweep
        referenceSweep = s.continuityReferenceSweep
        verticalReferenceSweep = s.verticalReferenceSweep
        coincidentReferenceSweep = s.coincidentReferenceSweep
        inputQuality = s.inputQuality
        previousVolumeUsed = s.previousVolumeUsed
        meanConfidence = s.meanConfidence
        unresolvedGates = s.unresolvedGates
        unfoldedGates = s.unfoldedGates
        maskedLargeFolds = s.maskedLargeFoldGates
        contradictedLargeFolds = s.contradictedLargeFoldGates
        validGates = s.validGates
        dualPRFCorrected = s.dualPRFCorrectedGates
        fillRaysIgnored = s.fillRaysIgnored
        milliseconds = s.milliseconds
    }
}

/// Whether LLSD shear leaves out dealiased gates of low confidence (`LLSDShear.Options.minimumConfidence`, VCONF
/// < 50). Rule (`automatic`, the default): on for sweeps with a Nyquist velocity below 25 m/s — FMI's low-PRF
/// sweeps, where a wrongly dealiased patch makes a false shear line and the mask removes most of it; off at 25 m/s
/// and above — NEXRAD's Doppler cuts, where dealiasing errors are rare and the mask only cuts into real
/// strong-gradient cores (KTLX 2013-05-20 20:08 0.5°: peak ASHR 25.1 → 22.0 with the mask).
nonisolated enum ShearConfidenceMask: String, Codable, Hashable, Sendable, CaseIterable {
    case automatic
    case on
    case off

    var title: String {
        switch self {
        case .automatic: "auto (on below NI 25 m/s)"
        case .on: "on"
        case .off: "off"
        }
    }

    var next: ShearConfidenceMask {
        switch self {
        case .automatic: .on
        case .on: .off
        case .off: .automatic
        }
    }

    func applies(nyquist: Double?) -> Bool {
        switch self {
        case .on: true
        case .off: false
        case .automatic: (nyquist ?? 0) < VelocityDealiaser.Options().referenceNyquist
        }
    }
}

/// The LLSD kernel: `standard` (2.5 km × 0.75 km, at least 3 rays and 3 gates, after a 3×3 median of the velocity; Smith
/// & Elmore 2004, MRMS) or `fine` (`LLSDShear.Options.fine`: 1.0 km × 0.5 km, no median), for couplets of 1–2 km at the
/// cost of noisier shear.
nonisolated enum ShearKernel: String, Codable, Hashable, Sendable, CaseIterable {
    case standard
    case fine

    var title: String {
        switch self {
        case .standard: "standard (2.5 × 0.75 km, 3×3 median)"
        case .fine: "fine (1.0 × 0.5 km, no median; noisier)"
        }
    }

    var next: ShearKernel { self == .standard ? .fine : .standard }

    /// The LLSD options of the preset (before the mask settings).
    var options: LLSDShear.Options { self == .fine ? .fine : LLSDShear.Options() }
}

/// What LLSD did on one sweep.
nonisolated struct SweepShearInfo: Sendable, Hashable {
    var velocityQuantity: Quantity
    var dealiased: Bool
    /// The confidence mask was applied (`ShearConfidenceMask`, a dealiased input with VCONF), and the gates it
    /// left out.
    var confidenceMask: Bool
    var lowConfidenceGates: Int
    /// Gates moved by the local fold repair.
    var repairedGates: Int
}

/// How a volume's dealiasing was chained to the previous volume of its radar (see `AnalysisStore`).
nonisolated struct DealiasChainLink: Sendable, Hashable {
    /// The volume whose dealiased velocity was passed as `previous:`; nil: none.
    var previousKey: String?
    var previousTime: Date?
    /// Its `AnalysisStore` generation then (a recomputed predecessor makes this result stale).
    var previousGeneration = 0
    /// Computed without the previous volume because that one was not final yet; recomputed when it is.
    var provisional = false
}

/// Milliseconds per stage of one volume's analysis.
nonisolated struct AnalysisTimings: Sendable, Hashable {
    var dealias = 0.0
    var vad = 0.0
    var stormRelative = 0.0
    var shear = 0.0
    var clutter = 0.0
    var augment = 0.0
    var total = 0.0
}

/// The derived moments of one volume and what was learnt making them.
nonisolated struct VolumeAnalysis: Sendable {
    /// Per sweep (index-aligned with the volume): VRADDH, VFOLD, VCONF, SRV, ASHR, RSHR, THMDBZH where computed.
    var derived: [[Quantity: Moment]]
    var dealias: [Int: SweepDealiasInfo] = [:]
    /// The dealiaser's input (VRADH, or a rejected provider VRADDH when the file has no VRADH).
    var dealiasInput: Quantity?
    /// Velocity sweeps not dealiased, and why (no usable Nyquist velocity).
    var skippedSweeps: [Int: String] = [:]
    var chain = DealiasChainLink()
    /// LLSD per sweep, and the mask mode and kernel it was computed with.
    var shear: [Int: SweepShearInfo] = [:]
    var shearMask: ShearConfidenceMask = .automatic
    var shearKernel: ShearKernel = .standard
    var vad: VADProfiler.Profile?
    /// The freezing level from the melting-layer signature of this volume's QVP (for POH, unless the user gave one).
    var freezingLevel: FreezingLevel.Estimate?
    /// Thickness-weighted mean of the VAD levels 0–6 km above the radar, with the layer it actually covers.
    var meanWind: VADMeanWind?
    /// The motion SRV was computed with, and its description.
    var motion: WindVector?
    var motionTitle = ""
    /// The motion came from the environment (a model motion, or the model fallback for a too-shallow VAD).
    var motionFromEnvironment = false
    /// The stamp of the environment motions SRV was computed with — also when none of them was usable (a model
    /// motion the model lacks): SRV is current until the environment changes. Nil: there were none.
    var environmentStamp: Int?
    /// The dealiasing used the environment's wind profile as first guess: its source; nil: not used.
    var dealiasFirstGuess: String?
    /// The environment wind the dealiasing consulted (its stamp and the first-guess setting), whether or not it could
    /// use it; nil: the first guess was off or there was no wind.
    var dealiasFirstGuessStamp: Int?
    var dealiasFirstGuessMode: EnvironmentFirstGuess?
    var timings = AnalysisTimings()

    /// `volume` with the derived moments added (a provider VRADDH that was rejected is replaced).
    func applied(to volume: RadarVolume) -> RadarVolume {
        var out = volume
        for (i, moments) in derived.enumerated() where i < out.sweeps.count {
            for (q, m) in moments { out.sweeps[i].moments[q] = m }
        }
        return out
    }
}

/// Derived moments of a volume, computed off the main thread (`analyze` is synchronous: call it from a detached
/// task, or directly for offscreen renders).
nonisolated enum VolumeAnalyzer {
    static let derivedQuantities: [Quantity] = [.dealiasedVelocity, .velocityFoldNumber, .dealiasingConfidence,
                                                 .stormRelativeVelocity, .azimuthalShear, .radialShear, .clutterRemoved]

    /// Dealiasing (whole volume), VAD, SRV, LLSD shear and TH − DBZH.
    /// Range-folded gates (NEXRAD) are read as they are: every product used here treats them as no value
    /// (`Moment.physicalValues`, `MomentEncoding.value`), and the velocity products keep them range folded in
    /// VRADDH, VFOLD, VCONF and SRV, so the derived fields show them purple like the raw one.
    /// - Parameters:
    ///   - previous: the previous volume of the radar with its dealiased velocity and confidence applied
    ///     (`VolumeAnalysis.applied(to:)`), for the dealiaser's temporal continuity; nil: none.
    ///   - shearMask: the LLSD confidence-mask mode; shearKernel: the LLSD kernel.
    static func analyze(_ volume: RadarVolume, motion: StormMotion, previous: RadarVolume? = nil,
                        shearMask: ShearConfidenceMask = .automatic, shearKernel: ShearKernel = .standard,
                        environment: VolumeEnvironmentInputs? = nil,
                        dealiasFirstGuess: EnvironmentFirstGuess = .off,
                        isCancelled: @escaping @Sendable () -> Bool = { false }) -> VolumeAnalysis {
        let start = ContinuousClock.now
        var a = VolumeAnalysis(derived: Array(repeating: [:], count: volume.sweeps.count))
        a.shearMask = shearMask
        a.shearKernel = shearKernel

        // 1. Dealias every velocity sweep (VelocityInput rules decide what a provider's VRADDH is worth).
        var t = ContinuousClock.now
        let hasRaw = volume.sweeps.contains { $0.moments[.vradh] != nil }
        let hasProvider = volume.sweeps.contains { $0.moments[.dealiasedVelocity] != nil }
        var dealiased = volume
        // The first guess consulted, also when it could not be used (no velocity to dealias, an empty profile): the
        // store counts the dealiasing current when these match its inputs (`AnalysisStore.environmentCurrent`), and
        // recorded only where used, a volume without velocity was planned again without end.
        if dealiasFirstGuess != .off, environment?.windProfile != nil {
            a.dealiasFirstGuessStamp = environment?.stamp
            a.dealiasFirstGuessMode = dealiasFirstGuess
        }
        if hasRaw || hasProvider {
            var options = VelocityDealiaser.Options()
            options.quantity = hasRaw ? .vradh : .dealiasedVelocity
            a.dealiasInput = options.quantity
            if dealiasFirstGuess != .off, let wind = environment?.windProfile, !wind.isEmpty {
                options.environmentalWind = wind
                options.environmentalWindRole = dealiasFirstGuess == .override ? .override : .fallback
                a.dealiasFirstGuess = environment?.windSource
            }
            let result = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous, isCancelled: isCancelled)
            a.skippedSweeps = result.skippedSweeps
            for (i, r) in result.sweeps.enumerated() {
                guard let r, i < volume.sweeps.count else { continue }
                let sweep = volume.sweeps[i]
                var origin = SweepDealiasInfo.Origin.here
                if let provider = sweep.moments[.dealiasedVelocity] {
                    origin = VelocityInput.trusted(provider, nyquist: sweep.nyquistVelocity) ? .providerKept : .providerReplaced
                }
                if origin != .providerKept {
                    let confidence = r.confidenceMoment()
                    a.derived[i][.dealiasedVelocity] = r.velocity
                    a.derived[i][.velocityFoldNumber] = r.foldMoment()
                    a.derived[i][.dealiasingConfidence] = confidence
                    dealiased.sweeps[i].moments[.dealiasedVelocity] = r.velocity
                    // LLSD's confidence mask reads it.
                    dealiased.sweeps[i].moments[.dealiasingConfidence] = confidence
                }
                a.dealias[i] = SweepDealiasInfo(r, origin: origin)
            }
        }
        a.timings.dealias = t.duration(to: .now).milliseconds
        // Cancelled (`AnalysisStore`: the volume is gone): the caller discards what there is.
        if isCancelled() { return a }

        // 2. VAD profile from the dealiased volume (its VRADDH is trusted: no second dealiasing).
        t = ContinuousClock.now
        if hasRaw || hasProvider {
            var o = VADProfiler.Options()
            o.dealiasIfNeeded = false
            let profile = VADProfiler.profile(volume: dealiased, options: o)
            a.vad = profile
            a.meanWind = meanWind(profile, siteHeight: volume.site.height)
        }
        a.timings.vad = t.duration(to: .now).milliseconds

        // Freezing level (bright band) for POH.
        if volume.sweeps.contains(where: { $0.moments[.rhohv] != nil }) {
            a.freezingLevel = FreezingLevel.estimate(volume: volume)
        }

        if isCancelled() { return a }

        // 3–5. Per sweep, in parallel: SRV, LLSD shear, TH − DBZH.
        (a.motion, a.motionTitle, a.motionFromEnvironment) = stormMotion(motion, meanWind: a.meanWind, environment: environment?.motions)
        a.environmentStamp = environment?.motions == nil ? nil : environment?.stamp
        let perSweep = perSweepProducts(dealiased, motion: a.motion, shearMask: shearMask, kernel: shearKernel, isCancelled: isCancelled)
        for (i, products) in perSweep.moments.enumerated() {
            for (q, m) in products { a.derived[i][q] = m }
        }
        a.shear = perSweep.shearInfo
        a.timings.stormRelative = perSweep.stormRelative
        a.timings.shear = perSweep.shear
        a.timings.clutter = perSweep.clutter
        a.timings.total = start.duration(to: .now).milliseconds
        return a
    }

    /// SRV only (the storm motion changed): from the dealiased velocity in `analysed` (base volume with the derived
    /// moments applied).
    static func stormRelative(_ analysed: RadarVolume, motion: WindVector?) -> (moments: [Int: Moment], milliseconds: Double) {
        let start = ContinuousClock.now
        guard let motion else { return ([:], 0) }
        let slots = Mutex<[Int: Moment]>([:])
        DispatchQueue.concurrentPerform(iterations: analysed.sweeps.count) { i in
            let sweep = analysed.sweeps[i]
            guard VelocityInput.choose(sweep) != nil, let m = try? StormRelativeVelocity.compute(sweep: sweep, motion: motion)
            else { return }
            slots.withLock { $0[i] = m }
        }
        return (slots.withLock { $0 }, start.duration(to: .now).milliseconds)
    }

    /// Thickness-weighted mean of the VAD levels 0–6 km above the radar (nil with fewer than 3 levels).
    static func meanWind(_ profile: VADProfiler.Profile, siteHeight: Double) -> VADMeanWind? {
        VADMeanWind(levels: profile.levels.map { (height: $0.height - siteHeight, wind: $0.wind) })
    }

    /// The motion SRV uses and its description: the user's (or a cell's) motion, else the VAD mean when it is deep
    /// enough, else none (the description says why and how to set one).
    static func stormMotion(_ motion: StormMotion, meanWind: VADMeanWind?) -> (WindVector?, String) {
        let r = stormMotion(motion, meanWind: meanWind, environment: nil)
        return (r.0, r.1)
    }

    /// As `stormMotion(_:meanWind:)`, with the environment: a model motion is taken from `environment`, and when
    /// the VAD is missing or too shallow the model 0–6 km mean wind becomes the default — only with an environment
    /// loaded, and labelled as such. The third value says the motion came from the environment.
    static func stormMotion(_ motion: StormMotion, meanWind: VADMeanWind?, environment: ModelMotions?) -> (WindVector?, String, Bool) {
        if motion.vector != nil { return (motion.vector, motion.title, false) }
        if case .model(let kind) = motion {
            guard let environment else {
                return (nil, "none: " + kind.title + " needs an environment — fetch one (Analysis ▸ Environment ▸ Fetch, ⌥⇧E)", false)
            }
            guard let w = environment.vector(kind) else {
                return (nil, "none: " + environment.source + " has no " + kind.title + " (winds too shallow) — " + StormMotion.howToSet, false)
            }
            return (w, environment.title(kind, vector: w), true)
        }
        let why: String
        if let m = meanWind {
            if m.deepEnough { return (m.wind, m.title + String(format: ": from %03.0f° at %.1f m/s", m.wind.directionFrom, m.wind.speed), false) }
            why = m.title + String(format: " is too shallow (needs levels to %.0f km AGL)", VADMeanWind.stormMotionDepth / 1000)
        } else {
            why = "no VAD wind"
        }
        if let environment, let w = environment.meanWind06 {
            return (w, environment.title(.meanWind06, vector: w) + " — VAD default not usable: " + why, true)
        }
        return (nil, "none: " + why + " — " + StormMotion.howToSet, false)
    }

    /// LLSD only (the confidence-mask mode or the kernel changed), from `analysed` (base volume with the derived moments).
    static func shear(_ analysed: RadarVolume, shearMask: ShearConfidenceMask, kernel: ShearKernel = .standard,
                      isCancelled: @escaping @Sendable () -> Bool = { false })
        -> (moments: [Int: [Quantity: Moment]], info: [Int: SweepShearInfo], milliseconds: Double) {
        let start = ContinuousClock.now
        let slots = Mutex<([Int: [Quantity: Moment]], [Int: SweepShearInfo])>(([:], [:]))
        DispatchQueue.concurrentPerform(iterations: analysed.sweeps.count) { i in
            guard !isCancelled(), let (moments, info) = shear(analysed.sweeps[i], shearMask: shearMask, kernel: kernel) else { return }
            slots.withLock { $0.0[i] = moments; $0.1[i] = info }
        }
        let (moments, info) = slots.withLock { $0 }
        return (moments, info, start.duration(to: .now).milliseconds)
    }

    /// ASHR and RSHR of one velocity sweep below the birdbath (nil otherwise).
    static func shear(_ sweep: Sweep, shearMask: ShearConfidenceMask, kernel: ShearKernel = .standard) -> ([Quantity: Moment], SweepShearInfo)? {
        guard let input = VelocityInput.choose(sweep), abs(sweep.elevation) < SweepMatching.birdbathElevation else { return nil }
        var o = kernel.options
        // Clear-air noise makes speckled shear: only where there is (weak) echo.
        if sweep.moments[.dbzh] != nil { o.reflectivityMask = 0 }
        let masked = shearMask.applies(nyquist: sweep.nyquistVelocity)
        if !masked { o.minimumConfidence = nil }
        guard let r = try? LLSDShear.compute(sweep: sweep, options: o) else { return nil }
        let info = SweepShearInfo(velocityQuantity: r.velocityQuantity, dealiased: r.dealiased,
                                  confidenceMask: masked && input.dealiased && sweep.moments[.dealiasingConfidence] != nil,
                                  lowConfidenceGates: r.lowConfidenceGates, repairedGates: r.repairedGates)
        return ([.azimuthalShear: r.azimuthalShear, .radialShear: r.radialShear], info)
    }

    private struct PerSweep: Sendable {
        var moments: [[Quantity: Moment]]
        var shearInfo: [Int: SweepShearInfo] = [:]
        var stormRelative = 0.0
        var shear = 0.0
        var clutter = 0.0
    }

    private static func perSweepProducts(_ volume: RadarVolume, motion: WindVector?, shearMask: ShearConfidenceMask,
                                         kernel: ShearKernel, isCancelled: @escaping @Sendable () -> Bool) -> PerSweep {
        let n = volume.sweeps.count
        let state = Mutex(PerSweep(moments: Array(repeating: [:], count: n)))
        DispatchQueue.concurrentPerform(iterations: n) { i in
            guard !isCancelled() else { return }
            let sweep = volume.sweeps[i]
            var out: [Quantity: Moment] = [:]
            var srvMs = 0.0, shearMs = 0.0, clutterMs = 0.0
            var shearInfo: SweepShearInfo?
            if VelocityInput.choose(sweep) != nil, abs(sweep.elevation) < SweepMatching.birdbathElevation {
                var t = ContinuousClock.now
                if let motion, let m = try? StormRelativeVelocity.compute(sweep: sweep, motion: motion) {
                    out[.stormRelativeVelocity] = m
                }
                srvMs = t.duration(to: .now).milliseconds
                t = ContinuousClock.now
                if !isCancelled(), let (moments, info) = shear(sweep, shearMask: shearMask, kernel: kernel) {
                    for (q, m) in moments { out[q] = m }
                    shearInfo = info
                }
                shearMs = t.duration(to: .now).milliseconds
            }
            if sweep.moments[.th] != nil, sweep.moments[.dbzh] != nil, !isCancelled() {
                let t = ContinuousClock.now
                if let m = try? QualityControl.clutterRemoved(sweep: sweep) { out[.clutterRemoved] = m }
                clutterMs = t.duration(to: .now).milliseconds
            }
            state.withLock { s in
                s.moments[i] = out
                s.shearInfo[i] = shearInfo
                s.stormRelative += srvMs
                s.shear += shearMs
                s.clutter += clutterMs
            }
        }
        return state.withLock { $0 }
    }
}
