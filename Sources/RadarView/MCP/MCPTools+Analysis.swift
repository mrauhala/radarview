import Foundation
import ImageIO
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Synchronization

// MARK: MCP (M7)

/// Segmented and tracked cells of one radar's loaded volumes (`list_cells`, `cell_track`).
nonisolated struct MCPCellRun: Sendable {
    var radar: String
    var site: RadarSite
    var threshold: Double
    /// m MSL; nil: POH not computed.
    var freezingLevel: Double?
    var freezingNote: String
    /// Volumes whose freezing level came from the environment (model or sounding; precedence user > model >
    /// bright band): their note is `ViewerModel.freezingLevelLines`.
    var environmentKeys: Set<String> = []
    /// The freezing level was given (the tool's freezing_level_km or the viewer's own value): the environment and the
    /// bright band are listed as cross-checks.
    var freezingFromCaller = false
    var keys: [String]
    var times: [Date]
    var frames: [[StormCell]]
    var tracking: CellTracker.Result
    var commonElevations: [Double]
}

/// What `scanCouplets` found: the couplets with echo of at least `minimumDBZ` (within the separation limit; `broad`: the
/// pairs beyond it, when asked), and how many distinct weaker ones it set aside.
nonisolated struct CoupletScan: Sendable {
    var couplets: [MCPCouplet] = []
    var broad: [MCPCouplet] = []
    /// Couplets within the margin around the circle (`scanCouplets`' `margin`): context for continuity and jets.
    var around: [MCPCouplet] = []
    /// Broad pairs within the margin (with `broad`): what a track near the circle's edge may take.
    var broadAround: [MCPCouplet] = []
    var weak = 0
}

/// One couplet found by `find_couplets`.
nonisolated struct MCPCouplet: Sendable {
    var key: String
    var time: Date
    var measurement: CoupletCaliper.Measurement
    var midpoint: LatLon
    /// Reflectivity at the couplet: the median of the outbound gate, the inbound gate and the midpoint (dBZ; nil:
    /// no reflectivity on the sweep). No echo counts as −∞.
    var reflectivity: Double?
    /// The extremes against their surroundings (`CoupletCaliper.peakCheck`).
    var outboundCheck: CoupletCaliper.PeakCheck? = nil
    var inboundCheck: CoupletCaliper.PeakCheck? = nil
    /// The extreme gates' own reflectivity, RHOHV and SQI.
    var outboundEcho = CoupletGateEcho()
    var inboundEcho = CoupletGateEcho()
    /// The same volume's nearest higher-Nyquist sweep at the extreme gates (couplets on a sweep with NI < 20 m/s).
    var highNyquist: CoupletHighNyquistCheck? = nil
    /// Found on a 125 m dual-PRF sweep, whose velocity is noisy (spurious 25–56 m/s pairs): it supports no other couplet.
    var noisySweep = false
    /// The separation limit at the couplet (m; `CoupletSearch.limit`) and whether the pair lies beyond it (broad shear).
    var limit = 0.0
    var broadShear = false
    /// Shear ΔV / separation (s⁻¹).
    var shear: Double { measurement.separation > 0 ? measurement.deltaV / measurement.separation : 0 }

    /// An extreme deviates from its surroundings by a dual-PRF unfolding step: it may be an error, not wind.
    var dualPRFSuspect: Bool { outboundCheck?.dualPRFStep != nil || inboundCheck?.dualPRFStep != nil }

    /// Why each extreme gate is noise rather than echo (`CoupletGateEcho.noise`); empty when neither is. `scanCouplets`
    /// picks its extremes among gates that pass the test, so only a couplet made otherwise (or with another min_dbz) has one.
    func noiseGates(minimumDBZ: Double) -> [(name: String, echo: CoupletGateEcho, reason: String)] {
        [("outbound", outboundEcho), ("inbound", inboundEcho)].compactMap { name, echo in
            echo.noise(minimumDBZ: minimumDBZ).map { (name, echo, $0) }
        }
    }

    /// The stronger gates the search left out as noise: "noise gate of −12.3 m/s left out at the inbound extreme (−6.0
    /// dBZ, RHOHV 0.39)".
    var noiseLeftOut: [String] {
        [("outbound", measurement.outboundNoise), ("inbound", measurement.inboundNoise)].compactMap { name, n in
            n.map { String(format: "noise gate of %+.1f m/s left out at the %@ extreme (%@): the extreme kept is the strongest gate "
                           + "in echo", $0.gate.velocity, name, $0.reason) }
        }
    }
}

/// One extreme gate's own echo and the noise test (`CoupletCaliper.GateEcho`): no echo or echo below 5 dBZ, RHOHV < 0.8
/// below 35 dBZ, or (no RHOHV) SQI < 0.5.
typealias CoupletGateEcho = CoupletCaliper.GateEcho

/// `find_couplets`' cross-check of a couplet on a low-Nyquist sweep: the same volume's nearest-elevation sweep with a
/// Nyquist velocity of at least 20 m/s (FMI's 0.4°/2°/4° dual-PRF sweeps), its velocity at the two extreme gates (the
/// median of its gates over each extreme gate's range extent) and the elevation and start-time differences.
nonisolated struct CoupletHighNyquistCheck: Sendable, Equatable {
    var sweepIndex: Int
    var elevation: Double
    /// Elevation and sweep start time minus the couplet sweep's (degrees, s; nil: no start times).
    var elevationDifference: Double
    var timeDifference: Double?
    var outbound: Double?
    var inbound: Double?
    var outboundDifference: Double?
    var inboundDifference: Double?
    /// How far the extreme gates were moved by the storm motion over the time difference (m; 0: no motion known).
    var moved: Double = 0
    /// The couplet sweep's Nyquist velocity (m/s).
    var nyquist: Double = 0
    /// The median of the reference gate's 8 neighbours on the reference sweep at each extreme (nil: fewer than 3 values).
    var outboundAround: Double? = nil
    var inboundAround: Double? = nil
    /// The reference gate has a value but fewer than 3 of its 8 neighbours do: a lone gate in no echo.
    var outboundIsolated = false
    var inboundIsolated = false
    /// Whether the reference sweep is a 125 m dual-PRF sweep (its velocity is noisy).
    var noisyReference = false

    /// The least disagreement that counts (m/s).
    static let tolerance = 3.0
    /// Disagreement that counts: more than the couplet sweep's Nyquist velocity (at least 3 m/s) at either extreme. The
    /// reference is then nearer another fold of the extreme's value than the value itself: the error dealiasing makes.
    /// Smaller differences come from the sweeps' heights, times and gate sizes (Utajärvi, 21 Jun 2021 11:45, 0.3°:
    /// +12.3 m/s against +8.0 on the 0.4° sweep 239 s later, the inbound extreme the same, a couplet both sweeps see).
    var limit: Double { max(Self.tolerance, nyquist) }
    /// Gates moved farther than this by the storm motion are not the same air (m).
    static let maximumMove = 5000.0

    /// The reference at an extreme is not credible: more than the couplet sweep's NI (at least 3 m/s) from the median of
    /// its own 8 neighbours, or a lone gate with fewer than 3 neighbours in echo (Kuopio 28 Jun 2009 14:55, the 0.3°
    /// 125 m dual-PRF sweep: −35.3 m/s at the 500 m sweep's +2.5 m/s outbound gate, with no echo around it).
    func outlier(_ reference: Double?, _ around: Double?, isolated: Bool) -> Bool {
        guard let reference else { return false }
        if isolated { return true }
        guard let around else { return false }
        return abs(reference - around) > limit
    }
    var outboundOutlier: Bool { outlier(outbound, outboundAround, isolated: outboundIsolated) }
    var inboundOutlier: Bool { outlier(inbound, inboundAround, isolated: inboundIsolated) }
    /// "reference gate is an outlier on its own sweep (…)" when one is; nil otherwise.
    var outlierText: String? {
        let parts = [("outbound", outbound, outboundAround, outboundOutlier), ("inbound", inbound, inboundAround, inboundOutlier)]
            .filter { $0.3 }.map { name, value, around, _ in
                around.map { String(format: "%+.1f m/s at the %@ extreme against %+.1f around it", value ?? 0, name, $0) }
                    ?? String(format: "%+.1f m/s at the %@ extreme, a lone gate: fewer than 3 of its 8 neighbours have echo", value ?? 0, name)
            }
        guard !parts.isEmpty else { return nil }
        return "reference gate is an outlier on its own sweep (" + parts.joined(separator: "; ")
            + (noisyReference ? "; a 125 m dual-PRF sweep" : "") + ")"
    }

    /// Why the two sweeps cannot be compared: no echo at the reference for an extreme, gates moved too far, or a
    /// reference gate that is an outlier on its own sweep.
    var notComparable: String? {
        if moved > Self.maximumMove { return String(format: "the gates were moved %.1f km with the storm", moved / 1000) }
        if let outlierText, !credibleDisagreement { return outlierText }
        switch (outbound, inbound) {
        case (nil, nil): return "no echo at either extreme on the reference sweep"
        case (nil, _): return "no echo at the outbound extreme on the reference sweep"
        case (_, nil): return "no echo at the inbound extreme on the reference sweep"
        default: return nil
        }
    }
    /// More than `limit` apart at an extreme the reference sees, with the gates not moved too far: also when the other
    /// extreme has no echo there (Kuopio 28 Jun 2009 14:55, 0.3°: −20.8 m/s at the inbound extreme against −11.3 on the
    /// 0.4° sweep, no echo there at the outbound one).
    var disagrees: Bool { moved <= Self.maximumMove && credibleDisagreement }
    /// An extreme whose reference is credible (not an outlier) disagrees by more than `limit`.
    var credibleDisagreement: Bool {
        [(outboundDifference, outboundOutlier), (inboundDifference, inboundOutlier)].contains { d, o in !o && (d.map(abs) ?? 0) > limit }
    }
    /// "agrees", "disagrees" (with "; no echo at the … extreme on the reference sweep" when one extreme is not seen),
    /// or "not comparable: …".
    var verdict: String {
        if disagrees {
            let other = [outlierText, notComparable].compactMap { $0 }
            return "disagrees" + (other.isEmpty ? "" : "; " + other.joined(separator: "; "))
        }
        return notComparable.map { "not comparable: " + $0 } ?? "agrees"
    }
}

/// Other couplets near one (`MCPToolbox.continuity`): of the same sense within 6 km, in other volumes (±15 min)
/// and on other sweeps of the same volume; `supporting…` counts only those with at least half its ΔV/2 whose
/// extremes are not suspected dual-PRF errors.
nonisolated struct CoupletContinuity: Sendable, Equatable {
    var volumes = 0
    var sweeps = 0
    var supportingVolumes = 0
    var supportingSweeps = 0
    /// Other volumes of the radar loaded within ±15 min (whatever the window asked for); 0: continuity across
    /// volumes could not be checked. Nil: not counted.
    var otherVolumesLoaded: Int? = nil
    var supporting: Int { supportingVolumes + supportingSweeps }
}

/// What `find_couplets` orders couplets by: the volume time, the reliability (0 low, 1 moderate, 2 higher), ΔV/2
/// (Vrot for rotation), whether it is rotation, and the shear ΔV/separation (s⁻¹).
nonisolated struct CoupletRankKey: Sendable, Equatable {
    var time: Date
    var reliability: Int
    var halfDeltaV: Double
    var rotational: Bool
    var shear: Double = 0
    /// Likely one jet (`CoupletJetNote.capped`): of equal reliability (moderate or higher), it ranks after the others.
    var jet = false
}

/// A couplet that shares an extreme gate (within 2 gates) with an opposite-sense pair on the same sweep: likely one jet,
/// not rotation. `capped`: its reliability is at most moderate.
nonisolated struct CoupletJetNote: Sendable, Equatable {
    var text: String
    var capped: Bool
}

/// `find_couplets`' presets: settings for a kind of search, used where the call gives none.
nonisolated enum CoupletPreset: String, Sendable {
    /// Waterspouts and landspouts: the parent circulation hangs in weak echo under a rain-free base, small and low.
    /// Every sweep up to 3° but the 125 m dual-PRF ones, whose unfolding errors are as large as the Vrot sought (Utö,
    /// 18 Jul 2017: the 0.4° 125 m sweep also read 44 dBZ of ships and sea clutter at 09:30, before any storm); the
    /// lowest single-PRF sweep stays in (FMI's 0.3° where it is scanned).
    case waterspout

    var radiusKm: Double { 10 }
    var maximumElevation: Double { 3.0 }
    var minimumVrot: Double { 3 }
    var minimumDBZ: Double { CoupletPreset.waterspoutMinimumDBZ }
    var maximumSeparationKm: Double { CoupletPreset.waterspoutSeparationKm }
    static let waterspoutMinimumDBZ = 5.0
    static let waterspoutSeparationKm = 2.5

    var summary: String {
        String(format: "radius %.0f km, sweeps up to %.1f° without the 125 m dual-PRF ones, Vrot ≥ %.0f m/s, min_dbz %.0f (the noise "
               + "test still applies), max_separation %.1f km; for AzShear images use the fine LLSD kernel", radiusKm, maximumElevation,
               minimumVrot, minimumDBZ, maximumSeparationKm)
    }

    func settings(radius: Double, maxElevation: Double, minimumVrot: Double, minimumDBZ: Double) -> JSONValue {
        ["name": .string(rawValue), "radius_km": .rounded(radius / 1000, 1), "max_elevation_deg": .rounded(maxElevation, 2),
         "sweeps": "all up to max_elevation_deg but the 125 m dual-PRF ones (velocity too noisy for these speeds)", "min_vrot_ms": .number(minimumVrot), "min_dbz": .number(minimumDBZ),
         "max_separation_km": .rounded(maximumSeparationKm, 1),
         "llsd_kernel": "fine (set_view_state velocity.shear_kernel, for AzShear images)"]
    }
}

extension MCPToolbox {
    /// A time argument of the analysis tools. The server instructions give the format with an example once (as for
    /// lat/lon), so the property says only UTC ISO-8601.
    static func utcTime(_ description: String) -> JSONValue {
        Schema.string(description + " UTC ISO-8601.", maxLength: 40)
    }

    func analysisTools() -> [MCPTool] {
        let at = { (what: String) -> [String: JSONValue] in
            [
                "radar": Schema.string("Radar id (default: the focused viewport's)", maxLength: 40),
                "time": Self.utcTime("Nearest volume (default: the one shown)." + (what.isEmpty ? "" : " " + what)),
            ]
        }
        let point: [String: JSONValue] = ["lat": Schema.latitude(), "lon": Schema.longitude()]
        // The array says what its items are.
        let quantity: JSONValue = ["type": "string", "maxLength": .number(20)]
        return [
            tool("probe", "Values at a point",
                 """
                 Every quantity at a point on each PPI sweep: the gate values, the beam centre/bottom/top height \
                 (km MSL) and beam width there, and caveats (dealiasing, dual-PRF, range). States other than a value are words: "no echo" (measured, below the noise), \
                 "no data", "outside" (beyond the sweep).
                 """,
                 input: Schema.object(at("").merging(point) { a, _ in a }.merging([
                    "sweep": Schema.integer("Only this sweep (file order)", minimum: 0, maximum: 60),
                    "elevation": Schema.number("Only the sweep nearest this elevation", minimum: -2, maximum: 90),
                    "quantities": Schema.array(quantity, "Only these quantities", maxItems: 20),
                    "difference": Schema.object([
                        "quantity": Schema.string("B's (default A's)", maxLength: 20),
                        "sweep": Schema.integer("B's sweep", minimum: 0, maximum: 60),
                        "elevation": Schema.number("Or B's elevation (default A's)", minimum: -2, maximum: 90),
                    ], description: "B − A: A is sweep/elevation (default lowest) and the first of quantities; both gates "
                        + "(heights, scan times) and B − A, or why they are not comparable"),
                 ]) { a, _ in a }, required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.probe(args, ctx)
            },
            tool("vertical_profile", "Column above a point",
                 """
                 One gate per elevation above a point (lowest first): beam centre/bottom/top heights (km MSL) and \
                 the value of each quantity, plus echo tops (18/30/45/50 dBZ) and VIL there. For cores, BWER \
                 and ZDR/KDP columns aloft, and the gaps between beams.
                 """,
                 input: Schema.object(at("").merging(point) { a, _ in a }.merging([
                    "quantities": Schema.array(quantity, "Quantities (default reflectivity, ZDR, RHOHV, KDP, dealiased velocity, "
                                               + "width)", maxItems: 12),
                 ]) { a, _ in a }, required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.verticalProfile(args, ctx)
            },
            tool("cross_section_data", "Vertical section as numbers",
                 """
                 Samples a vertical section along a line into a grid: distances (km from start), heights (km MSL, bottom first) and values[height][distance]. A number is a \
                 value; "-" is no echo (measured, below noise); "x" is not sampled (between or outside beams, no data). \
                 Use render_image with a section viewport to look at it.
                 """,
                 input: Schema.object(at("").merging([
                    "start": Schema.point("Start of the line"), "end": Schema.point("End of the line"),
                    "through": Schema.object([
                        "lat": Schema.latitude(), "lon": Schema.longitude(),
                        "bearing_deg": Schema.number("Direction of the line", minimum: 0, maximum: 360),
                        "length_km": Schema.number("Length", minimum: 2, maximum: 400),
                    ].merging(Self.cellThroughProperties) { a, _ in a },
                    description: "Instead of end: lat/lon with bearing_deg, or a cell (from start, else the radar)"),
                    "quantity": Schema.string("Quantity (default DBZH)", maxLength: 20),
                    "top_km": Schema.number("Top (km MSL)", minimum: 1, maximum: 20, default: 12),
                    "columns": Schema.integer("Samples along the line", minimum: 10, maximum: 120, default: 60),
                    "rows": Schema.integer("Samples in height", minimum: 10, maximum: 80, default: 40),
                    "mode": Schema.string("beam: only inside half-power beams (honest gaps); nearest: nearest sweep; "
                                          + "interpolated: between sweeps", enum: ["beam", "nearest", "interpolated"], default: "beam"),
                 ]) { a, _ in a }),
                 annotations: .reading) { box, args, ctx in
                try await box.crossSection(args, ctx)
            },
            tool("list_cells", "Storm cells",
                 """
                 Segments 3D reflectivity cells in every loaded volume of a radar, tracks them, and lists the cells \
                 at one time ranked by VIL: max reflectivity and its height, echo tops, VIL, VIL density, POH (needs \
                 freezing_level_km or a dual-pol melting layer), MESH/POSH (Witt 1998; need the environment's -20 C \
                 height), FMI's HHI/THI, ranges the beams allow, dual-pol statistics, area, motion, track id (for \
                 cell_track), and new_updraft (echo aloft first; rule in new_updraft_rule). Only the elevations \
                 every volume shares are used, so alternating scan strategies make no false trends.
                 """,
                 input: Schema.object(at("").merging([
                    "threshold_dbz": Schema.number("Cell threshold", minimum: 25, maximum: 60, default: 35),
                    "freezing_level_km": Schema.number("Freezing level (km MSL) from a sounding or model", minimum: 0, maximum: 6),
                    "max_cells": Schema.integer("Cells to list", minimum: 1, maximum: 30, default: 8),
                    "lightning": Schema.boolean("Add lightning counts per cell (FMI open data; needs the network)", default: true),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Only cells this near lat/lon", minimum: 1, maximum: 300, default: 50),
                    "per_sweep": Schema.boolean("Max dBZ per elevation"),
                 ]) { a, _ in a }),
                 annotations: .reading) { box, args, ctx in
                try await box.listCells(args, ctx)
            },
            tool("cell_track", "One cell over time",
                 """
                 One tracked cell (track_id, or the cell nearest lat/lon at time) per volume: max reflectivity and its \
                 height, echo tops, VIL, VIL density, POH, MESH, HHI/THI (and their persistence), area, position and \
                 motion; then trends: a new updraft (first echo aloft, then at the lowest beam), core descent (the \
                 height of the max reflectivity falling), VIL or echo-top collapse, splits and mergers. Heights come \
                 from discrete elevations: steps of one sweep are not trends.
                 """,
                 input: Schema.object([
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "track_id": Schema.integer("From list_cells", minimum: 0, maximum: 100_000),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "time": Self.utcTime("With lat/lon: when to pick the cell."),
                    "threshold_dbz": Schema.number("Cell threshold (as in list_cells)", minimum: 25, maximum: 60, default: 35),
                    "freezing_level_km": Schema.number("Freezing level (km MSL), for POH", minimum: 0, maximum: 6),
                    "lightning": Schema.boolean("Add lightning per volume and the lightning-jump cue (FMI open data; needs the network)",
                                                default: true),
                    "per_sweep": Schema.boolean("Max dBZ per elevation"),
                 ]),
                 annotations: .reading) { box, args, ctx in
                try await box.cellTrack(args, ctx)
            },
            tool("find_couplets", "Velocity couplets",
                 """
                 Velocity couplets on the low sweeps near a point; any circle covering a couplet \
                 returns it unchanged. Per couplet: Vrot (rotation only; convergent/divergent are radial shear), ΔV, \
                 separation, shear, height, range, the extremes' dBZ and RHOHV, a high-Nyquist cross-check, the \
                 dealiasing grade, continuity, reliability and flags. Per time step: the best by rank_by and the \
                 strongest rotation; top_overall ranks the window. Candidates for a human to check, not detections.
                 """,
                 input: Schema.object([
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Radius around lat/lon (or the radar)", minimum: 2, maximum: 150, default: 25),
                    "start": Self.utcTime("First time (default: all loaded)."),
                    "end": Schema.string("Last time, as start", maxLength: 40),
                    "max_elevation_deg": Schema.number("Sweeps up to this elevation", minimum: 0, maximum: 10, default: 2.5),
                    "sweep": Schema.integer("Only this sweep", minimum: 0, maximum: 60),
                    "min_vrot_ms": Schema.number("Smallest Vrot to report", minimum: 3, maximum: 50, default: 10),
                    "min_dbz": Schema.number("Least median dBZ at extremes and midpoint; -40: clear air too",
                                             minimum: -40, maximum: 50, default: 20),
                    "min_reliability": Schema.string("Least reliability listed", enum: ["low", "moderate", "higher"],
                                                     default: "low"),
                    "sense": Schema.string("Only this sense (rotation, radial_shear: either of two)",
                                           enum: ["cyclonic", "anticyclonic", "rotation", "convergent", "divergent", "radial_shear"]),
                    "rank_by": Schema.string("Order", enum: ["reliability", "vrot", "shear", "time"], default: "reliability"),
                    "max_separation_km": Schema.number("Widest pair, km (default max(3, 4 beam widths, min(8, ΔV m/s / 2.5))); wider: broad shear",
                                                       minimum: 0.5, maximum: 10),
                    "broad_shear": Schema.boolean("Also list broad shear", default: false),
                    "preset": Schema.string("waterspout: 10 km, to 3° but 125 m dual-PRF, Vrot 3, min_dbz 5, 2.5 km apart",
                                            enum: ["waterspout"]),
                    "group_by": Schema.string("time: per time step; none: the window's best; track: tracks over sweeps and volumes "
                                              + "(path, depth, motion, reliability)",
                                              enum: ["time", "none", "track"], default: "time"),
                    "per_time": Schema.integer("Couplets per time step", minimum: 1, maximum: 10, default: 1),
                    "max_results": Schema.integer("Couplets (group_by none), in top_overall, or tracks", minimum: 1, maximum: 40, default: 10),
                 ]),
                 annotations: .reading) { box, args, ctx in
                try await box.findCouplets(args, ctx)
            },
            tool("vad_profile", "Wind profile (VAD)",
                 "The VAD wind profile of a volume: wind (from) and speed per height (km MSL) with fit quality; mean_wind (thickness-weighted, levels 0–6 km AGL, with the layer it covers); bulk shear from the lowest level to 1, 3, 6 km AGL (null if that is above 0.5 km AGL); the storm motion for SRV (the VAD mean only if its levels reach 4 km AGL). mean_wind_0_6_km: deprecated.",
                 input: Schema.object(at("").merging(["image": Schema.boolean("Also the VAD panel image (hodograph, time–height)", default: false)]) { a, _ in a }),
                 annotations: .reading) { box, args, ctx in
                try await box.vadProfile(args, ctx)
            },
            tool("sweep_summary", "Sweeps of a volume",
                 "Every sweep of a volume: index (what sweep arguments take), elevation, gate length, range, rays, Nyquist velocity, PRFs, quantities, start time, and how its velocity was dealiased: grade (good/fair/poor) with reasons, refinement against a high-Nyquist sweep, previous-volume check, confidence, unresolved gates, input quality; plus LLSD shear settings, the dealiasing chain and the freezing level.",
                 input: Schema.object(at("")), annotations: .reading) { box, args, ctx in
                try await box.sweepSummary(args, ctx)
            },
            tool("data_quality_notes", "Data quality and limits",
                 """
                 Caveats for an assessment: incomplete volumes, fair/poor dealiasing grades, dual-PRF noise, the scan \
                 strategy, and at lat/lon the beam heights, the lowest height seen, gaps between \
                 elevations and the cone of silence; plus what radar cannot show. Cite these in any write-up.
                 """,
                 input: Schema.object(at("").merging(point) { a, _ in a }), annotations: .reading) { box, args, ctx in
                try await box.dataQualityNotes(args, ctx)
            },
        ]
    }

    // MARK: Helpers

    /// The loaded volume (fresh: with analysis installed when finished) for the radar/time arguments; waits for
    /// its analysis when `analysed`.
    func analysisVolume(_ args: MCPArguments, _ context: ToolContext, analysed: Bool) async throws -> LoadedVolume {
        let time = try parseTime(args.string("time"), name: "time")
        try await waitForLoad(.time(time), context: context)
        let picked = try volume(radar: args.string("radar"), time: time)
        if analysed { try await waitForAnalysis([picked.key], context: context, releasingGate: true) }
        return model.volumes.first { $0.key == picked.key } ?? picked
    }

    static func stateWord(_ state: VolumeSampleState) -> String {
        switch state {
        case .value: "value"
        case .undetect: "no echo"
        case .nodata, .noRay: "no data"
        case .gap: "between beams"
        case .belowBeams: "below lowest beam"
        case .aboveBeams: "above highest beam"
        case .rangeFolded: "range folded"
        case .outside: "outside"
        }
    }

    static func gateWord(_ state: GateState) -> String {
        switch state {
        case .value: "value"
        case .undetect: "no echo"
        case .nodata, .noRay: "no data"
        case .rangeFolded: "range folded"
        case .outside: "outside"
        }
    }

    static func resolveQuantities(_ names: [String]?, in volume: RadarVolume, defaults: [[Quantity]]) -> [Quantity] {
        let present = volume.quantities
        if let names, !names.isEmpty {
            return names.map { name in
                switch name.uppercased() {
                case "REFLECTIVITY", "Z": ViewerModel.reflectivityChain.first { present.contains($0) } ?? .dbzh
                case "VELOCITY", "V": [Quantity.dealiasedVelocity, .vradh].first { present.contains($0) } ?? .vradh
                default: Quantity(name.uppercased())
                }
            }
        }
        return defaults.compactMap { chain in chain.first { present.contains($0) } }
    }

    static func value(_ v: Double?, _ quantity: Quantity) -> JSONValue {
        guard let v, v.isFinite else { return .null }
        return .rounded(v, quantity == .rhohv ? 3 : 2)
    }

    // MARK: probe

    func probe(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        guard let p = args.point() else { throw ToolFailure("lat and lon are required.") }
        let volume = loaded.volume
        let polar = Self.polar(volume, p)
        var sweeps = Self.ppiSweeps(volume)
        if let s = args.int("sweep") {
            guard volume.sweeps.indices.contains(s) else { throw ToolFailure("Sweep \(s) does not exist (0…\(volume.sweeps.count - 1)).") }
            sweeps = [s]
        } else if let e = args.double("elevation"), let best = sweeps.min(by: { abs(volume.sweeps[$0].elevation - e) < abs(volume.sweeps[$1].elevation - e) }) {
            sweeps = [best]
        }
        var difference: GateDifference?, pair: (a: Int, b: Int)?
        if let raw = args["difference"], raw.objectValue != nil {
            let spec = MCPArguments(raw)
            let d = try Self.differencePair(volume, loaded: loaded, point: p, args: args, spec: spec)
            (difference, pair) = (d.difference, (d.a, d.b))
            sweeps = d.a == d.b ? [d.a] : [d.a, d.b]
        }
        let wanted = args.strings("quantities").map { Set(Self.resolveQuantities($0, in: volume, defaults: [])) }
        var rows: [JSONValue] = []
        var shearKernel: LLSDShear.Kernel?
        let kernelPreset = model.shearKernel(loaded.key)
        for i in sweeps {
            let sweep = volume.sweeps[i]
            guard let lut = loaded.gpu.sweeps[safe: i]?.lut,
                  let sample = PolarSampler.sample(volume: volume, sweepIndex: i, lut: lut, at: p.geoPoint) else { continue }
            var values: [String: JSONValue] = [:]
            for v in sample.values where wanted?.contains(v.quantity) ?? true {
                values[v.quantity.name] = v.state == .value ? Self.value(v.value, v.quantity) : .string(Self.gateWord(v.state))
            }
            var row: [String: JSONValue] = ["sweep": .int(i), "beam": Self.beam(volume, sweep: sweep, groundRange: polar.range, azimuth: polar.azimuth),
                                            "state": .string(Self.gateWord(sample.state)), "values": .object(values)]
            let flags = sweepFlags(loaded, sweepIndex: i, groundRange: nil,
                                   velocity: values.keys.contains { $0.hasPrefix("VRAD") || $0 == "SRV" })
            if !flags.isEmpty { row["flags"] = .array(flags.map { .string($0) }) }
            if values["ASHR"]?.doubleValue != nil || values["RSHR"]?.doubleValue != nil {
                let k = LLSDShear.kernel(range: polar.range, rayWidth: SweepGeometry(sweep).typicalRayWidth, rangeStep: sweep.rangeStep,
                                         options: kernelPreset.options)
                row["llsd_kernel_km"] = [.rounded(k.across / 1000, 1), .rounded(k.along / 1000, 1)]
                row["llsd_kernel"] = .string(kernelPreset.rawValue)
                shearKernel = shearKernel ?? k
            }
            rows.append(.object(row))
        }
        let rangeFlags = sweepFlags(loaded, sweepIndex: sweeps.first ?? 0, groundRange: polar.range, azimuth: polar.azimuth, velocity: false)
        var result: [String: JSONValue] = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "point": p.json,
            "range_km": .rounded(polar.range / 1000, 1), "azimuth_deg": .rounded(polar.azimuth, 1),
            "sweeps": .array(rows), "range_flags": .array(rangeFlags.map { .string($0) }),
        ]
        if let difference, let pair { result["difference"] = Self.differenceJSON(difference, sweeps: pair) }
        if let tracks = rotationTracksAt(p) { result["rotation_track"] = tracks }
        let low = rows.first.flatMap { $0["values"]?.objectValue }
        let z = (low?["DBZH"] ?? low?["TH"]).map { $0.doubleValue.map { String(format: "%.1f dBZ", $0) } ?? ($0.stringValue ?? "?") } ?? "n/a"
        return .data("\(loaded.siteID) \(ISOTime.string(loaded.time)) at \(String(format: "%.4f, %.4f", p.latitude, p.longitude)): "
                     + String(format: "%.1f km from the radar, ", polar.range / 1000)
                     + (difference.map { Self.differenceSentence($0) } ?? "lowest sweep reflectivity \(z); \(rows.count) sweep(s) read.")
                     + (shearKernel.map {
                         String(format: " ASHR/RSHR: LLSD plane fit over %d rays × %d gates (%.1f × %.1f km here, llsd_kernel_km; %@ kernel)%@: "
                                + "a couplet of 1–2 gates reads as a fraction of its ΔV/separation (find_couplets).",
                                $0.rays, $0.bins, $0.across / 1000, $0.along / 1000, kernelPreset.rawValue,
                                kernelPreset == .fine ? ", no median: noisier" : " after a 3×3 median")
                     } ?? ""),
                     .object(result))
    }

    /// The two gates of `probe`'s `difference`: A on `sweep` (or the sweep nearest `elevation`, else the lowest) with
    /// the first of `quantities`, B on `difference.sweep` (or nearest `difference.elevation`, else the sweep at A's
    /// elevation carrying B's quantity) with `difference.quantity` (else A's). Sweeps are picked as the viewer picks
    /// them (`SweepMatching`: on NEXRAD the preferred of the split cuts and repeats at an elevation).
    static func differencePair(_ volume: RadarVolume, loaded: LoadedVolume, point: LatLon, args: MCPArguments,
                               spec: MCPArguments) throws -> (difference: GateDifference, a: Int, b: Int) {
        let named = Self.resolveQuantities(args.strings("quantities"), in: volume, defaults: []).first
        let other = spec.string("quantity").flatMap { Self.resolveQuantities([$0], in: volume, defaults: []).first }
        guard let qa = named ?? other else {
            throw ToolFailure("difference needs a quantity: the first of quantities (A), or difference.quantity (B; A takes the same).")
        }
        let qb = other ?? qa
        func pick(_ q: Quantity, sweep: Int?, elevation: Double?, like reference: Int?, role: String) throws -> Int {
            if let sweep {
                guard volume.sweeps.indices.contains(sweep) else {
                    throw ToolFailure("Sweep \(sweep) does not exist (0…\(volume.sweeps.count - 1)).")
                }
                return sweep
            }
            let order = SweepMatching.ppiOrder(volume, quantity: q)
            guard !order.isEmpty else { throw ToolFailure("\(role)'s quantity \(q.name) is on no PPI sweep of this volume.") }
            if let elevation {
                return order.min { abs(volume.sweeps[$0].elevation - elevation) < abs(volume.sweeps[$1].elevation - elevation) } ?? order[0]
            }
            return SweepMatching.match(in: volume, quantity: q, like: reference.map { volume.sweeps[$0] }) ?? order[0]
        }
        let a = try pick(qa, sweep: args.int("sweep"), elevation: args.double("elevation"), like: nil, role: "A")
        let b = try pick(qb, sweep: spec.int("sweep"), elevation: spec.double("elevation"), like: a, role: "B")
        guard a != b || qa != qb else {
            throw ToolFailure("B is A's gate (\(qa.name) on sweep \(a)): give difference another sweep, elevation or quantity.")
        }
        func side(_ s: Int, _ q: Quantity) -> GateDifference.Side {
            let sweep = volume.sweeps[s]
            let sample = loaded.gpu.sweeps[safe: s].flatMap {
                PolarSampler.sample(volume: volume, sweepIndex: s, lut: $0.lut, at: point.geoPoint, primary: q)
            }
            let gate = sample?.values.first { $0.quantity == q }
            return GateDifference.Side(quantity: q, state: gate?.state ?? (sample == nil ? .outside : nil), value: gate?.value,
                                       elevation: sweep.elevation, beamCentre: sample?.beamCentreHeight,
                                       beamBottom: sample?.beamBottomHeight, beamTop: sample?.beamTopHeight,
                                       time: sweep.startTime ?? volume.nominalTime, site: volume.site.id)
        }
        return (GateDifference(a: side(a, qa), b: side(b, qb)), a, b)
    }

    static func differenceJSON(_ d: GateDifference, sweeps: (a: Int, b: Int)) -> JSONValue {
        func side(_ s: GateDifference.Side, _ sweep: Int) -> JSONValue {
            var o: [String: JSONValue] = [
                "sweep": .int(sweep), "quantity": .string(s.quantity.name),
                "value": s.number.map { Self.value($0, s.quantity) } ?? .string(GateDifference.stateWord(s.state)),
                "elevation_deg": s.elevation.map { .rounded($0, 2) } ?? .null, "scan_time": Self.iso(s.time),
            ]
            for (key, h) in [("beam_centre_km_msl", s.beamCentre), ("beam_bottom_km_msl", s.beamBottom), ("beam_top_km_msl", s.beamTop)] {
                o[key] = h.map { .rounded($0 / 1000, 2) } ?? .null
            }
            return .object(o)
        }
        var o: [String: JSONValue] = ["a": side(d.a, sweeps.a), "b": side(d.b, sweeps.b), "units": d.units.map { .string($0) } ?? .null,
                                      "b_minus_a": d.notComparable == nil ? d.raw.map { Self.value($0, d.b.quantity) } ?? .null : .null,
                                      "rule": .string(GateDifference.rule)]
        if let reason = d.notComparable {
            o["not_comparable"] = .string(reason)
        } else if let parts = d.parts {
            o["text"] = .string("B − A  " + parts.joined(separator: " · "))
        }
        return .object(o)
    }

    static func differenceSentence(_ d: GateDifference) -> String {
        if d.notComparable == nil, let parts = d.parts { return "B − A " + parts.joined(separator: " · ") + "." }
        return "B − A not given: " + (d.notComparable ?? "no difference") + "."
    }

    // MARK: vertical_profile
    // MARK: vertical_profile

    func verticalProfile(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        guard let p = args.point() else { throw ToolFailure("lat and lon are required.") }
        let volume = loaded.volume
        let polar = Self.polar(volume, p)
        let quantities = Self.resolveQuantities(args.strings("quantities"), in: volume, defaults: [
            ViewerModel.reflectivityChain, [.zdr], [.rhohv], [.kdp], [.dealiasedVelocity, .vradh], [Quantity("WRADH")],
        ])
        guard !quantities.isEmpty else { throw ToolFailure("None of those quantities is in the volume.") }
        let antenna = volume.site.height
        // One row per gate of the first quantity's column; other quantities by sweep index.
        var byQuantity: [Quantity: [Int: VolumeColumnGate]] = [:]
        var columnOrder: [VolumeColumnGate] = []
        for q in quantities {
            let sampler = VolumeSamplerReference(volume: volume, quantity: q)
            let column = sampler.column(groundDistance: polar.range, azimuth: polar.azimuth)
            byQuantity[q] = Dictionary(column.map { ($0.sweepIndex, $0) }, uniquingKeysWith: { a, _ in a })
            if column.count > columnOrder.count { columnOrder = column }
        }
        var rows: [JSONValue] = []
        var previousTop: Double?
        var gaps: [JSONValue] = []
        for g in columnOrder.sorted(by: { $0.centre < $1.centre }) {
            var values: [String: JSONValue] = [:]
            for q in quantities {
                guard let gate = byQuantity[q]?[g.sweepIndex] else { continue }
                values[q.name] = gate.state == .value ? Self.value(gate.value, q) : .string(Self.stateWord(gate.state))
            }
            if let top = previousTop, g.bottom > top + 50 {
                gaps.append(["from_km": .rounded((top + antenna) / 1000, 2), "to_km": .rounded((g.bottom + antenna) / 1000, 2)])
            }
            previousTop = max(previousTop ?? -1e9, g.top)
            rows.append([
                "sweep": .int(g.sweepIndex), "elevation_deg": .rounded(volume.sweeps[g.sweepIndex].elevation, 2),
                "beam_centre_km_msl": .rounded((g.centre + antenna) / 1000, 2),
                "beam_bottom_km_msl": .rounded((g.bottom + antenna) / 1000, 2), "beam_top_km_msl": .rounded((g.top + antenna) / 1000, 2),
                "values": .object(values),
            ])
        }
        var products: [String: JSONValue] = [:]
        if let z = ViewerModel.reflectivityChain.first(where: { volume.quantities.contains($0) }) {
            let sampler = VolumeSamplerReference(volume: volume, quantity: z)
            var tops: [String: JSONValue] = [:]
            for t in [18.0, 30, 45, 50] {
                let top = sampler.echoTop(groundDistance: polar.range, azimuth: polar.azimuth, threshold: t)
                tops["\(Int(t))"] = top.top.map { .rounded($0 / 1000, 2) } ?? .string(Self.stateWord(top.state))
                if top.top != nil, top.uncertainty == nil { tops["\(Int(t))_open"] = true }
            }
            products["echo_tops_km_msl"] = .object(tops)
            products["echo_top_reference"] = .string(Self.displayedEchoTopReference)
            let vil = sampler.vil(groundDistance: polar.range, azimuth: polar.azimuth)
            products["vil_kg_m2"] = vil.value.map { .rounded($0, 1) } ?? .string(Self.stateWord(vil.state))
        }
        var flags = sweepFlags(loaded, sweepIndex: columnOrder.first?.sweepIndex ?? 0, groundRange: polar.range, azimuth: polar.azimuth,
                               velocity: false)
        if !gaps.isEmpty { flags.append("The beams leave gaps in height (listed in gaps): nothing is measured there.") }
        if let top = rows.last?["beam_top_km_msl"]?.doubleValue {
            flags.append(String(format: "Nothing above %.1f km MSL is measured here (top of the highest beam).", top))
        }
        if let bottom = rows.first?["beam_bottom_km_msl"]?.doubleValue {
            flags.append(String(format: "Nothing below %.1f km MSL is measured here (bottom of the lowest beam).", bottom))
        }
        let result: JSONValue = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "point": p.json,
            "range_km": .rounded(polar.range / 1000, 1), "azimuth_deg": .rounded(polar.azimuth, 1),
            "levels": .array(rows), "gaps": .array(gaps), "products": .object(products),
            "flags": .array(flags.map { .string($0) }),
            "isotherms": environmentAt(loaded.key, point: p),
        ]
        return .data("Column above \(String(format: "%.4f, %.4f", p.latitude, p.longitude)) at \(ISOTime.string(loaded.time)): "
                     + "\(rows.count) elevation(s), \(quantities.map(\.name).joined(separator: ", ")).", result)
    }

    // MARK: cross_section_data

    func crossSection(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        let volume = loaded.volume
        let start: GeoPoint, end: GeoPoint
        var cell: CellSectionChoice?
        _ = try Self.cellSectionAim(args["through"], name: "through")
        if let t = args["through"], Self.throughCell(t) {
            // Through a cell, as the section viewport's section.through (one resolver); start is the observer.
            guard args["end"] == nil else { throw ToolFailure("Give end or a cell's through, not both (with a cell, start is the observer).") }
            let observer = args["start"].flatMap { s in s["lat"]?.doubleValue.flatMap { lat in s["lon"]?.doubleValue.map { GeoPoint(latitude: lat, longitude: $0) } } }
            let choice = try await cellSection(t, name: "through", radar: loaded.siteID, key: loaded.key, observer: observer, context: context)
            (start, end) = (choice.line.start, choice.line.end)
            cell = choice
        } else if let a = args["start"], let b = args["end"], let la = a["lat"]?.doubleValue, let oa = a["lon"]?.doubleValue,
           let lb = b["lat"]?.doubleValue, let ob = b["lon"]?.doubleValue {
            start = GeoPoint(latitude: la, longitude: oa)
            end = GeoPoint(latitude: lb, longitude: ob)
        } else if let t = args["through"], let lat = t["lat"]?.doubleValue, let lon = t["lon"]?.doubleValue, let bearing = t["bearing_deg"]?.doubleValue {
            let line = VerticalSectionParameters.through(GeoPoint(latitude: lat, longitude: lon), bearing: bearing,
                                                         length: (t["length_km"]?.doubleValue ?? 60) * 1000)
            (start, end) = (line.start, line.end)
        } else {
            throw ToolFailure("Give start and end, or through {lat, lon, bearing_deg}, {cell} or {lat, lon, radius_km}.")
        }
        let line = Sphere.distanceAndBearing(from: start, to: end)
        guard line.distance >= 1000 else { throw ToolFailure("The line must be at least 1 km long.") }
        let quantity = Self.resolveQuantities(args.string("quantity").map { [$0] }, in: volume, defaults: [ViewerModel.reflectivityChain]).first ?? .dbzh
        guard volume.quantities.contains(quantity) else {
            throw ToolFailure("\(quantity.name) is not in this volume. Available: \(PolarSampler.orderedQuantities(Array(volume.quantities)).map(\.name).joined(separator: ", ")).")
        }
        let columns = args.int("columns") ?? 60, rows = args.int("rows") ?? 40
        let top = (args.double("top_km") ?? 12) * 1000
        let bottom = max(0, volume.site.height)
        let mode: VolumeSamplingMode = switch args.string("mode") ?? "beam" {
        case "nearest": .nearest
        case "interpolated": .interpolated
        default: .beam
        }
        let grid = try await Self.offMain { flag -> [[Double?]] in
            let sampler = VolumeSamplerReference(volume: volume, quantity: quantity)
            var out: [[Double?]] = []
            for r in 0..<rows where !flag.isSet {
                let h = bottom + (top - bottom) * (Double(r) + 0.5) / Double(rows)
                var row: [Double?] = []
                for c in 0..<columns {
                    let d = line.distance * Double(c) / Double(columns - 1)
                    let p = Sphere.destination(from: start, bearing: line.bearing, distance: d)
                    let s = sampler.sample(at: p, altitude: h, mode: mode)
                    switch s.state {
                    case .value: row.append(s.value ?? .nan)
                    case .undetect: row.append(-.infinity)
                    default: row.append(nil)
                    }
                }
                out.append(row)
            }
            try Task.checkCancellation()
            return out
        }
        let (values, measured, best) = Self.sectionValues(grid)
        let distances = (0..<columns).map { JSONValue.rounded(line.distance * Double($0) / Double(columns - 1) / 1000, 2) }
        let heights = (0..<rows).map { JSONValue.rounded((bottom + (top - bottom) * (Double($0) + 0.5) / Double(rows)) / 1000, 2) }
        var maximum: JSONValue = .null
        if let best {
            let p = Sphere.destination(from: start, bearing: line.bearing, distance: line.distance * Double(best.c) / Double(columns - 1))
            maximum = ["value": .rounded(best.v, 1), "distance_km": distances[best.c], "height_km_msl": heights[best.r],
                       "lat": .rounded(p.latitude, 4), "lon": .rounded(p.longitude, 4)]
        }
        var flags: [String] = []
        let sampledFraction = Double(measured) / Double(rows * columns)
        if mode == .beam { flags.append(String(format: "beam mode: %.0f %% of the grid is measured (a value, or \"-\": no echo); \"x\" cells are not "
                                               + "(outside every beam, or no usable value)", sampledFraction * 100)) }
        if quantity.name.hasPrefix("VRAD") {
            flags.append("velocity is radial (toward/away from the radar), not the wind along the section")
            for i in Self.ppiSweeps(volume) {
                flags += sweepFlags(loaded, sweepIndex: i, groundRange: nil, velocity: true).map { "sweep \(i): \($0)" }
            }
        }
        var result: [String: JSONValue] = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "quantity": .string(quantity.name),
            "start": start.latLon.json, "end": end.latLon.json, "length_km": .rounded(line.distance / 1000, 1),
            "bearing_deg": .rounded(line.bearing, 0), "mode": .string(args.string("mode") ?? "beam"),
            "distances_km": .array(distances), "heights_km_msl": .array(heights), "values": .array(values),
            "maximum": maximum, "flags": .array((flags + (cell?.notes ?? [])).map { .string($0) }),
        ]
        var through = ""
        if let cell {
            result["through_cell"] = Self.aimedJSON(cell)
            through = String(format: "Through %@ at %@: %@; %@, bearing %.0f°. ", cell.label, ISOTime.string(cell.time), cell.line.coreText,
                             Self.lineOrigin(cell.line, observer: cell.observer, radar: loaded.siteID), cell.line.bearing)
        }
        return .data(through + "\(quantity.name) section \(String(format: "%.0f km", line.distance / 1000)) long at \(ISOTime.string(loaded.time)), "
                     + "\(rows)×\(columns) samples" + (best.map { String(format: "; maximum %.1f at %.1f km height", $0.v, heights[$0.r].doubleValue ?? 0) } ?? "")
                     + ".", .object(result))
    }

    /// cross_section_data's grid as printed: a value to 0.1, "-" for no echo, "x" outside every beam or without a
    /// usable value (NaN, +inf); the cells measured (values and no echo: what the "x" cells are not) and the maximum.
    nonisolated static func sectionValues(_ grid: [[Double?]]) -> (values: [JSONValue], measured: Int, best: (v: Double, r: Int, c: Int)?) {
        var best: (v: Double, r: Int, c: Int)?
        var measured = 0
        let values: [JSONValue] = grid.enumerated().map { r, row in
            .array(row.enumerated().map { c, v in
                guard let v, v.isFinite || v == -.infinity else { return "x" }
                measured += 1
                if v == -.infinity { return "-" }
                if v > (best?.v ?? -.infinity) { best = (v, r, c) }
                return .rounded(v, 1)
            })
        }
        return (values, measured, best)
    }

    // MARK: Cells

    /// Segments and tracks the cells of `radar` (cached per threshold, freezing level and volume set).
    func cellRun(radar: String, threshold: Double, freezingKm: Double?, context: ToolContext) async throws -> MCPCellRun {
        let list = volumes(of: radar)
        guard !list.isEmpty else { throw ToolFailure("No volume of \(radar) is loaded.") }
        // Without a caller's (or the viewer's) value, each volume takes the environment's freezing level where one
        // is loaded (POH: the model's 0 °C surface at each column), else the melting-layer estimate.
        var found: [String: (height: Double, field: IsothermSurface?)] = [:]
        if freezingKm == nil {
            for v in list {
                guard let c = model.analysis.freezingChoice(v.key), c.used.origin == .model || c.used.origin == .sounding else { continue }
                found[v.key] = (c.height, model.analysis.freezingField(v.key))
            }
        }
        let environment = found
        // The −20 °C height for the hail indices (the environment's, whoever gave the freezing level).
        var minus20Found: [String: CellAnalyzer.Minus20] = [:]
        for v in list {
            if let m = model.analysis.minus20(v.key) { minus20Found[v.key] = CellAnalyzer.Minus20(height: m.candidate.height, field: m.field) }
        }
        let minus20 = minus20Found
        let environmentTag = environment.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(Int($0.value.height))" + CellAnalyzer.fieldTag($0.value.field) }.joined(separator: ",")
            + "|" + minus20.sorted { $0.key < $1.key }.map { "\($0.key)=\(Int($0.value.height))" + CellAnalyzer.fieldTag($0.value.field) }
                .joined(separator: ",")
        let signature = "\(radar)|\(threshold)|\(freezingKm.map { String($0) } ?? "auto")|" + environmentTag + "|" + list.map(\.key).joined(separator: ";")
        if let cached = cellRuns[signature] { return cached }
        await context.progress(0, of: 2, "Segmenting cells in \(list.count) volumes of \(radar)")
        let inputs = list.map { (key: $0.key, volume: $0.volume) }
        let site = list[0].volume.site
        let run = try await Self.offMain { flag -> MCPCellRun in
            let (freezing, note): (Double?, String) = if let km = freezingKm {
                (km * 1000, String(format: "freezing level %.2f km MSL given by the caller (freezing_level_km or the viewer's setting)", km))
            } else if inputs.allSatisfy({ environment[$0.key] != nil }) {
                (nil, "freezing level from the environment (see freezing_level_used)")
            } else {
                Self.estimateFreezingLevel(inputs.map(\.volume))
            }
            try Task.checkCancellation()
            let common = inputs.count > 1 ? CellTracker.commonSweeps(inputs.map(\.volume)) : nil
            let slots = Mutex<[Int: [StormCell]]>([:])
            DispatchQueue.concurrentPerform(iterations: inputs.count) { k in
                guard !flag.isSet else { return }
                var o = CellSegmentation.Options()
                o.threshold = threshold
                o.sweeps = common?[k]
                o.freezingLevel = environment[inputs[k].key]?.height ?? freezing
                o.freezingLevelField = environment[inputs[k].key]?.field
                if o.freezingLevel != nil, let m = minus20[inputs[k].key] {
                    o.minus20Level = m.height
                    o.minus20Field = m.field
                }
                let cells = (try? CellSegmentation(volume: inputs[k].volume, options: o).segment()) ?? []
                slots.withLock { $0[k] = cells }
            }
            try Task.checkCancellation()
            let byIndex = slots.withLock { $0 }
            let frames = inputs.indices.map { byIndex[$0] ?? [] }
            let tracking = CellTracker.track(frames: frames)
            var elevations: [Double] = []
            if let set = common?.first { elevations = set.map { inputs[0].volume.sweeps[$0].elevation }.sorted() }
            return MCPCellRun(radar: radar, site: site, threshold: threshold, freezingLevel: freezing, freezingNote: note,
                              environmentKeys: Set(environment.keys), freezingFromCaller: freezingKm != nil,
                              keys: inputs.map(\.key), times: inputs.map(\.volume.nominalTime), frames: frames, tracking: tracking,
                              commonElevations: elevations)
        }
        if cellRuns.count > 8 { cellRuns.removeAll() }
        cellRuns[signature] = run
        return run
    }

    /// The run's freezing-level note for volume `key`: the precedence lines when the environment gave it.
    func freezingNote(_ run: MCPCellRun, key: String?) -> String {
        guard let key, run.environmentKeys.contains(key) else { return run.freezingNote }
        return model.freezingLevelLines(key).first ?? run.freezingNote
    }

    /// The freezing level used and its cross-checks (environment), one line each; the note otherwise.
    func freezingUsed(_ run: MCPCellRun, key: String?) -> [JSONValue] {
        guard let key, run.environmentKeys.contains(key) else {
            guard run.freezingFromCaller, let h = run.freezingLevel else { return [.string(run.freezingNote)] }
            return [.string(run.freezingNote)] + model.freezingCrossChecks(key, against: h).map { .string($0) }
        }
        return model.freezingLevelLines(key).map { .string($0) }
    }

    /// The −20 °C height the hail indices of volume `key` used, with its source; why there is none otherwise.
    func minus20Note(_ key: String?) -> String {
        guard let m = model.analysis.minus20(key) else {
            return "none: MESH/POSH need the model's or a sounding's -20 C height (call environment)"
        }
        return "-20 C level " + m.candidate.text + (m.field != nil ? "; per column from the model's sloping surface" : "")
    }

    /// The freezing level from the dual-pol melting layer of the volumes (median of confident estimates).
    nonisolated static func estimateFreezingLevel(_ volumes: [RadarVolume]) -> (Double?, String) {
        let picks = stride(from: 0, to: volumes.count, by: max(1, volumes.count / 6)).map { volumes[$0] }
        var heights: [Double] = []
        var reason = ""
        for v in picks {
            let e = FreezingLevel.estimate(volume: v)
            if let h = FreezingLevel.level(user: nil, estimate: e) { heights.append(h) } else if reason.isEmpty { reason = e.reason }
        }
        guard !heights.isEmpty else {
            return (nil, "no freezing level: POH not computed (" + (reason.isEmpty ? "no melting layer found" : reason)
                    + "); pass freezing_level_km from a sounding or model")
        }
        let h = heights.sorted()[heights.count / 2]
        return (h, String(format: "freezing level %.1f km MSL estimated from the melting layer of %d volume(s) (ring average around "
                          + "the radar; convective updraughts lift it locally); pass freezing_level_km to override", h / 1000, heights.count))
    }

    /// What a cell's maximum left out (`PointTargetFilter`), when anything was.
    static func leftOutJSON(_ cell: StormCell?) -> JSONValue? {
        guard let cell, cell.maxLeftOutCount > 0 else { return nil }
        let more = cell.maxLeftOutCount - cell.maxLeftOut.count
        return .array(cell.maxLeftOut.map { .string($0) } + (more > 0 ? [.string("and \(more) more")] : []))
    }

    /// The maximum per elevation (`per_sweep`): the gate, its beam-centre height and value.
    static func sweepMaximaJSON(_ cell: StormCell?) -> JSONValue {
        .array((cell?.sweepMaxima ?? []).map { m in
            ["elevation_deg": .rounded(m.elevation, 1), "gate_m": .rounded(m.gateLength, 0), "dbz": .rounded(m.value, 1),
             "at": m.location.position.json, "height_km_msl": .rounded(m.location.height / 1000, 2)]
        })
    }

    func cellJSON(_ cell: StormCell, run: MCPCellRun, frame: Int, index: Int, perSweep: Bool = false) -> JSONValue {
        let site = LatLon(run.site)
        let r = site.distanceAndAzimuth(to: cell.centroid.position)
        let trackID = run.tracking.trackIDs[safe: frame]?[safe: index]
        let track = trackID.flatMap { id in run.tracking.tracks.first { $0.id == id } }
        var tops: [String: JSONValue] = [:]
        var open: [JSONValue] = []
        for (t, h) in cell.echoTops.sorted(by: { $0.key < $1.key }) {
            tops["\(Int(t))"] = h.isFinite ? .rounded(h / 1000, 1) : .null
            if cell.echoTopsOpen[t] == true, h.isFinite { open.append(.int(Int(t))) }
        }
        var o: [String: JSONValue] = [
            "rank": .int(cell.id), "track_id": trackID.map { .int($0) } ?? .null,
            "max_dbz": .rounded(cell.maxReflectivity, 1), "max_dbz_height_km_msl": .rounded(cell.maxLocation.height / 1000, 1),
            "max_dbz_at": cell.maxLocation.position.json, "centroid": cell.centroid.position.json,
            "range_km": .rounded(r.distance / 1000, 1), "azimuth_deg": .rounded(r.azimuth, 0),
            "echo_tops_km_msl": .object(tops), "vil_kg_m2": .rounded(cell.vil, 1), "vild_g_m3": .rounded(cell.vilDensity, 2),
            "poh": cell.probabilityOfHail.map { .rounded($0, 2) } ?? .null,
            "poh_freezing_level_km_msl": cell.freezingLevel.map { .rounded($0 / 1000, 2) } ?? .null,
            "poh_echo_top_45_km_msl": cell.pohEchoTop.map { .rounded($0 / 1000, 2) } ?? .null,
            "poh_range": cell.pohRange.map { [.rounded($0.lowerBound, 2), .rounded($0.upperBound, 2)] } ?? .null,
            "poh_reliability": .rounded(cell.pohReliability, 2),
            "hhi": .rounded(cell.hhi, 1),
            "hhi_range": cell.hhiRange.map { [.rounded($0.lowerBound, 1), .rounded($0.upperBound, 1)] } ?? .null,
            "thi": .rounded(cell.thi, 1),
            "thi_range": cell.thiRange.map { [.rounded($0.lowerBound, 1), .rounded($0.upperBound, 1)] } ?? .null,
            "hhi_freezing_level_km_msl": cell.hhiFreezingLevel.map { .rounded($0 / 1000, 2) } ?? .null,
            "hail": Self.hailJSON(cell.hail),
            "area_km2": .rounded(cell.footprintArea, 0), "volume_km3": .rounded(cell.volume, 0),
            "height_range_km_msl": [.rounded(cell.heightRange.lowerBound / 1000, 1), .rounded(cell.heightRange.upperBound / 1000, 1)],
        ]
        if !open.isEmpty { o["echo_tops_open"] = .array(open) }
        if let e = cell.openTop45 { o["open_top_45_extrapolated"] = Self.openTopJSON(e) }
        if let l = Self.leftOutJSON(cell) { o["max_dbz_left_out"] = l }
        if cell.maxIsPointTarget { o["max_is_point_target"] = true }
        if perSweep { o["max_dbz_per_sweep"] = Self.sweepMaximaJSON(cell) }
        if let d = cell.dualPolarisation {
            o["dual_pol"] = ["max_zdr_db": .finite(d.maxZDR), "mean_zdr_db": .finite(d.meanZDR), "max_kdp_deg_km": .finite(d.maxKDP),
                             "min_rhohv": .finite(d.minRHOHV)]
        }
        if let track {
            var t: [String: JSONValue] = ["start": Self.iso(track.start), "end": Self.iso(track.end), "volumes": .int(track.points.count)]
            if let m = track.points.first(where: { $0.frame == frame })?.motion ?? track.motion ?? track.points.last(where: { $0.motion != nil })?.motion {
                t["motion"] = ["toward_deg": .rounded(m.heading, 0), "from_deg": .rounded(m.directionFrom, 0), "speed_ms": .rounded(m.speed, 1)]
            }
            if let s = track.splitFrom { t["split_from"] = .int(s) }
            if let m = track.mergedInto { t["merged_into"] = .int(m) }
            o["track"] = .object(t)
        }
        var flags: [String] = []
        if !open.isEmpty { flags.append("echo tops at the highest elevation: the echo may reach higher (tops are lower bounds)") }
        if r.distance < 20_000 { flags.append("near the radar: the cone of silence hides the upper part") }
        if cell.probabilityOfHail == nil { flags.append("POH not computed (no freezing level: call environment, or pass freezing_level_km)") }
        if let h45 = cell.pohEchoTop, let et45 = cell.echoTops[45], et45.isFinite, h45 - et45 > 1000 {
            flags.append(String(format: "POH uses a 45 dBZ top of %.1f km interpolated between tilts, %.1f km above the beam-top echo "
                                + "top: the tilt above still has nearly 45 dBZ", h45 / 1000, (h45 - et45) / 1000))
        }
        if let rel = cell.pohReliability, rel < 0.5, let r = cell.pohRange {
            flags.append(String(format: "POH poorly constrained (reliability %.2f): the tilt spacing and beam width there allow POH %.0f–%.0f %%",
                                rel, r.lowerBound * 100, r.upperBound * 100))
        }
        if let h0 = cell.freezingLevel, cell.probabilityOfHail != nil, FMIHailIndex.applies(siteID: run.site.id),
           let caveat = FMIHailIndex.freezingLevelCaveat(h0) {
            flags.append(caveat)
        }
        if let e = cell.openTop45, let hhi = cell.hhi, e.hhi > hhi + 0.05 {
            flags.append(String(format: "45 dBZ top open in %d column(s) (the highest beam still ≥ 45 dBZ): POH/HHI are lower bounds; "
                                + "FMI's extrapolation at 5 dBZ/km gives POH %.0f %%, HHI %.1f (open_top_45_extrapolated: an estimate)",
                                e.columns, e.poh * 100, e.hhi))
        }
        if let h = cell.hail {
            flags.append(contentsOf: h.sampling.union(h.minus20Sampling).phrases)
        } else if cell.probabilityOfHail != nil {
            flags.append("MESH/POSH not computed: no −20 °C height (call environment)")
        }
        if cell.vil <= 0 { flags.append("VIL 0: no column has two covering sweeps to integrate") }
        if cell.vilDensity.isNaN { flags.append("VIL density null: no column of the cell has an 18 dBZ echo top") }
        flags.append(String(format: "heights are beam centres of %d elevations: the max-Z height moves in steps of one sweep", cell.scanElevations.count))
        o["flags"] = .array(flags.map { .string($0) })
        return .object(o)
    }

    func listCells(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        try await waitForLoad(.all, context: context)
        let radar = try radar(args.string("radar"))
        let threshold = args.double("threshold_dbz") ?? 35
        let run = try await cellRun(radar: radar, threshold: threshold, freezingKm: args.double("freezing_level_km") ?? model.userFreezingLevel.map { $0 / 1000 },
                                    context: context)
        let target = try volume(radar: radar, time: try parseTime(args.string("time"), name: "time"))
        guard let frame = run.keys.firstIndex(of: target.key) else { throw ToolFailure("That volume was not segmented; retry.") }
        var indices = Array(run.frames[frame].indices)
        if let p = args.point() {
            let radius = (args.double("radius_km") ?? 50) * 1000
            indices = indices.filter { p.distanceAndAzimuth(to: run.frames[frame][$0].centroid.position).distance <= radius }
        }
        indices.sort { CellSegmentation.ranksBefore(run.frames[frame][$0], run.frames[frame][$1]) }
        let shown = indices.prefix(args.int("max_cells") ?? 8)
        var cells = shown.map { cellJSON(run.frames[frame][$0], run: run, frame: frame, index: $0, perSweep: args.bool("per_sweep") == true) }
        // New updrafts: echo aloft before the lowest beam anywhere in the cell in the half hour before.
        let ids = shown.compactMap { run.tracking.trackIDs[safe: frame]?[safe: $0] }
        let probes = shown.map { index in
            UpdraftProbe(key: index, time: target.time, centre: run.frames[frame][index].centroid.position,
                         area: run.frames[frame][index].footprintArea)
        }
        let (updrafts, echo) = try await newUpdrafts(run: run, probes: probes)
        for (n, index) in shown.enumerated() {
            guard let all = updrafts[index], let newest = all.last, case .object(var o) = cells[n] else { continue }
            let u = Self.updraftJSON(newest, threshold: echo)
            o["new_updraft"] = u
            o["new_updrafts"] = .array(all.suffix(4).reversed().map { Self.updraftJSON($0, threshold: echo) })
            if case .array(var flags) = o["flags"] ?? .array([]) {
                flags.insert(u["text"] ?? .null, at: 0)
                o["flags"] = .array(flags)
            }
            cells[n] = .object(o)
        }
        var lightningNote: String?
        if args.bool("lightning") ?? true {
            let (byTrack, note) = await cellLightning(run: run, trackIDs: ids, context: context)
            lightningNote = note
            for (n, index) in shown.enumerated() {
                guard let id = run.tracking.trackIDs[safe: frame]?[safe: index], let l = byTrack[id], case .object(var o) = cells[n],
                      let rows = l["per_volume"]?.arrayValue else { continue }
                let now = rows.first { $0["time"] == Self.iso(target.time) }
                o["lightning"] = ["this_volume": now ?? .null, "track_total": l["total"] ?? .null, "track_cg": l["cg"] ?? .null,
                                  "jumps": l["jumps"] ?? .array([]), "attribution": l["attribution"] ?? .null]
                cells[n] = .object(o)
            }
        }
        let result: JSONValue = [
            "radar": radarDescription(target), "time": Self.iso(target.time), "threshold_dbz": .number(threshold),
            "cells_in_volume": .int(run.frames[frame].count), "listed": .int(cells.count),
            "ranking": .string("VIL, " + CellSegmentation.rankingTieBreaks),
            "like_with_like_elevations": .array(run.commonElevations.map { .rounded($0, 2) }),
            "freezing_level": .string(freezingNote(run, key: target.key)),
            "freezing_level_used": .array(freezingUsed(run, key: target.key)),
            "tracked_volumes": .int(run.keys.count), "tracks": .int(run.tracking.tracks.count),
            "cells": .array(cells),
            "heights": .string(Self.cellHeightReferences),
            "max_dbz_rule": .string(PointTargetFilter.rule),
            "new_updraft_rule": .string(Self.newUpdraftRule),
            "hail_rule": .string(Self.hailRule),
            "hhi_rule": .string(Self.hhiRule),
            "minus20_level_used": .string(minus20Note(target.key)),
            "lightning_note": .string(lightningNote),
        ]
        let top = shown.first.map { run.frames[frame][$0] }
        let clutter = shown.count { run.frames[frame][$0].maxIsPointTarget }
        return .data("\(run.frames[frame].count) cell(s) ≥ \(Int(threshold)) dBZ at \(ISOTime.string(target.time))"
                     + (top.map { String(format: "; strongest %.0f dBZ at %.1f km, VIL %.0f kg/m²", $0.maxReflectivity, $0.maxLocation.height / 1000, $0.vil)
                                  + ($0.maxLeftOut.first.map { " (" + $0 + ")" } ?? "") } ?? "")
                     + (clutter > 0 ? "; \(clutter) listed of point targets only (max_is_point_target)" : "")
                     + ".", result)
    }

    func cellTrack(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        try await waitForLoad(.all, context: context)
        let radar = try radar(args.string("radar"))
        let threshold = args.double("threshold_dbz") ?? 35
        let run = try await cellRun(radar: radar, threshold: threshold, freezingKm: args.double("freezing_level_km") ?? model.userFreezingLevel.map { $0 / 1000 },
                                    context: context)
        var trackID = args.int("track_id")
        if trackID == nil {
            guard let p = args.point() else { throw ToolFailure("Give track_id (from list_cells) or lat/lon (with time).") }
            let target = try volume(radar: radar, time: try parseTime(args.string("time"), name: "time"))
            guard let frame = run.keys.firstIndex(of: target.key),
                  let nearest = run.frames[frame].indices.min(by: {
                      p.distanceAndAzimuth(to: run.frames[frame][$0].centroid.position).distance
                          < p.distanceAndAzimuth(to: run.frames[frame][$1].centroid.position).distance }) else {
                throw ToolFailure("No cell ≥ \(Int(threshold)) dBZ at \(ISOTime.string(target.time)).")
            }
            let d = p.distanceAndAzimuth(to: run.frames[frame][nearest].centroid.position).distance
            guard d < 30_000 else { throw ToolFailure(String(format: "The nearest cell is %.0f km away from that point.", d / 1000)) }
            trackID = run.tracking.trackIDs[safe: frame]?[safe: nearest]
        }
        guard let id = trackID, let track = run.tracking.tracks.first(where: { $0.id == id }) else {
            throw ToolFailure("Track \(trackID.map(String.init) ?? "?") does not exist at threshold \(Int(threshold)) dBZ (ids change with the threshold).")
        }
        let site = LatLon(run.site)
        let points: [JSONValue] = track.points.map { p in
            var tops: [String: JSONValue] = [:]
            for (t, h) in p.echoTops.sorted(by: { $0.key < $1.key }) { tops["\(Int(t))"] = h.isFinite ? .rounded(h / 1000, 1) : .null }
            let r = site.distanceAndAzimuth(to: p.centroid.position)
            var o: [String: JSONValue] = [
                "time": Self.iso(p.time), "event": .string(p.event.rawValue),
                "max_dbz": .rounded(p.maxReflectivity, 1), "max_dbz_height_km_msl": .rounded(p.maxLocation.height / 1000, 1),
                "echo_tops_km_msl": .object(tops), "vil_kg_m2": .rounded(p.vil, 1), "vild_g_m3": .rounded(p.vilDensity, 2),
                "poh": p.probabilityOfHail.map { .rounded($0, 2) } ?? .null, "area_km2": .rounded(p.footprintArea, 0),
                "poh_freezing_level_km_msl": run.frames[safe: p.frame]?[safe: p.cellIndex]?.freezingLevel.map { .rounded($0 / 1000, 2) } ?? .null,
                "poh_echo_top_45_km_msl": run.frames[safe: p.frame]?[safe: p.cellIndex]?.pohEchoTop.map { .rounded($0 / 1000, 2) } ?? .null,
                "poh_reliability": .rounded(run.frames[safe: p.frame]?[safe: p.cellIndex]?.pohReliability, 2),
                "hhi": .rounded(run.frames[safe: p.frame]?[safe: p.cellIndex]?.hhi, 1),
                "thi": .rounded(run.frames[safe: p.frame]?[safe: p.cellIndex]?.thi, 1),
                "hhi_range": Self.rangeJSON(run.frames[safe: p.frame]?[safe: p.cellIndex]?.hhiRange),
                "thi_range": Self.rangeJSON(run.frames[safe: p.frame]?[safe: p.cellIndex]?.thiRange),
                "hail": Self.hailJSON(run.frames[safe: p.frame]?[safe: p.cellIndex]?.hail),
                "centroid": p.centroid.position.json, "range_km": .rounded(r.distance / 1000, 1),
            ]
            if let m = p.motion { o["motion"] = ["toward_deg": .rounded(m.heading, 0), "speed_ms": .rounded(m.speed, 1)] }
            if !p.mergedFrom.isEmpty { o["merged_from"] = .array(p.mergedFrom.map { .int($0) }) }
            if let d = p.dualPolarisation { o["max_zdr_db"] = .finite(d.maxZDR); o["max_kdp_deg_km"] = .finite(d.maxKDP) }
            if let e = run.frames[safe: p.frame]?[safe: p.cellIndex]?.openTop45 { o["open_top_45_extrapolated"] = Self.openTopJSON(e) }
            if let l = Self.leftOutJSON(run.frames[safe: p.frame]?[safe: p.cellIndex]) { o["max_dbz_left_out"] = l }
            if run.frames[safe: p.frame]?[safe: p.cellIndex]?.maxIsPointTarget == true { o["max_is_point_target"] = true }
            if args.bool("per_sweep") == true { o["max_dbz_per_sweep"] = Self.sweepMaximaJSON(run.frames[safe: p.frame]?[safe: p.cellIndex]) }
            return .object(o)
        }
        var trends = Self.trends(track)
        // New updrafts along the track (each point's footprint, the half hour before it); one per first-echo time.
        let (found, echo) = try await newUpdrafts(run: run, probes: track.points.enumerated().map { n, p in
            UpdraftProbe(key: n, time: p.time, centre: p.centroid.position, area: p.footprintArea)
        })
        let all = found.values.reduce([UpdraftFinding]()) { Self.merge($0, $1) }
        let updrafts = all.prefix(6).map { Self.updraftJSON($0, threshold: echo) }
        if !all.isEmpty {
            let first = all[0]
            trends.insert("\(all.count) new updraft(s) (echo aloft before the lowest beam) along the track, the first "
                          + (Self.updraftJSON(first, threshold: echo)["text"]?.stringValue ?? "") + ".", at: 0)
        }
        let updraft: JSONValue? = updrafts.isEmpty ? nil : .array(updrafts)
        var lightning: JSONValue = .null
        if args.bool("lightning") ?? true {
            let (byTrack, note) = await cellLightning(run: run, trackIDs: [id], context: context)
            lightning = byTrack[id] ?? (note.map { .string("not available: " + $0) } ?? .null)
            if let jumps = byTrack[id]?["jumps"]?.arrayValue?.compactMap(\.stringValue), !jumps.isEmpty {
                trends.append("Lightning jump (stroke rate rising > 2σ) at " + jumps.map { String($0.dropFirst(11).prefix(5)) + "Z" }
                    .joined(separator: ", ") + ".")
            }
        }
        var result: [String: JSONValue] = [
            "lightning": lightning,
            "new_updrafts": updraft ?? .array([]), "new_updraft_rule": .string(Self.newUpdraftRule),
            "radar": .string(radar), "track_id": .int(id), "threshold_dbz": .number(threshold),
            "start": Self.iso(track.start), "end": Self.iso(track.end), "duration_min": .rounded(track.duration / 60, 0),
            "points": .array(points), "trends": .array(trends.map { .string($0) }),
            "freezing_level": .string(freezingNote(run, key: track.points.last.flatMap { run.keys[safe: $0.frame] })),
            "heights": .string(Self.cellHeightReferences),
            "max_dbz_rule": .string(PointTargetFilter.rule),
            "hail_rule": .string(Self.hailRule),
            "hhi_rule": .string(Self.hhiRule),
            "hhi_persistence": Self.hhiPersistence(track.points.map { p in
                (p.time, run.frames[safe: p.frame]?[safe: p.cellIndex]?.hhi)
            }),
            "thi_persistence": Self.hhiPersistence(track.points.map { p in
                (p.time, run.frames[safe: p.frame]?[safe: p.cellIndex]?.thi)
            }),
            "like_with_like_elevations": .array(run.commonElevations.map { .rounded($0, 2) }),
            "flags": .array([
                "max-Z heights are beam centres: a change of one elevation step is the resolution, not necessarily a trend",
                "a cell whose core is outside the like-with-like elevations is described only by those elevations",
                "tracking links overlapping footprints; splits and mergers can swap identities",
            ].map { .string($0) }),
        ]
        if let m = track.motion ?? track.points.last(where: { $0.motion != nil })?.motion {
            result["motion"] = ["toward_deg": .rounded(m.heading, 0), "from_deg": .rounded(m.directionFrom, 0), "speed_ms": .rounded(m.speed, 1)]
        }
        if let s = track.splitFrom { result["split_from"] = .int(s) }
        if let m = track.mergedInto { result["merged_into"] = .int(m) }
        let clutter = track.points.count { run.frames[safe: $0.frame]?[safe: $0.cellIndex]?.maxIsPointTarget == true }
        return .data("Track \(id): \(track.points.count) volumes \(ISOTime.string(track.start)) – \(ISOTime.string(track.end)). "
                     + (trends.isEmpty ? "No marked trend." : trends.joined(separator: " "))
                     + (clutter > 0 ? " Point targets only in \(clutter) volume(s) (max_is_point_target)." : ""), .object(result))
    }

    /// FMI's hail index (`FMIHailIndex`), once per result.
    static let hhiRule = "hhi: FMI's hail index (Tuovinen et al. 2020, WAF 35, 711-721, Eq. 2) read as POH in per cent, not clipped, "
        + "/ 10, 0-15 (10 ~ H45 - H0 of 5.5 km), from the largest H45 - H0 over the cell; hhi_range: what the beams allow. "
        + "thi: FMI's tuned index from FMI's interpretation guide for THI (internal, supplied by the user): HHI +2 when 0 C "
        + "(hhi_freezing_level_km_msl, MSL) is below 1.2 km, +1 from 1.2 to below 1.7 km, -1 above 3.5 km, added after HHI's 15 cap "
        + "and before its 0 floor (0-17); the 2020 paper prints the opposite sign. A Finnish index: elsewhere only arithmetic. "
        + "hhi_persistence/thi_persistence: the longest run of consecutive volumes (gaps up to 10 min) at or above 8 and 10, "
        + "minutes from the first to the last; FMI asked the public for hail reports at HHI 8-10 for 15 min. A survey "
        + "criterion, not a hail forecast. Finnish radars: a flag when 0 C is >= 3.5 km (POH/HHI overestimated) or <= 1.5 km "
        + "(underestimated). open_top_45_extrapolated: where the highest beam still has >= 45 dBZ, FMI's procedure "
        + "(Saltikoff et al. 2010, JAMC 49, 101-114) extrapolates the 45 dBZ top at 5 dBZ/km above that beam's centre; "
        + "columns = footprint columns with an open top; an estimate (FMI: can overestimate; near the radar, where the highest "
        + "beam is low, it can fall far short), never the measured value."

    /// [low, high] rounded to 0.1, or null.
    static func rangeJSON(_ r: ClosedRange<Double>?) -> JSONValue {
        r.map { [.rounded($0.lowerBound, 1), .rounded($0.upperBound, 1)] } ?? .null
    }

    /// FMI's open-top estimate of a cell (`OpenTop45Estimate`).
    static func openTopJSON(_ e: OpenTop45Estimate) -> JSONValue {
        ["columns": .int(e.columns), "echo_top_45_km_msl": .rounded(e.echoTop45 / 1000, 1), "extrapolated": .bool(e.extrapolated),
         "poh": .rounded(e.poh, 2), "hhi": .rounded(e.hhi, 1), "thi": .rounded(e.thi, 1)]
    }

    /// The longest run of consecutive volumes (gaps up to 10 min) with HHI at or above each of
    /// `FMIHailIndex.persistenceThresholds`.
    static func hhiPersistence(_ samples: [(time: Date, hhi: Double?)]) -> JSONValue {
        var out: [JSONValue] = []
        for t in FMIHailIndex.persistenceThresholds {
            var best: (from: Date, to: Date, n: Int)?
            var current: (from: Date, to: Date, n: Int)?
            for s in samples {
                guard let h = s.hhi, h >= t else { current = nil; continue }
                if let c = current, s.time.timeIntervalSince(c.to) <= 600 { current = (c.from, s.time, c.n + 1) } else { current = (s.time, s.time, 1) }
                if let c = current, c.to.timeIntervalSince(c.from) > (best.map { $0.to.timeIntervalSince($0.from) } ?? -1) { best = c }
            }
            var o: [String: JSONValue] = ["threshold": .number(t), "volumes": .int(best?.n ?? 0),
                                          "longest_minutes": .rounded(best.map { $0.to.timeIntervalSince($0.from) / 60 } ?? 0, 0)]
            if let b = best { o["from"] = Self.iso(b.from); o["to"] = Self.iso(b.to) }
            out.append(.object(o))
        }
        return .array(out)
    }

    /// A cell's hail indices for `list_cells` and `cell_track` (null without them). Ranges: what the beams allow;
    /// a null upper end is unbounded (hail flux in the highest beam).
    static func hailJSON(_ h: CellHailIndices?) -> JSONValue {
        guard let h else { return .null }
        func range(_ r: ClosedRange<Double>?, _ scale: Double, _ digits: Int) -> JSONValue {
            guard let r else { return .null }
            return [.rounded(r.lowerBound / scale, digits), .rounded(r.upperBound / scale, digits)]
        }
        return [
            "mesh_mm": .rounded(h.mesh, 0), "mesh_range_mm": range(h.meshRange, 1, 0),
            "posh": .rounded((h.posh * 10).rounded() / 10, 1), "posh_range": range(h.poshRange, 1, 2),
            "shi_j_m_s": .rounded(h.shi, 0),
            "freezing_level_km_msl": .rounded(h.freezingLevel / 1000, 2), "minus20_level_km_msl": .rounded(h.minus20Level / 1000, 2),
            "dbz_at_minus20c": h.reflectivityAtMinus20.map { $0 == -.infinity ? .string("no echo") : .rounded($0, 1) } ?? .null,
            "echo_top_50_above_minus20c_km": .rounded(h.top50AboveMinus20.map { $0 / 1000 }, 1),
            "echo_top_50_above_minus20c_range_km": range(h.top50AboveMinus20Range, 1000, 1),
        ]
    }

    /// The definitions behind `hailJSON`, once per result.
    static let hailRule = "hail: SHI, MESH (mm) and POSH (rounded to 10 %) of Witt et al. 1998 (WAF 13, 286-303) per column as Stumpf et "
        + "al. 2004 (22nd SLS P7.8), from the 0 and -20 C heights at that column; the column with the largest SHI. dbz_at_minus20c: largest "
        + "over the cell; echo_top_50_above_minus20c_km: highest interpolated 50 dBZ top minus the -20 C height. Ranges: what the tilt "
        + "spacing and beam width allow; null upper end = unbounded. US S-band calibration (POSH over-forecast outside the US Plains); "
        + "not tuned for C band. poh_range/poh_reliability: POH at both ends of the heights the 45 dBZ crossing can have; reliability = 1 - spread."

    /// The echo tops shown (the viewer's echo-top product, the vertical profile's and the cells' tops).
    static let displayedEchoTopReference = "beam top: upper edge of the half-power beam of the highest gate at or above the threshold"
    /// What the cells' heights are measured to.
    static let cellHeightReferences = "echo_tops_km_msl: " + displayedEchoTopReference + "; poh (45 dBZ, the top in poh_echo_top_45_km_msl) and vild_g_m3 (18 dBZ): "
        + ColumnProducts.hailEchoTopReference + "; max_dbz_height_km_msl: beam centre"

    static let newUpdraftRule = "In 3 km columns on a 3 km grid over the cell (its equivalent radius + 3 km, at least 4 km), in the volumes from "
        + "30 min before to 15 min after: the first volume with echo ≥ (cell threshold − 5) dBZ on a sweep whose beam centre is ≥ 2 km above the "
        + "lowest beam's, while the lowest beam is below it and at least 15 dB weaker (else it is the edge of a core already there), after a "
        + "volume without it aloft (at or before the time asked); no neighbouring column 3 km away has 6 dB more on that sweep (else it "
        + "is the overhang of a core beside it); growing: the column's maximum does not fall in the next volume and is 5 dB above the first "
        + "echo's within two. Then the first volume whose lowest beam reaches it. First echoes within 10 min and 8 km are one updraft (not once "
        + "the first reached the lowest beam); at most 3 per cell (the latest), 6 per track."

    /// Plain-language trends of a track: core descent, echo-top and VIL collapse, peak values.
    static func trends(_ track: CellTracker.Track) -> [String] {
        let p = track.points
        guard p.count >= 3 else { return ["Too few volumes for a trend."] }
        var out: [String] = []
        let hhmm = { (d: Date) in ISOTime.string(d) }
        // Core descent: from a volume with a ≥ 50 dBZ core, the max-Z height falls ≥ 1.5 km within 20 min and the next
        // volume stays ≥ 1 km below the start (one jump between scan strategies is not a descent). Non-overlapping
        // episodes, largest first.
        var episodes: [(i: Int, j: Int, drop: Double)] = []
        for i in p.indices where p[i].maxReflectivity >= 50 {
            var best: (j: Int, drop: Double)?
            for j in (i + 1)..<p.count where p[j].time.timeIntervalSince(p[i].time) <= 1200 {
                let drop = p[i].maxLocation.height - p[j].maxLocation.height
                let persists = j + 1 >= p.count || p[i].maxLocation.height - p[j + 1].maxLocation.height >= 1000
                if drop >= 1500, persists, drop > (best?.drop ?? 0) { best = (j, drop) }
            }
            if let best { episodes.append((i, best.j, best.drop)) }
        }
        var chosen: [(i: Int, j: Int, drop: Double)] = []
        for e in episodes.sorted(by: { $0.drop > $1.drop }) where !chosen.contains(where: { e.i <= $0.j && $0.i <= e.j }) {
            chosen.append(e)
        }
        for e in chosen.sorted(by: { $0.i < $1.i }).prefix(3) {
            out.append(String(format: "Core descent %@ – %@: the max-Z core fell from %.1f km (%.0f dBZ) to %.1f km (%.0f dBZ); "
                              + "consistent with a descending precipitation core (hail or downburst risk), at elevation-step resolution.",
                              hhmm(p[e.i].time), hhmm(p[e.j].time), p[e.i].maxLocation.height / 1000, p[e.i].maxReflectivity,
                              p[e.j].maxLocation.height / 1000, p[e.j].maxReflectivity))
        }
        // Echo tops and VIL: from the maximum to the lowest value within the next 45 min.
        func fall(_ value: (CellTracker.Point) -> Double?, minimum: Double, relative: Double?) -> (Int, Int)? {
            let values = p.map { value($0).flatMap { $0.isFinite ? $0 : nil } }
            guard let peak = values.indices.filter({ values[$0] != nil }).max(by: { values[$0]! < values[$1]! }), let top = values[peak] else { return nil }
            let later = values.indices.filter { $0 > peak && p[$0].time.timeIntervalSince(p[peak].time) <= 2700 }
            guard let low = later.min(by: { (values[$0] ?? -1e9) < (values[$1] ?? -1e9) }) else { return nil }
            let bottom = values[low] ?? 0
            guard top - bottom >= minimum, relative.map({ bottom <= top * (1 - $0) }) ?? true else { return nil }
            return (peak, low)
        }
        for t in [50.0, 45.0] {
            if let (a, b) = fall({ $0.echoTops[t] }, minimum: 1500, relative: nil) {
                let steps = (a..<b).count { (p[$0 + 1].echoTops[t] ?? .nan).isFinite && (p[$0].echoTops[t] ?? .nan) > (p[$0 + 1].echoTops[t] ?? .nan) }
                let end = p[b].echoTops[t] ?? .nan
                out.append(String(format: "%.0f dBZ echo top lowered from %.1f km (%@) to %@ (%@), %d of %d steps down: the core is descending or collapsing.",
                                  t, (p[a].echoTops[t] ?? 0) / 1000, hhmm(p[a].time), end.isFinite ? String(format: "%.1f km", end / 1000) : "below the threshold",
                                  hhmm(p[b].time), steps, b - a))
                break
            }
        }
        if let (a, b) = fall({ $0.vil }, minimum: 8, relative: 0.3) {
            out.append(String(format: "VIL fell from %.0f kg/m² (%@) to %.0f kg/m² (%@).", p[a].vil, hhmm(p[a].time), p[b].vil, hhmm(p[b].time)))
        }
        let zs = p.map(\.maxReflectivity)
        if let mx = zs.max(), let i = zs.firstIndex(of: mx) {
            out.append(String(format: "Peak %.0f dBZ at %@ (max-Z height %.1f km); first %.0f dBZ, last %.0f dBZ.", mx, hhmm(p[i].time),
                              p[i].maxLocation.height / 1000, zs[0], zs[zs.count - 1]))
        }
        if let m = p.compactMap(\.probabilityOfHail).max(), m > 0 {
            out.append(String(format: "Max POH %.0f %%.", m * 100))
        }
        return out
    }

    // MARK: find_couplets

    func findCouplets(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let start = try parseTime(args.string("start"), name: "start")
        let end = try parseTime(args.string("end"), name: "end", relativeTo: start)
        // The window and ±15 min around it (the continuity check).
        try await waitForLoad(.range(start?.addingTimeInterval(-900), end?.addingTimeInterval(900)), context: context)
        let radar = try radar(args.string("radar"))
        var list = volumes(of: radar).filter { v in (start.map { v.time >= $0.addingTimeInterval(-150) } ?? true)
            && (end.map { v.time <= $0.addingTimeInterval(150) } ?? true) }
        guard !list.isEmpty else { throw ToolFailure("No volume of \(radar) in that range (loaded: \(timeSpan(volumes(of: radar)))).") }
        // Loaded volumes within ±15 min of the window but outside it: searched near the window's couplets for continuity
        // only (a one-volume window does not make every couplet "isolated").
        let windowKeys = Set(list.map(\.key))
        var neighbours = volumes(of: radar).filter { v in
            !windowKeys.contains(v.key) && list.contains { abs($0.time.timeIntervalSince(v.time)) <= 900 }
        }
        try await waitForAnalysis((list + neighbours).map(\.key), context: context, releasingGate: true)
        list = list.compactMap { v in model.volumes.first { $0.key == v.key } }
        neighbours = neighbours.compactMap { v in model.volumes.first { $0.key == v.key } }
        guard !list.isEmpty else { throw ToolFailure("The volumes of that range were unloaded meanwhile.") }
        let site = LatLon(list[0].volume.site)
        let centre = args.point() ?? site
        // preset "waterspout": the settings of `CoupletPreset.waterspout` where the call gives none.
        let preset = args.string("preset").flatMap(CoupletPreset.init(rawValue:))
        let radius = (args.double("radius_km") ?? (args.point() == nil ? 120 : preset?.radiusKm ?? 25)) * 1000
        let maxElevation = args.double("max_elevation_deg") ?? preset?.maximumElevation ?? 2.5
        let minimumVrot = args.double("min_vrot_ms") ?? preset?.minimumVrot ?? 10
        let minimumDBZ = args.double("min_dbz") ?? preset?.minimumDBZ ?? 20
        let maximumSeparation = (args.double("max_separation_km") ?? preset?.maximumSeparationKm).map { $0 * 1000 }
        let includeBroad = args.bool("broad_shear") ?? false
        let reliabilityOrder = ["low": 0, "moderate": 1, "higher": 2]
        let minimumReliability = reliabilityOrder[args.string("min_reliability") ?? "low"] ?? 0
        var jobs: [(key: String, time: Date, volume: RadarVolume, sweeps: [Int])] = []
        var neighbourJobs: [(key: String, time: Date, volume: RadarVolume, sweeps: [Int])] = []
        for (k, v) in (list + neighbours).enumerated() {
            let sweeps: [Int]
            if let s = args.int("sweep") {
                guard v.volume.sweeps.indices.contains(s) else { throw ToolFailure("Sweep \(s) does not exist.") }
                sweeps = [s]
            } else {
                sweeps = Self.ppiSweeps(v.volume).filter { i in
                    let sw = v.volume.sweeps[i]
                    return sw.elevation <= maxElevation + 0.05 && !(preset != nil && Self.isDualPRF(sw) && sw.rangeStep <= 130)
                        && (sw.moments[.vradh] != nil || sw.moments[.dealiasedVelocity] != nil)
                }
            }
            guard !sweeps.isEmpty else { continue }
            if k < list.count { jobs.append((v.key, v.time, v.volume, sweeps)) } else { neighbourJobs.append((v.key, v.time, v.volume, sweeps)) }
        }
        guard !jobs.isEmpty else { throw ToolFailure("No sweep at or below \(maxElevation)° carries velocity.") }
        // The search reads its circle and up to 20 km around it (`CoupletSearch`) on every sweep.
        let area = Double(jobs.reduce(0) { $0 + $1.sweeps.count }) * .pi * pow(radius / 1000 + 20, 2)
        guard area <= 8_000_000 else {
            throw ToolFailure(String(format: "That search is too large (%.1f million km² of sweeps); give lat/lon with a smaller radius_km, "
                                     + "or a shorter time range.", area / 1e6))
        }
        var found: [MCPCouplet] = []
        var broadFound: [MCPCouplet] = []
        // Couplets of the window's volumes within 6 km outside the circle (the continuity distance): what continuity and
        // shared gates see near its edge, so a couplet's reliability does not depend on the circle either. Tracks read
        // 12 km around it (`CoupletTracker.contextMargin`): the couplets a track may take, and what decides theirs.
        let tracking = args.string("group_by") == "track"
        let margin = tracking ? CoupletTracker.contextMargin : 6000
        var windowAround: [MCPCouplet] = []
        var broadAround: [MCPCouplet] = []
        var motions: [String: (vector: WindVector, title: String)] = [:]
        var droppedWeak = 0
        for (n, job) in jobs.enumerated() {
            try context.checkCancellation()
            await context.progress(Double(n), of: Double(jobs.count), "Searching couplets at \(ISOTime.string(job.time)) (\(n + 1) of \(jobs.count))")
            let (key, time, volume, sweeps) = job
            let analysis = model.analysis.analysis(key)
            let motion = analysis?.motion
            if let motion { motions[key] = (motion, analysis?.motionTitle ?? "") }
            // Clear air and noise: dropped, not flagged (a sweep without reflectivity keeps its couplets, flagged).
            let scan = try await Self.offMain { flag in
                Self.scanCouplets(key: key, time: time, volume: volume, sweeps: sweeps, centre: centre, radius: radius, minimumVrot: minimumVrot,
                                  minimumDBZ: minimumDBZ, maximumSeparation: maximumSeparation, broad: includeBroad, margin: margin,
                                  motion: motion, cancelled: flag)
            }
            droppedWeak += scan.weak
            found += scan.couplets
            broadFound += scan.broad
            windowAround += scan.around
            broadAround += scan.broadAround
        }
        // The neighbours, over the circle and 6 km around it (the continuity distance): the couplets a search over the
        // whole span would see near the ones found.
        var around: [MCPCouplet] = []
        for (n, job) in neighbourJobs.enumerated() where !found.isEmpty {
            try context.checkCancellation()
            await context.progress(Double(jobs.count), of: Double(jobs.count),
                                   "Continuity: volume \(ISOTime.string(job.time)) outside the window (\(n + 1) of \(neighbourJobs.count))")
            let (key, time, volume, sweeps) = job
            let motion = model.analysis.analysis(key)?.motion
            around += try await Self.offMain { flag in
                Self.scanCouplets(key: key, time: time, volume: volume, sweeps: sweeps, centre: centre, radius: radius + margin,
                                  minimumVrot: minimumVrot, minimumDBZ: minimumDBZ, maximumSeparation: maximumSeparation,
                                  motion: motion, cancelled: flag)
            }.couplets
        }
        let loadedTimes = (jobs + neighbourJobs).map { (key: $0.key, time: $0.time) }
        // Continuity of the found couplets, and for tracks of the margin's too (a track may take them).
        let assessed = found + (tracking ? windowAround : [])
        let continuities = assessed.map { c in
            var continuity = Self.continuity(c, among: found + windowAround + around, minimumDBZ: minimumDBZ)
            continuity.otherVolumesLoaded = loadedTimes.count { $0.key != c.key && abs($0.time.timeIntervalSince(c.time)) <= 900 }
            return continuity
        }
        // Only a couplet's own continuity decides its note; the others are the opposite-sense partners.
        let allJets = Self.jetNotes(found + windowAround, continuities: continuities
                                    + Array(repeating: CoupletContinuity(), count: found.count + windowAround.count - continuities.count),
                                    pool: found + windowAround + around, minimumDBZ: minimumDBZ)
        let jets = Array(allJets.prefix(found.count))
        let evaluated = found.indices.map { k in
            (couplet: found[k], assessment: assessCouplet(found[k], continuity: continuities[k], minimumDBZ: minimumDBZ, jet: jets[k]))
        }
        if tracking {
            // The members: the couplets of the sense asked (rotation by default) in the circle and the margin, and broad
            // pairs when asked.
            let trackSense = args.string("sense") ?? "rotation"
            var members: [CoupletTracker.Member] = []
            for (k, c) in assessed.enumerated() where Self.senseMatches(c.measurement, trackSense) {
                let assessment = k < found.count ? evaluated[k].assessment
                    : assessCouplet(c, continuity: continuities[k], minimumDBZ: minimumDBZ, jet: allJets[k])
                members.append(CoupletTracker.Member(couplet: c, inside: k < found.count,
                                                     reliability: reliabilityOrder[assessment.reliability] ?? 0,
                                                     jet: allJets[k]?.capped == true, edge: Self.echoEdgeCap(c) != nil))
            }
            if includeBroad {
                for (k, c) in (broadFound + broadAround).enumerated() where Self.senseMatches(c.measurement, trackSense) {
                    let assessment = assessCouplet(c, continuity: CoupletContinuity(), minimumDBZ: minimumDBZ, jet: nil)
                    members.append(CoupletTracker.Member(couplet: c, inside: k < broadFound.count,
                                                         reliability: reliabilityOrder[assessment.reliability] ?? 0,
                                                         edge: Self.echoEdgeCap(c) != nil))
                }
            }
            let window = jobs.sorted { $0.time < $1.time }
            return coupletTracks(members, keys: window.map(\.key), times: window.map(\.time), radar: radar, site: site, centre: centre,
                                 radius: radius, motions: motions, sense: trackSense, found: found.count, droppedWeak: droppedWeak,
                                 settings: (minimumVrot, minimumDBZ, minimumReliability, args.string("rank_by") ?? "reliability",
                                            args.int("max_results") ?? 10), preset: preset.map { ($0, maxElevation) })
        }
        let isRotation = { (c: MCPCouplet) in Self.isRotational(c.measurement) }
        let trusted = { (e: (couplet: MCPCouplet, assessment: CoupletAssessment)) in e.assessment.reliability != "low" }
        func strongestTrusted(_ ordered: [(couplet: MCPCouplet, assessment: CoupletAssessment)],
                              _ extra: (MCPCouplet) -> Bool = { _ in true })
            -> (e: (couplet: MCPCouplet, assessment: CoupletAssessment), jetOnly: Bool)? {
            Self.strongestTrusted(ordered, reliability: \.assessment.reliability, jet: \.assessment.jetCapped) { extra($0.couplet) }
                .map { ($0.pick, $0.jetOnly) }
        }
        let maxResults = args.int("max_results") ?? 10
        let rankBy = args.string("rank_by") ?? "reliability"
        let groupByTime = (args.string("group_by") ?? "time") == "time"
        let sense = args.string("sense")
        // Filters (min_reliability, sense) first; then the order of rank_by over what is left.
        let eligibleIndices = evaluated.indices.filter { k in
            (reliabilityOrder[evaluated[k].assessment.reliability] ?? 0) >= minimumReliability
                && Self.senseMatches(evaluated[k].couplet.measurement, sense)
        }
        let keys = eligibleIndices.map { k in
            CoupletRankKey(time: evaluated[k].couplet.time, reliability: reliabilityOrder[evaluated[k].assessment.reliability] ?? 0,
                           halfDeltaV: evaluated[k].couplet.measurement.rotationalVelocity, rotational: isRotation(evaluated[k].couplet),
                           shear: evaluated[k].couplet.shear, jet: evaluated[k].assessment.jetCapped)
        }
        let ranking = Self.rankCouplets(keys, by: rankBy)
        var notes: [String] = []
        var picks: [(index: Int, reason: String)]
        // The couplets listed per time step: per_time, or less when lowered to keep the list short.
        var perTimeListed = max(1, args.int("per_time") ?? 1)
        if groupByTime {
            // Every time step's best (and its strongest rotation): weaker couplets of one time are not pushed out of
            // the list by stronger ones at another (the trombi case: 6–7.6 m/s cyclonic couplets at 13:25–13:35
            // below 8–11 m/s ones at 14:xx).
            let asked = args.int("per_time") ?? 1
            var perTime = asked
            picks = Self.pickPerTime(keys, ranking: ranking, perTime: perTime)
            while picks.count > Self.maximumGroupedCouplets, perTime > 1 {
                perTime -= 1
                picks = Self.pickPerTime(keys, ranking: ranking, perTime: perTime)
            }
            if perTime < asked {
                notes.append("per_time lowered to \(perTime) to keep the list within \(Self.maximumGroupedCouplets) couplets; ask a shorter window for more.")
            }
            perTimeListed = max(1, perTime)
            if picks.count > Self.maximumGroupedCouplets {
                notes.append("Only the first \(Self.maximumGroupedCouplets) of \(picks.count) couplets are listed; ask a shorter window (start/end).")
                picks = Array(picks.prefix(Self.maximumGroupedCouplets))
            }
        } else {
            picks = ranking.prefix(maxResults).map { ($0, "top") }
        }
        // Single polarisation: the noise test has reflectivity (and SQI) only.
        let withoutRHOHV = picks.count { pick in
            let c = evaluated[eligibleIndices[pick.index]].couplet
            return c.outboundEcho.rhohv == nil && c.inboundEcho.rhohv == nil
        }
        if withoutRHOHV > 0 {
            notes.append("No RHOHV at the extreme gates of \(withoutRHOHV) listed couplet(s): their noise test uses reflectivity (and SQI where measured) only.")
        }
        let listed: [JSONValue] = picks.map { pick in
            guard case .object(var o) = evaluated[eligibleIndices[pick.index]].assessment.json else { return .null }
            o["listed_as"] = .string(pick.reason)
            return .object(o)
        }
        func brief(_ e: (couplet: MCPCouplet, assessment: CoupletAssessment)) -> JSONValue {
            let m = e.couplet.measurement
            var o: [String: JSONValue] = [
                "time": Self.iso(e.couplet.time), "vrot_ms": Self.isRotational(m) ? .rounded(m.rotationalVelocity, 1) : .null,
                "half_delta_v_ms": .rounded(m.rotationalVelocity, 1), "separation_km": .rounded(m.separation / 1000, 2),
                "shear_per_s": .rounded(e.couplet.shear, 4),
                "sweep": .int(m.sweepIndex), "elevation_deg": .rounded(m.elevation, 1),
                "gate_length_m": .rounded(e.assessment.gateLength, 0), "sense": .string(m.sense.rawValue), "at": e.couplet.midpoint.json,
                "height_km_msl": .rounded(m.beamHeight / 1000, 2), "reliability": .string(e.assessment.reliability)]
            // These entries carry no flags: strongest and strongest_rotation go by Vrot alone and may be such a pair.
            if e.assessment.jetCapped { o["note"] = "likely a single jet, not rotation (see its flags)" }
            return .object(o)
        }
        // Per time: the candidates left after the filters, and the high-Nyquist low sweeps (an empty time is listed too).
        var perTimeJSON: [JSONValue] = []
        for job in jobs {
            let here = eligibleIndices.filter { evaluated[$0].couplet.key == job.key }
            var o: [String: JSONValue] = ["time": Self.iso(job.time), "candidates": .int(here.count)]
            let highNI = Self.highNyquistLowSweeps(job.volume)
            if !highNI.isEmpty { o["high_nyquist_low_sweeps"] = .array(highNI.map { .int($0) }) }
            if !groupByTime {
                // The old compact peak entries (any reliability; rotation only; moderate or higher only).
                let byVrot = here.map { evaluated[$0] }.sorted {
                    $0.couplet.measurement.rotationalVelocity > $1.couplet.measurement.rotationalVelocity
                }
                o["strongest"] = byVrot.first.map(brief) ?? .null
                o["strongest_rotation"] = byVrot.first { isRotation($0.couplet) }.map(brief) ?? .null
                o["strongest_moderate_or_higher"] = strongestTrusted(byVrot).map { pick in
                    guard pick.jetOnly, case .object(var b) = brief(pick.e) else { return brief(pick.e) }
                    b["note"] = "likely a single jet: no unflagged pair of moderate or higher reliability at this time"
                    return .object(b)
                } ?? .null
            }
            perTimeJSON.append(.object(o))
        }
        let highNIVolumes = jobs.filter { !Self.highNyquistLowSweeps($0.volume).isEmpty }
        let rankText = ["reliability": "reliability (higher, moderate, low), then Vrot (ΔV/2 for shear)",
                        "vrot": "Vrot (ΔV/2 for shear) whatever the reliability",
                        "shear": "shear (ΔV/separation) whatever the reliability",
                        "time": "time, then reliability and Vrot"][rankBy] ?? rankBy
        let grouping = groupByTime
            ? "Grouped by time: each time step's best per_time couplet(s) in that order, plus its strongest rotation (listed_as says "
                + "which), in time order; top_overall is the window's ranking. "
            : "The max_results best of the window; peak_per_time gives each time step's strongest. "
        let separationText = maximumSeparation.map { String(format: "at most %.1f km apart", $0 / 1000) }
            ?? "at most max(3 km, 4 beam widths) apart, or up to 8 km with shear ≥ 0.0025 s⁻¹ (mesocyclone scale)"
        let method: String = "Every gate that is a local velocity maximum (minimum) among the gates that may be extremes (a value, ≥ 2 "
            + "similar neighbours, not noise) is paired with the local minimum (maximum) giving the largest ΔV in each sense, "
            + separationText + "; on the dealiased velocity where available; Vrot = (Vout − Vin)/2. A pair is dropped when a "
            + "stronger one of its sense shares a gate with it or lies within 3 km, and when the reflectivity at it (median of the two "
            + "extreme gates and the midpoint; no echo counts as none) is below min_dbz. The pairs whose midpoints lie in the circle "
            + "are listed: the same pairs for any circle that covers them. Wider or weaker pairs are broad shear, not vortex "
            + "candidates (broad_shear lists them). shear_per_s = ΔV/separation. Ranked by " + rankText + ". " + grouping
            + "Continuity: other loaded volumes within ±15 min (also outside start/end) with a couplet of the same sense within 6 km "
            + "(echo present, since weaker ones are dropped), and other sweeps of the same volume, counted separately; moderate or higher needs a supporting one (at "
            + "least half the ΔV/2, extremes not one dual-PRF unfolding step off the median around them, no noise extreme, not on a 125 m dual-PRF sweep). "
            + "Each extreme gate's own dbz, rhohv (or sqi), fold and confidence are given. A gate with no echo or below 5 dBZ, or with "
            + "RHOHV < 0.8 below 35 dBZ (without RHOHV: SQI < 0.5), is noise and never an extreme; a stronger noise gate within 2 km "
            + "of an extreme is named (flag \"noise gate of … left out\", noise_left_out at the gate) and caps the reliability at "
            + "moderate unless both extremes are ≥ 35 dBZ; where DBZH was removed, TH is read. Opposite-sense pairs within 6 km sharing an "
            + "extreme gate (within 2 gates) are likely one jet: both are capped at moderate unless one is clearly stronger (higher "
            + "Vrot, corroborated, and 1.5 times the Vrot or twice the support of the other sense). high_nyquist_check (sweeps with NI < 20 m/s): the same "
            + "volume's nearest higher-NI sweep within 1° at the extreme gates (median over each gate's range extent, moved with the "
            + "storm motion (storm_motion) over dt_s: moved_km), its elevation and start-time difference dt_s, and a verdict: disagrees (more than the "
            + "couplet sweep's NI apart at either extreme: another fold fits better) lowers the reliability one step; smaller differences "
            + "agree; gates moved more than 5 km, no echo at an extreme on that sweep with the other agreeing, or a reference gate more "
            + "than that NI from the median of its 8 neighbours (an outlier on its own sweep), is not comparable. sense: cyclonic/anticyclonic = rotation; "
            + "convergent/divergent = radial shear (not rotation)."
        var result: [String: JSONValue] = [
            "radar": .string(radar), "centre": centre.json, "radius_km": .rounded(radius / 1000, 0),
            "volumes_searched": .int(jobs.count), "continuity_volumes_outside_window": .int(neighbourJobs.count), "min_vrot_ms": .number(minimumVrot), "min_dbz": .number(minimumDBZ),
            "min_reliability": .string(args.string("min_reliability") ?? "low"), "sense": sense.map { .string($0) } ?? .null,
            "rank_by": .string(rankBy), "group_by": .string(groupByTime ? "time" : "none"),
            "max_separation_km": maximumSeparation.map { .rounded($0 / 1000, 2) } ?? "auto",
            "candidates": .int(found.count), "after_filters": .int(eligibleIndices.count), "dropped_below_min_dbz": .int(droppedWeak),
            "by_reliability": ["higher": .int(evaluated.count { $0.assessment.reliability == "higher" }),
                               "moderate": .int(evaluated.count { $0.assessment.reliability == "moderate" }),
                               "low": .int(evaluated.count { $0.assessment.reliability == "low" })],
            "couplets": .array(listed),
            "high_nyquist_low_sweep_volumes": .array(highNIVolumes.map { Self.iso($0.time) }),
            "method": .string(method),
            "caveats": .array([
                "Couplets are candidates, not tornado or mesocyclone detections: check them in images and in time/height continuity.",
                "Vrot from a beam wider than the vortex is underestimated; a 125 m dual-PRF sweep often shows spurious couplets.",
                "Radar sees rotation aloft (beam height given); it cannot confirm a tornado at the ground.",
                "RadarView is decision support, not a warning product.",
            ].map { .string($0) }),
            "notes": .array(notes.map { .string($0) }),
        ]
        if let preset { result["preset"] = preset.settings(radius: radius, maxElevation: maxElevation, minimumVrot: minimumVrot, minimumDBZ: minimumDBZ) }
        let motionUsed = Self.motionsUsed(jobs.map { motions[$0.key] })
        result["storm_motion"] = motionUsed.json
        if includeBroad {
            let wide = broadFound.filter { Self.senseMatches($0.measurement, sense) }.sorted { $0.measurement.deltaV > $1.measurement.deltaV }
            result["broad_shear_pairs"] = .array(wide.prefix(maxResults).map { c in
                guard case .object(var o) = assessCouplet(c, continuity: CoupletContinuity(), minimumDBZ: minimumDBZ, jet: nil).json else { return .null }
                o["vrot_ms"] = .null
                return .object(o)
            })
        }
        if groupByTime {
            result["per_time"] = .array(perTimeJSON)
            result["per_time_listed"] = .int(perTimeListed)
            result["top_overall"] = .array(ranking.prefix(maxResults).map { brief(evaluated[eligibleIndices[$0]]) })
        } else {
            result["peak_per_time"] = .array(perTimeJSON)
        }
        func line(_ label: String, _ e: (couplet: MCPCouplet, assessment: CoupletAssessment)?) -> String {
            guard let e else { return "" }
            let m = e.couplet.measurement
            let what = Self.isRotational(m)
                ? String(format: "Vrot %.1f m/s (ΔV %.1f over %.2f km, shear %.4f s⁻¹, %@)", m.rotationalVelocity, m.deltaV,
                         m.separation / 1000, e.couplet.shear, m.sense.rawValue)
                : String(format: "%@ radial shear, ΔV %.1f m/s over %.2f km (not rotation)", m.sense.rawValue, m.deltaV, m.separation / 1000)
            return String(format: " %@: %@ at %@ on %.1f° %.0f m gates, %.1f km height, reliability %@.", label, what,
                          ISOTime.string(e.couplet.time), m.elevation, e.assessment.gateLength, m.beamHeight / 1000, e.assessment.reliability)
        }
        let eligible = eligibleIndices.map { evaluated[$0] }
        let byVrot = eligible.sorted { $0.couplet.measurement.rotationalVelocity > $1.couplet.measurement.rotationalVelocity }
        let filters = (sense.map { ", sense \($0)" } ?? "") + (minimumReliability > 0 ? ", reliability ≥ \(args.string("min_reliability") ?? "")" : "")
        var summary = found.isEmpty ? "No couplet with Vrot ≥ \(Int(minimumVrot)) m/s and echo ≥ \(Int(minimumDBZ)) dBZ."
            : "\(found.count) couplet candidate(s) with ΔV/2 ≥ \(Int(minimumVrot)) m/s and echo ≥ \(Int(minimumDBZ)) dBZ"
                + (eligible.count == found.count ? "." : "; \(eligible.count) after the filters\(filters).")
                + line("Top (by \(rankBy))", ranking.first.map { evaluated[eligibleIndices[$0]] })
                + { () -> String in
                    let pick = strongestTrusted(byVrot, isRotation)
                    return line("Strongest rotation of moderate/higher reliability", pick?.e)
                        + (pick?.jetOnly == true ? " It is likely a single jet: no unflagged rotation of moderate or higher reliability." : "")
                }()
                + line("Strongest rotation of any reliability", byVrot.first { isRotation($0.couplet) })
        if groupByTime, !found.isEmpty {
            let times = Set(picks.map { keys[$0.index].time }).count
            summary += " Listed by time step: \(listed.count) couplet(s) at \(times) of \(jobs.count) times (each time's best and its "
                + "strongest rotation; group_by \"none\" lists the window's top \(maxResults) instead)."
        }
        if droppedWeak > 0 { summary += " \(droppedWeak) weaker-echo candidate(s) dropped (min_dbz)." }
        let noisy = found.count { !$0.noiseGates(minimumDBZ: minimumDBZ).isEmpty }
        let leftOut = found.count { !$0.noiseLeftOut.isEmpty }
        let contradicted = found.count { $0.highNyquist?.disagrees == true }
        if noisy > 0 { summary += " \(noisy) with a noise extreme gate (low)." }
        if leftOut > 0 { summary += " \(leftOut) with a stronger noise gate left out (named in the flags)." }
        if contradicted > 0 { summary += " \(contradicted) contradicted by the high-Nyquist sweep." }
        let jetCount = jets.count { $0 != nil }
        if jetCount > 0 { summary += " \(jetCount) share an extreme gate with an opposite-sense pair (likely one jet)." }
        if includeBroad { summary += " \(broadFound.count) broad-shear pair(s) beyond the separation limit (broad_shear_pairs)." }
        if let preset { summary += " Preset \(preset.rawValue): " + preset.summary + "." }
        if !highNIVolumes.isEmpty {
            summary += " High-Nyquist low sweep in " + highNIVolumes.map { ISOTime.string($0.time) }.joined(separator: ", ") + "."
        }
        if !found.isEmpty { summary += " " + motionUsed.text }
        if !notes.isEmpty { summary += " " + notes.joined(separator: " ") }
        return .data(summary + " Read the flags before relying on any.", .object(result))
    }

    /// The storm motions a couplet search used, one per volume searched (nil: none): the high-Nyquist cross-check moves
    /// the reference gates with it (moved_km), so a reader always sees which motion shaped the result, and whether it was
    /// set by hand. JSON: each distinct motion with its source and volume count (at most 4, the rest counted); the text
    /// names the motion when there is one.
    nonisolated static func motionsUsed(_ motions: [(vector: WindVector, title: String)?]) -> (json: JSONValue, text: String) {
        var order: [String] = []
        var groups: [String: (vector: WindVector, count: Int)] = [:]
        for m in motions.compactMap({ $0 }) {
            if groups[m.title] == nil { order.append(m.title) }
            groups[m.title, default: (m.vector, 0)].count += 1
        }
        let without = motions.count { $0 == nil }
        let entries: [JSONValue] = order.prefix(4).map { title in
            let g = groups[title]!
            return ["from_deg": .rounded(g.vector.directionFrom, 0), "speed_ms": .rounded(g.vector.speed, 1), "source": .string(title),
                    "volumes": .int(g.count)]
        }
        var json: [String: JSONValue] = ["used_for": "moving the high-Nyquist reference gates over dt_s (moved_km)",
                                         "motions": .array(entries), "volumes_without": .int(without)]
        if order.count > 4 { json["other_motions"] = .int(order.count - 4) }
        let text: String
        switch order.count {
        case 0: text = "No storm motion, so the high-Nyquist reference gates were not moved (moved_km 0)."
        case 1: text = "Storm motion for the high-Nyquist cross-check (moved_km): " + order[0]
            + (without > 0 ? " (\(without) volume(s) without one)." : ".")
        default: text = "Storm motion for the high-Nyquist cross-check (moved_km): each volume's own, \(order.count) different (storm_motion)"
            + (without > 0 ? "; \(without) volume(s) without one." : ".")
        }
        return (.object(json), text)
    }

    /// The couplets of `sweeps` whose midpoints lie within `radius` (m) of `centre` (`CoupletSearch`: the same couplets
    /// whatever the circle that covers them), with echo of at least `minimumDBZ`, each checked against its surroundings,
    /// its gates' echo and the high-Nyquist sweep. `maximumSeparation`: the separation limit (m; nil: automatic);
    /// `broad`: also the pairs beyond it. `cancelled`: once set the scan stops (and returns what it found so far).
    /// `motion`: the storm motion, which moves the extremes to where the high-Nyquist sweep saw them (`highNyquistCheck`).
    nonisolated static func scanCouplets(key: String, time: Date, volume: RadarVolume, sweeps: [Int], centre: LatLon, radius: Double,
                                         minimumVrot: Double, minimumDBZ: Double = -.infinity, maximumSeparation: Double? = nil,
                                         broad: Bool = false, margin: Double = 0, motion: WindVector? = nil,
                                         cancelled: CancellationFlag? = nil) -> CoupletScan {
        let results = Mutex(CoupletScan())
        DispatchQueue.concurrentPerform(iterations: sweeps.count) { k in
            let s = sweeps[k]
            let sweep = volume.sweeps[s]
            var options = CoupletSearch.Options()
            options.minimumDeltaV = 2 * minimumVrot
            options.maximumSeparation = maximumSeparation
            options.includeBroad = broad
            options.noiseMinimumDBZ = minimumDBZ
            options.minimumDBZ = minimumDBZ
            options.margin = margin
            let echo = CoupletCaliper.GateEchoReader(volume: volume, sweepIndex: s, sameElevation: SweepMatching.sameElevationTolerance)
            let found = CoupletSearch.find(volume: volume, sweepIndex: s, centre: centre, radius: radius, options: options, echo: echo) {
                cancelled?.isSet == true
            }
            let noisy = Self.isDualPRF(sweep) && sweep.rangeStep <= 130
            var kept: [MCPCouplet] = [], wide: [MCPCouplet] = [], near: [MCPCouplet] = [], wideNear: [MCPCouplet] = []
            for pair in found.pairs where pair.measurement.rotationalVelocity >= minimumVrot {
                var h = MCPCouplet(key: key, time: time, measurement: pair.measurement, midpoint: pair.midpoint, reflectivity: pair.reflectivity)
                h.limit = pair.limit
                h.broadShear = pair.broad
                h.noisySweep = noisy
                let q = h.measurement.velocityQuantity
                h.outboundCheck = CoupletCaliper.peakCheck(volume: volume, sweepIndex: s, gate: h.measurement.outbound, quantity: q)
                h.inboundCheck = CoupletCaliper.peakCheck(volume: volume, sweepIndex: s, gate: h.measurement.inbound, quantity: q)
                h.outboundEcho = echo.echo(at: h.measurement.outbound)
                h.inboundEcho = echo.echo(at: h.measurement.inbound)
                h.highNyquist = Self.highNyquistCheck(volume: volume, sweepIndex: s, measurement: h.measurement, motion: motion)
                if pair.broad { if pair.inside { wide.append(h) } else { wideNear.append(h) } } else if pair.inside { kept.append(h) } else { near.append(h) }
            }
            results.withLock { $0.couplets += kept; $0.broad += wide; $0.around += near; $0.broadAround += wideNear; $0.weak += found.weak }
        }
        return results.withLock { $0 }
    }

    /// An extreme gate's own reflectivity, RHOHV and SQI: on its sweep, else on a sweep at the same elevation that
    /// carries the quantity (NEXRAD's split cuts: dual-pol on the surveillance cut), at the gate's position. Where DBZH
    /// has no data at the gate (FMI removes echo it judges non-meteorological), TH, the unfiltered reflectivity, is read.
    nonisolated static func gateEcho(volume: RadarVolume, sweepIndex s: Int, gate: CoupletCaliper.GatePick) -> CoupletGateEcho {
        CoupletCaliper.GateEchoReader(volume: volume, sweepIndex: s, sameElevation: SweepMatching.sameElevationTolerance).echo(at: gate)
    }

    /// The cross-check of a couplet on a sweep with NI < 20 m/s against the same volume's nearest-elevation sweep (within
    /// 1°) with NI ≥ 20 m/s: that sweep's velocity at each extreme gate, the median of its gates over the extreme gate's
    /// range extent (four 125 m gates under a 500 m one), the gates moved by `motion` over the sweeps' time difference
    /// (FMI scans them 2–4 min apart: 1–3 km for a storm at 10–15 m/s). Nil when the couplet's sweep has NI ≥ 20 or no
    /// such sweep exists.
    nonisolated static func highNyquistCheck(volume: RadarVolume, sweepIndex s: Int, measurement m: CoupletCaliper.Measurement,
                                             motion: WindVector? = nil) -> CoupletHighNyquistCheck? {
        let sweep = volume.sweeps[s]
        guard let nyquist = sweep.nyquistVelocity, nyquist < 20 else { return nil }
        let candidates = volume.sweeps.indices.filter { i in
            let o = volume.sweeps[i]
            return i != s && !SweepMatching.isBirdbath(o) && (o.nyquistVelocity ?? 0) >= 20 && abs(o.elevation - sweep.elevation) <= 1
                && (o.moments[m.velocityQuantity] != nil || o.moments[.vradh] != nil)
        }
        guard let index = candidates.min(by: { abs(volume.sweeps[$0].elevation - sweep.elevation) < abs(volume.sweeps[$1].elevation - sweep.elevation) }),
              let moment = volume.sweeps[index].moments[m.velocityQuantity] ?? volume.sweeps[index].moments[.vradh] else { return nil }
        let other = volume.sweeps[index]
        let geometry = SweepGeometry(other)
        let site = LatLon(volume.site)
        let dt = other.startTime.flatMap { a in sweep.startTime.map { a.timeIntervalSince($0) } }
        let moved = motion.map { hypot($0.u, $0.v) * (dt ?? 0) } ?? 0
        let heading = motion.map { atan2($0.u, $0.v) * 180 / .pi } ?? 0
        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let v = values.sorted()
            return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
        }
        /// The reference value at the gate, the median of the 8 neighbours of its central gate, and whether it is a lone gate.
        func value(_ gate: CoupletCaliper.GatePick) -> (Double?, Double?, Bool) {
            let at = moved != 0 ? gate.position.destination(azimuth: moved > 0 ? heading : heading + 180, distance: abs(moved)) : gate.position
            let polar = site.distanceAndAzimuth(to: at)
            guard let ray = geometry.ray(azimuth: polar.azimuth), ray < moment.plane.rays,
                  let slant = BeamGeometry.standard.slantRange(groundDistance: polar.distance, elevation: other.elevation) else { return (nil, nil, false) }
            let half = max(sweep.rangeStep, other.rangeStep) / 2
            let first = max(0, Int(((slant - half) - other.rangeStart) / other.rangeStep))
            let last = min(moment.plane.bins - 1, Int(((slant + half) - other.rangeStart) / other.rangeStep))
            guard first <= last else { return (nil, nil, false) }
            let reference = median((first...last).filter { abs(geometry.rangeCenter(bin: $0) - slant) <= half }
                .compactMap { moment.encoding.value(moment.plane[ray, $0]) })
            guard let centre = geometry.bin(slantRange: slant) else { return (reference, nil, false) }
            var around: [Double] = []
            for d in -1...1 {
                guard let r = geometry.neighbourRay(ray, d) else { continue }
                for db in -1...1 where !(d == 0 && db == 0) {
                    let b = centre + db
                    guard b >= 0, b < moment.plane.bins, let w = moment.encoding.value(moment.plane[r, b]) else { continue }
                    around.append(w)
                }
            }
            return (reference, around.count >= 3 ? median(around) : nil, reference != nil && around.count < 3)
        }
        let (outbound, outboundAround, outboundIsolated) = value(m.outbound), (inbound, inboundAround, inboundIsolated) = value(m.inbound)
        return CoupletHighNyquistCheck(sweepIndex: index, elevation: other.elevation, elevationDifference: other.elevation - sweep.elevation,
                                       timeDifference: dt, outbound: outbound, inbound: inbound,
                                       outboundDifference: outbound.map { $0 - m.outbound.velocity },
                                       inboundDifference: inbound.map { $0 - m.inbound.velocity }, moved: abs(moved), nyquist: nyquist,
                                       outboundAround: outboundAround, inboundAround: inboundAround, outboundIsolated: outboundIsolated,
                                       inboundIsolated: inboundIsolated, noisyReference: Self.isDualPRF(other) && other.rangeStep <= 130)
    }

    struct CoupletAssessment {
        var json: JSONValue
        var reliability: String
        var gateLength: Double
        /// Likely one jet, capped (`CoupletJetNote.capped`).
        var jetCapped = false
    }

    /// The couplet as JSON with its reliability flags: "low" for POOR dealiasing or a low-confidence gate, 125 m dual-PRF noise,
    /// weak echo, isolated detections, or no supporting couplet (`CoupletContinuity`) — on a dual-PRF sweep an extreme
    /// one unfolding step off its surroundings needs that support most; "moderate" when other caveats apply; "higher"
    /// otherwise.
    func assessCouplet(_ c: MCPCouplet, continuity: CoupletContinuity, minimumDBZ: Double, jet: CoupletJetNote? = nil) -> CoupletAssessment {
        let m = c.measurement
        guard let loaded = model.volumes.first(where: { $0.key == c.key }), loaded.volume.sweeps.indices.contains(m.sweepIndex) else {
            return CoupletAssessment(json: .null, reliability: "low", gateLength: 0)
        }
        let sweep = loaded.volume.sweeps[m.sweepIndex]
        var flags = sweepFlags(loaded, sweepIndex: m.sweepIndex, groundRange: m.groundRange, velocity: true)
        if m.separation < 2 * m.beamWidthAcross {
            flags.append(String(format: "under-sampled: separation %.1f km < 2 beam widths (%.1f km): Vrot is underestimated and the core unresolved",
                                m.separation / 1000, 2 * m.beamWidthAcross / 1000))
        }
        if m.velocityQuantity != .dealiasedVelocity, (sweep.nyquistVelocity ?? 99) < 25 {
            flags.append("raw velocity (not dealiased) with NI < 25 m/s: aliasing may corrupt ΔV")
        }
        if continuity.volumes == 0, continuity.otherVolumesLoaded == 0 {
            flags.append("continuity not checked: no other volume of this radar is loaded within ±15 min (not counted against reliability)")
        } else if continuity.volumes == 0 {
            flags.append("isolated: no couplet of the same sense within 6 km in another volume (±15 min)"
                         + (continuity.sweeps > 0 ? "; seen on \(continuity.sweeps) other sweep(s) of this volume only" : ""))
        } else if continuity.supporting == 0 {
            flags.append(String(format: "uncorroborated: the couplets of the same sense within 6 km (other sweeps, ±15 min) are all "
                                + "below half its ΔV/2 (%.1f m/s) or suspect", m.rotationalVelocity / 2))
        }
        for (name, check) in [("outbound", c.outboundCheck), ("inbound", c.inboundCheck)] {
            guard let check, let step = check.dualPRFStep else { continue }
            flags.append(String(format: "the %@ extreme may be a dual-PRF unfolding error: %+.1f m/s is %+.1f from the median around it "
                                + "(%+.1f), one unfolding step (%+.1f)", name, check.background + check.deviation, check.deviation,
                                check.background, step)
                         + (continuity.supporting > 0 ? "; corroborated by \(continuity.supporting) other sweep(s)/volume(s)" : ""))
        }
        for gate in c.noiseGates(minimumDBZ: minimumDBZ) {
            flags.append("noise at the \(gate.name) extreme (\(gate.reason)): its velocity is not a wind measurement")
        }
        // Stronger gates left out as noise beside an extreme: the pair is at the edge of echo, where the velocities next to the
        // removed gate are the least trustworthy, so moderate at most, unless both extremes are well inside echo (≥ 35 dBZ,
        // the strong-echo rule: a tornado's debris).
        var informational: Set<String> = []
        flags += c.noiseLeftOut
        if let cap = Self.echoEdgeCap(c) {
            flags.append(cap)
        } else {
            informational.formUnion(c.noiseLeftOut)
        }
        // Opposite-sense pairs on one extreme: likely a single jet.
        if let jet {
            flags.append(jet.text)
            if !jet.capped { informational.insert(jet.text) }
        }
        if c.broadShear {
            let compact = CoupletSearch.compactLimit(beamWidthAcross: m.beamWidthAcross)
            flags.append(String(format: "broad shear: %.1f km apart, beyond max(3 km, 4 beam widths) = %.1f km here with shear %.4f s⁻¹ "
                                + "(below 0.0025, or beyond max_separation_km): storm-scale shear, not a vortex candidate",
                                m.separation / 1000, compact / 1000, c.shear))
        }
        // The higher-Nyquist sweep of the volume at the extremes: lowers the reliability one step when it disagrees.
        let highNyquistText = c.highNyquist.flatMap { h -> String? in
            guard h.disagrees else { return nil }
            func v(_ x: Double?) -> String { x.map { String(format: "%+.1f", $0) } ?? "none" }
            return String(format: "the %.1f° high-Nyquist sweep (%@%@) reads %@/%@ m/s at the extremes, not %+.1f/%+.1f (more than "
                          + "NI %.1f apart): a folding or noise artefact, or the couplet changed between the sweeps", h.elevation,
                          h.timeDifference.map { String(format: "%+.0f s", $0) } ?? "time unknown",
                          h.moved > 0 ? String(format: ", moved %.1f km with the storm", h.moved / 1000) : "",
                          v(h.outbound), v(h.inbound), m.outbound.velocity, m.inbound.velocity, h.limit)
                + (h.outlierText.map { "; " + $0 + ": that extreme is not compared" } ?? "")
        }
        let rotational = Self.isRotational(m) && !c.broadShear
        if !Self.isRotational(m) {
            flags.append("radially oriented (\(m.sense.rawValue)): radial shear, not rotation; Vrot does not apply")
        }
        // The dealiaser's view of the two extreme gates (fold number, confidence), as the caliper shows it.
        let gates = Self.gateChecks(m, sweep: sweep)
        let low = [gates.outbound.confidence, gates.inbound.confidence].compactMap { $0 }.filter { $0 < 50 }
        if !low.isEmpty {
            flags.append("an extreme gate has low dealiasing confidence (" + low.map { String(format: "%.0f %%", $0) }.joined(separator: ", ")
                         + "): it may be off by 2×NI")
        }
        var dbz: JSONValue = .null
        if let lut = loaded.gpu.sweeps[safe: m.sweepIndex]?.lut,
           let s = PolarSampler.sample(volume: loaded.volume, sweepIndex: m.sweepIndex, lut: lut, at: c.midpoint.geoPoint),
           let z = s.values.first(where: { $0.quantity == .dbzh || $0.quantity.name == "TH" }) {
            dbz = z.state == .value ? .finite(z.value) : .string(Self.gateWord(z.state))
        }
        let echo = Self.coupletEchoFlag(reflectivity: c.reflectivity, minimumDBZ: minimumDBZ)
        if let echo { flags.append(echo.text) }
        func gateJSON(_ g: CaliperGateCheck, _ check: CoupletCaliper.PeakCheck?, _ echo: CoupletGateEcho,
                      _ noise: CoupletCaliper.NoiseGate?) -> JSONValue {
            var o: [String: JSONValue] = ["fold": g.fold.map { .int($0) } ?? .null, "confidence_pct": g.confidence.map { .rounded($0, 0) } ?? .null]
            if let z = echo.dbz { o["dbz"] = z.isFinite ? .rounded(z, 1) : "no echo" }
            if let r = echo.rhohv { o["rhohv"] = .rounded(r, 2) } else if let q = echo.sqi { o["sqi"] = .rounded(q, 2) }
            if let check {
                o["median_around_ms"] = .rounded(check.background, 1)
                if let step = check.dualPRFStep { o["dual_prf_step_ms"] = .rounded(step, 1) }
            }
            if let noise {
                o["noise_left_out"] = ["velocity_ms": .rounded(noise.gate.velocity, 1), "at": noise.gate.position.json, "why": .string(noise.reason)]
            }
            return .object(o)
        }
        let grade = model.analysis.analysis(c.key)?.dealias[m.sweepIndex]
        let stacked = Self.stackedCaps(jetCapped: jet?.capped == true, echo: echo)
        if let stacked { flags.append(stacked) }
        var level = Self.coupletReliabilityLevel(flags: flags, informational: informational, severeEcho: echo?.severe == true || stacked != nil)
        if let highNyquistText {
            flags.append(highNyquistText)
            level = max(0, level - 1)
        }
        let reliability = ["low", "moderate", "higher"][level]
        let json: JSONValue = [
            "time": Self.iso(c.time), "sweep": .int(m.sweepIndex), "elevation_deg": .rounded(m.elevation, 2),
            "vrot_ms": rotational ? .rounded(m.rotationalVelocity, 1) : .null, "delta_v_ms": .rounded(m.deltaV, 1),
            "half_delta_v_ms": .rounded(m.rotationalVelocity, 1),
            "outbound_ms": .rounded(m.outbound.velocity, 1), "inbound_ms": .rounded(m.inbound.velocity, 1),
            "separation_km": .rounded(m.separation / 1000, 2), "shear_per_s": .rounded(c.shear, 4),
            "separation_limit_km": .rounded(c.limit / 1000, 1),
            "sense": .string(m.sense.rawValue), "rotation": .bool(rotational),
            "outbound_gate": gateJSON(gates.outbound, c.outboundCheck, c.outboundEcho, m.outboundNoise),
            "inbound_gate": gateJSON(gates.inbound, c.inboundCheck, c.inboundEcho, m.inboundNoise),
            "high_nyquist_check": c.highNyquist.map { h in
                ["sweep": .int(h.sweepIndex), "elevation_deg": .rounded(h.elevation, 1), "dt_s": h.timeDifference.map { .rounded($0, 0) } ?? .null,
                 "outbound_ms": h.outbound.map { .rounded($0, 1) } ?? .null, "inbound_ms": h.inbound.map { .rounded($0, 1) } ?? .null,
                 "outbound_around_ms": h.outboundAround.map { .rounded($0, 1) } ?? .null,
                 "inbound_around_ms": h.inboundAround.map { .rounded($0, 1) } ?? .null,
                 "moved_km": .rounded(h.moved / 1000, 1), "verdict": .string(h.verdict)]
            } ?? .null,
            "dealiasing_grade": grade.map { .string($0.grade.title.lowercased()) } ?? .null,
            "gate_to_gate": .bool(m.gateToGate),
            "at": c.midpoint.json, "range_km": .rounded(m.groundRange / 1000, 1),
            "beam_height_km_msl": .rounded(m.beamHeight / 1000, 2), "beam_width_km": .rounded(m.beamWidthAcross / 1000, 2),
            "gate_length_m": .rounded(sweep.rangeStep, 0), "nyquist_ms": .finite(sweep.nyquistVelocity),
            "velocity_quantity": .string(m.velocityQuantity.name), "reflectivity_dbz": dbz,
            "reflectivity_median_dbz": c.reflectivity.map { $0.isFinite ? .rounded($0, 1) : "no echo" } ?? .null,
            "other_volumes_with_couplet": .int(continuity.volumes), "other_sweeps_with_couplet": .int(continuity.sweeps),
            "other_volumes_loaded_15min": continuity.otherVolumesLoaded.map { .int($0) } ?? .null,
            "supporting_couplets": .int(continuity.supporting),
            "high_nyquist_sweep": .bool((sweep.nyquistVelocity ?? 0) >= 20),
            "reliability": .string(reliability), "flags": .array(flags.map { .string($0) }),
        ]
        return CoupletAssessment(json: json, reliability: reliability, gateLength: sweep.rangeStep, jetCapped: jet?.capped == true)
    }

    /// The longest list `find_couplets` gives when grouping by time (36 volumes of one radar, each with its best and
    /// its strongest rotation).
    static let maximumGroupedCouplets = 72

    /// Whether `m` has the sense asked for: cyclonic, anticyclonic, rotation (either), convergent, divergent,
    /// radial_shear (either); nil asks for any.
    nonisolated static func senseMatches(_ m: CoupletCaliper.Measurement, _ sense: String?) -> Bool {
        guard let sense else { return true }
        switch sense {
        case "rotation": return isRotational(m)
        case "radial_shear": return !isRotational(m)
        default: return m.sense.rawValue == sense
        }
    }

    /// Indices of `keys` in the order of `rank_by`: reliability (higher first, then ΔV/2, rotation before shear of
    /// the same strength), vrot (ΔV/2, then reliability) or time (earliest first, then as reliability). Ties keep
    /// the input order.
    nonisolated static func rankCouplets(_ keys: [CoupletRankKey], by rank: String) -> [Int] {
        func byReliability(_ a: CoupletRankKey, _ b: CoupletRankKey) -> Bool? {
            if a.reliability != b.reliability { return a.reliability > b.reliability }
            // A likely jet is never the best of moderate or higher reliability while an unflagged pair is.
            if a.reliability >= 1, a.jet != b.jet { return !a.jet }
            if a.halfDeltaV != b.halfDeltaV { return a.halfDeltaV > b.halfDeltaV }
            if a.rotational != b.rotational { return a.rotational }
            return nil
        }
        func before(_ a: CoupletRankKey, _ b: CoupletRankKey) -> Bool? {
            switch rank {
            case "vrot":
                if a.halfDeltaV != b.halfDeltaV { return a.halfDeltaV > b.halfDeltaV }
                return byReliability(a, b)
            case "shear":
                if a.shear != b.shear { return a.shear > b.shear }
                return byReliability(a, b)
            case "time":
                if a.time != b.time { return a.time < b.time }
                return byReliability(a, b)
            default:
                return byReliability(a, b)
            }
        }
        return keys.indices.sorted { i, j in before(keys[i], keys[j]) ?? (i < j) }
    }

    /// Grouping by time: for each time step (in time order) its first `perTime` couplets of `ranking`, then its
    /// strongest rotation (largest Vrot, any reliability) when that is not among them. Indices into `keys` with
    /// why each is listed.
    nonisolated static func pickPerTime(_ keys: [CoupletRankKey], ranking: [Int], perTime: Int) -> [(index: Int, reason: String)] {
        var out: [(index: Int, reason: String)] = []
        for time in Set(keys.map(\.time)).sorted() {
            let here = ranking.filter { keys[$0].time == time }
            let best = Array(here.prefix(max(1, perTime)))
            out += best.map { ($0, "best at this time") }
            var rotation: Int?
            for k in here where keys[k].rotational && keys[k].halfDeltaV > (rotation.map { keys[$0].halfDeltaV } ?? -.infinity) {
                rotation = k
            }
            if let rotation, !best.contains(rotation) { out.append((rotation, "strongest rotation at this time")) }
        }
        return out
    }

    /// The cap on a couplet from which a stronger noise gate beside an extreme was left out: it is at the edge of echo,
    /// where the velocities next to the removed gate are the least trustworthy (moderate at most). Nil when none was
    /// left out, or when both extremes are well inside echo (≥ 35 dBZ, the strong-echo rule: a tornado's debris).
    nonisolated static func echoEdgeCap(_ c: MCPCouplet) -> String? {
        guard !c.noiseLeftOut.isEmpty else { return nil }
        let inside = [c.outboundEcho.dbz, c.inboundEcho.dbz].allSatisfy { ($0 ?? -.infinity) >= CoupletGateEcho.strongEchoDBZ }
        return inside ? nil : "extreme at the echo edge, a stronger noise gate beside it was left out: reliability at most moderate"
    }

    /// The flag on the echo at a couplet (`MCPCouplet.reflectivity`: the median of the extreme gates and the midpoint,
    /// what min_dbz drops on), and whether it makes the couplet low. Weak echo asked for (min_dbz below 20, as the
    /// waterspout preset's 5; both extremes passed the per-gate noise test) caps it at moderate; weak echo not asked for
    /// makes it low. Nil: echo of 20 dBZ or more.
    nonisolated static func coupletEchoFlag(reflectivity r: Double?, minimumDBZ: Double) -> (text: String, severe: Bool, capped: Bool)? {
        if let r, r.isFinite, r < 20, minimumDBZ < 20, r >= minimumDBZ {
            return (String(format: "weak echo at the couplet (%.0f dBZ < 20 dBZ, kept by min_dbz %.0f): reliability at most moderate",
                           r, minimumDBZ), false, true)
        } else if let r, r < max(minimumDBZ, 20) {
            return (r.isFinite ? String(format: "weak echo at the couplet (%.0f dBZ < 20 dBZ): likely noise or clear air", r)
                               : "weak or no echo at the couplet: likely noise or clear air", true, false)
        } else if r == nil {
            return ("no reflectivity on this sweep: echo at the couplet not checked", false, false)
        }
        return nil
    }

    /// The first of `ordered` (strongest first) of moderate or higher reliability meeting `extra`: an unflagged one
    /// before any likely jet (`jet`), so a likely jet is picked only when no unflagged pair qualifies (`jetOnly`).
    nonisolated static func strongestTrusted<T>(_ ordered: [T], reliability: (T) -> String, jet: (T) -> Bool,
                                                where extra: (T) -> Bool = { _ in true }) -> (pick: T, jetOnly: Bool)? {
        if let e = ordered.first(where: { reliability($0) != "low" && extra($0) && !jet($0) }) { return (e, false) }
        return ordered.first { reliability($0) != "low" && extra($0) }.map { ($0, true) }
    }

    /// Two independent caps stack once: a pair that is likely one jet and in weak echo kept by min_dbz is low (each
    /// alone is "at most moderate"). The flag naming both, nil when they do not meet.
    nonisolated static func stackedCaps(jetCapped: Bool, echo: (text: String, severe: Bool, capped: Bool)?) -> String? {
        guard jetCapped, echo?.capped == true else { return nil }
        return "two caps at once, likely a single jet and weak echo kept by min_dbz: reliability low"
    }

    /// A couplet's reliability before the high-Nyquist check: 0 low (a severe flag, or `severeEcho`), 2 higher (no flag
    /// but informational ones and an unchecked continuity), else 1 moderate. The weak echo kept by min_dbz is not severe:
    /// it starts "weak" like the noise one, and a prefix test once made every waterspout-preset couplet low.
    nonisolated static func coupletReliabilityLevel(flags: [String], informational: Set<String>, severeEcho: Bool) -> Int {
        let severe = severeEcho || flags.contains {
            $0.hasPrefix("dealiasing grade POOR") || $0.hasPrefix("an extreme gate has low") || $0.hasPrefix("125 m")
                || $0.hasPrefix("isolated") || $0.hasPrefix("uncorroborated") || $0.hasPrefix("velocity not")
                || $0.hasPrefix("noise at") || $0.hasPrefix("broad shear")
        }
        if severe { return 0 }
        return flags.allSatisfy { $0.hasPrefix("continuity not checked") || informational.contains($0) } ? 2 : 1
    }

    /// Couplets on one sweep of one volume whose extreme gate of one role (outbound or inbound) lies within 2 gates of an
    /// opposite-sense pair's (cyclonic/anticyclonic, convergent/divergent) with its midpoint within 6 km: one velocity
    /// maximum (a jet) read as rotation both ways (Utö, 18 Jul 2017 10:00, 2.0°: one −9.4 m/s gate the inbound extreme of
    /// a 6.6 m/s cyclonic and a 5.9 m/s anticyclonic pair). Both are capped at moderate unless one is clearly stronger:
    /// a higher Vrot, a supporting couplet (`continuities`), and either at least 1.5 times the other's Vrot or at least
    /// twice the support the other's sense has around it (`continuity(sense:vrot:…)` over `pool`: Moore, 20 May 2013
    /// 20:12, 0.5°: the tornado's Vrot 41.9 m/s with 8 supporting couplets against an anticyclonic 31.4 with 2 keeps its
    /// reliability). Everything it reads lies within 6 km of the couplet, so any circle covering the couplet (scanned with
    /// a 6 km margin) gives the same note.
    nonisolated static func jetNotes(_ found: [MCPCouplet], continuities: [CoupletContinuity], pool: [MCPCouplet] = [],
                                     minimumDBZ: Double = 20) -> [CoupletJetNote?] {
        func opposite(_ a: CoupletCaliper.Sense, _ b: CoupletCaliper.Sense) -> Bool {
            switch (a, b) {
            case (.cyclonic, .anticyclonic), (.anticyclonic, .cyclonic), (.convergent, .divergent), (.divergent, .convergent): return true
            default: return false
            }
        }
        /// Within 2 gates in range and in azimuth (rays across north: a large index difference, a small angle).
        func near(_ a: CoupletCaliper.GatePick, _ b: CoupletCaliper.GatePick) -> Bool {
            let rays = abs(a.ray - b.ray)
            return abs(a.bin - b.bin) <= 2 && (rays <= 2 || (rays > 100 && min(abs(a.azimuth - b.azimuth), 360 - abs(a.azimuth - b.azimuth)) < 3))
        }
        var notes = [CoupletJetNote?](repeating: nil, count: found.count)
        for i in found.indices {
            for j in found.indices where j != i {
                let a = found[i], b = found[j]
                guard a.key == b.key, a.measurement.sweepIndex == b.measurement.sweepIndex,
                      opposite(a.measurement.sense, b.measurement.sense),
                      a.midpoint.distanceAndAzimuth(to: b.midpoint).distance <= 6000 else { continue }
                let role: String
                if near(a.measurement.inbound, b.measurement.inbound) { role = "inbound" }
                else if near(a.measurement.outbound, b.measurement.outbound) { role = "outbound" }
                else { continue }
                let va = a.measurement.rotationalVelocity, vb = b.measurement.rotationalVelocity
                let own = continuities[i].supporting
                let other = continuity(sense: b.measurement.sense, vrot: vb, key: a.key, sweepIndex: a.measurement.sweepIndex,
                                       time: a.time, at: a.midpoint, among: pool, minimumDBZ: minimumDBZ).supporting
                let muchStronger = va > vb && own > 0 && va >= 1.5 * vb
                let betterCorroborated = va > vb && own > 0 && own >= 2 * max(1, other)
                let clearlyStronger = muchStronger || betterCorroborated
                func couplets(_ n: Int) -> String { n == 1 ? "1 supporting couplet" : "\(n) supporting couplets" }
                let text = String(format: "shares its %@ extreme with %@ %@ pair (ΔV/2 %.1f m/s)",
                                  role, b.measurement.sense == .anticyclonic ? "an" : "a", b.measurement.sense.rawValue, vb)
                    + (muchStronger ? "; this one is at least 1.5 times as strong and corroborated: not taken for a jet"
                       : betterCorroborated
                       ? "; this one is stronger and better corroborated (\(couplets(own)); \(other) for the \(b.measurement.sense.rawValue) "
                         + "sense here): not taken for a jet"
                       : ": likely a single jet, not rotation; reliability at most moderate")
                // The note that caps, if any, wins.
                if notes[i] == nil || (notes[i]?.capped == false && !clearlyStronger) {
                    notes[i] = CoupletJetNote(text: text, capped: !clearlyStronger)
                }
            }
        }
        return notes
    }

    /// Continuity of a couplet: other volumes (±15 min) with a couplet of the same sense within 6 km, and other sweeps
    /// of the same volume with one; and of those, the ones that support it (`CoupletContinuity`): not a suspected
    /// dual-PRF error and no noise extreme gate (`MCPCouplet.noiseGates`). `among` holds only couplets with echo
    /// (weaker ones are dropped before).
    nonisolated static func continuity(_ c: MCPCouplet, among found: [MCPCouplet], minimumDBZ: Double = 20) -> CoupletContinuity {
        continuity(sense: c.measurement.sense, vrot: c.measurement.rotationalVelocity, key: c.key,
                   sweepIndex: c.measurement.sweepIndex, time: c.time, at: c.midpoint, among: found, minimumDBZ: minimumDBZ)
    }

    /// `continuity(_:among:)` for a couplet of `sense` and `vrot` on sweep `sweepIndex` of volume `key` at `at`.
    nonisolated static func continuity(sense: CoupletCaliper.Sense, vrot: Double, key: String, sweepIndex: Int, time: Date,
                                       at point: LatLon, among found: [MCPCouplet], minimumDBZ: Double = 20) -> CoupletContinuity {
        var volumes = Set<String>(), sweeps = Set<Int>()
        var supportingVolumes = Set<String>(), supportingSweeps = Set<Int>()
        for o in found where o.measurement.sense == sense
            && abs(o.time.timeIntervalSince(time)) <= 900 && o.midpoint.distanceAndAzimuth(to: point).distance <= 6000 {
            let supports = o.measurement.rotationalVelocity >= 0.5 * vrot && !o.dualPRFSuspect
                && !o.noisySweep && o.noiseGates(minimumDBZ: minimumDBZ).isEmpty
            if o.key != key {
                volumes.insert(o.key)
                if supports { supportingVolumes.insert(o.key) }
            } else if o.measurement.sweepIndex != sweepIndex {
                sweeps.insert(o.measurement.sweepIndex)
                if supports { supportingSweeps.insert(o.measurement.sweepIndex) }
            }
        }
        return CoupletContinuity(volumes: volumes.count, sweeps: sweeps.count, supportingVolumes: supportingVolumes.count,
                                 supportingSweeps: supportingSweeps.count)
    }

    /// Rotation only for cyclonic/anticyclonic shear (`CaliperResult.isRotational`); radial shear is not rotation.
    nonisolated static func isRotational(_ m: CoupletCaliper.Measurement) -> Bool {
        CaliperResult(request: CaliperRequest(volumeKey: "", sweepIndex: m.sweepIndex, from: m.outbound.position),
                      measurement: m, warnings: []).isRotational
    }

    /// Fold number and dealiasing confidence at the extreme gates (`AnalysisStore.measure`'s check), for a
    /// dealiased or storm-relative velocity; empty for raw velocity.
    nonisolated static func gateChecks(_ m: CoupletCaliper.Measurement, sweep: Sweep) -> (outbound: CaliperGateCheck, inbound: CaliperGateCheck) {
        guard m.velocityQuantity != .vradh else { return (CaliperGateCheck(), CaliperGateCheck()) }
        func check(_ g: CoupletCaliper.GatePick) -> CaliperGateCheck {
            func value(_ q: Quantity) -> Double? {
                guard let moment = sweep.moments[q], g.ray < moment.plane.rays, g.bin < moment.plane.bins else { return nil }
                return moment.encoding.value(moment.plane[g.ray, g.bin])
            }
            return CaliperGateCheck(fold: value(.velocityFoldNumber).map { Int($0.rounded()) }, confidence: value(.dealiasingConfidence))
        }
        return (check(m.outbound), check(m.inbound))
    }

    // MARK: vad_profile

    func vadProfile(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        guard let analysis = model.analysis.analysis(loaded.key) else { throw ToolFailure("The analysis of this volume is not available.") }
        guard let vad = analysis.vad, !vad.levels.isEmpty else {
            return .data("No VAD profile: too little velocity coverage (clear air or no echo around the radar).",
                         ["radar": radarDescription(loaded), "time": Self.iso(loaded.time), "levels": []])
        }
        let levels = vad.levels.sorted { $0.height < $1.height }
        let rows: [JSONValue] = levels.map { l in
            var o: [String: JSONValue] = [
                "height_km_msl": .rounded(l.height / 1000, 2), "from_deg": .rounded(l.wind.directionFrom, 0), "speed_ms": .rounded(l.wind.speed, 1),
                "u_ms": .rounded(l.wind.u, 1), "v_ms": .rounded(l.wind.v, 1), "rms_ms": .rounded(l.rms, 1), "coverage": .rounded(l.coverage, 2),
                "rings": .int(l.rings),
            ]
            if l.coverage < 0.5 || l.rms > 4 { o["flag"] = "weak fit (low coverage or high RMS)" }
            return .object(o)
        }
        func wind(at h: Double) -> WindVector? {
            guard let lo = levels.last(where: { $0.height <= h }), let hi = levels.first(where: { $0.height >= h }) else { return nil }
            if hi.height - lo.height < 1 { return lo.wind }
            let f = (h - lo.height) / (hi.height - lo.height)
            return WindVector(u: lo.wind.u + f * (hi.wind.u - lo.wind.u), v: lo.wind.v + f * (hi.wind.v - lo.wind.v))
        }
        let siteHeight = loaded.volume.site.height
        let shear = Self.bulkShear(levels: levels.map { (height: $0.height - siteHeight, wind: $0.wind) }, wind: { wind(at: $0 + siteHeight) })
        var motion: JSONValue = .null
        if let m = analysis.motion {
            motion = ["from_deg": .rounded(m.directionFrom, 0), "speed_ms": .rounded(m.speed, 1), "source": .string(analysis.motionTitle)]
        }
        var result: JSONValue = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "velocity": .string(vad.velocityQuantity.name),
            "levels": .array(rows),
            "mean_wind": analysis.meanWind.map(Self.meanWindJSON) ?? .null,
            "bulk_shear": .object(shear), "storm_motion_for_srv": motion,
            "flags": .array(([
                "VAD assumes uniform wind over each ring around the radar: convective outflows and storms distort it",
                "heights limited to where echo or clear-air returns exist; the lowest level is above the lowest beam",
            ] + ((levels.last?.height ?? 0) < loaded.volume.site.height + 6000
                 ? [String(format: "levels reach only %.1f km: shear over deeper layers is not available (null)", (levels.last?.height ?? 0) / 1000)]
                 : [])).map { .string($0) }),
        ]
        if case .object(var o) = result {
            // The old key only where its name is true: a mean from near the ground to 4 km or more.
            if let m = analysis.meanWind, m.bottom <= Self.bulkShearMaximumBase, m.deepEnough {
                o["mean_wind_0_6_km"] = ["from_deg": .rounded(m.wind.directionFrom, 0), "speed_ms": .rounded(m.wind.speed, 1)]
            }
            if analysis.motion == nil {
                o["storm_motion_note"] = .string("No storm motion, so no SRV: " + analysis.motionTitle.replacingOccurrences(of: "none: ", with: "")
                    .replacingOccurrences(of: Self.viewerHowTo, with: Self.claudeHowTo))
            }
            result = .object(o)
        }
        let lowest = levels[0]
        var images: [ContentBlock] = []
        if args.bool("image") ?? false {
            // The VAD panel as the window draws it: the hodograph of this volume (heights labelled, storm motion) and
            // the time–height winds of the radar's loaded volumes.
            let site = AnalysisStore.siteID(loaded.volume)
            let series = model.volumes.filter { AnalysisStore.siteID($0.volume) == site }
                .compactMap { v in model.analysis.analysis(v.key)?.vad.map { (time: v.time, profile: $0) } }.sorted { $0.time < $1.time }
            let size = CGSize(width: 520, height: 330)
            // The time–height plot's volumes: centred on this one among those analysed so far.
            let columns = AnalysisCharts.vadColumns(AnalysisCharts.vadLayout(CGRect(origin: .zero, size: size),
                                                                             motionTitle: "storm motion " + analysis.motionTitle).timeHeight)
            let window = AnalysisCharts.vadWindow(series.map(\.time), current: loaded.time, columns: columns).map { series[$0].time }
            var timeHeight: [String: JSONValue] = ["start": Self.iso(window.first), "end": Self.iso(window.last),
                                                   "volumes": .int(window.count), "marked": Self.iso(loaded.time)]
            let waiting = model.volumes.filter { AnalysisStore.siteID($0.volume) == site && model.analysis.analysis($0.key) == nil }.count
            // Off centre for want of analyses (not at the event's end): said so.
            if waiting > 0, window.count < columns || window.firstIndex(of: loaded.time) != columns / 2 {
                timeHeight["note"] = .string("\(waiting) loaded volume(s) not analysed yet are not shown: call again later for a window centred on \(ISOTime.string(loaded.time))")
            }
            let panel = try panelImage(stem: "\(loaded.siteID)-\(Self.fileTime(loaded.time))Z-vad") { url in
                try AnalysisCharts.writeImage(size: size, to: url) { ctx, rect in
                    AnalysisCharts.drawVAD(ctx, rect: rect, series: series, current: loaded.time, siteHeight: loaded.volume.site.height,
                                           motion: analysis.motion, motionTitle: "storm motion " + analysis.motionTitle)
                }
            }
            if case .object(var o) = result { o["image"] = .string(panel.path); o["time_height"] = .object(timeHeight); result = .object(o) }
            images = panel.content
        }
        return .data(String(format: "VAD at %@: %d levels %.1f–%.1f km MSL; lowest %.0f° %.1f m/s", ISOTime.string(loaded.time), levels.count,
                            lowest.height / 1000, (levels.last?.height ?? 0) / 1000, lowest.wind.directionFrom, lowest.wind.speed)
                     + (analysis.meanWind.map { "; " + $0.title + String(format: " from %.0f° at %.1f m/s.", $0.wind.directionFrom, $0.wind.speed) } ?? "."),
                     result, images: images)
    }

    /// A panel drawn by `draw` to a PNG in the output folder: its path, and the image inline (JPEG when large) with a
    /// link to the file.
    func panelImage(stem: String, draw: (URL) throws -> Void) throws -> (path: String, content: [ContentBlock]) {
        let url = try outputURL(filename: nil, stem: stem, extension: "png", allowed: ["png"])
        try draw(url)
        var data = try Data(contentsOf: url), mime = "image/png"
        // As column_history: JPEG inline when the PNG is large.
        if data.count > 900_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            data = try MCPImaging.encode(image, type: .jpeg, quality: 0.85)
            mime = "image/jpeg"
        }
        return (url.path, [.image(data, mimeType: mime),
                           .resourceLink(uri: url.absoluteString, name: url.lastPathComponent, description: "Panel image", mimeType: "image/png")])
    }

    /// Bulk shear may start only from a near-surface wind: the lowest VAD level at most this high (m above the radar).
    nonisolated static let bulkShearMaximumBase = 500.0

    /// Bulk shear (vector difference) from the lowest level to 1, 3 and 6 km above the radar, with the real base height.
    /// `levels` are sorted, heights above the radar; `wind(h)` interpolates (nil outside the levels). All null, with the
    /// reason, when the lowest level is above `bulkShearMaximumBase`: a shear from 1.5 km is not a 0–1 km shear.
    nonisolated static func bulkShear(levels: [(height: Double, wind: WindVector)], wind: (Double) -> WindVector?) -> [String: JSONValue] {
        guard let base = levels.first else { return [:] }
        var shear: [String: JSONValue] = ["base_km_agl": .rounded(base.height / 1000, 2)]
        let nearSurface = base.height <= bulkShearMaximumBase
        for top in [1.0, 3, 6] {
            let key = "0_\(Int(top))_km_ms"
            if nearSurface, top * 1000 > base.height, let w = wind(top * 1000) {
                shear[key] = .rounded(hypot(w.u - base.wind.u, w.v - base.wind.v), 1)
            } else {
                shear[key] = .null
            }
        }
        shear["note"] = nearSurface
            ? .string(String(format: "from the lowest VAD level (%.2f km AGL) to 1, 3 and 6 km AGL; null where the levels do not reach", base.height / 1000))
            : .string(String(format: "null: the lowest VAD level is %.1f km AGL, above %.1f km, so there is no near-surface wind to start from",
                             base.height / 1000, bulkShearMaximumBase / 1000))
        return shear
    }

    nonisolated static func meanWindJSON(_ m: VADMeanWind) -> JSONValue {
        ["from_deg": .rounded(m.wind.directionFrom, 0), "speed_ms": .rounded(m.wind.speed, 1),
         "layer_bottom_km_agl": .rounded(m.bottom / 1000, 2), "layer_top_km_agl": .rounded(m.top / 1000, 2), "levels": .int(m.levels),
         "weighting": "thickness (trapezoids between levels)", "label": .string(m.title),
         "default_storm_motion": .bool(m.deepEnough)]
    }

    // MARK: sweep_summary

    func sweepSummary(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        let volume = loaded.volume
        let analysis = model.analysis.analysis(loaded.key)
        let ppi = Set(Self.ppiSweeps(volume))
        let rows: [JSONValue] = volume.sweeps.indices.map { i in
            let s = volume.sweeps[i]
            var o: [String: JSONValue] = [
                "sweep": .int(i), "elevation_deg": .rounded(s.elevation, 2), "ppi": .bool(ppi.contains(i)),
                "gate_length_m": .rounded(s.rangeStep, 0), "bins": .int(s.binCount), "rays": .int(s.rayCount),
                "max_range_km": .rounded(s.maxRange / 1000, 0), "nyquist_ms": .finite(s.nyquistVelocity),
                "prf_hz": s.highPRF.map { h in s.lowPRF.map { [.rounded(h, 0), .rounded($0, 0)] } ?? [.rounded(h, 0)] } ?? .null,
                "dual_prf": .bool(Self.isDualPRF(s)), "start": Self.iso(s.startTime),
                "quantities": .array(PolarSampler.orderedQuantities(Array(s.moments.keys)).map { .string($0.name) }),
            ]
            if let d = analysis?.dealias[i] {
                let origin = switch d.origin {
                case .here: "dealiased by RadarView"
                case .providerKept: "provider's dealiased velocity kept"
                case .providerReplaced: "provider's dealiased velocity rejected and replaced"
                }
                o["dealiasing"] = [
                    "origin": .string(origin), "nyquist_ms": .rounded(d.nyquist, 1),
                    "grade": .string(d.grade.title.lowercased()), "grade_reasons": .array(d.gradeReasons.map { .string($0) }),
                    "refinement": .string(d.refinementStatus.rawValue), "refinement_note": d.refinementNote.map { .string($0) } ?? .null,
                    "rejected_reference_sweep": d.rejectedReferenceSweep.map { .int($0) } ?? .null,
                    "reference_sweep": d.referenceSweep.map { .int($0) } ?? .null,
                    "coincident_reference_sweep": d.coincidentReferenceSweep.map { .int($0) } ?? .null,
                    "contradicted_large_fold_gates": .int(d.contradictedLargeFolds),
                    "previous_volume_used": .bool(d.previousVolumeUsed),
                    "mean_confidence": d.validGates > 0 ? .rounded(d.meanConfidence, 2) : .null,
                    "unresolved_fraction": d.validGates > 0 ? .rounded(d.unresolvedFraction, 3) : .null,
                    "unfolded_fraction": d.validGates > 0 ? .rounded(Double(d.unfoldedGates) / Double(d.validGates), 3) : .null,
                    "input_quality": d.inputQuality.map { q in q.problems.isEmpty ? "ok" : .string(q.summary) } ?? .null,
                    "fill_rays_ignored": .int(d.fillRaysIgnored),
                ]
            } else if let reason = analysis?.skippedSweeps[i] {
                o["dealiasing"] = ["skipped": .string(reason)]
            }
            if let sh = analysis?.shear[i] {
                o["shear"] = ["from": .string(sh.velocityQuantity.name), "confidence_mask": .bool(sh.confidenceMask),
                              "low_confidence_gates": .int(sh.lowConfidenceGates), "repaired_gates": .int(sh.repairedGates)]
            }
            let flags = sweepFlags(loaded, sweepIndex: i, groundRange: nil, velocity: s.moments[.vradh] != nil)
            if !flags.isEmpty { o["flags"] = .array(flags.map { .string($0) }) }
            return .object(o)
        }
        var result: [String: JSONValue] = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "sweeps": .array(rows),
            "beam_width_deg": .finite(volume.beamWidthH), "analysis": analysis == nil ? "pending" : "done",
            "scan_label": .string(loaded.reference.label), "attribution": .string(loaded.attribution),
        ]
        if let p = loaded.parts, !p.missing.isEmpty { result["missing_parts"] = .string(p.missingText) }
        if let analysis {
            let chain = analysis.chain
            result["dealias_chain"] = chain.previousKey == nil ? "not chained (first volume, or chaining off)"
                : ["previous_volume": chain.previousTime.map { Self.iso($0) } ?? .null, "provisional": .bool(chain.provisional)]
            result["shear_mask"] = .string(analysis.shearMask.rawValue)
            result["shear_kernel"] = .string(analysis.shearKernel.rawValue)
            result["freezing_level"] = .string(model.freezingLevelTitle(loaded.key))
            let grades = analysis.dealias.values.map(\.grade)
            result["dealiasing_grades"] = ["good": .int(grades.count { $0 == .good }), "fair": .int(grades.count { $0 == .fair }),
                                           "poor": .int(grades.count { $0 == .poor })]
        }
        return .data("\(volume.sweeps.count) sweeps at \(ISOTime.string(loaded.time)): elevations "
                     + Self.ppiSweeps(volume).map { String(format: "%.1f", volume.sweeps[$0].elevation) }.joined(separator: ", ") + "°.",
                     .object(result))
    }

    // MARK: data_quality_notes

    func dataQualityNotes(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let loaded = try await analysisVolume(args, context, analysed: true)
        let volume = loaded.volume
        let analysis = model.analysis.analysis(loaded.key)
        var volumeNotes: [String] = []
        if let p = loaded.parts, !p.missing.isEmpty { volumeNotes.append("Incomplete volume: \(p.missingText).") }
        for (i, sweep) in volume.sweeps.enumerated() {
            if let bad = sweep.attributes[ODIMReader.undecodableAttribute] {
                volumeNotes.append(String(format: "Sweep %d (%.1f°): moment(s) could not be decoded and are missing: ", i, sweep.elevation)
                                   + bad + ".")
            }
            if sweep.isTerrainFollowing {
                let e = (0..<sweep.rayCount).map { sweep.rayElevation($0) }
                volumeNotes.append(String(format: "Sweep %d is terrain-following: its elevation varies by azimuth (%.1f–%.1f°; %.1f° is "
                                          + "nominal); heights use each ray's elevation.", i, e.min() ?? 0, e.max() ?? 0, sweep.elevation))
            }
        }
        let dealias = analysis?.dealias ?? [:]
        for grade in [SweepDealiasInfo.Grade.poor, .fair] {
            let sweeps = dealias.filter { $0.value.grade == grade }.keys.sorted()
            guard !sweeps.isEmpty else { continue }
            volumeNotes.append("Dealiasing grade \(grade.title) on sweep(s) " + sweeps.map { i in
                String(format: "%d (%.1f°: ", i, volume.sweeps[i].elevation) + (dealias[i]?.gradeReasons.joined(separator: "; ") ?? "") + ")"
            }.joined(separator: ", ") + (grade == .poor ? ": velocities there may be off by multiples of 2×NI." : "."))
        }
        if let skipped = analysis?.skippedSweeps, !skipped.isEmpty {
            volumeNotes.append("Velocity not dealiased on sweep(s) " + skipped.keys.sorted().map { "\($0) (\(skipped[$0] ?? ""))" }
                .joined(separator: ", ") + ".")
        }
        if analysis?.chain.provisional == true {
            volumeNotes.append("Dealiasing is provisional: the previous volume's analysis was not ready; it is recomputed when it is.")
        }
        let fine = volume.sweeps.indices.filter { Self.isDualPRF(volume.sweeps[$0]) && volume.sweeps[$0].rangeStep <= 130 }
        if !fine.isEmpty {
            volumeNotes.append("125 m dual-PRF sweep(s) " + fine.map(String.init).joined(separator: ", ")
                               + ": velocity noisy (dual-PRF errors); couplets there need confirmation on other sweeps.")
        }
        let list = volumes(of: loaded.siteID)
        if let types = lastEvent?["radars"]?.arrayValue?.first(where: { $0["site"]?.stringValue == loaded.siteID })?["scan_types"],
           let count = types["types"]?.arrayValue?.count, count > 1 {
            volumeNotes.append("The radar alternates \(count) scan strategies: compare like with like (cells use the shared elevations).")
        }
        let gaps = zip(list, list.dropFirst()).map { $1.time.timeIntervalSince($0.time) }
        if let g = gaps.max(), g > 900 { volumeNotes.append(String(format: "A gap of %.0f min in the loaded volumes.", g / 60)) }
        volumeNotes.append(String(format: "Time between volumes about %.0f min: short-lived features (tornadoes, downburst onset) can fall between scans.",
                                  (gaps.sorted()[safe: gaps.count / 2] ?? 300) / 60))
        var pointNotes: [String] = []
        var pointJSON: JSONValue = .null
        if let p = args.point() {
            let polar = Self.polar(volume, p)
            let ppi = Self.ppiSweeps(volume)
            let beams = ppi.map { Self.beam(volume, sweep: volume.sweeps[$0], groundRange: polar.range, azimuth: polar.azimuth) }
            if let lowest = beams.first {
                pointNotes.append(String(format: "Range %.0f km: the lowest beam's centre is %.1f km above sea level (bottom %.1f km); "
                                         + "nothing below is seen.", polar.range / 1000, lowest["beam_centre_km_msl"]?.doubleValue ?? 0,
                                         lowest["beam_bottom_km_msl"]?.doubleValue ?? 0))
                pointNotes.append(String(format: "Beam width there %.1f km: features smaller than about twice that are smoothed.",
                                         lowest["beam_width_km"]?.doubleValue ?? 0))
            }
            if let top = beams.last?["beam_top_km_msl"]?.doubleValue {
                if top < 18 {
                    pointNotes.append(String(format: "The highest beam's top is %.1f km here: echo tops above are not measured (cone of silence "
                                             + "near the radar).", top))
                } else {
                    pointNotes.append("The elevations reach above any storm top here; echo tops are limited by the gaps between elevations, not by the highest beam.")
                }
            }
            pointNotes += sweepFlags(loaded, sweepIndex: ppi.first ?? 0, groundRange: polar.range, azimuth: polar.azimuth, velocity: false)
            pointJSON = ["point": p.json, "range_km": .rounded(polar.range / 1000, 1), "beams": .array(beams)]
        }
        let limits = [
            "Radar measures precipitation and motion aloft along the beam; it cannot see what reached the ground (hail size at the surface, damage, a tornado touching down).",
            "Reflectivity ≥ 55–60 dBZ aloft, high VIL density, POH, ZDR near 0 dB in a high-Z core and reduced RHOHV are hail indicators, not proof; hail size is not measured.",
            "A velocity couplet shows rotation at beam height; a tornado (trombi) needs ground truth (reports, damage survey).",
            "A downburst is inferred from a descending core and divergence near the ground; the lowest beam may be above the outflow.",
            "Attenuation at C band behind intense cores reduces reflectivity downrange; dual-pol (ZDR, KDP) is affected by differential attenuation.",
        ]
        let result: JSONValue = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time),
            "volume": .array(volumeNotes.map { .string($0) }), "at_point": pointJSON, "at_point_notes": .array(pointNotes.map { .string($0) }),
            "radar_cannot_show": .array(limits.map { .string($0) }),
            "attribution": .string(loaded.attribution),
            "provider_notes": lastEvent?["radars"] ?? .null,
        ]
        return .data("\(volumeNotes.count + pointNotes.count) data-quality note(s) for \(loaded.siteID) at \(ISOTime.string(loaded.time)).", result)
    }
}

extension Double {
    fileprivate func nanTo(_ fallback: Double) -> Double { isNaN ? fallback : self }
}
