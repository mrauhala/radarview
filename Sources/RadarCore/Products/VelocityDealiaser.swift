import Foundation

/// Radial-velocity dealiasing: dual-PRF outlier correction, 2D region-based unfolding per sweep, anchoring
/// of the fold number to a reference wind, region-level refinement against validated references (a coincident
/// high-Nyquist sweep, other elevations, the previous volume, the VAD), and a per-gate confidence.
///
/// **Region-based unfolding** follows Py-ART's `dealias_region_based` (Helmus & Collis 2016, JORS 4(1) e25;
/// the idea goes back to region-growing unfolders such as Bergen & Albers 1988):
/// 1. The Nyquist interval [−NI, NI] is split into `intervalSplits` bands; 4-connected gates in the same band
///    form regions (rays wrap around on full circles).
/// 2. Regions touching each other (directly, or across at most `skipAlongRay` / `skipBetweenRays` missing
///    gates) are joined by an edge weighted by the number of gate pairs, carrying the summed velocity
///    difference across it.
/// 3. Repeatedly, the edge with the largest weight is taken, the smaller region (by number of edges) is
///    unfolded by the integer number of 2·NI that minimises the mean difference across the edge, and the two
///    are merged; edges of the merged regions are combined (weights add). Union-find with fold offsets,
///    a binary heap with lazy deletion and an open-addressing edge table keep this near O(E log E).
/// 4. Each remaining connected component is shifted by a whole number of 2·NI so that it agrees with a
///    reference ("anchoring"): the environmental wind when given, else a VAD profile built from the volume's
///    high-Nyquist sweeps (volume mode), else a VAD sinusoid fitted to the sweep's largest component (whose
///    own fold is chosen so the mean fold number is zero and the VAD offset a0 lies within ±NI).
///
/// **Input repair and validation.** Rays whose every gate holds one value at the Nyquist limit are fill, not
/// data (FMI's 2009 125 m dual-PRF sweeps pad duplicated azimuths with the top code while declaring nodata 0)
/// and are ignored (`Statistics.fillRaysIgnored`). Every sweep gets an `InputQuality` (gates at ±NI, fill rays,
/// dual-PRF residuals after correction, ray-to-ray versus gate-to-gate consistency, even/odd ray bias); a
/// sweep that fails `ReferenceLimits` is never used as a reference for another sweep nor for the volume VAD,
/// and inside an accepted reference, gates in neighbourhoods dense with dual-PRF corrections or residual
/// outliers do not vote.
///
/// **Region-level refinement** (volume mode). Merge-tree subtrees (everything joined through one link — what a
/// wrong link shifts) are re-folded when weighted reference votes clearly prefer another fold:
/// - *coincident*: a validated sweep with ≥ 1.5× the Nyquist velocity within `maximumRefinementElevationGap`
///   (FMI's 0.4° Doppler sweep for the 0.3° low-PRF one); any subtree size; `Statistics.refinementStatus`
///   says whether it happened and, if not, why (`refinementNote`);
/// - *non-coincident*, only subtrees of at least `minimumNonCoincidentSubtree` gates (a mesocyclone is judged
///   only by a coincident reference): the nearest validated high-NI sweep within
///   `verticalRefinementElevationGap`, adjusted for the wind change between the two beam heights with the
///   volume's VAD profile; the previous volume's dealiased sweep at the same elevation (`previous:`, optionally
///   advected with `echoMotion`); and the VAD / environmental wind itself (weak).
///
/// **Vertical continuity** (volume mode, optional): sweeps are finalised in order of decreasing Nyquist
/// velocity; each component of a later sweep is compared with the nearest finalised, validated sweep in
/// elevation (within `maximumElevationGap`) at the same ground position, and shifted when a clear majority of
/// its gates disagree by the same whole number of 2·NI.
///
/// **Confidence** (`SweepResult.confidence`, `VCONF`, 0–100): per merge-tree subtree, the weighted share of
/// reference votes agreeing with the final fold (coincident 1, previous volume 0.6, other elevation ≤ 0.5,
/// VAD 0.2); a subtree without enough votes inherits from the subtree it was merged into, capped by how
/// unambiguous that link was; components nothing anchors stay low. Gates below `unresolvedConfidence` count
/// as unresolved (`Statistics.unresolvedGates`): the UI should hatch or dim them; `maskUnresolved` removes them.
///
/// **Undetect and nodata** gates are never filled: VRADDH keeps the raw moment's sentinels. Gates removed by
/// the degraded dual-PRF mode, and fill rays, become nodata.
///
/// **Limitations the UI must show:** dealiasing errors appear as whole patches off by 2·NI; low-NI sweeps
/// without a validated coincident reference are only as good as the other evidence (`refinementStatus`,
/// confidence); the result is only as good as the dual-PRF correction underneath. The raw field must stay one
/// key away.
public enum VelocityDealiaser {
    public struct Options: Sendable, Hashable {
        /// Bands the Nyquist interval is split into for region finding (Py-ART default 3).
        public var intervalSplits: Int = 3
        /// Missing gates bridged when connecting regions along a ray, and rays bridged between rays.
        /// (Py-ART uses 100/100; smaller values here because disconnected components are anchored to a
        /// reference wind instead of being joined over large gaps.)
        public var skipAlongRay: Int = 16
        public var skipBetweenRays: Int = 4
        /// Regions are cut into tiles of at most this many rays and this length along the ray (metres), so a
        /// wrong link inside a large band-connected patch can be corrected tile by tile. 0 disables.
        public var regionTileRays: Int = 16
        public var regionTileLength: Double = 16000
        /// Run the dual-PRF outlier correction first on sweeps whose PRFs can be determined.
        public var correctDualPRF: Bool = true
        public var dualPRF = DualPRFCorrection.Options()
        /// Environmental wind (NWP, sounding) for anchoring; how it is used: `environmentalWindRole`.
        public var environmentalWind: WindProfile? = nil
        /// `override` (default): the environmental wind replaces the VAD references. `fallback`: the volume's own
        /// VAD reference profile stays first; the environmental wind is used where it has none (no validated
        /// high-Nyquist sweep: the whole profile; otherwise only heights more than `environmentalExtension` above or
        /// below the profile's levels).
        public var environmentalWindRole: EnvironmentalWindRole = .override
        public var environmentalExtension: Double = 1000
        /// Volume mode: sweeps with at least this Nyquist velocity (m/s) build the VAD reference profile.
        public var referenceNyquist: Double = 25
        /// Volume mode: vertical-continuity pass.
        public var verticalContinuity: Bool = true
        /// Largest elevation difference (degrees) between a sweep and its continuity reference.
        public var maximumElevationGap: Double = 2.5
        /// Largest elevation difference (degrees) for region-level refinement against a higher-Nyquist sweep
        /// at any subtree size (a "coincident" reference).
        public var maximumRefinementElevationGap: Double = 0.5
        /// Minimum number of gates with a reference before a component is shifted.
        public var minimumSupport: Int = 10
        /// Share of a component's referenced gates that must agree on the shift.
        public var minimumAgreement: Double = 0.6
        /// Velocity quantity to dealias.
        public var quantity: Quantity = .vradh
        /// Beam propagation model (heights for the reference wind).
        public var beam: BeamGeometry = .standard

        /// Ignore fill rays (every gate one value at ±NI; see the type's documentation).
        public var ignoreFillRays: Bool = true
        /// Validate sweeps before they serve as references (`InputQuality`, `referenceLimits`).
        public var validateReferences: Bool = true
        public var referenceLimits = ReferenceLimits()
        /// Region-level refinement of large subtrees against a validated high-NI sweep up to this far in
        /// elevation (degrees), adjusted for the wind change with height. 0 disables.
        public var verticalRefinementElevationGap: Double = 2.0
        /// Largest beam-height difference (m) at which the non-coincident sweep may vote: further apart, the
        /// wind changes by a whole 2·NI too often in convective storms (strong, inhomogeneous shear).
        public var verticalRefinementMaximumHeightDifference: Double = 2000
        /// Smallest merge-tree subtree (gates) that the non-coincident references (other elevation, previous
        /// volume, VAD) may re-fold.
        public var minimumNonCoincidentSubtree: Int = 150
        /// Use `previous:` (when given) as a reference.
        public var temporalContinuity: Bool = true
        /// Oldest previous volume used (s).
        public var maximumPreviousAge: Double = 900
        /// Echo motion for advecting the previous volume (nil: not advected). Each advected value is turned from the
        /// beam it was measured on to the new gate's beam with the VAD profile; without that turn, advecting made the
        /// previous volume a worse predictor of the coincident high-NI sweep (Ahti 2021-06-21: 95.0 % of the gates
        /// within NI in place, 89.7 % advected, 95.7 % advected and turned). The app passes none: advected by the echo
        /// motion from reflectivity cross-correlation, the dealiased low sweeps did not get better on the fixtures
        /// (Paula, Ahti: 0.05–0.45 % fewer gates agreeing with the held-out high-NI sweep; see DESIGN.md).
        public var echoMotion: WindVector? = nil
        /// Re-fold large subtrees that disagree with the VAD / environmental wind (weak votes).
        public var regionalAnchoring: Bool = true
        /// Confidence (0…1) below which a gate counts as unresolved.
        public var unresolvedConfidence: Double = 0.5
        /// Write unresolved gates as nodata in VRADDH (the fold numbers and confidence keep them).
        public var maskUnresolved: Bool = false
        /// A gate unfolded by 3 or more intervals with confidence (0…1) below this is nodata in VRADDH (VFOLD and
        /// VCONF keep it): where a wrong fold costs most (+3 at NI 7.6 m/s adds 46 m/s) and the evidence is against
        /// it. 0 turns it off.
        public var largeFoldMinimumConfidence: Double = 0.25
        /// Volume mode, low-NI sweeps: a gate unfolded by 3 or more intervals that no validated sweep within
        /// `maximumRefinementElevationGap` confirms (none within NI of it) and at least one contradicts (NI or more
        /// away) gets a confidence just below `largeFoldMinimumConfidence`, so VRADDH leaves it out
        /// (`Statistics.contradictedLargeFoldGates`). Where the coincident sweep's echo ends, such gates have no other
        /// check: Paula 14:05 0.3° kept +3 specks (38–48 m/s) 60–68 km east at 50–98 % confidence, inherited through
        /// one merge link, where 0.5° and 0.7° read +2 (22–26 m/s).
        public var crossCheckLargeFolds: Bool = true
        /// Sample a dual-PRF reference sweep through a spike filter: the nearest gate unless it is an outlier from
        /// the median of the gates covering this gate (`reference(from:)`); off: the nearest gate always.
        public var dualPRFReferenceMedian: Bool = true
        /// VRADDH encoding: ±L with L the sweep's largest |v| rounded up to 8 m/s, at least 32, at most this
        /// (`DerivedEncoding.velocity(limit:)`; read back with `DerivedEncoding.velocityLimit(of:)`); nil = the
        /// fixed ±327 m/s encoding (`DerivedEncoding.velocity`).
        public var adaptiveEncodingCap: Double? = 100

        public init() {}
    }

    /// Limits a sweep must meet to serve as a reference for another sweep or for the volume VAD.
    public struct ReferenceLimits: Sendable, Hashable {
        /// Largest share of valid raw gates exactly at ±NI (the top or bottom code).
        public var maximumLimitFraction: Double = 0.02
        /// Largest share of rays that are fill, when `ignoreFillRays` is off (ignored fill rays are repaired,
        /// not a reason to reject the sweep).
        public var maximumFillRayFraction: Double = 0.02
        /// Largest share of gates still deviating from their neighbours after the dual-PRF correction.
        public var maximumResidualFraction: Double = 0.05
        /// Largest ratio of the median ray-to-ray to the median gate-to-gate velocity difference.
        public var maximumRayToRayRatio: Double = 4
        /// Largest median difference between even and odd neighbouring rays (m/s): a PRF-dependent bias.
        public var maximumParityBias: Double = 1.5
        /// Fewest valid gates.
        public var minimumValidGates: Int = 1000
        public init() {}
    }

    /// Why a sweep is not fit to be a reference.
    public enum QualityProblem: String, Sendable, Hashable, Codable, CaseIterable {
        /// Too many gates exactly at ±NI: saturated or mis-declared sentinel codes.
        case nyquistLimitSaturation
        /// Rays that are fill, not data, and `ignoreFillRays` is off.
        case fillRays
        /// Many gates still inconsistent with their neighbours after the dual-PRF correction.
        case dualPRFResiduals
        /// Neighbouring rays disagree far more than neighbouring gates along a ray.
        case rayToRayInconsistency
        /// Even and odd rays are biased against each other.
        case parityBias
        case tooFewGates
    }

    /// Input checks of one sweep (raw velocity; residuals after the dual-PRF correction).
    public struct InputQuality: Sendable, Hashable {
        public var rays = 0
        /// Valid raw gates outside ignored fill rays.
        public var validGates = 0
        /// Valid raw gates exactly at ±NI (within 0.6 code steps), not counting ignored fill rays.
        public var gatesAtNyquistLimit = 0
        /// Fill rays found (ignored when `Options.ignoreFillRays`).
        public var fillRays = 0
        /// Share of valid gates changed by the dual-PRF correction.
        public var dualPRFCorrectedFraction = 0.0
        /// Share of valid gates deviating from their 8 neighbours' circular mean by more than the outlier
        /// threshold after the correction.
        public var residualFraction = 0.0
        /// Median |Δv| between neighbouring rays at the same gate and between neighbouring gates of a ray (m/s).
        public var rayToRayDifference = 0.0
        public var gateToGateDifference = 0.0
        /// Median (even − odd) ray difference (m/s).
        public var parityBias = 0.0
        /// Problems against `ReferenceLimits`; empty = usable as a reference.
        public var problems: [QualityProblem] = []

        public var limitFraction: Double { validGates > 0 ? Double(gatesAtNyquistLimit) / Double(validGates) : 0 }
        public var usableAsReference: Bool { problems.isEmpty }

        /// One line for the UI, e.g. "83 % of gates at ±NI, 168 fill rays".
        public var summary: String {
            var parts: [String] = []
            for p in problems {
                switch p {
                case .nyquistLimitSaturation: parts.append(String(format: "%.0f %% of gates at ±NI", 100 * limitFraction))
                case .fillRays: parts.append("\(fillRays) fill rays of \(rays)")
                case .dualPRFResiduals: parts.append(String(format: "%.1f %% dual-PRF residuals", 100 * residualFraction))
                case .rayToRayInconsistency:
                    parts.append(String(format: "ray-to-ray |Δv| %.1f vs %.1f m/s along rays", rayToRayDifference, gateToGateDifference))
                case .parityBias: parts.append(String(format: "even/odd ray bias %.1f m/s", parityBias))
                case .tooFewGates: parts.append("\(validGates) valid gates")
                }
            }
            return parts.isEmpty ? "ok" : parts.joined(separator: ", ")
        }
    }

    /// Whether a sweep was refined against a coincident reference, and if not, why.
    public enum RefinementStatus: String, Sendable, Hashable, Codable {
        /// Refined region by region against a validated sweep with ≥ 1.5× its Nyquist velocity within
        /// `maximumRefinementElevationGap`.
        case refined
        /// The sweep's own Nyquist velocity is at least `referenceNyquist`.
        case notNeeded
        /// No sweep with ≥ 1.5× the Nyquist velocity within `maximumRefinementElevationGap`.
        case noCoincidentReference
        /// Such a sweep exists but failed validation (`Statistics.refinementNote`).
        case referenceRejected
        /// `dealias(sweep:)`, or the vertical-continuity pass is off.
        case singleSweep
    }

    /// What decided the fold of a sweep's largest component.
    /// How `Options.environmentalWind` is used.
    public enum EnvironmentalWindRole: String, Sendable, Hashable, Codable {
        case override, fallback
    }

    public enum Anchor: String, Sendable, Hashable, Codable {
        case environmentalWind, volumeProfile, sweepVAD, centred, verticalContinuity
    }

    public struct Statistics: Sendable, Hashable {
        public var validGates = 0
        public var dualPRFApplied = false
        public var dualPRFCorrectedGates = 0
        public var dualPRFRemovedGates = 0
        public var highPRFRayParity: Int?
        public var regions = 0
        public var components = 0
        public var largestComponentGates = 0
        /// Gates whose fold number is not zero.
        public var unfoldedGates = 0
        /// Gates left out of VRADDH as large folds with low confidence (`Options.largeFoldMinimumConfidence`).
        public var maskedLargeFoldGates = 0
        /// Of those, gates whose ≥ 3 fold the sweeps within `maximumRefinementElevationGap` contradicted and none
        /// confirmed (`Options.crossCheckLargeFolds`), and the sweeps that were asked.
        public var contradictedLargeFoldGates = 0
        public var crossCheckSweeps: [Int] = []
        /// Fold number → gates.
        public var foldHistogram: [Int: Int] = [:]
        public var mainAnchor: Anchor = .centred
        /// Components (other than the largest) shifted to agree with a reference.
        public var componentsShiftedByReference = 0
        /// Components shifted by the vertical-continuity pass.
        public var componentsShiftedByContinuity = 0
        /// Merge-tree regions re-folded against the coincident reference.
        public var regionsShiftedByContinuity = 0
        /// Sweep index of the component-level vertical-continuity reference: the nearest finalised, validated sweep in
        /// elevation (within `maximumElevationGap`), whatever its Nyquist velocity; not the refinement reference.
        public var continuityReferenceSweep: Int? = nil
        /// Sweep index of the coincident high-NI sweep the regions were refined against (`refinementStatus == .refined`).
        public var coincidentReferenceSweep: Int? = nil
        /// True when refined against a validated coincident reference (`refinementStatus == .refined`).
        /// Low-Nyquist sweeps (FMI NI ≈ 7.6 m/s) without one are much less reliable in strong, sheared winds;
        /// the UI should flag them and show `confidence`.
        public var refinedAgainstReference = false
        /// Merge-tree regions re-folded (as large subtrees, ≥ 5 % of the main component) against the sweep's own
        /// VAD fit.
        public var regionsShiftedByVAD = 0
        /// Wall time of this sweep's work (dual-PRF + regions + anchoring), milliseconds.
        public var milliseconds: Double = 0

        /// Input checks of this sweep (also decides whether it may serve as a reference).
        public var inputQuality = InputQuality()
        /// Fill rays set to nodata.
        public var fillRaysIgnored = 0
        /// Coincident refinement: done, or why not.
        public var refinementStatus: RefinementStatus = .singleSweep
        /// Human-readable reason when a coincident reference was rejected (e.g. "sweep 5 (0.30°, NI 35.9)
        /// rejected: 83 % of gates at ±NI, 168 fill rays of 360").
        public var refinementNote: String? = nil
        /// The coincident sweep that was rejected.
        public var rejectedReferenceSweep: Int? = nil
        /// Non-coincident high-NI sweep used for region refinement (height-adjusted), and regions it moved.
        public var verticalReferenceSweep: Int? = nil
        /// Regions re-folded by the non-coincident pass (other elevation, previous volume, VAD together).
        public var regionsShiftedByNonCoincidentReferences = 0
        /// The previous volume supplied a reference for this sweep.
        public var previousVolumeUsed = false
        /// Gates with confidence below `unresolvedConfidence`, and the mean confidence (0…1) of all valid gates.
        public var unresolvedGates = 0
        public var meanConfidence = 0.0
    }

    public struct SweepResult: Sendable {
        /// Index into `RadarVolume.sweeps` (or -1 for a lone sweep).
        public var sweepIndex: Int
        /// Nyquist velocity used (m/s).
        public var nyquist: Double
        /// `VRADDH`, canonical velocity encoding.
        public var velocity: Moment
        /// Per gate: VRADDH = (dual-PRF corrected raw) + 2·NI·n. Zero where there is no value.
        public var foldNumbers: [Int8]
        /// Per gate: 0 untouched, 1 corrected by the dual-PRF step, 2 removed by it (degraded mode) or a fill ray.
        public var dualPRFFlags: [UInt8]
        public var statistics: Statistics
        /// Per gate: confidence in the fold, 0…100 (0 where there is no value). See the type's documentation.
        public var confidence: [UInt8] = []

        /// Fold numbers as a moment (`VFOLD`, integer encoding; undetect/nodata copied from VRADDH).
        public func foldMoment() -> Moment {
            let plane = velocity.plane
            let values = foldNumbers.map { Float($0) }
            var masked = values
            let samples = plane.samples
            let encoding = velocity.encoding
            for i in 0..<masked.count where encoding.isSentinel(samples[i]) {
                masked[i] = .nan
            }
            return MomentEncoder.encode(masked, rays: plane.rays, bins: plane.bins, quantity: .velocityFoldNumber,
                                        encoding: DerivedEncoding.integer, sentinels: plane,
                                        rangeFoldedCode: encoding.rangeFoldedCode)
        }

        /// Confidence as a moment (`VCONF`, percent 0…100, integer encoding; sentinels copied from VRADDH, so
        /// with `maskUnresolved` the masked gates carry their confidence only here when the raw gate had a value).
        public func confidenceMoment() -> Moment {
            let plane = velocity.plane
            var values = [Float](repeating: .nan, count: plane.count)
            let samples = plane.samples
            let encoding = velocity.encoding
            for i in 0..<values.count where i < confidence.count {
                if !encoding.isSentinel(samples[i]) {
                    values[i] = Float(confidence[i])
                } else if confidence[i] > 0 {
                    values[i] = Float(confidence[i])
                }
            }
            return MomentEncoder.encode(values, rays: plane.rays, bins: plane.bins, quantity: .dealiasingConfidence,
                                        encoding: DerivedEncoding.integer, sentinels: plane,
                                        rangeFoldedCode: encoding.rangeFoldedCode)
        }

        /// VRADDH − raw (`VCORR`, m/s): everything the dealiaser changed, dual-PRF corrections included.
        public func correctionMoment(raw: Moment) -> Moment {
            let a = velocity.physicalValues()
            let b = raw.physicalValues()
            var d = [Float](repeating: .nan, count: a.count)
            for i in 0..<a.count where !a[i].isNaN && !b[i].isNaN { d[i] = a[i] - b[i] }
            return MomentEncoder.encode(d, rays: velocity.plane.rays, bins: velocity.plane.bins,
                                        quantity: .velocityCorrection, encoding: DerivedEncoding.velocity,
                                        sentinels: velocity.plane, rangeFoldedCode: velocity.encoding.rangeFoldedCode)
        }
    }

    public struct VolumeResult: Sendable {
        /// Index-aligned with `RadarVolume.sweeps`; nil where the sweep has no velocity or no Nyquist velocity.
        public var sweeps: [SweepResult?]
        /// The reference profile used for anchoring (environmental, or the VAD of the high-NI sweeps).
        public var referenceProfile: WindProfile?
        /// Total wall time, milliseconds.
        public var milliseconds: Double
        /// Sweeps with the velocity quantity that were not dealiased, and why (no usable Nyquist velocity:
        /// `Sweep.nyquistDerivationProblem(wavelength:)`). For the UI.
        public var skippedSweeps: [Int: String] = [:]

        /// A copy of `volume` with `VRADDH` (and `VFOLD` when `includeFoldNumbers`, `VCONF` when
        /// `includeConfidence`) added to each sweep.
        public func applied(to volume: RadarVolume, includeFoldNumbers: Bool = false,
                            includeConfidence: Bool = false) -> RadarVolume {
            var out = volume
            for (i, result) in sweeps.enumerated() {
                guard let result, i < out.sweeps.count else { continue }
                out.sweeps[i].moments[.dealiasedVelocity] = result.velocity
                if out.sweeps[i].nyquistVelocity == nil { out.sweeps[i].nyquistVelocity = result.nyquist }
                if includeFoldNumbers { out.sweeps[i].moments[.velocityFoldNumber] = result.foldMoment() }
                if includeConfidence { out.sweeps[i].moments[.dealiasingConfidence] = result.confidenceMoment() }
            }
            return out
        }
    }

    // MARK: Public entry points

    /// Dealiases one sweep on its own (no volume reference, no vertical continuity).
    ///
    /// - Parameters:
    ///   - wavelength: centimetres, for the dual-PRF parameters when only one PRF is in the file, and for the
    ///     Nyquist velocity when the file declares none (TDWR: λ·PRF/4, `Sweep.nyquistVelocity(wavelength:)`).
    ///   - siteHeight: antenna height above MSL (m), for the environmental-wind reference heights.
    /// - Throws: `missingNyquistVelocity` when the Nyquist velocity is neither declared nor derivable.
    public static func dealias(sweep: Sweep, wavelength: Double? = nil, siteHeight: Double = 0,
                               options: Options = Options()) throws -> SweepResult {
        guard sweep.moments[options.quantity] != nil else {
            throw ProductError.missingQuantity(options.quantity, sweep: -1)
        }
        guard let ni = sweep.nyquistVelocity(wavelength: wavelength), ni > 0 else {
            throw ProductError.missingNyquistVelocity(sweep: -1)
        }
        var sweep = sweep
        sweep.nyquistVelocity = ni
        var work = SweepWork(sweep: sweep, index: -1, nyquist: ni, wavelength: wavelength, siteHeight: siteHeight,
                             options: options)
        work.unfoldRegions(options: options)
        if let wind = options.environmentalWind, !wind.isEmpty {
            let reference = work.reference(profile: wind, beam: options.beam)
            work.anchorAll(reference: reference, options: options, anchor: .environmentalWind)
            let evidence = SweepWork.Evidence(values: reference, weight: max(0.25, work.vadWeight), mask: nil, primary: false)
            if options.regionalAnchoring {
                work.statistics.regionsShiftedByNonCoincidentReferences += work.refineWeighted(
                    [evidence], minimumSubtreeGates: max(500, work.validCount / 20), minimumSupport: 50,
                    minimumAgreement: 0.8, dominance: 4)
            }
            work.evidence.append(evidence)
        } else {
            work.anchorSelf(options: options)
            let fits = work.ringFits(component: work.mainComponent >= 0 ? work.mainComponent : nil)
            if fits.contains(where: { $0 != nil }) {
                work.evidence.append(.init(values: work.reference(fits: fits), weight: max(0.25, work.vadWeight), mask: nil, primary: false))
            }
        }
        work.computeConfidence(options: options)
        return work.result(rawMoment: sweep.moments[options.quantity], options: options)
    }

    /// Dealiases every sweep of a volume that has the velocity quantity and a Nyquist velocity (declared, or
    /// derived from a single PRF and the volume's wavelength: `RadarVolume.withDerivedNyquistVelocities()`;
    /// sweeps with neither are skipped, their result nil). Sweeps are processed in parallel where they are
    /// independent. Range-folded gates (NEXRAD) are no data for the analysis and stay range folded in VRADDH.
    ///
    /// - Parameters:
    ///   - previous: an earlier volume of the same radar (≤ `maximumPreviousAge` older) carrying
    ///     dealiased velocity — e.g. `VolumeResult.applied(to:includeConfidence: true)` of the previous call;
    ///     its `VCONF`, when present, restricts the reference to confident gates. Used for low-Nyquist sweeps as a
    ///     non-coincident reference (`temporalContinuity`).
    ///   - isCancelled: checked once per sweep and pass (never per gate); once true the remaining work is skipped
    ///     and the result has no sweeps (the caller discards it).
    public static func dealias(volume: RadarVolume, options: Options = Options(),
                               previous: RadarVolume? = nil,
                               isCancelled: @escaping @Sendable () -> Bool = { false }) -> VolumeResult {
        let start = ContinuousClock.now
        let volume = volume.withDerivedNyquistVelocities()
        let (all, profile) = works(volume: volume, options: options, previous: previous, isCancelled: isCancelled)

        // 4. Confidence and output.
        var results = [SweepResult?](repeating: nil, count: volume.sweeps.count)
        let finished = ConcurrentSlots<SweepResult>(count: all.count)
        parallelFor(all.count) { k in
            guard !isCancelled() else { return }
            var work = all[k]
            work.computeConfidence(options: options)
            finished.set(k, work.result(rawMoment: volume.sweeps[work.index].moments[options.quantity], options: options))
        }
        guard !isCancelled() else { return VolumeResult(sweeps: results, referenceProfile: nil, milliseconds: 0) }
        for (k, r) in finished.values().enumerated() { results[all[k].index] = r }
        var skipped: [Int: String] = [:]
        let problems = volume.nyquistDerivationProblems()
        for (i, sweep) in volume.sweeps.enumerated() where sweep.moments[options.quantity] != nil && results[i] == nil {
            skipped[i] = problems[i] ?? "no Nyquist velocity"
        }
        let elapsed = ContinuousClock.now - start
        return VolumeResult(sweeps: results, referenceProfile: profile,
                            milliseconds: Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3,
                            skippedSweeps: skipped)
    }

    /// Steps 1–3 of `dealias(volume:)` on a volume whose Nyquist velocities are already derived: the finalised
    /// per-sweep work (in the order of the candidate sweeps) and the reference profile; none once `isCancelled`.
    static func works(volume: RadarVolume, options: Options, previous: RadarVolume?,
                      isCancelled: @escaping @Sendable () -> Bool = { false }) -> ([SweepWork], WindProfile?) {
        let candidates = volume.sweeps.indices.filter {
            volume.sweeps[$0].moments[options.quantity] != nil && (volume.sweeps[$0].nyquistVelocity ?? 0) > 0
        }
        // 1. Input checks, dual-PRF, regions, self-anchoring: in parallel.
        let works = ConcurrentSlots<SweepWork>(count: candidates.count)
        parallelFor(candidates.count) { k in
            guard !isCancelled() else { return }
            let index = candidates[k]
            let sweep = volume.sweeps[index]
            var work = SweepWork(sweep: sweep, index: index, nyquist: sweep.nyquistVelocity ?? 1,
                                 wavelength: volume.wavelength, siteHeight: volume.site.height, options: options)
            guard !isCancelled() else { return }
            work.unfoldRegions(options: options)
            guard !isCancelled() else { return }
            if let wind = options.environmentalWind, !wind.isEmpty, options.environmentalWindRole == .override {
                work.anchorAll(reference: work.reference(profile: wind, beam: options.beam), options: options,
                               anchor: .environmentalWind)
            } else {
                work.anchorSelf(options: options)
            }
            works.set(k, work)
        }
        guard !isCancelled() else { return ([], nil) }
        var all = works.values()
        let usable = all.map { !options.validateReferences || $0.statistics.inputQuality.usableAsReference }

        // 2. Reference profile from the validated high-Nyquist sweeps; re-anchor every sweep against it.
        let environmental = (options.environmentalWind?.isEmpty ?? true) ? nil : options.environmentalWind
        var profile = options.environmentalWindRole == .override ? environmental : nil
        if profile == nil {
            let sources = all.indices.filter { Double(all[$0].nyquist) >= options.referenceNyquist && usable[$0] }.map { all[$0] }
            profile = referenceProfile(from: sources, beam: options.beam)
            var anchor = Anchor.volumeProfile
            if let environmental {
                // Fallback: the environmental wind where the volume has no reference of its own.
                if let own = profile, !own.isEmpty {
                    profile = Self.extended(own, with: environmental, margin: options.environmentalExtension)
                } else {
                    profile = environmental
                    anchor = .environmentalWind
                }
            }
            if let profile, !profile.isEmpty {
                let p = profile
                let shared = ConcurrentSlots<SweepWork>(count: all.count)
                let snapshot = all
                parallelFor(snapshot.count) { k in
                    guard !isCancelled() else { return }
                    var work = snapshot[k]
                    work.anchorAll(reference: work.reference(profile: p, beam: options.beam), options: options,
                                   anchor: anchor)
                    shared.set(k, work)
                }
                guard !isCancelled() else { return ([], nil) }
                all = shared.values()
            }
        }
        let profileReference: WindProfile? = (profile?.isEmpty ?? true) ? nil : profile

        // 3. Vertical continuity and region refinement, most reliable (highest NI) sweeps first.
        let previousSweeps = options.temporalContinuity ? previousReferences(previous, for: volume, works: all, options: options)
                                                        : [Int: PreviousSweep]()
        if options.verticalContinuity && all.count > 1 {
            let order = all.indices.sorted {
                (all[$0].nyquist, -abs(all[$0].elevation)) > (all[$1].nyquist, -abs(all[$1].elevation))
            }
            var done: [Int] = []
            for k in order {
                guard !isCancelled() else { return ([], nil) }
                let elevation = all[k].elevation
                let referenceCandidates = done.filter { usable[$0] && abs(all[$0].elevation - elevation) <= options.maximumElevationGap }
                if let ref = referenceCandidates.min(by: {
                    (abs(all[$0].elevation - elevation), -all[$0].nyquist) < (abs(all[$1].elevation - elevation), -all[$1].nyquist)
                }) {
                    let reference = all[k].reference(from: all[ref], beam: options.beam, shear: profileReference, median: options.dualPRFReferenceMedian)
                    all[k].statistics.continuityReferenceSweep = all[ref].index
                    all[k].anchorAll(reference: reference, options: options, anchor: .verticalContinuity,
                                     continuity: true)
                }
                if Double(all[k].nyquist) >= options.referenceNyquist {
                    all[k].statistics.refinementStatus = .notNeeded
                    if let vad = all[k].vadEvidence(profile: profileReference, beam: options.beam) {
                    all[k].refineHighNyquist(vad: vad, options: options)
                    all[k].evidence.append(vad)
                }
                } else {
                    refineLowNyquist(&all, k: k, done: done, usable: usable, profile: profileReference,
                                     previous: previousSweeps[k], options: options)
                }
                all[k].computeConfidence(options: options)
                done.append(k)
            }
            if options.crossCheckLargeFolds && options.largeFoldMinimumConfidence > 0 {
                for k in done where Double(all[k].nyquist) < options.referenceNyquist {
                    guard !isCancelled() else { return ([], nil) }
                    crossCheckLargeFolds(&all, k: k, usable: usable, profile: profileReference, options: options)
                }
            }
        } else {
            for k in all.indices {
                if let vad = all[k].vadEvidence(profile: profileReference, beam: options.beam) {
                    all[k].refineHighNyquist(vad: vad, options: options)
                    all[k].evidence.append(vad)
                }
                all[k].statistics.refinementStatus = Double(all[k].nyquist) >= options.referenceNyquist ? .notNeeded
                    : (options.verticalContinuity ? .noCoincidentReference : .singleSweep)
            }
        }
        return (all, profile)
    }

    /// Region refinement of a low-Nyquist sweep `all[k]` against the evidence available: first the
    /// non-coincident references together (other elevation, previous volume, VAD as a tie-breaker), large
    /// subtrees only; then the VAD alone for very large subtrees (`regionalAnchoring`); then the coincident
    /// sweep at any size. Keeps the references as evidence for the confidence.
    static func refineLowNyquist(_ all: inout [SweepWork], k: Int, done: [Int], usable: [Bool], profile: WindProfile?,
                                 previous: PreviousSweep?, options: Options) {
        let elevation = all[k].elevation
        let ni = all[k].nyquist
        let fast = done.filter { all[$0].nyquist >= 1.5 * ni }
        let coincidentAll = fast.filter { abs(all[$0].elevation - elevation) <= options.maximumRefinementElevationGap }
        let nearest: (Int, Int) -> Bool = {
            (abs(all[$0].elevation - elevation), -all[$0].nyquist) < (abs(all[$1].elevation - elevation), -all[$1].nyquist)
        }
        let coincident = coincidentAll.filter { usable[$0] }.min(by: nearest)

        var weak: [SweepWork.Evidence] = []
        if options.verticalRefinementElevationGap > 0,
           let vertical = fast.filter({ usable[$0] && $0 != coincident
                                        && abs(all[$0].elevation - elevation) <= options.verticalRefinementElevationGap })
               .min(by: nearest) {
            let gap = abs(all[vertical].elevation - elevation)
            let reference = all[k].reference(from: all[vertical], beam: options.beam, shear: profile, maximumHeightDifference: options.verticalRefinementMaximumHeightDifference, median: options.dualPRFReferenceMedian)
            let weight = Float(0.5 * (1 - gap / (2 * max(options.verticalRefinementElevationGap, 1e-6))))
            weak.append(.init(values: reference, weight: weight, mask: all[k].aliasConsistencyMask(reference)))
            all[k].statistics.verticalReferenceSweep = all[vertical].index
        }
        if let previous {
            let reference = all[k].reference(previous: previous, beam: options.beam, profile: profile)
            weak.append(.init(values: reference, weight: 0.8, mask: all[k].aliasConsistencyMask(reference)))
            all[k].statistics.previousVolumeUsed = true
        }
        var vad = all[k].vadEvidence(profile: profile, beam: options.beam)
        if let v = vad { vad?.mask = all[k].aliasConsistencyMask(v.values) }
        let validCount = all[k].validCount
        var shifted = 0
        if !weak.isEmpty {
            let votes = weak + [vad].compactMap { $0 }
            for _ in 0..<2 {
                let n = all[k].refineWeighted(votes, minimumSubtreeGates: max(options.minimumNonCoincidentSubtree, validCount / 400),
                                              minimumSupport: 30, minimumAgreement: 0.6, dominance: 2,
                                              minimumPrimary: 15)
                shifted += n
                if n == 0 { break }
            }
        }
        if options.regionalAnchoring, let vad {
            shifted += all[k].refineWeighted([vad], minimumSubtreeGates: max(500, validCount / 20), minimumSupport: 50,
                                             minimumAgreement: 0.75, dominance: 3)
        }
        all[k].statistics.regionsShiftedByNonCoincidentReferences += shifted
        all[k].evidence += weak + [vad].compactMap { $0 }

        if let c = coincident {
            let reference = all[k].reference(from: all[c], beam: options.beam, median: options.dualPRFReferenceMedian)
            all[k].statistics.regionsShiftedByContinuity += all[k].refineRegions(reference: reference, options: options)
            all[k].statistics.refinedAgainstReference = true
            all[k].statistics.refinementStatus = .refined
            all[k].statistics.coincidentReferenceSweep = all[c].index
            all[k].evidence.append(.init(values: reference, weight: 1, mask: nil))
        } else if let rejected = coincidentAll.min(by: nearest) {
            let q = all[rejected].statistics.inputQuality
            all[k].statistics.refinementStatus = .referenceRejected
            all[k].statistics.rejectedReferenceSweep = all[rejected].index
            all[k].statistics.refinementNote = String(format: "sweep %d (%.2f°, NI %.1f m/s) rejected as reference: %@",
                                                      all[rejected].index, all[rejected].elevation,
                                                      Double(all[rejected].nyquist), q.summary)
        } else {
            all[k].statistics.refinementStatus = .noCoincidentReference
        }
    }

    /// `Options.crossCheckLargeFolds` for `all[k]`, after every sweep is finalised: marks the gates unfolded by 3 or
    /// more that no validated sweep within `maximumRefinementElevationGap` confirms and at least one contradicts
    /// (`SweepWork.contradicted`; `computeConfidence` caps them below `largeFoldMinimumConfidence`). Each other sweep
    /// is sampled as for the coincident refinement (dual-PRF ones through the spike filter, gates its validation or
    /// its confidence leave out give nothing), adjusted for the wind change between the beam heights.
    static func crossCheckLargeFolds(_ all: inout [SweepWork], k: Int, usable: [Bool], profile: WindProfile?, options: Options) {
        let elevation = all[k].elevation, ni = all[k].nyquist
        let others = all.indices.filter {
            $0 != k && usable[$0] && abs(all[$0].elevation - elevation) <= options.maximumRefinementElevationGap
        }
        guard !others.isEmpty else { return }
        let work = all[k]
        guard work.gateRegion.contains(where: { $0 >= 0 && abs(work.fold(region: Int($0))) >= 3 }) else { return }
        let references = others.map {
            work.reference(from: all[$0], beam: options.beam, shear: profile, median: options.dualPRFReferenceMedian)
        }
        var flags = [Bool](repeating: false, count: work.gateRegion.count)
        var count = 0
        for g in flags.indices {
            let r = Int(work.gateRegion[g])
            guard r >= 0, abs(work.fold(region: r)) >= 3 else { continue }
            let v = work.dealiased(g)
            var confirmed = false, contradicted = false
            for reference in references {
                let x = reference[g]
                if x.isNaN { continue }
                if abs(x - v) < ni { confirmed = true; break }
                contradicted = true
            }
            if contradicted && !confirmed { flags[g] = true; count += 1 }
        }
        all[k].contradicted = count > 0 ? flags : []
        all[k].statistics.contradictedLargeFoldGates = count
        all[k].statistics.crossCheckSweeps = others.map { all[$0].index }
    }

    /// A previous volume's dealiased sweep matched to a sweep of this volume.
    struct PreviousSweep: @unchecked Sendable {
        let geometry: SweepGeometry
        let elevation: Double
        /// Dealiased velocity, NaN where none or not confident.
        let values: [Float]
        /// Seconds between the two volumes.
        let age: Double
        let motion: WindVector?
    }

    /// For each work index, the previous volume's sweep at the same elevation (±0.15°) with dealiased velocity.
    static func previousReferences(_ previous: RadarVolume?, for volume: RadarVolume, works: [SweepWork],
                                   options: Options) -> [Int: PreviousSweep] {
        guard let previous, previous.site.id == volume.site.id || previous.site.id.isEmpty || volume.site.id.isEmpty
        else { return [:] }
        let age = volume.nominalTime.timeIntervalSince(previous.nominalTime)
        guard age > 0, age <= options.maximumPreviousAge else { return [:] }
        var cache: [Int: PreviousSweep] = [:]
        var out: [Int: PreviousSweep] = [:]
        for (k, work) in works.enumerated() where Double(work.nyquist) < options.referenceNyquist {
            let candidates = previous.sweeps.indices.filter { i in
                let s = previous.sweeps[i]
                guard abs(s.elevation - work.elevation) <= 0.15, let choice = VelocityInput.choose(s), choice.dealiased,
                      s.moments[choice.quantity] != nil else { return false }
                return true
            }
            guard let best = candidates.min(by: {
                let a = previous.sweeps[$0], b = previous.sweeps[$1]
                return (abs(a.elevation - work.elevation), abs(a.rangeStep - work.geometry.rangeStep))
                    < (abs(b.elevation - work.elevation), abs(b.rangeStep - work.geometry.rangeStep))
            }) else { continue }
            if let cached = cache[best] { out[k] = cached; continue }
            let s = previous.sweeps[best]
            guard let quantity = VelocityInput.choose(s)?.quantity, let moment = s.moments[quantity] else { continue }
            var values = moment.physicalValues()
            if let confidence = s.moments[.dealiasingConfidence], confidence.plane.count == values.count {
                let c = confidence.physicalValues()
                for i in values.indices where !(c[i] >= 50) { values[i] = .nan }
            }
            let p = PreviousSweep(geometry: SweepGeometry(s), elevation: s.elevation, values: values, age: age,
                                  motion: options.echoMotion)
            cache[best] = p
            out[k] = p
        }
        return out
    }

    /// VAD reference profile (heights MSL) from dealiased sweeps: rings with good azimuthal coverage, binned
    /// into 250 m layers, median wind per layer.
    /// `own` with the levels of `environmental` more than `margin` below its lowest or above its highest level.
    static func extended(_ own: WindProfile, with environmental: WindProfile, margin: Double) -> WindProfile {
        guard let low = own.levels.first?.height, let high = own.levels.last?.height else { return environmental }
        let outside = environmental.levels.filter { $0.height < low - margin || $0.height > high + margin }
        return outside.isEmpty ? own : WindProfile(levels: own.levels + outside)
    }

    static func referenceProfile(from works: [SweepWork], beam: BeamGeometry) -> WindProfile? {
        var layers: [Int: (u: [Double], v: [Double])] = [:]
        for work in works where abs(work.elevation) <= 45 && abs(work.elevation) >= 0.2 {
            let fits = work.ringFits(component: nil)
            let cosEl = cos(work.elevation * .pi / 180)
            for fit in fits {
                guard let fit else { continue }
                let range = work.geometry.rangeCenter(bin: fit.centerBin)
                guard range >= 2000 else { continue }
                let height = beam.heightAboveAntenna(range: range, elevation: work.elevation) + work.siteHeight
                let layer = Int((height / 250).rounded(.down))
                layers[layer, default: ([], [])].u.append(fit.b1 / cosEl)
                layers[layer, default: ([], [])].v.append(fit.a1 / cosEl)
            }
        }
        let levels = layers.compactMap { (layer, value) -> WindProfile.Level? in
            guard value.u.count >= 2 else { return nil }
            return WindProfile.Level(height: (Double(layer) + 0.5) * 250,
                                     wind: WindVector(u: median(value.u), v: median(value.v)))
        }
        return levels.isEmpty ? nil : WindProfile(levels: levels)
    }
}


// MARK: - Thread-safe result slots

/// Fixed slots written once each from `concurrentPerform` iterations.
final class ConcurrentSlots<T>: @unchecked Sendable {
    private var storage: [T?]
    private let lock = NSLock()
    init(count: Int) { storage = [T?](repeating: nil, count: count) }
    func set(_ i: Int, _ value: T) { lock.withLock { storage[i] = value } }
    func values() -> [T] { lock.withLock { storage.compactMap { $0 } } }
    func optionalValues() -> [T?] { lock.withLock { storage } }
}

// MARK: - Per-sweep work

struct SweepWork: @unchecked Sendable {
    let index: Int
    let geometry: SweepGeometry
    let elevation: Double
    let nyquist: Float
    let siteHeight: Double
    var values: [Float]               // dual-PRF corrected, NaN = no value
    var dualFlags: [UInt8]
    var gateRegion: [Int32] = []      // -1: no value
    var regionFold: [Int32] = []      // fold relative to the component's frame
    var regionParent: [Int32] = []    // merge tree: the region each region was merged into (root: itself)
    /// The link that merged each region into its parent: how clearly the mean difference across it was a whole
    /// number of intervals (1 clear … 0 half-way), and its weight (gate pairs, a clear pair counting 16).
    var regionEdgeClarity: [Float] = []
    var regionEdgeWeight: [Float] = []
    var regionComponent: [Int32] = []
    var componentSize: [Int] = []
    var componentShift: [Int32] = []
    var mainComponent: Int = -1
    var statistics = VelocityDealiaser.Statistics()
    var clockStart: ContinuousClock.Instant
    /// Gates of this sweep that may vote when it serves as a reference for another sweep (false in
    /// neighbourhoods dense with dual-PRF corrections or residual outliers).
    var referenceMask: [Bool] = []
    /// References kept for the confidence (per gate of this sweep).
    var evidence: [Evidence] = []
    var confidence: [UInt8] = []
    /// Per gate (empty: none): a ≥ 3 fold the neighbouring elevations contradict (`crossCheckLargeFolds`).
    var contradicted: [Bool] = []
    /// Confidence of a component nothing anchors (high-NI sweeps rarely fold).
    var baseConfidence: Float

    struct Evidence {
        var values: [Float]
        var weight: Float
        var mask: [Bool]?
        /// Counts towards `minimumPrimary` in `refineWeighted` (false for the VAD).
        var primary: Bool = true
    }

    var validCount: Int { statistics.validGates }

    init(sweep: Sweep, index: Int, nyquist: Double, wavelength: Double?, siteHeight: Double,
         options: VelocityDealiaser.Options) {
        clockStart = ContinuousClock.now
        self.index = index
        geometry = SweepGeometry(sweep)
        elevation = sweep.elevation
        self.nyquist = Float(nyquist)
        self.siteHeight = siteHeight
        baseConfidence = Float(min(0.9, max(0.35, 0.9 * nyquist / max(options.referenceNyquist, 1))))
        let moment = sweep.moments[options.quantity]
        let raw = moment?.physicalValues() ?? []
        var input = raw
        var flags = [UInt8](repeating: 0, count: raw.count)
        // Input checks on the raw field: gates at ±NI and fill rays.
        var quality = VelocityDealiaser.InputQuality()
        quality.rays = geometry.rays
        let codeStep = Float(moment?.encoding.gain ?? 0.01)
        let limit = Float(nyquist) - max(0.6 * codeStep, 0.002 * Float(nyquist))
        let rays = geometry.rays, bins = geometry.bins
        var fill = 0
        for ray in 0..<rays where raw.count == rays * bins {
            var n = 0, atLimit = 0
            var lo = Float.infinity, hi = -Float.infinity
            for b in 0..<bins {
                let v = raw[ray * bins + b]
                if v.isNaN { continue }
                n += 1
                if abs(v) >= limit { atLimit += 1 }
                lo = min(lo, v); hi = max(hi, v)
            }
            if n >= max(10, bins * 9 / 10) && atLimit == n && hi - lo <= 1e-3 {
                fill += 1
                if options.ignoreFillRays {
                    for b in 0..<bins { input[ray * bins + b] = .nan; flags[ray * bins + b] = 2 }
                    continue
                }
            }
            quality.validGates += n
            quality.gatesAtNyquistLimit += atLimit
        }
        quality.fillRays = fill
        if options.ignoreFillRays { statistics.fillRaysIgnored = fill }
        var vals = input
        var parameters: DualPRFCorrection.Parameters? = nil
        if options.correctDualPRF, let p = DualPRFCorrection.Parameters.from(sweep: sweep, wavelength: wavelength) {
            parameters = p
            let r = DualPRFCorrection.correct(values: input, geometry: geometry, parameters: p,
                                              nyquist: nyquist, options: options.dualPRF)
            vals = r.values
            for i in 0..<flags.count where flags[i] == 0 { flags[i] = r.flags[i] }
            statistics.dualPRFApplied = true
            statistics.dualPRFCorrectedGates = r.correctedGates
            statistics.dualPRFRemovedGates = r.removedGates
            statistics.highPRFRayParity = r.highPRFRayParity
        }
        values = vals
        dualFlags = flags
        // Consistency of the corrected field, and the gates fit to vote as a reference.
        let consistency = SweepWork.consistency(values: vals, flags: flags, geometry: geometry,
                                                extendedNyquist: Float(nyquist),
                                                threshold: Float(parameters?.lowNyquist ?? 0.5 * nyquist))
        referenceMask = consistency.mask
        quality.residualFraction = consistency.residualFraction
        quality.rayToRayDifference = consistency.rayToRay
        quality.gateToGateDifference = consistency.gateToGate
        quality.parityBias = consistency.parityBias
        let valid = max(1, quality.validGates)
        quality.dualPRFCorrectedFraction = Double(statistics.dualPRFCorrectedGates) / Double(valid)
        let limits = options.referenceLimits
        var problems: [VelocityDealiaser.QualityProblem] = []
        if quality.limitFraction > limits.maximumLimitFraction { problems.append(.nyquistLimitSaturation) }
        if !options.ignoreFillRays && Double(fill) > limits.maximumFillRayFraction * Double(max(1, rays)) {
            problems.append(.fillRays)
        }
        if quality.residualFraction > limits.maximumResidualFraction { problems.append(.dualPRFResiduals) }
        if quality.gateToGateDifference > 0,
           quality.rayToRayDifference > limits.maximumRayToRayRatio * max(quality.gateToGateDifference, 0.25) {
            problems.append(.rayToRayInconsistency)
        }
        if abs(quality.parityBias) > limits.maximumParityBias { problems.append(.parityBias) }
        if quality.validGates < limits.minimumValidGates { problems.append(.tooFewGates) }
        quality.problems = problems
        statistics.inputQuality = quality
    }

    // MARK: Regions and merging

    mutating func unfoldRegions(options: VelocityDealiaser.Options) {
        let rays = geometry.rays, bins = geometry.bins
        // Regions are cut into tiles so that one region cannot span a whole storm through narrow necks: the
        // merging joins consistent tiles again at once, and the refinement can re-fold a tile on its own.
        let tileRays = max(0, options.regionTileRays)
        let tileBins = options.regionTileLength > 0 ? max(4, Int((options.regionTileLength / geometry.rangeStep).rounded())) : 0
        let count = rays * bins
        let ni = nyquist
        let splits = max(1, options.intervalSplits)

        // Bands.
        var band = [UInt8](repeating: 255, count: count)
        var valid = 0
        for i in 0..<count {
            let v = values[i]
            if v.isNaN { continue }
            valid += 1
            let t = (min(max(v, -ni), ni) + ni) / (2 * ni) * Float(splits)
            band[i] = UInt8(min(splits - 1, max(0, Int(t))))
        }
        statistics.validGates = valid

        // Runs of equal band along each ray.
        var runStart: [Int32] = [], runEnd: [Int32] = [], runBand: [UInt8] = []
        var rayRuns = [Int32](repeating: 0, count: rays + 1)
        runStart.reserveCapacity(valid / 4 + 16)
        runEnd.reserveCapacity(valid / 4 + 16)
        runBand.reserveCapacity(valid / 4 + 16)
        band.withUnsafeBufferPointer { bd in
            for ray in 0..<rays {
                rayRuns[ray] = Int32(runStart.count)
                let base = ray * bins
                var b = 0
                while b < bins {
                    let x = bd[base + b]
                    if x == 255 { b += 1; continue }
                    var e = b + 1
                    while e < bins && bd[base + e] == x && (tileBins == 0 || e % tileBins != 0) { e += 1 }
                    runStart.append(Int32(b)); runEnd.append(Int32(e)); runBand.append(x)
                    b = e
                }
            }
        }
        rayRuns[rays] = Int32(runStart.count)
        let runCount = runStart.count

        // Union-find over runs (4-connectivity between neighbouring rays, same band).
        var parent = [Int32](0..<Int32(runCount))
        func find(_ x: Int32, _ p: inout [Int32]) -> Int32 {
            var x = x
            while p[Int(x)] != x {
                p[Int(x)] = p[Int(p[Int(x)])]
                x = p[Int(x)]
            }
            return x
        }
        func connect(_ r1: Int, _ r2: Int) {
            var i = Int(rayRuns[r1]), j = Int(rayRuns[r2])
            let iEnd = Int(rayRuns[r1 + 1]), jEnd = Int(rayRuns[r2 + 1])
            while i < iEnd && j < jEnd {
                if runStart[i] < runEnd[j] && runStart[j] < runEnd[i] && runBand[i] == runBand[j] {
                    let a = find(Int32(i), &parent), b = find(Int32(j), &parent)
                    if a != b { parent[Int(max(a, b))] = min(a, b) }
                }
                if runEnd[i] < runEnd[j] { i += 1 } else { j += 1 }
            }
        }
        if rays > 1 {
            for ray in 0..<(rays - 1) where tileRays == 0 || (ray + 1) % tileRays != 0 { connect(ray, ray + 1) }
            if geometry.isFullCircle && rays > 2 && (tileRays == 0 || tileRays >= rays) { connect(rays - 1, 0) }
        }
        var runRegion = [Int32](repeating: -1, count: runCount)
        var regionOfRoot = [Int32](repeating: -1, count: runCount)
        var regionSize: [Int32] = []
        for i in 0..<runCount {
            let root = Int(find(Int32(i), &parent))
            if regionOfRoot[root] < 0 {
                regionOfRoot[root] = Int32(regionSize.count)
                regionSize.append(0)
            }
            let region = regionOfRoot[root]
            runRegion[i] = region
            regionSize[Int(region)] += runEnd[i] - runStart[i]
        }
        let regions = regionSize.count
        statistics.regions = regions
        var gateRegion = [Int32](repeating: -1, count: count)
        for ray in 0..<rays {
            for i in Int(rayRuns[ray])..<Int(rayRuns[ray + 1]) {
                let base = ray * bins
                for b in Int(runStart[i])..<Int(runEnd[i]) { gateRegion[base + b] = runRegion[i] }
            }
        }

        // Edges between regions.
        var table = EdgeTable(expected: max(64, regions * 4))
        var edgeA: [Int32] = [], edgeB: [Int32] = [], edgeCount: [Int32] = [], edgeSum: [Double] = []
        // Gate pairs are weighted by how unambiguous their implied fold shift is: a difference near a whole
        // number of intervals (0, ±2NI) counts 16, one near an odd multiple of NI (noise or real shear across
        // the folding boundary) counts 1. Edge weights and sums are in these units.
        let pairInterval = 2 * Double(ni)
        @inline(__always) func addPair(_ ga: Int, _ gb: Int) {
            let ra = gateRegion[ga], rb = gateRegion[gb]
            if ra == rb { return }
            let lo = min(ra, rb), hi = max(ra, rb)
            let d = Double(ra == lo ? values[ga] - values[gb] : values[gb] - values[ga])
            let ratio = d / pairInterval
            let confidence = 1 - 2 * abs(ratio - ratio.rounded())
            let w = Int32(1 + (15 * confidence).rounded())
            let key = UInt64(UInt32(lo)) << 32 | UInt64(UInt32(hi))
            let e = table.find(key)
            if e >= 0 {
                edgeCount[Int(e)] += w
                edgeSum[Int(e)] += Double(w) * d
            } else {
                table.insert(key, Int32(edgeA.count))
                edgeA.append(lo); edgeB.append(hi); edgeCount.append(w); edgeSum.append(Double(w) * d)
            }
        }
        // Along rays: consecutive runs.
        for ray in 0..<rays {
            let first = Int(rayRuns[ray]), last = Int(rayRuns[ray + 1])
            if last - first < 2 { continue }
            for i in first..<(last - 1) {
                let gap = Int(runStart[i + 1] - runEnd[i])
                if gap <= options.skipAlongRay {
                    addPair(ray * bins + Int(runEnd[i]) - 1, ray * bins + Int(runStart[i + 1]))
                }
            }
        }
        // Between rays, per bin, bridging up to skipBetweenRays missing rays.
        let skip = max(0, options.skipBetweenRays)
        var lastRay = [Int32](repeating: -1, count: bins)
        let wrap = geometry.isFullCircle && rays > 2
        if wrap {
            for ray in max(0, rays - skip - 1)..<rays {
                for b in 0..<bins where gateRegion[ray * bins + b] >= 0 { lastRay[b] = Int32(ray) }
            }
        }
        for ray in 0..<rays {
            let base = ray * bins
            for b in 0..<bins {
                let g = base + b
                if gateRegion[g] < 0 { continue }
                let last = Int(lastRay[b])
                if last >= 0 {
                    var distance = ray - last
                    if distance <= 0 { distance += rays }
                    if distance <= skip + 1 && last != ray { addPair(last * bins + b, g) }
                }
                lastRay[b] = Int32(ray)
            }
        }

        // Merge.
        var regionParent = [Int32](0..<Int32(regions))
        var regionOffset = [Int32](repeating: 0, count: regions)
        var edgeClarity = [Float](repeating: 1, count: regions)
        var edgeWeight = [Float](repeating: 0, count: regions)
        var head = [Int32](repeating: -1, count: regions)
        var degree = [Int32](repeating: 0, count: regions)
        var nodeEdge: [Int32] = [], nodeNext: [Int32] = []
        nodeEdge.reserveCapacity(edgeA.count * 3)
        nodeNext.reserveCapacity(edgeA.count * 3)
        @inline(__always) func link(_ region: Int32, _ edge: Int32) {
            nodeEdge.append(edge)
            nodeNext.append(head[Int(region)])
            head[Int(region)] = Int32(nodeEdge.count - 1)
            degree[Int(region)] += 1
        }
        var alive = [Bool](repeating: true, count: edgeA.count)
        var heap = MaxHeap()
        for e in 0..<edgeA.count {
            link(edgeA[e], Int32(e))
            link(edgeB[e], Int32(e))
            heap.push(count: edgeCount[e], edge: Int32(e))
        }
        let interval = 2 * Double(ni)
        while let top = heap.pop() {
            let e = Int(top.edge)
            guard alive[e], edgeCount[e] == top.count else { continue }
            let a = edgeA[e], b = edgeB[e]
            let mean = edgeSum[e] / Double(edgeCount[e])      // v_a − v_b
            // Merge the region with fewer edges into the other.
            let (x, y, shift): (Int32, Int32, Int32) = degree[Int(a)] <= degree[Int(b)]
                ? (a, b, Int32((-mean / interval).rounded()))
                : (b, a, Int32((mean / interval).rounded()))
            alive[e] = false
            regionParent[Int(x)] = y
            regionOffset[Int(x)] = shift
            let ratio = mean / interval
            edgeClarity[Int(x)] = Float(1 - 2 * abs(ratio - ratio.rounded()))
            edgeWeight[Int(x)] = Float(edgeCount[e])
            var node = head[Int(x)]
            while node >= 0 {
                let edge = Int(nodeEdge[Int(node)])
                node = nodeNext[Int(node)]
                guard alive[edge] else { continue }
                alive[edge] = false
                let other = edgeA[edge] == x ? edgeB[edge] : edgeA[edge]
                if other == y { continue }
                let dXC = edgeA[edge] == x ? edgeSum[edge] : -edgeSum[edge]
                let n = edgeCount[edge]
                let dYC = dXC + Double(n) * interval * Double(shift)
                let lo = min(y, other), hi = max(y, other)
                let key = UInt64(UInt32(lo)) << 32 | UInt64(UInt32(hi))
                let t = table.find(key)
                if t >= 0 && alive[Int(t)] {
                    let ti = Int(t)
                    edgeSum[ti] += edgeA[ti] == y ? dYC : -dYC
                    edgeCount[ti] += n
                    heap.push(count: edgeCount[ti], edge: t)
                } else {
                    let ne = Int32(edgeA.count)
                    edgeA.append(y); edgeB.append(other); edgeCount.append(n); edgeSum.append(dYC)
                    alive.append(true)
                    table.insert(key, ne)
                    link(y, ne)
                    link(other, ne)
                    heap.push(count: n, edge: ne)
                }
            }
            head[Int(x)] = -1
            degree[Int(y)] += degree[Int(x)]
        }

        // Resolve folds relative to roots.
        var fold = [Int32](repeating: 0, count: regions)
        var root = [Int32](repeating: -1, count: regions)
        var stack: [Int32] = []
        for r in 0..<regions where root[r] < 0 {
            var x = Int32(r)
            stack.removeAll(keepingCapacity: true)
            while regionParent[Int(x)] != x && root[Int(x)] < 0 {
                stack.append(x)
                x = regionParent[Int(x)]
            }
            var baseFold: Int32 = 0
            var baseRoot = x
            if root[Int(x)] >= 0 {
                baseFold = fold[Int(x)]
                baseRoot = root[Int(x)]
            } else {
                root[Int(x)] = x
                fold[Int(x)] = 0
            }
            // Unwind: fold(child) = offset(child) + fold(parent).
            var acc = baseFold
            for node in stack.reversed() {
                acc += regionOffset[Int(node)]
                fold[Int(node)] = acc
                root[Int(node)] = baseRoot
            }
        }
        var componentOfRoot = [Int32](repeating: -1, count: regions)
        var componentSizes: [Int] = []
        var regionComponent = [Int32](repeating: -1, count: regions)
        for r in 0..<regions {
            let rt = Int(root[r])
            if componentOfRoot[rt] < 0 {
                componentOfRoot[rt] = Int32(componentSizes.count)
                componentSizes.append(0)
            }
            regionComponent[r] = componentOfRoot[rt]
            componentSizes[Int(componentOfRoot[rt])] += Int(regionSize[r])
        }
        self.gateRegion = gateRegion
        self.regionParent = regionParent
        regionEdgeClarity = edgeClarity
        regionEdgeWeight = edgeWeight
        regionFold = fold
        self.regionComponent = regionComponent
        componentSize = componentSizes
        componentShift = [Int32](repeating: 0, count: componentSizes.count)
        statistics.components = componentSizes.count
        mainComponent = componentSizes.indices.max(by: { componentSizes[$0] < componentSizes[$1] }) ?? -1
        statistics.largestComponentGates = mainComponent >= 0 ? componentSizes[mainComponent] : 0
    }

    // MARK: Anchoring

    @inline(__always) func dealiased(_ gate: Int) -> Float {
        let r = Int(gateRegion[gate])
        let k = regionFold[r] + componentShift[Int(regionComponent[r])]
        return values[gate] + 2 * nyquist * Float(k)
    }

    /// The fold number of a region's gates.
    @inline(__always) func fold(region r: Int) -> Int32 { regionFold[r] + componentShift[Int(regionComponent[r])] }

    /// Centres every component (mean fold number zero, Py-ART's `centered`), then anchors the largest with
    /// its own VAD offset and the others with the VAD sinusoid of the largest.
    mutating func anchorSelf(options: VelocityDealiaser.Options) {
        guard !componentSize.isEmpty else { return }
        var foldSum = [Int](repeating: 0, count: componentSize.count)
        for g in 0..<gateRegion.count {
            let r = Int(gateRegion[g])
            if r < 0 { continue }
            foldSum[Int(regionComponent[r])] += Int(regionFold[r])
        }
        for c in 0..<componentSize.count where componentSize[c] > 0 {
            componentShift[c] = -Int32((Double(foldSum[c]) / Double(componentSize[c])).rounded())
        }
        statistics.mainAnchor = .centred
        guard mainComponent >= 0 else { return }
        let fits = ringFits(component: mainComponent)
        let a0 = fits.compactMap { $0?.a0 }
        if a0.count >= 3 {
            let k = Int32((-median(a0) / Double(2 * nyquist)).rounded())
            if k != 0 { componentShift[mainComponent] += k }
            statistics.mainAnchor = .sweepVAD
        }
        // High-Nyquist sweeps rarely fold, so the VAD of the raw field is a reference that wrong links cannot
        // drag: subtrees a whole 2·NI away from it are merge errors (typically chains through dual-PRF
        // outliers).
        if Double(nyquist) >= options.referenceNyquist && options.regionalAnchoring {
            let rawFits = ringFits(component: nil, raw: true)
            if rawFits.contains(where: { $0 != nil }) {
                let minimumSubtree = nyquist >= 35 ? 50 : 200
                statistics.regionsShiftedByVAD += refineWeighted(
                    [Evidence(values: reference(fits: rawFits), weight: 1, mask: nil)], minimumSubtreeGates: minimumSubtree,
                    minimumSupport: 0.5 * Float(minimumSubtree), minimumAgreement: 0.8, dominance: 4)
            }
        }
        // Large subtrees of the main component joined by a wrong link (sparse or noisy data, sharp shear at
        // the folding boundary) disagree with the sweep's own VAD by whole intervals: re-fold them (twice, as
        // the fit improves once they are right). Then the other components against the same reference.
        let minimumSubtree = max(500, componentSize[mainComponent] / 20)
        for _ in 0..<2 {
            let fits = ringFits(component: mainComponent)
            guard fits.contains(where: { $0 != nil }) else { break }
            let changed = refineRegions(reference: self.reference(fits: fits), options: options,
                                        minimumSubtreeGates: minimumSubtree)
            statistics.regionsShiftedByVAD += changed
            if changed == 0 { break }
        }
        let refits = ringFits(component: mainComponent)
        if refits.contains(where: { $0 != nil }) {
            let reference = self.reference(fits: refits)
            anchorAll(reference: reference, options: options, anchor: nil, skipMain: true)
        }
    }

    /// Corrects wrong links inside components against a per-gate reference from a sweep with a much higher
    /// Nyquist velocity. The merge tree is walked from the roots: a subtree (everything merged through one
    /// link) whose reference votes clearly prefer another fold than its parent's is shifted as a whole — a wrong
    /// link shifts exactly such a subtree. "Clearly": ≥ `minimumSupport` votes, ≥ `minimumAgreement` of them
    /// for one shift, and at least twice the votes for keeping the parent's. Returns the regions changed.
    /// `minimumSubtreeGates` restricts corrections to large subtrees (for smooth references such as a VAD fit,
    /// which must not "correct" small real features like a mesocyclone).
    @discardableResult
    mutating func refineRegions(reference: [Float], options: VelocityDealiaser.Options,
                                minimumSubtreeGates: Int = 0) -> Int {
        guard regionParent.count > 1 else { return 0 }
        return refineWeighted([Evidence(values: reference, weight: 1, mask: nil)], minimumSubtreeGates: minimumSubtreeGates,
                              minimumSupport: Float(options.minimumSupport),
                              minimumAgreement: Float(options.minimumAgreement), dominance: 2)
    }

    /// Shifts components to agree with a per-gate reference velocity (NaN = none).
    mutating func anchorAll(reference: [Float], options: VelocityDealiaser.Options,
                            anchor: VelocityDealiaser.Anchor?, skipMain: Bool = false, continuity: Bool = false) {
        let comps = componentSize.count
        guard comps > 0 else { return }
        let span = 8
        let width = 2 * span + 1
        var histogram = [Int32](repeating: 0, count: comps * width)
        let interval = 2 * nyquist
        for g in 0..<gateRegion.count {
            let r = Int(gateRegion[g])
            if r < 0 { continue }
            let ref = reference[g]
            if ref.isNaN { continue }
            let c = Int(regionComponent[r])
            let v = dealiased(g)
            let k = min(span, max(-span, Int(((ref - v) / interval).rounded())))
            histogram[c * width + k + span] += 1
        }
        for c in 0..<comps {
            if skipMain && c == mainComponent { continue }
            var total = 0, best = 0, bestK = 0
            for k in -span...span {
                let n = Int(histogram[c * width + k + span])
                total += n
                if n > best { best = n; bestK = k }
            }
            guard total >= options.minimumSupport || (total > 0 && total * 2 >= componentSize[c] && total >= 3) else { continue }
            guard Double(best) >= options.minimumAgreement * Double(total) else { continue }
            if bestK != 0 {
                componentShift[c] += Int32(bestK)
                if c == mainComponent {
                    if continuity { statistics.componentsShiftedByContinuity += 1 }
                } else if continuity {
                    statistics.componentsShiftedByContinuity += 1
                } else {
                    statistics.componentsShiftedByReference += 1
                }
            }
            if c == mainComponent, let anchor, !continuity { statistics.mainAnchor = anchor }
            if c == mainComponent, continuity, bestK != 0 { statistics.mainAnchor = .verticalContinuity }
        }
    }

    struct RingFit {
        var centerBin: Int
        var a0: Double
        var a1: Double
        var b1: Double
    }

    /// First-harmonic VAD fits per ring of ~1 km of the dealiased field (only `component` when given).
    /// A ring needs ≥ 20 gates in ≥ 27 of 36 10° sectors.
    func ringFits(component: Int?, raw: Bool = false) -> [RingFit?] {
        let bins = geometry.bins, rays = geometry.rays
        let ringBins = max(1, Int((1000 / geometry.rangeStep).rounded()))
        let rings = (bins + ringBins - 1) / ringBins
        var cosA = [Double](repeating: 0, count: rays), sinA = cosA
        for i in 0..<rays {
            cosA[i] = cos(geometry.azimuthCenter[i] * .pi / 180)
            sinA[i] = sin(geometry.azimuthCenter[i] * .pi / 180)
        }
        var fits = [RingFit?](repeating: nil, count: rings)
        // Robust: refit twice keeping gates within NI, then 0.6 NI, of the previous fit, so that parts of a ring
        // that are folded wrongly (by whole intervals) do not drag the fit.
        let limits: [Double] = [.infinity, Double(nyquist), 0.6 * Double(nyquist)]
        for ring in 0..<rings {
            let b0 = ring * ringBins, b1 = min(bins, b0 + ringBins)
            var previous: [Double]? = nil
            for limit in limits {
                var fit = HarmonicFit(harmonics: 1)
                for ray in 0..<rays {
                    for b in b0..<b1 {
                        let g = ray * bins + b
                        let r = Int(gateRegion[g])
                        if r < 0 { continue }
                        if let component, Int(regionComponent[r]) != component { continue }
                        let v = Double(raw ? values[g] : dealiased(g))
                        if let p = previous, abs(v - (p[0] + p[1] * cosA[ray] + p[2] * sinA[ray])) > limit { continue }
                        fit.add(cos: cosA[ray], sin: sinA[ray], azimuth: geometry.azimuthCenter[ray], value: v)
                    }
                }
                guard fit.n >= 20, fit.coveredSectors >= 27, let c = fit.solve() else { break }
                previous = c
            }
            guard let c = previous else { continue }
            fits[ring] = RingFit(centerBin: min(bins - 1, (b0 + b1) / 2), a0: c[0], a1: c[1], b1: c[2])
        }
        return fits
    }

    /// Per-gate reference from ring fits: the nearest ring with a fit within 5 rings.
    func reference(fits: [RingFit?]) -> [Float] {
        let bins = geometry.bins, rays = geometry.rays
        let ringBins = max(1, Int((1000 / geometry.rangeStep).rounded()))
        var nearest = [Int](repeating: -1, count: fits.count)
        for ring in 0..<fits.count {
            var best = -1
            for d in 0...5 {
                if ring - d >= 0, fits[ring - d] != nil { best = ring - d; break }
                if ring + d < fits.count, fits[ring + d] != nil { best = ring + d; break }
            }
            nearest[ring] = best
        }
        var out = [Float](repeating: .nan, count: rays * bins)
        for ray in 0..<rays {
            let a = geometry.azimuthCenter[ray] * .pi / 180
            let c = cos(a), s = sin(a)
            for b in 0..<bins {
                let ring = min(fits.count - 1, b / ringBins)
                let k = nearest[ring]
                guard k >= 0, let f = fits[k] else { continue }
                out[ray * bins + b] = Float(f.a0 + f.a1 * c + f.b1 * s)
            }
        }
        return out
    }

    /// Per-gate reference from a wind profile (heights MSL).
    func reference(profile: WindProfile, beam: BeamGeometry) -> [Float] {
        let bins = geometry.bins, rays = geometry.rays
        var u = [Double](repeating: 0, count: bins), v = u
        let cosEl = cos(elevation * .pi / 180)
        for b in 0..<bins {
            let h = beam.heightAboveAntenna(range: geometry.rangeCenter(bin: b), elevation: elevation) + siteHeight
            let w = profile.wind(atHeight: h) ?? .zero
            u[b] = w.u * cosEl
            v[b] = w.v * cosEl
        }
        var out = [Float](repeating: .nan, count: rays * bins)
        for ray in 0..<rays {
            let a = geometry.azimuthCenter[ray] * .pi / 180
            let s = sin(a), c = cos(a)
            for b in 0..<bins { out[ray * bins + b] = Float(u[b] * s + v[b] * c) }
        }
        return out
    }

    /// How far (m/s) a dual-PRF reference gate may lie from the median around it before it counts as a residual
    /// unfolding error: half the smaller unfolding step of FMI's 1200/900 Hz scans (2·Vl ≈ 24 m/s at C band); real
    /// shear across a few gates stays below it.
    static let dualPRFSpike: Float = 12

    /// Per-gate reference from another finalised sweep at the same ground position. Gates the other sweep's
    /// validation excluded (`referenceMask`) give none. With `shear`, the wind change between the two beam
    /// heights (from that profile) is added, so a sweep 1–2° higher still predicts the fold.
    func reference(from other: SweepWork, beam: BeamGeometry, shear: WindProfile? = nil,
                   maximumHeightDifference: Double = .infinity, median: Bool = true) -> [Float] {
        let bins = geometry.bins, rays = geometry.rays
        var otherBin = [Int](repeating: -1, count: bins)
        var du = [Double](repeating: 0, count: bins), dv = du
        let cosEl = cos(elevation * .pi / 180), cosOther = cos(other.elevation * .pi / 180)
        for b in 0..<bins {
            let range = geometry.rangeCenter(bin: b)
            let ground = beam.groundDistance(range: range, elevation: elevation)
            guard let r = beam.slantRange(groundDistance: ground, elevation: other.elevation),
                  let ob = other.geometry.bin(slantRange: r) else { continue }
            if maximumHeightDifference.isFinite
                && abs(beam.heightAboveAntenna(range: r, elevation: other.elevation)
                       - beam.heightAboveAntenna(range: range, elevation: elevation)) > maximumHeightDifference { continue }
            otherBin[b] = ob
            if let shear {
                let h1 = beam.heightAboveAntenna(range: range, elevation: elevation) + siteHeight
                let h2 = beam.heightAboveAntenna(range: r, elevation: other.elevation) + siteHeight
                if let w1 = shear.wind(atHeight: h1), let w2 = shear.wind(atHeight: h2) {
                    du[b] = w1.u * cosEl - w2.u * cosOther
                    dv[b] = w1.v * cosEl - w2.v * cosOther
                }
            }
        }
        let mask = other.referenceMask
        let useMask = mask.count == other.values.count
        let otherConfidence = other.confidence
        let useConfidence = otherConfidence.count == other.values.count
        func usable(_ g: Int) -> Bool {
            !(other.gateRegion[g] < 0 || (useMask && !mask[g]) || (useConfidence && otherConfidence[g] < 50))
        }
        var out = [Float](repeating: .nan, count: rays * bins)
        // A dual-PRF reference keeps residual unfolding errors (±2Vh, ±2Vl) the validation missed, one gate here and
        // there: a single gate would vote them in (Paula, fiuta 2021-06-22 14:05: 0.3° unfolded one interval too far
        // where its 0.4° reference had −5 and −38 m/s among +30, and most gates there were left out by its
        // validation). The nearest gate is taken unless it lies more than `dualPRFSpike` from the median of the gates
        // covering this gate (±1 ray, at least ±1 gate along the ray; 3 usable at least) or is unusable: then that
        // median. The fill is what fixes Paula (without it the gates there stay +3 at low confidence and are left
        // out); it costs some smoothness elsewhere: Ahti 2021-06-21 11:40 and 11:45 0.3° have 5–6 % more fold-sized
        // jumps between neighbouring gates than with the nearest gate alone.
        if other.statistics.dualPRFApplied && median {
            let obins = other.geometry.bins, orays = other.geometry.rays
            var span = [(Int, Int)](repeating: (-1, -1), count: bins)
            for b in 0..<bins where otherBin[b] >= 0 {
                let range = geometry.rangeCenter(bin: b), half = geometry.rangeStep / 2
                func otherBinAt(_ r: Double) -> Int? {
                    beam.slantRange(groundDistance: beam.groundDistance(range: r, elevation: elevation), elevation: other.elevation)
                        .flatMap { other.geometry.bin(slantRange: $0) }
                }
                let lo = min(otherBinAt(range - half) ?? otherBin[b], otherBin[b] - 1)
                let hi = max(otherBinAt(range + half) ?? otherBin[b], otherBin[b] + 1)
                span[b] = (max(0, lo), min(obins - 1, hi))
            }
            let fullCircle = other.geometry.isFullCircle
            var samples: [Float] = []
            for ray in 0..<rays {
                guard let oray = other.geometry.ray(azimuth: geometry.azimuthCenter[ray]) else { continue }
                let a = geometry.azimuthCenter[ray] * .pi / 180
                let s = sin(a), c = cos(a)
                let neighbourRays = [oray - 1, oray, oray + 1].compactMap { r -> Int? in
                    if r >= 0 && r < orays { return r }
                    return fullCircle ? (r + orays) % orays : nil
                }
                for b in 0..<bins where otherBin[b] >= 0 {
                    samples.removeAll(keepingCapacity: true)
                    for r in neighbourRays {
                        for ob in span[b].0...span[b].1 {
                            let g = r * obins + ob
                            if usable(g) { samples.append(other.dealiased(g)) }
                        }
                    }
                    guard samples.count >= 3 else { continue }
                    samples.sort()
                    let n = samples.count
                    let median = n % 2 == 1 ? samples[n / 2] : 0.5 * (samples[n / 2 - 1] + samples[n / 2])
                    let nearest = oray * obins + otherBin[b]
                    let single = usable(nearest) ? other.dealiased(nearest) : .nan
                    let value = !single.isNaN && abs(single - median) <= Self.dualPRFSpike ? single : median
                    out[ray * bins + b] = value + Float(du[b] * s + dv[b] * c)
                }
            }
            return out
        }
        for ray in 0..<rays {
            guard let oray = other.geometry.ray(azimuth: geometry.azimuthCenter[ray]) else { continue }
            let a = geometry.azimuthCenter[ray] * .pi / 180
            let s = sin(a), c = cos(a)
            for b in 0..<bins {
                let ob = otherBin[b]
                if ob < 0 { continue }
                let g = oray * other.geometry.bins + ob
                if !usable(g) { continue }
                out[ray * bins + b] = other.dealiased(g) + Float(du[b] * s + dv[b] * c)
            }
        }
        return out
    }

    /// Per-gate reference from the previous volume's dealiased sweep at the same elevation, advected
    /// backwards by its echo motion when given. With `profile`, an advected value is turned from the beam it was
    /// measured on to this gate's beam (the profile wind's radial component on each).
    func reference(previous: VelocityDealiaser.PreviousSweep, beam: BeamGeometry, profile: WindProfile? = nil) -> [Float] {
        let bins = geometry.bins, rays = geometry.rays
        let pg = previous.geometry
        var ground = [Double](repeating: 0, count: bins)
        var fixedBin = [Int](repeating: -1, count: bins)
        for b in 0..<bins {
            ground[b] = beam.groundDistance(range: geometry.rangeCenter(bin: b), elevation: elevation)
            if let r = beam.slantRange(groundDistance: ground[b], elevation: previous.elevation),
               let pb = pg.bin(slantRange: r) { fixedBin[b] = pb }
        }
        let dx = -(previous.motion?.u ?? 0) * previous.age, dy = -(previous.motion?.v ?? 0) * previous.age
        let advect = dx * dx + dy * dy > 1
        let scale = Float(cos(elevation * .pi / 180) / cos(previous.elevation * .pi / 180))
        var wind = [WindVector?](repeating: nil, count: bins)
        if advect, let profile {
            for b in 0..<bins {
                wind[b] = profile.wind(atHeight: beam.heightAboveAntenna(range: geometry.rangeCenter(bin: b), elevation: elevation) + siteHeight)
            }
        }
        let cosEl = Float(cos(elevation * .pi / 180))
        var out = [Float](repeating: .nan, count: rays * bins)
        for ray in 0..<rays {
            let a = geometry.azimuthCenter[ray] * .pi / 180
            let s = sin(a), c = cos(a)
            let fixedRay = advect ? nil : pg.ray(azimuth: geometry.azimuthCenter[ray])
            if !advect && fixedRay == nil { continue }
            for b in 0..<bins {
                let pray: Int, pbin: Int
                var turn: Float = 0
                if advect {
                    let x = ground[b] * s + dx, y = ground[b] * c + dy
                    var az = atan2(x, y) * 180 / .pi
                    if az < 0 { az += 360 }
                    guard let r = pg.ray(azimuth: az),
                          let range = beam.slantRange(groundDistance: (x * x + y * y).squareRoot(), elevation: previous.elevation),
                          let pb = pg.bin(slantRange: range) else { continue }
                    pray = r; pbin = pb
                    if let w = wind[b] {
                        let d = (x * x + y * y).squareRoot()
                        if d > 0 { turn = Float(w.u * (s - x / d) + w.v * (c - y / d)) * cosEl }
                    }
                } else {
                    guard let r = fixedRay, fixedBin[b] >= 0 else { continue }
                    pray = r; pbin = fixedBin[b]
                }
                let v = previous.values[pray * pg.bins + pbin]
                if !v.isNaN { out[ray * bins + b] = v * scale + turn }
            }
        }
        return out
    }

    /// Weight of the VAD as evidence: a fold disagreeing with it means a deviation of at least NI, which is
    /// common at NI 7.6 m/s in storms and rare at NI 48.
    var vadWeight: Float { min(1, 0.15 * max(1, nyquist / 7.5)) }

    /// The VAD as weak evidence: the volume profile when there is one, else this sweep's own ring fits.
    func vadEvidence(profile: WindProfile?, beam: BeamGeometry) -> Evidence? {
        if let profile {
            return Evidence(values: reference(profile: profile, beam: beam), weight: vadWeight, mask: nil, primary: false)
        }
        let fits = ringFits(component: mainComponent >= 0 ? mainComponent : nil)
        guard fits.contains(where: { $0 != nil }) else { return nil }
        return Evidence(values: reference(fits: fits), weight: vadWeight, mask: nil, primary: false)
    }

    /// High-Nyquist sweeps: subtrees that disagree with the VAD by a whole 2·NI (a deviation of at least NI)
    /// are merge errors, typically chains through uncorrected dual-PRF outliers, not weather: re-fold them
    /// (`regionalAnchoring`). Subtrees of ≥ 200 gates, or ≥ 50 when NI ≥ 35 m/s (only a tornado deviates
    /// that much from the VAD, on a smaller scale).
    mutating func refineHighNyquist(vad: Evidence, options: VelocityDealiaser.Options) {
        guard options.regionalAnchoring, Double(nyquist) >= options.referenceNyquist else { return }
        let minimumSubtree = nyquist >= 35 ? 50 : 200
        statistics.regionsShiftedByNonCoincidentReferences += refineWeighted(
            [vad], minimumSubtreeGates: minimumSubtree, minimumSupport: 0.2 * Float(minimumSubtree),
            minimumAgreement: 0.8, dominance: 4)
    }

    /// Local alias consistency of a reference: a reference that is right differs from the raw velocity by a
    /// whole number of 2·NI (plus noise), one that is wrong (shear between elevations, advection, a VAD in a
    /// storm) by anything. A gate's reference may vote when, within ±2 rays and ±4 bins, at least
    /// `minimumShare` of the gates differ from it by less than NI/3 modulo 2·NI (random: 1/3).
    func aliasConsistencyMask(_ reference: [Float], minimumShare: Float = 0.6) -> [Bool] {
        let rays = geometry.rays, bins = geometry.bins, count = values.count
        var mask = [Bool](repeating: false, count: count)
        guard reference.count == count, count == rays * bins else { return mask }
        let period = 2 * nyquist, tolerance = nyquist / 3
        var rowOK = [Int32](repeating: 0, count: count), rowN = rowOK
        let halfBins = 4, halfRays = 2
        var prefixOK = [Int32](repeating: 0, count: bins + 1), prefixN = prefixOK
        for ray in 0..<rays {
            for b in 0..<bins {
                let g = ray * bins + b
                var ok: Int32 = 0, n: Int32 = 0
                let v = values[g], r = reference[g]
                if !v.isNaN && !r.isNaN {
                    n = 1
                    let d = r - v
                    if abs(d - period * (d / period).rounded()) < tolerance { ok = 1 }
                }
                prefixOK[b + 1] = prefixOK[b] + ok
                prefixN[b + 1] = prefixN[b] + n
            }
            for b in 0..<bins {
                let lo = max(0, b - halfBins), hi = min(bins, b + halfBins + 1)
                rowOK[ray * bins + b] = prefixOK[hi] - prefixOK[lo]
                rowN[ray * bins + b] = prefixN[hi] - prefixN[lo]
            }
        }
        for ray in 0..<rays {
            for b in 0..<bins {
                let g = ray * bins + b
                if reference[g].isNaN || values[g].isNaN { continue }
                var ok: Int32 = 0, n: Int32 = 0
                for d in -halfRays...halfRays {
                    guard let r = d == 0 ? ray : geometry.neighbourRay(ray, d) else { continue }
                    ok += rowOK[r * bins + b]; n += rowN[r * bins + b]
                }
                mask[g] = n >= 5 && Float(ok) >= minimumShare * Float(n)
            }
        }
        return mask
    }

    // MARK: Validation

    struct Consistency {
        var mask: [Bool]
        var residualFraction = 0.0
        var rayToRay = 0.0
        var gateToGate = 0.0
        var parityBias = 0.0
    }

    /// Residual outliers (deviation from the circular mean of the 8 neighbours, period 2·NI, beyond
    /// `threshold`), median |Δv| ray to ray and gate to gate, the median even − odd ray difference, and the
    /// reference mask: false at residual outliers and where more than 30 % of the gates within ±2 rays and
    /// ±4 bins were corrected by the dual-PRF step or are residual outliers.
    static func consistency(values: [Float], flags: [UInt8], geometry: SweepGeometry, extendedNyquist: Float,
                            threshold: Float) -> Consistency {
        let rays = geometry.rays, bins = geometry.bins, count = values.count
        guard count == rays * bins, rays >= 3, bins >= 3, extendedNyquist > 0 else {
            return Consistency(mask: [Bool](repeating: true, count: count))
        }
        let period = 2 * extendedNyquist
        let toAngle = 2 * Float.pi / period
        @inline(__always) func wrap(_ d: Float) -> Float { d - period * (d / period).rounded() }
        var cs = [Float](repeating: 0, count: count), sn = cs
        for g in 0..<count where !values[g].isNaN {
            cs[g] = cos(values[g] * toAngle)
            sn[g] = sin(values[g] * toAngle)
        }
        let histogramBins = 512
        let absScale = Float(histogramBins) / (period / 2)
        var rayHistogram = [Int](repeating: 0, count: histogramBins + 1), gateHistogram = rayHistogram
        var parityHistogram = [Int](repeating: 0, count: 2 * histogramBins + 1)
        var bad = [UInt8](repeating: 0, count: count)
        var residual = 0, valid = 0
        for ray in 0..<rays {
            let up = geometry.neighbourRay(ray, -1), down = geometry.neighbourRay(ray, 1)
            for b in 0..<bins {
                let g = ray * bins + b
                let v = values[g]
                if v.isNaN { continue }
                valid += 1
                if flags[g] == 1 { bad[g] = 1 }
                var sx: Float = 0, sy: Float = 0, n = 0
                for r in [up, ray, down] {
                    guard let r else { continue }
                    for bb in max(0, b - 1)...min(bins - 1, b + 1) {
                        let h = r * bins + bb
                        if h == g || values[h].isNaN { continue }
                        sx += cs[h]; sy += sn[h]; n += 1
                    }
                }
                if n >= 4 && sx * sx + sy * sy > 1e-6 {
                    let mean = atan2(sy, sx) / toAngle
                    if abs(wrap(v - mean)) > threshold { residual += 1; bad[g] = 2 }
                }
                if b + 1 < bins, !values[g + 1].isNaN {
                    gateHistogram[min(histogramBins, Int(abs(wrap(values[g + 1] - v)) * absScale))] += 1
                }
                if let down, down != ray, !values[down * bins + b].isNaN {
                    let w = values[down * bins + b]
                    rayHistogram[min(histogramBins, Int(abs(wrap(w - v)) * absScale))] += 1
                    if ray % 2 != down % 2 {
                        let d = ray % 2 == 0 ? wrap(v - w) : wrap(w - v)
                        parityHistogram[min(2 * histogramBins, max(0, Int((d * absScale).rounded()) + histogramBins))] += 1
                    }
                }
            }
        }
        func median(_ h: [Int]) -> Int? {
            let total = h.reduce(0, +)
            guard total > 0 else { return nil }
            var acc = 0
            for (i, n) in h.enumerated() { acc += n; if 2 * acc >= total { return i } }
            return h.count - 1
        }
        var out = Consistency(mask: [Bool](repeating: true, count: count))
        out.residualFraction = valid > 0 ? Double(residual) / Double(valid) : 0
        if let m = median(rayHistogram) { out.rayToRay = (Double(m) + 0.5) / Double(absScale) }
        if let m = median(gateHistogram) { out.gateToGate = (Double(m) + 0.5) / Double(absScale) }
        if let m = median(parityHistogram) { out.parityBias = Double(m - histogramBins) / Double(absScale) }
        // Neighbourhood density of bad gates (prefix sums along rays, then ±2 rays).
        var rowBad = [Int32](repeating: 0, count: count), rowValid = rowBad
        let halfBins = 4, halfRays = 2
        for ray in 0..<rays {
            var prefixBad = [Int32](repeating: 0, count: bins + 1), prefixValid = prefixBad
            for b in 0..<bins {
                let g = ray * bins + b
                prefixBad[b + 1] = prefixBad[b] + (bad[g] != 0 ? 1 : 0)
                prefixValid[b + 1] = prefixValid[b] + (values[g].isNaN ? 0 : 1)
            }
            for b in 0..<bins {
                let lo = max(0, b - halfBins), hi = min(bins, b + halfBins + 1)
                rowBad[ray * bins + b] = prefixBad[hi] - prefixBad[lo]
                rowValid[ray * bins + b] = prefixValid[hi] - prefixValid[lo]
            }
        }
        for ray in 0..<rays {
            for b in 0..<bins {
                let g = ray * bins + b
                if values[g].isNaN { continue }
                if bad[g] == 2 { out.mask[g] = false; continue }
                var nb: Int32 = 0, nv: Int32 = 0
                for d in -halfRays...halfRays {
                    guard let r = d == 0 ? ray : geometry.neighbourRay(ray, d) else { continue }
                    nb += rowBad[r * bins + b]; nv += rowValid[r * bins + b]
                }
                if nv > 0 && 10 * nb > 3 * nv { out.mask[g] = false }
            }
        }
        return out
    }

    // MARK: Weighted refinement and confidence

    /// Region refinement with votes from several references, each with a weight and an optional gate mask.
    /// A subtree of at least `minimumSubtreeGates` gates is re-folded when the weighted votes for another fold
    /// reach `minimumSupport` (gate × weight), at least `minimumAgreement` of all its votes and `dominance` ×
    /// the votes for keeping its parent's fold, and the `primary` references contribute at least
    /// `minimumPrimary` of them. Returns the regions changed.
    mutating func refineWeighted(_ references: [Evidence], minimumSubtreeGates: Int, minimumSupport: Float,
                                 minimumAgreement: Float, dominance: Float, minimumPrimary: Float = 0) -> Int {
        let regions = regionParent.count
        guard regions > 1, !references.isEmpty else { return 0 }
        let span = 8, width = 2 * span + 1
        let interval = 2 * nyquist
        var votes = [Float](repeating: 0, count: regions * width)
        var primary = [Float](repeating: 0, count: minimumPrimary > 0 ? regions * width : 0)
        for e in references where e.weight > 0 && e.values.count == gateRegion.count {
            let reference = e.values
            let useMask = (e.mask?.count ?? 0) == gateRegion.count
            for g in 0..<gateRegion.count {
                let r = Int(gateRegion[g])
                if r < 0 { continue }
                let ref = reference[g]
                if ref.isNaN || (useMask && !e.mask![g]) { continue }
                let k = min(span, max(-span, Int(((ref - dealiased(g)) / interval).rounded())))
                votes[r * width + k + span] += e.weight
                if minimumPrimary > 0 && e.primary { primary[r * width + k + span] += e.weight }
            }
        }
        return applySubtreeVotes(votes, primary: primary, span: span, minimumSubtreeGates: minimumSubtreeGates,
                                 minimumSupport: minimumSupport, minimumAgreement: minimumAgreement,
                                 dominance: dominance, minimumPrimary: minimumPrimary)
    }

    /// Children before parents (reversed: parents before children) order of the merge tree.
    func mergeTreeOrder() -> [Int32] {
        let regions = regionParent.count
        var firstChild = [Int32](repeating: -1, count: regions), nextSibling = [Int32](repeating: -1, count: regions)
        var roots: [Int32] = []
        for r in 0..<regions {
            let p = Int(regionParent[r])
            if p == r { roots.append(Int32(r)); continue }
            nextSibling[r] = firstChild[p]
            firstChild[p] = Int32(r)
        }
        var order: [Int32] = []
        order.reserveCapacity(regions)
        var stack = roots
        while let x = stack.popLast() {
            order.append(x)
            var c = firstChild[Int(x)]
            while c >= 0 { stack.append(c); c = nextSibling[Int(c)] }
        }
        return order
    }

    mutating func applySubtreeVotes(_ votes: [Float], primary: [Float], span: Int, minimumSubtreeGates: Int,
                                    minimumSupport: Float, minimumAgreement: Float, dominance: Float,
                                    minimumPrimary: Float) -> Int {
        let regions = regionParent.count
        let width = 2 * span + 1
        var size = [Int32](repeating: 0, count: regions)
        for r in gateRegion where r >= 0 { size[Int(r)] += 1 }
        let order = mergeTreeOrder()
        var subtree = votes
        var subtreePrimary = primary
        let usePrimary = minimumPrimary > 0 && primary.count == votes.count
        for x in order.reversed() {
            let p = Int(regionParent[Int(x)])
            if p == Int(x) { continue }
            for k in 0..<width { subtree[p * width + k] += subtree[Int(x) * width + k] }
            if usePrimary { for k in 0..<width { subtreePrimary[p * width + k] += subtreePrimary[Int(x) * width + k] } }
            size[p] += size[Int(x)]
        }
        var shift = [Int32](repeating: 0, count: regions)
        for x in order {
            let xi = Int(x), p = Int(regionParent[xi])
            let inherited = p == xi ? 0 : shift[p]
            shift[xi] = inherited
            if p == xi || Int(size[xi]) < minimumSubtreeGates { continue }
            var total: Float = 0, best: Float = 0, bestK = 0
            for k in -span...span {
                let n = subtree[xi * width + k + span]
                total += n
                if n > best { best = n; bestK = k }
            }
            let keep = subtree[xi * width + Int(inherited) + span]
            guard bestK != Int(inherited), total >= minimumSupport, best >= minimumAgreement * total,
                  best >= dominance * keep else { continue }
            if usePrimary {
                var primaryTotal: Float = 0
                for k in 0..<width { primaryTotal += subtreePrimary[xi * width + k] }
                guard primaryTotal >= minimumPrimary else { continue }
            }
            shift[xi] = Int32(bestK)
        }
        var changed = 0
        for r in 0..<regions where shift[r] != 0 {
            regionFold[r] += shift[r]
            changed += 1
        }
        return changed
    }

    /// Per-gate confidence (0…100) from the evidence, region by region (see `VelocityDealiaser`). Log-odds:
    /// the prior (the parent region's confidence, shrunk towards ½ by how ambiguous the merging link was; the
    /// sweep's base confidence for roots) plus, per reference, 3.5 × weight × (2 × agreeing share − 1) × the
    /// share of 20 gates it covers.
    mutating func computeConfidence(options: VelocityDealiaser.Options) {
        let regions = regionParent.count
        let count = gateRegion.count
        confidence = [UInt8](repeating: 0, count: count)
        guard regions > 0 else { return }
        var logOdds = [Float](repeating: 0, count: regions)
        var n = [Int32](repeating: 0, count: regions), ok = n
        for e in evidence where e.weight > 0 && e.values.count == count {
            for r in 0..<regions { n[r] = 0; ok[r] = 0 }
            let useMask = (e.mask?.count ?? 0) == count
            for g in 0..<count {
                let r = Int(gateRegion[g])
                if r < 0 { continue }
                let ref = e.values[g]
                if ref.isNaN || (useMask && !e.mask![g]) { continue }
                n[r] += 1
                if abs(ref - dealiased(g)) < nyquist { ok[r] += 1 }
            }
            let lambda = 3.5 * e.weight
            for r in 0..<regions where n[r] > 0 {
                let share = Float(ok[r]) / Float(n[r])
                logOdds[r] += lambda * min(1, Float(n[r]) / 20) * (2 * share - 1)
            }
        }
        @inline(__always) func logit(_ p: Float) -> Float { log(p / (1 - p)) }
        let base = logit(min(0.98, max(0.02, baseConfidence)))
        var regionConfidence = [Float](repeating: 0, count: regions)
        for x in mergeTreeOrder() {
            let xi = Int(x), p = Int(regionParent[xi])
            var prior = base
            if p != xi {
                let link = max(0, min(1, regionEdgeClarity[xi])) * min(1, regionEdgeWeight[xi] / 48)
                let inherited = 0.5 + (regionConfidence[p] - 0.5) * link
                prior = logit(min(0.98, max(0.02, inherited)))
            }
            let l = prior + logOdds[xi]
            regionConfidence[xi] = 1 / (1 + exp(-l))
        }
        let threshold = Float(options.unresolvedConfidence)
        var unresolved = 0
        var sum = 0.0, valid = 0
        // Contradicted large folds (`crossCheckLargeFolds`): just below the large-fold limit, so VRADDH leaves them out.
        let capContradicted = contradicted.count == count && options.largeFoldMinimumConfidence > 0
        let cap = Float(options.largeFoldMinimumConfidence) - 0.01
        for g in 0..<count {
            let r = Int(gateRegion[g])
            if r < 0 { continue }
            var c = regionConfidence[r]
            if capContradicted && contradicted[g] { c = min(c, cap) }
            confidence[g] = UInt8(max(1, min(100, Int((c * 100).rounded()))))
            if c < threshold { unresolved += 1 }
            sum += Double(c)
            valid += 1
        }
        statistics.unresolvedGates = unresolved
        statistics.meanConfidence = valid > 0 ? sum / Double(valid) : 0
    }

    // MARK: Output

    func result(rawMoment: Moment?, options: VelocityDealiaser.Options) -> VelocityDealiaser.SweepResult {
        let count = values.count
        var out = [Float](repeating: .nan, count: count)
        var folds = [Int8](repeating: 0, count: count)
        var stats = statistics
        var histogram: [Int: Int] = [:]
        let maskBelow = UInt8(max(0, min(100, Int((options.unresolvedConfidence * 100).rounded()))))
        let largeFoldBelow = UInt8(max(0, min(100, Int((options.largeFoldMinimumConfidence * 100).rounded()))))
        let haveConfidence = confidence.count == count
        for g in 0..<count {
            let r = Int(gateRegion[g])
            if r < 0 { continue }
            let k = Int(regionFold[r] + componentShift[Int(regionComponent[r])])
            folds[g] = Int8(clamping: k)
            histogram[k, default: 0] += 1
            if k != 0 { stats.unfoldedGates += 1 }
            if options.maskUnresolved && haveConfidence && confidence[g] < maskBelow { continue }
            if abs(k) >= 3 && haveConfidence && confidence[g] < largeFoldBelow {
                stats.maskedLargeFoldGates += 1
                continue
            }
            out[g] = values[g] + 2 * nyquist * Float(k)
        }
        stats.foldHistogram = histogram
        let elapsed = ContinuousClock.now - clockStart
        stats.milliseconds = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3
        let encoding = options.adaptiveEncodingCap.map {
            DerivedEncoding.velocity(limit: DerivedEncoding.velocityLimit(of: out, cap: $0))
        } ?? DerivedEncoding.velocity
        let moment = MomentEncoder.encode(out, rays: geometry.rays, bins: geometry.bins, quantity: .dealiasedVelocity,
                                          encoding: encoding, sentinels: rawMoment?.plane,
                                          rangeFoldedCode: rawMoment?.encoding.rangeFoldedCode)
        return VelocityDealiaser.SweepResult(sweepIndex: index, nyquist: Double(nyquist), velocity: moment,
                                             foldNumbers: folds, dualPRFFlags: dualFlags, statistics: stats,
                                             confidence: haveConfidence ? confidence : [UInt8](repeating: 0, count: count))
    }
}

// MARK: - Small data structures

/// Open-addressing hash table UInt64 → Int32 (no deletion).
struct EdgeTable {
    private var keys: [UInt64]
    private var slots: [Int32]
    private var mask: Int
    private var used = 0
    private static let empty = UInt64.max

    init(expected: Int) {
        var capacity = 16
        while capacity < expected * 2 { capacity <<= 1 }
        keys = [UInt64](repeating: Self.empty, count: capacity)
        slots = [Int32](repeating: -1, count: capacity)
        mask = capacity - 1
    }

    @inline(__always) private func hash(_ key: UInt64) -> Int {
        Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 20) & mask
    }

    @inline(__always) func find(_ key: UInt64) -> Int32 {
        var i = hash(key)
        while true {
            let k = keys[i]
            if k == key { return slots[i] }
            if k == Self.empty { return -1 }
            i = (i + 1) & mask
        }
    }

    mutating func insert(_ key: UInt64, _ value: Int32) {
        if (used + 1) * 2 > keys.count { grow() }
        var i = hash(key)
        while keys[i] != Self.empty && keys[i] != key { i = (i + 1) & mask }
        if keys[i] == Self.empty { used += 1 }
        keys[i] = key
        slots[i] = value
    }

    private mutating func grow() {
        let oldKeys = keys, oldSlots = slots
        let capacity = keys.count * 2
        keys = [UInt64](repeating: Self.empty, count: capacity)
        slots = [Int32](repeating: -1, count: capacity)
        mask = capacity - 1
        used = 0
        for i in 0..<oldKeys.count where oldKeys[i] != Self.empty { insert(oldKeys[i], oldSlots[i]) }
    }
}

/// Binary max-heap of (count, edge) packed into UInt64.
struct MaxHeap {
    private var items: [UInt64] = []

    mutating func push(count: Int32, edge: Int32) {
        items.append(UInt64(UInt32(bitPattern: count)) << 32 | UInt64(UInt32(bitPattern: edge)))
        var i = items.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if items[p] >= items[i] { break }
            items.swapAt(p, i)
            i = p
        }
    }

    mutating func pop() -> (count: Int32, edge: Int32)? {
        guard let first = items.first else { return nil }
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var i = 0
            let n = items.count
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < n && items[l] > items[m] { m = l }
                if r < n && items[r] > items[m] { m = r }
                if m == i { break }
                items.swapAt(i, m)
                i = m
            }
        }
        return (Int32(bitPattern: UInt32(first >> 32)), Int32(bitPattern: UInt32(first & 0xFFFF_FFFF)))
    }
}
