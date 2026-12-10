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

/// What `scanCouplets` found: the couplets with echo of at least `minimumDBZ`, and how many distinct weaker ones it set aside.
nonisolated struct CoupletScan: Sendable {
    var couplets: [MCPCouplet] = []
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

    /// An extreme deviates from its surroundings by a dual-PRF unfolding step: it may be an error, not wind.
    var dualPRFSuspect: Bool { outboundCheck?.dualPRFStep != nil || inboundCheck?.dualPRFStep != nil }

    /// Why each extreme gate is noise rather than echo (`CoupletGateEcho.noise`); empty when neither is.
    func noiseGates(minimumDBZ: Double) -> [(name: String, echo: CoupletGateEcho, reason: String)] {
        [("outbound", outboundEcho), ("inbound", inboundEcho)].compactMap { name, echo in
            echo.noise(minimumDBZ: minimumDBZ).map { (name, echo, $0) }
        }
    }
}

/// One extreme gate's own echo: reflectivity (−∞: no echo; nil: no reflectivity on the sweep or its same-elevation
/// companion), RHOHV and SQI (nil: not measured).
nonisolated struct CoupletGateEcho: Sendable, Equatable {
    var dbz: Double?
    var rhohv: Double?
    var sqi: Double?

    /// Echo weaker than this (or `minimumDBZ` when lower) is noise at a single gate.
    static let noiseDBZ = 5.0
    /// RHOHV below this in echo weaker than `strongEchoDBZ` is noise or non-meteorological echo; in stronger echo it is
    /// hail, mixed phase or debris (a tornadic debris signature), so it does not count there.
    static let noiseRHOHV = 0.8
    static let strongEchoDBZ = 35.0
    /// Without RHOHV (single polarisation): SQI below this.
    static let noiseSQI = 0.5

    /// Why the gate's velocity is not a wind measurement, or nil: no echo or echo below 5 dBZ, RHOHV < 0.8 below
    /// 35 dBZ, or (no RHOHV) SQI < 0.5. Nil also when the gate has no reflectivity to test.
    func noise(minimumDBZ: Double) -> String? {
        guard let dbz else { return nil }
        guard dbz.isFinite else { return "no echo" }
        if dbz < min(Self.noiseDBZ, minimumDBZ) { return String(format: "%.1f dBZ", dbz) }
        if let rhohv, rhohv < Self.noiseRHOHV, dbz < Self.strongEchoDBZ { return String(format: "%.1f dBZ, RHOHV %.2f", dbz, rhohv) }
        if rhohv == nil, let sqi, sqi < Self.noiseSQI { return String(format: "%.1f dBZ, SQI %.2f", dbz, sqi) }
        return nil
    }
}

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

    /// The least disagreement that counts (m/s).
    static let tolerance = 3.0
    /// Disagreement that counts: more than the couplet sweep's Nyquist velocity (at least 3 m/s) at either extreme. The
    /// reference is then nearer another fold of the extreme's value than the value itself: the error dealiasing makes.
    /// Smaller differences come from the sweeps' heights, times and gate sizes (Utajärvi, 21 Jun 2021 11:45, 0.3°:
    /// +12.3 m/s against +8.0 on the 0.4° sweep 239 s later, the inbound extreme the same, a couplet both sweeps see).
    var limit: Double { max(Self.tolerance, nyquist) }
    /// Gates moved farther than this by the storm motion are not the same air (m).
    static let maximumMove = 5000.0

    /// Why the two sweeps cannot be compared: no echo at the reference for an extreme, or gates moved too far.
    var notComparable: String? {
        if moved > Self.maximumMove { return String(format: "the gates were moved %.1f km with the storm", moved / 1000) }
        switch (outbound, inbound) {
        case (nil, nil): return "no echo at either extreme on the reference sweep"
        case (nil, _): return "no echo at the outbound extreme on the reference sweep"
        case (_, nil): return "no echo at the inbound extreme on the reference sweep"
        default: return nil
        }
    }
    var disagrees: Bool {
        notComparable == nil && [outboundDifference, inboundDifference].contains { ($0.map(abs) ?? 0) > limit }
    }
    /// "agrees", "disagrees" or "not comparable: …".
    var verdict: String { notComparable.map { "not comparable: " + $0 } ?? (disagrees ? "disagrees" : "agrees") }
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
/// (Vrot for rotation) and whether it is rotation.
nonisolated struct CoupletRankKey: Sendable, Equatable {
    var time: Date
    var reliability: Int
    var halfDeltaV: Double
    var rotational: Bool
}

extension MCPToolbox {
    func analysisTools() -> [MCPTool] {
        let at = { (what: String) -> [String: JSONValue] in
            [
                "radar": Schema.string("Radar id (default: the focused viewport's radar)", maxLength: 40),
                "time": Schema.time("Volume nearest this time (default: the one shown). \(what)"),
            ]
        }
        let point: [String: JSONValue] = ["lat": Schema.latitude(), "lon": Schema.longitude()]
        return [
            tool("probe", "Values at a point",
                 """
                 Reads every quantity at a point on each PPI sweep (or one sweep / elevation): the gate values, the \
                 beam centre/bottom/top height (km above sea level) and beam width there, and caveats (dealiasing, \
                 dual-PRF, range). States other than a value are words: "no echo" (measured, below the noise), \
                 "no data", "outside" (beyond the sweep).
                 """,
                 input: Schema.object(at("").merging(point) { a, _ in a }.merging([
                    "sweep": Schema.integer("Only this sweep (file order)", minimum: 0, maximum: 60),
                    "elevation": Schema.number("Only the sweep nearest this elevation (degrees)", minimum: -2, maximum: 90),
                    "quantities": Schema.array(Schema.string("Quantity", maxLength: 20), "Only these quantities", maxItems: 20),
                 ]) { a, _ in a }, required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.probe(args, ctx)
            },
            tool("vertical_profile", "Column above a point",
                 """
                 The column above a point, one gate per elevation (lowest first): beam centre/bottom/top heights (km \
                 MSL) and the value of each quantity, plus echo tops (18/30/45/50 dBZ) and VIL there. Shows what the \
                 radar sees aloft (cores, BWER, ZDR/KDP columns) and the gaps between beams that it cannot see.
                 """,
                 input: Schema.object(at("").merging(point) { a, _ in a }.merging([
                    "quantities": Schema.array(Schema.string("Quantity", maxLength: 20),
                                               "Quantities (default reflectivity, ZDR, RHOHV, KDP, dealiased velocity, width)", maxItems: 12),
                 ]) { a, _ in a }, required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.verticalProfile(args, ctx)
            },
            tool("cross_section_data", "Vertical section as numbers",
                 """
                 Samples a vertical section between two points (or through a point along a bearing) into a grid: \
                 distances (km from start), heights (km MSL, bottom first) and values[height][distance]. A number is a \
                 value; "-" is no echo (measured, below noise); "x" is not sampled (between or outside beams, no data). \
                 Use render_image with a section viewport to look at it.
                 """,
                 input: Schema.object(at("").merging([
                    "start": Schema.point("Start of the line"), "end": Schema.point("End of the line"),
                    "through": Schema.object([
                        "lat": Schema.latitude(), "lon": Schema.longitude(),
                        "bearing_deg": Schema.number("Direction of the line", minimum: 0, maximum: 360),
                        "length_km": Schema.number("Length", minimum: 2, maximum: 400),
                    ], required: ["lat", "lon", "bearing_deg"], description: "Alternative to start/end"),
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
                 Segments 3D reflectivity cells (≥ threshold) in every loaded volume of a radar, tracks them, and \
                 lists the cells at one time ranked by VIL: max reflectivity and its height, echo tops, VIL, VIL \
                 density, POH (only with a freezing level: argument, or estimated from a dual-pol melting layer), \
                 MESH/POSH (Witt 1998; need the environment's -20 C height), FMI's HHI/THI, ranges the beams allow, \
                 dual-pol statistics, area, motion and track id (for cell_track), and new_updraft when echo appeared \
                 aloft before it reached the lowest beam at the start of the track (rule in new_updraft_rule). \
                 Like-with-like: only the elevations every volume shares are used, so alternating scan strategies do \
                 not create false trends. Decision support, not a warning product.
                 """,
                 input: Schema.object(at("").merging([
                    "threshold_dbz": Schema.number("Cell threshold", minimum: 25, maximum: 60, default: 35),
                    "freezing_level_km": Schema.number("Freezing level (km MSL) from a sounding or model, for POH", minimum: 0, maximum: 6),
                    "max_cells": Schema.integer("Cells to list", minimum: 1, maximum: 30, default: 8),
                    "lightning": Schema.boolean("Add lightning counts per cell (FMI open data; needs the network)", default: true),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Only cells within this distance of lat/lon", minimum: 1, maximum: 300, default: 50),
                 ]) { a, _ in a }),
                 annotations: .reading) { box, args, ctx in
                try await box.listCells(args, ctx)
            },
            tool("cell_track", "One cell over time",
                 """
                 The history of one tracked cell (track_id from list_cells, or the cell nearest lat/lon at a time): \
                 per volume the max reflectivity and its height, echo tops, VIL, VIL density, POH, MESH, HHI/THI (and their \
                 persistence), area, position and \
                 motion, then trends: a new updraft (first echo aloft, then at the lowest beam), core descent (the \
                 height of the max reflectivity falling), VIL or echo-top collapse, splits and mergers. Heights come from discrete elevations: steps of one sweep are not trends.
                 """,
                 input: Schema.object([
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "track_id": Schema.integer("Track id from list_cells", minimum: 0, maximum: 100_000),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "time": Schema.time("With lat/lon: the time at which to pick the cell."),
                    "threshold_dbz": Schema.number("Cell threshold (as in list_cells)", minimum: 25, maximum: 60, default: 35),
                    "freezing_level_km": Schema.number("Freezing level (km MSL), for POH", minimum: 0, maximum: 6),
                    "lightning": Schema.boolean("Add lightning per volume and the lightning-jump cue (FMI open data; needs the network)",
                                                default: true),
                 ]),
                 annotations: .reading) { box, args, ctx in
                try await box.cellTrack(args, ctx)
            },
            tool("find_couplets", "Velocity couplets",
                 """
                 Velocity couplets on the low sweeps (dealiased) near a point over a time range. Per couplet: Vrot \
                 (cyclonic/anticyclonic only; convergent/divergent pairs are radial shear, no Vrot), ΔV, separation, \
                 height, range, reflectivity, each extreme gate's dBZ, RHOHV, fold and confidence (noise gates make it \
                 low), a high-Nyquist sweep cross-check, the sweep's dealiasing \
                 grade, continuity (other volumes ±15 min within 6 km, and other sweeps, same sense) and reliability \
                 flags. Couplets below min_dbz (default 20) are dropped. Grouped by time step (each time's best by \
                 rank_by, plus its strongest rotation) so weak couplets are not hidden by stronger ones at other times; \
                 top_overall ranks the window; group_by "none" lists the window's best. Also volumes with a \
                 high-Nyquist low sweep. Candidates for a human to check, not detections. Not a warning product.
                 """,
                 input: Schema.object([
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Search radius around lat/lon (or the radar)", minimum: 2, maximum: 150, default: 25),
                    "start": Schema.time("First time (default: all loaded)."), "end": Schema.time("Last time."),
                    "max_elevation_deg": Schema.number("Sweeps up to this elevation", minimum: 0, maximum: 10, default: 2.5),
                    "sweep": Schema.integer("Only this sweep", minimum: 0, maximum: 60),
                    "min_vrot_ms": Schema.number("Smallest Vrot to report", minimum: 3, maximum: 50, default: 10),
                    "min_dbz": Schema.number("Drop couplets whose reflectivity (median of the two extreme gates and the midpoint) is "
                                             + "below this; -40 keeps clear-air couplets", minimum: -40, maximum: 50, default: 20),
                    "min_reliability": Schema.string("List only couplets of at least this reliability", enum: ["low", "moderate", "higher"],
                                                     default: "low"),
                    "sense": Schema.string("Only this sense (rotation: either rotating one; radial_shear: either other)",
                                           enum: ["cyclonic", "anticyclonic", "rotation", "convergent", "divergent", "radial_shear"]),
                    "rank_by": Schema.string("Order", enum: ["reliability", "vrot", "time"], default: "reliability"),
                    "group_by": Schema.string("time: per time step; none: the window's best", enum: ["time", "none"], default: "time"),
                    "per_time": Schema.integer("Couplets per time step", minimum: 1, maximum: 10, default: 1),
                    "max_results": Schema.integer("Couplets to list (group_by none) or in top_overall", minimum: 1, maximum: 40, default: 10),
                 ]),
                 annotations: .reading) { box, args, ctx in
                try await box.findCouplets(args, ctx)
            },
            tool("vad_profile", "Wind profile (VAD)",
                 "The VAD wind profile of a volume: wind (from) and speed per height (km MSL) with fit quality; mean_wind (thickness-weighted, levels 0–6 km AGL, with the layer it covers); bulk shear from the lowest level to 1, 3, 6 km AGL (null if that is above 0.5 km AGL); the storm motion for SRV (the VAD mean only if its levels reach 4 km AGL). image: the hodograph panel. mean_wind_0_6_km: deprecated.",
                 input: Schema.object(at("").merging(["image": Schema.boolean("Also the VAD panel image (hodograph, time–height)", default: false)]) { a, _ in a }),
                 annotations: .reading) { box, args, ctx in
                try await box.vadProfile(args, ctx)
            },
            tool("sweep_summary", "Sweeps of a volume",
                 "Every sweep of a volume: index, elevation, gate length, range, rays, Nyquist velocity, PRFs, quantities, start time, and how its velocity was dealiased: grade (good/fair/poor) with reasons, refinement against a high-Nyquist sweep, previous-volume check, confidence, unresolved gates, input quality; plus LLSD shear settings, the dealiasing chain and the freezing level. Sweep indices are what sweep arguments refer to.",
                 input: Schema.object(at("")), annotations: .reading) { box, args, ctx in
                try await box.sweepSummary(args, ctx)
            },
            tool("data_quality_notes", "Data quality and limits",
                 """
                 Caveats for an assessment: incomplete volumes, fair/poor dealiasing grades, dual-PRF noise, the scan \
                 strategy, and at a point (optional) the beam heights, the lowest height seen, gaps between \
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
        let wanted = args.strings("quantities").map { Set(Self.resolveQuantities($0, in: volume, defaults: [])) }
        var rows: [JSONValue] = []
        var shearKernel: LLSDShear.Kernel?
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
                let k = LLSDShear.kernel(range: polar.range, rayWidth: SweepGeometry(sweep).typicalRayWidth, rangeStep: sweep.rangeStep)
                row["llsd_kernel_km"] = [.rounded(k.across / 1000, 1), .rounded(k.along / 1000, 1)]
                shearKernel = shearKernel ?? k
            }
            rows.append(.object(row))
        }
        let rangeFlags = sweepFlags(loaded, sweepIndex: sweeps.first ?? 0, groundRange: polar.range, azimuth: polar.azimuth, velocity: false)
        let result: JSONValue = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "point": p.json,
            "range_km": .rounded(polar.range / 1000, 1), "azimuth_deg": .rounded(polar.azimuth, 1),
            "sweeps": .array(rows), "range_flags": .array(rangeFlags.map { .string($0) }),
        ]
        let low = rows.first.flatMap { $0["values"]?.objectValue }
        let z = (low?["DBZH"] ?? low?["TH"]).map { $0.doubleValue.map { String(format: "%.1f dBZ", $0) } ?? ($0.stringValue ?? "?") } ?? "n/a"
        return .data("\(loaded.siteID) \(ISOTime.string(loaded.time)) at \(String(format: "%.4f, %.4f", p.latitude, p.longitude)): "
                     + String(format: "%.1f km from the radar, ", polar.range / 1000) + "lowest sweep reflectivity \(z); \(rows.count) sweep(s) read."
                     + (shearKernel.map {
                         String(format: " ASHR/RSHR: LLSD plane fit over %d rays × %d gates (%.1f × %.1f km here, llsd_kernel_km) after a 3×3 median: "
                                + "a couplet of 1–2 gates reads as a fraction of its ΔV/separation (find_couplets).",
                                $0.rays, $0.bins, $0.across / 1000, $0.along / 1000)
                     } ?? ""),
                     result)
    }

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
        if let a = args["start"], let b = args["end"], let la = a["lat"]?.doubleValue, let oa = a["lon"]?.doubleValue,
           let lb = b["lat"]?.doubleValue, let ob = b["lon"]?.doubleValue {
            start = GeoPoint(latitude: la, longitude: oa)
            end = GeoPoint(latitude: lb, longitude: ob)
        } else if let t = args["through"], let lat = t["lat"]?.doubleValue, let lon = t["lon"]?.doubleValue, let bearing = t["bearing_deg"]?.doubleValue {
            let line = VerticalSectionParameters.through(GeoPoint(latitude: lat, longitude: lon), bearing: bearing,
                                                         length: (t["length_km"]?.doubleValue ?? 60) * 1000)
            (start, end) = (line.start, line.end)
        } else {
            throw ToolFailure("Give start and end, or through {lat, lon, bearing_deg}.")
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
        var best: (v: Double, r: Int, c: Int)?
        var measured = 0
        let values: [JSONValue] = grid.enumerated().map { r, row in
            .array(row.enumerated().map { c, v in
                guard let v else { return "x" }
                measured += 1
                if v == -.infinity { return "-" }
                if v.isFinite, v > (best?.v ?? -.infinity) { best = (v, r, c) }
                return v.isFinite ? .rounded(v, 1) : "x"
            })
        }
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
        if mode == .beam { flags.append(String(format: "beam mode: %.0f %% of the grid lies inside a beam; \"x\" cells are not measured", sampledFraction * 100)) }
        if quantity.name.hasPrefix("VRAD") {
            flags.append("velocity is radial (toward/away from the radar), not the wind along the section")
            for i in Self.ppiSweeps(volume) {
                flags += sweepFlags(loaded, sweepIndex: i, groundRange: nil, velocity: true).map { "sweep \(i): \($0)" }
            }
        }
        let result: JSONValue = [
            "radar": radarDescription(loaded), "time": Self.iso(loaded.time), "quantity": .string(quantity.name),
            "start": start.latLon.json, "end": end.latLon.json, "length_km": .rounded(line.distance / 1000, 1),
            "bearing_deg": .rounded(line.bearing, 0), "mode": .string(args.string("mode") ?? "beam"),
            "distances_km": .array(distances), "heights_km_msl": .array(heights), "values": .array(values),
            "maximum": maximum, "flags": .array(flags.map { .string($0) }),
        ]
        return .data("\(quantity.name) section \(String(format: "%.0f km", line.distance / 1000)) long at \(ISOTime.string(loaded.time)), "
                     + "\(rows)×\(columns) samples" + (best.map { String(format: "; maximum %.1f at %.1f km height", $0.v, heights[$0.r].doubleValue ?? 0) } ?? "")
                     + ".", result)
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

    func cellJSON(_ cell: StormCell, run: MCPCellRun, frame: Int, index: Int) -> JSONValue {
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
        var cells = shown.map { cellJSON(run.frames[frame][$0], run: run, frame: frame, index: $0) }
        // New updrafts: echo aloft before the lowest beam anywhere in the cell in the half hour before.
        let ids = shown.compactMap { run.tracking.trackIDs[safe: frame]?[safe: $0] }
        let probes = shown.map { index in
            UpdraftProbe(key: index, time: target.time, centre: run.frames[frame][index].centroid.position,
                         area: run.frames[frame][index].footprintArea)
        }
        let (updrafts, echo) = await newUpdrafts(run: run, probes: probes)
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
            "new_updraft_rule": .string(Self.newUpdraftRule),
            "hail_rule": .string(Self.hailRule),
            "hhi_rule": .string(Self.hhiRule),
            "minus20_level_used": .string(minus20Note(target.key)),
            "lightning_note": .string(lightningNote),
        ]
        let top = shown.first.map { run.frames[frame][$0] }
        return .data("\(run.frames[frame].count) cell(s) ≥ \(Int(threshold)) dBZ at \(ISOTime.string(target.time))"
                     + (top.map { String(format: "; strongest %.0f dBZ at %.1f km, VIL %.0f kg/m²", $0.maxReflectivity, $0.maxLocation.height / 1000, $0.vil) } ?? "")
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
            return .object(o)
        }
        var trends = Self.trends(track)
        // New updrafts along the track (each point's footprint, the half hour before it); one per first-echo time.
        let (found, echo) = await newUpdrafts(run: run, probes: track.points.enumerated().map { n, p in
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
        return .data("Track \(id): \(track.points.count) volumes \(ISOTime.string(track.start)) – \(ISOTime.string(track.end)). "
                     + (trends.isEmpty ? "No marked trend." : trends.joined(separator: " ")), .object(result))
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
        let radius = (args.double("radius_km") ?? (args.point() == nil ? 120 : 25)) * 1000
        let maxElevation = args.double("max_elevation_deg") ?? 2.5
        let minimumVrot = args.double("min_vrot_ms") ?? 10
        let minimumDBZ = args.double("min_dbz") ?? 20
        let reliabilityOrder = ["low": 0, "moderate": 1, "higher": 2]
        let minimumReliability = reliabilityOrder[args.string("min_reliability") ?? "low"] ?? 0
        let centres = Self.coupletCentres(site: site, centre: centre, radius: radius)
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
                    return sw.elevation <= maxElevation + 0.05 && (sw.moments[.vradh] != nil || sw.moments[.dealiasedVelocity] != nil)
                }
            }
            guard !sweeps.isEmpty else { continue }
            if k < list.count { jobs.append((v.key, v.time, v.volume, sweeps)) } else { neighbourJobs.append((v.key, v.time, v.volume, sweeps)) }
        }
        guard !jobs.isEmpty else { throw ToolFailure("No sweep at or below \(maxElevation)° carries velocity.") }
        let work = jobs.reduce(0) { $0 + $1.sweeps.count } * centres.count
        guard work <= 400_000 else {
            throw ToolFailure("That search is too large (\(work) windows); give lat/lon with a smaller radius_km, or a shorter time range.")
        }
        var found: [MCPCouplet] = []
        var droppedWeak = 0
        for (n, job) in jobs.enumerated() {
            try context.checkCancellation()
            await context.progress(Double(n), of: Double(jobs.count), "Searching couplets at \(ISOTime.string(job.time)) (\(n + 1) of \(jobs.count))")
            let (key, time, volume, sweeps) = job
            let pts = centres
            let motion = model.analysis.analysis(key)?.motion
            // Clear air and noise: dropped, not flagged (a sweep without reflectivity keeps its couplets, flagged).
            let scan = try await Self.offMain { flag in
                Self.scanCouplets(key: key, time: time, volume: volume, sweeps: sweeps, centres: pts, minimumVrot: minimumVrot,
                                  minimumDBZ: minimumDBZ, motion: motion, cancelled: flag)
            }
            droppedWeak += scan.weak
            found += scan.couplets
        }
        // The neighbours, only at centres within reach of a couplet found: 4 km search + 6 km continuity + 3 km (a hit
        // merged into a stronger one within 3 km), so they count what a search over the whole span would.
        var around: [MCPCouplet] = []
        let near = found.isEmpty ? [] : centres.filter { p in found.contains { $0.midpoint.distanceAndAzimuth(to: p).distance <= 13_000 } }
        for (n, job) in neighbourJobs.enumerated() where !near.isEmpty {
            try context.checkCancellation()
            await context.progress(Double(jobs.count), of: Double(jobs.count),
                                   "Continuity: volume \(ISOTime.string(job.time)) outside the window (\(n + 1) of \(neighbourJobs.count))")
            let (key, time, volume, sweeps) = job
            let motion = model.analysis.analysis(key)?.motion
            around += try await Self.offMain { flag in
                Self.scanCouplets(key: key, time: time, volume: volume, sweeps: sweeps, centres: near, minimumVrot: minimumVrot,
                                  minimumDBZ: minimumDBZ, motion: motion, cancelled: flag)
            }.couplets
        }
        let loadedTimes = (jobs + neighbourJobs).map { (key: $0.key, time: $0.time) }
        let evaluated = found.map { c in
            var continuity = Self.continuity(c, among: found + around, minimumDBZ: minimumDBZ)
            continuity.otherVolumesLoaded = loadedTimes.count { $0.key != c.key && abs($0.time.timeIntervalSince(c.time)) <= 900 }
            return (couplet: c, assessment: assessCouplet(c, continuity: continuity, minimumDBZ: minimumDBZ))
        }
        let isRotation = { (c: MCPCouplet) in Self.isRotational(c.measurement) }
        let trusted = { (e: (couplet: MCPCouplet, assessment: CoupletAssessment)) in e.assessment.reliability != "low" }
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
                           halfDeltaV: evaluated[k].couplet.measurement.rotationalVelocity, rotational: isRotation(evaluated[k].couplet))
        }
        let ranking = Self.rankCouplets(keys, by: rankBy)
        var notes: [String] = []
        var picks: [(index: Int, reason: String)]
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
            return ["time": Self.iso(e.couplet.time), "vrot_ms": Self.isRotational(m) ? .rounded(m.rotationalVelocity, 1) : .null,
                    "half_delta_v_ms": .rounded(m.rotationalVelocity, 1),
                    "sweep": .int(m.sweepIndex), "elevation_deg": .rounded(m.elevation, 1),
                    "gate_length_m": .rounded(e.assessment.gateLength, 0), "sense": .string(m.sense.rawValue), "at": e.couplet.midpoint.json,
                    "height_km_msl": .rounded(m.beamHeight / 1000, 2), "reliability": .string(e.assessment.reliability)]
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
                o["strongest_moderate_or_higher"] = byVrot.first(where: trusted).map(brief) ?? .null
            }
            perTimeJSON.append(.object(o))
        }
        let highNIVolumes = jobs.filter { !Self.highNyquistLowSweeps($0.volume).isEmpty }
        let rankText = ["reliability": "reliability (higher, moderate, low), then Vrot (ΔV/2 for shear)",
                        "vrot": "Vrot (ΔV/2 for shear) whatever the reliability",
                        "time": "time, then reliability and Vrot"][rankBy] ?? rankBy
        let grouping = groupByTime
            ? "Grouped by time: each time step's best per_time couplet(s) in that order, plus its strongest rotation (listed_as says "
                + "which), in time order; top_overall is the window's ranking. "
            : "The max_results best of the window; peak_per_time gives each time step's strongest. "
        let method: String = "Extreme outbound and inbound gates (each supported by ≥ 2 similar neighbours) within 4 km of centres on a "
            + "3 km grid, on the dealiased velocity where available; Vrot = (Vout − Vin)/2. Dropped when "
            + "the reflectivity at the couplet (median of the two extreme gates and the midpoint; no echo counts as none) is below "
            + "min_dbz; then pairs of one sense sharing a gate or within 3 km are merged. Ranked by " + rankText + ". " + grouping
            + "Continuity: other loaded volumes within ±15 min (also outside start/end) with a couplet of the same sense within 6 km "
            + "(echo present, since weaker ones are dropped), and other sweeps of the same volume, counted separately; moderate or higher needs a supporting one (at "
            + "least half the ΔV/2, extremes not one dual-PRF unfolding step off the median around them, no noise extreme, not on a 125 m dual-PRF sweep). "
            + "Each extreme gate's own dbz, rhohv (or sqi), fold and confidence are given: a gate with no echo or below 5 dBZ, or with "
            + "RHOHV < 0.8 below 35 dBZ (without RHOHV: SQI < 0.5), is noise, which makes the couplet low (it is kept, since the other "
            + "extreme may be real); where DBZH was removed, TH is read. high_nyquist_check (sweeps with NI < 20 m/s): the same "
            + "volume's nearest higher-NI sweep within 1° at the extreme gates (median over each gate's range extent, moved with the "
            + "storm motion over dt_s: moved_km), its elevation and start-time difference dt_s, and a verdict: disagrees (more than the "
            + "couplet sweep's NI apart at either extreme: another fold fits better) lowers the reliability one step; smaller differences "
            + "agree; no echo at an extreme on that sweep, or gates moved more than 5 km, is not comparable. sense: cyclonic/anticyclonic = rotation; "
            + "convergent/divergent = radial shear (not rotation)."
        var result: [String: JSONValue] = [
            "radar": .string(radar), "centre": centre.json, "radius_km": .rounded(radius / 1000, 0),
            "volumes_searched": .int(jobs.count), "continuity_volumes_outside_window": .int(neighbourJobs.count), "min_vrot_ms": .number(minimumVrot), "min_dbz": .number(minimumDBZ),
            "min_reliability": .string(args.string("min_reliability") ?? "low"), "sense": sense.map { .string($0) } ?? .null,
            "rank_by": .string(rankBy), "group_by": .string(groupByTime ? "time" : "none"),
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
        if groupByTime {
            result["per_time"] = .array(perTimeJSON)
            result["per_time_listed"] = .int(args.int("per_time") ?? 1)
            result["top_overall"] = .array(ranking.prefix(maxResults).map { brief(evaluated[eligibleIndices[$0]]) })
        } else {
            result["peak_per_time"] = .array(perTimeJSON)
        }
        func line(_ label: String, _ e: (couplet: MCPCouplet, assessment: CoupletAssessment)?) -> String {
            guard let e else { return "" }
            let m = e.couplet.measurement
            let what = Self.isRotational(m) ? String(format: "Vrot %.1f m/s (ΔV %.1f, %@)", m.rotationalVelocity, m.deltaV, m.sense.rawValue)
                : String(format: "%@ radial shear, ΔV %.1f m/s (not rotation)", m.sense.rawValue, m.deltaV)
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
                + line("Strongest rotation of moderate/higher reliability", byVrot.first { isRotation($0.couplet) && trusted($0) })
                + line("Strongest rotation of any reliability", byVrot.first { isRotation($0.couplet) })
        if groupByTime, !found.isEmpty {
            let times = Set(picks.map { keys[$0.index].time }).count
            summary += " Listed by time step: \(listed.count) couplet(s) at \(times) of \(jobs.count) times (each time's best and its "
                + "strongest rotation; group_by \"none\" lists the window's top \(maxResults) instead)."
        }
        if droppedWeak > 0 { summary += " \(droppedWeak) weaker-echo candidate(s) dropped (min_dbz)." }
        let noisy = found.count { !$0.noiseGates(minimumDBZ: minimumDBZ).isEmpty }
        let contradicted = found.count { $0.highNyquist?.disagrees == true }
        if noisy > 0 { summary += " \(noisy) with a noise extreme gate (low)." }
        if contradicted > 0 { summary += " \(contradicted) contradicted by the high-Nyquist sweep." }
        if !highNIVolumes.isEmpty {
            summary += " High-Nyquist low sweep in " + highNIVolumes.map { ISOTime.string($0.time) }.joined(separator: ", ") + "."
        }
        if !notes.isEmpty { summary += " " + notes.joined(separator: " ") }
        return .data(summary + " Read the flags before relying on any.", .object(result))
    }

    /// `cancelled`: checked at every centre; once set the scan stops (and returns what it found so far).
    /// `motion`: the storm motion, which moves the extremes to where the high-Nyquist sweep saw them (`highNyquistCheck`).
    nonisolated static func scanCouplets(key: String, time: Date, volume: RadarVolume, sweeps: [Int], centres: [LatLon],
                                         minimumVrot: Double, minimumDBZ: Double = -.infinity, motion: WindVector? = nil,
                                         cancelled: CancellationFlag? = nil) -> CoupletScan {
        let results = Mutex(CoupletScan())
        let site = LatLon(volume.site)
        DispatchQueue.concurrentPerform(iterations: sweeps.count) { k in
            let s = sweeps[k]
            let sweep = volume.sweeps[s]
            let geometry = SweepGeometry(sweep)
            let dbz = sweep.moments[.dbzh] ?? sweep.moments[Quantity("TH")]
            /// Reflectivity at a gate: a value, −∞ for no echo / no data.
            func z(ray: Int?, bin: Int?) -> Double {
                guard let dbz, let ray, let bin, ray < dbz.plane.rays, bin < dbz.plane.bins else { return -.infinity }
                return dbz.encoding.value(dbz.plane[ray, bin]) ?? -.infinity
            }
            var hits: [MCPCouplet] = []
            // A short-range sweep (TDWR Doppler cuts end near 89 km) cannot reach centres beyond its last gate plus
            // the search window: skip them rather than ask the caliper.
            let reach = BeamGeometry.standard.groundDistance(range: sweep.maxRange, elevation: sweep.elevation)
                + CoupletCaliper.Options().searchRadius
            for c in centres where site.distanceAndAzimuth(to: c).distance <= reach {
                if cancelled?.isSet == true { break }
                guard let m = CoupletCaliper.find(volume: volume, sweepIndex: s, centre: c), m.rotationalVelocity >= minimumVrot else { continue }
                let mid = LatLon(latitude: (m.outbound.position.latitude + m.inbound.position.latitude) / 2,
                                 longitude: (m.outbound.position.longitude + m.inbound.position.longitude) / 2)
                var reflectivity: Double?
                if dbz != nil {
                    let polar = site.distanceAndAzimuth(to: mid)
                    let slant = BeamGeometry.standard.slantRange(groundDistance: polar.distance, elevation: sweep.elevation)
                    let values = [z(ray: m.outbound.ray, bin: m.outbound.bin), z(ray: m.inbound.ray, bin: m.inbound.bin),
                                  z(ray: geometry.ray(azimuth: polar.azimuth), bin: slant.flatMap { geometry.bin(slantRange: $0) })].sorted()
                    reflectivity = values[1]
                }
                hits.append(MCPCouplet(key: key, time: time, measurement: m, midpoint: mid, reflectivity: reflectivity))
            }
            hits.sort { $0.measurement.rotationalVelocity > $1.measurement.rotationalVelocity }
            /// The strongest of each group of hits of one sense that share an extreme gate or lie within 3 km: a pair of
            /// another sense (a radial-shear pair sharing the tornado's inbound gate) is a different signature, kept apart.
            func distinct(_ list: [MCPCouplet]) -> [MCPCouplet] {
                var kept: [MCPCouplet] = []
                for h in list where !kept.contains(where: { $0.measurement.sense == h.measurement.sense && (
                    ($0.measurement.outbound.ray == h.measurement.outbound.ray && $0.measurement.outbound.bin == h.measurement.outbound.bin)
                        || ($0.measurement.inbound.ray == h.measurement.inbound.ray && $0.measurement.inbound.bin == h.measurement.inbound.bin)
                        || $0.midpoint.distanceAndAzimuth(to: h.midpoint).distance < 3000) }) {
                    kept.append(h)
                }
                return kept
            }
            // Weak echo is set aside before the merging, so that a pair dropped for it cannot take a valid one with it.
            let strong = { (h: MCPCouplet) in h.reflectivity.map { $0 >= minimumDBZ } ?? true }
            let weak = distinct(hits.filter { !strong($0) }).count
            let noisy = Self.isDualPRF(sweep) && sweep.rangeStep <= 130
            var kept: [MCPCouplet] = []
            for var h in distinct(hits.filter(strong)) {
                h.noisySweep = noisy
                let q = h.measurement.velocityQuantity
                h.outboundCheck = CoupletCaliper.peakCheck(volume: volume, sweepIndex: s, gate: h.measurement.outbound, quantity: q)
                h.inboundCheck = CoupletCaliper.peakCheck(volume: volume, sweepIndex: s, gate: h.measurement.inbound, quantity: q)
                h.outboundEcho = Self.gateEcho(volume: volume, sweepIndex: s, gate: h.measurement.outbound)
                h.inboundEcho = Self.gateEcho(volume: volume, sweepIndex: s, gate: h.measurement.inbound)
                h.highNyquist = Self.highNyquistCheck(volume: volume, sweepIndex: s, measurement: h.measurement, motion: motion)
                kept.append(h)
            }
            results.withLock { $0.couplets += kept; $0.weak += weak }
        }
        return results.withLock { $0 }
    }

    /// find_couplets' search centres: a 3 km grid within `radius` (m) of `centre`, 5–250 km from the radar.
    nonisolated static func coupletCentres(site: LatLon, centre: LatLon, radius: Double) -> [LatLon] {
        let c = site.distanceAndAzimuth(to: centre)
        let cx = c.distance * sin(c.azimuth * .pi / 180), cy = c.distance * cos(c.azimuth * .pi / 180)
        let spacing = 3000.0
        let n = Int(radius / spacing)
        var centres: [LatLon] = []
        for i in -n...n {
            for j in -n...n {
                let dx = Double(i) * spacing, dy = Double(j) * spacing
                guard hypot(dx, dy) <= radius else { continue }
                let x = cx + dx, y = cy + dy
                guard hypot(x, y) >= 5000, hypot(x, y) <= 250_000 else { continue }
                centres.append(site.point(x: x, y: y))
            }
        }
        return centres
    }

    /// An extreme gate's own reflectivity, RHOHV and SQI: on its sweep, else on a sweep at the same elevation that
    /// carries the quantity (NEXRAD's split cuts: dual-pol on the surveillance cut), at the gate's position. Where DBZH
    /// has no data at the gate (FMI removes echo it judges non-meteorological), TH, the unfiltered reflectivity, is read.
    nonisolated static func gateEcho(volume: RadarVolume, sweepIndex s: Int, gate: CoupletCaliper.GatePick) -> CoupletGateEcho {
        let sweep = volume.sweeps[s]
        let polar = LatLon(volume.site).distanceAndAzimuth(to: gate.position)
        let others = volume.sweeps.indices.filter { $0 != s && abs(volume.sweeps[$0].elevation - sweep.elevation) <= SweepMatching.sameElevationTolerance }
            .sorted { i, j in
                func dt(_ k: Int) -> Double { abs((volume.sweeps[k].startTime ?? volume.nominalTime).timeIntervalSince(sweep.startTime ?? volume.nominalTime)) }
                return dt(i) < dt(j)
            }
        /// The value of the first of `quantities` with data at the gate (`noEcho` for an undetect gate), on the first
        /// sweep that carries any of them; nil for no data or quantities not measured.
        func read(_ quantities: [Quantity], noEcho: Double?) -> Double? {
            for i in [s] + others {
                let other = volume.sweeps[i]
                let moments = quantities.compactMap { other.moments[$0] }
                guard !moments.isEmpty else { continue }
                var ray: Int? = gate.ray, bin: Int? = gate.bin
                if i != s {
                    let geometry = SweepGeometry(other)
                    ray = geometry.ray(azimuth: polar.azimuth)
                    bin = BeamGeometry.standard.slantRange(groundDistance: polar.distance, elevation: other.elevation).flatMap { geometry.bin(slantRange: $0) }
                }
                guard let ray, let bin else { return nil }
                for moment in moments where ray < moment.plane.rays && bin < moment.plane.bins {
                    let code = moment.plane[ray, bin]
                    if let value = moment.encoding.value(code) { return value }
                    if code == MomentEncoding.undetectCode { return noEcho }
                }
                return nil
            }
            return nil
        }
        return CoupletGateEcho(dbz: read([.dbzh, .th], noEcho: -.infinity), rhohv: read([.rhohv], noEcho: nil), sqi: read([.sqih], noEcho: nil))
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
        func value(_ gate: CoupletCaliper.GatePick) -> Double? {
            let at = moved != 0 ? gate.position.destination(azimuth: moved > 0 ? heading : heading + 180, distance: abs(moved)) : gate.position
            let polar = site.distanceAndAzimuth(to: at)
            guard let ray = geometry.ray(azimuth: polar.azimuth), ray < moment.plane.rays,
                  let slant = BeamGeometry.standard.slantRange(groundDistance: polar.distance, elevation: other.elevation) else { return nil }
            let half = max(sweep.rangeStep, other.rangeStep) / 2
            let first = max(0, Int(((slant - half) - other.rangeStart) / other.rangeStep))
            let last = min(moment.plane.bins - 1, Int(((slant + half) - other.rangeStart) / other.rangeStep))
            guard first <= last else { return nil }
            let values = (first...last).filter { abs(geometry.rangeCenter(bin: $0) - slant) <= half }
                .compactMap { moment.encoding.value(moment.plane[ray, $0]) }.sorted()
            guard !values.isEmpty else { return nil }
            return values.count % 2 == 1 ? values[values.count / 2] : (values[values.count / 2 - 1] + values[values.count / 2]) / 2
        }
        let outbound = value(m.outbound), inbound = value(m.inbound)
        return CoupletHighNyquistCheck(sweepIndex: index, elevation: other.elevation, elevationDifference: other.elevation - sweep.elevation,
                                       timeDifference: dt, outbound: outbound, inbound: inbound,
                                       outboundDifference: outbound.map { $0 - m.outbound.velocity },
                                       inboundDifference: inbound.map { $0 - m.inbound.velocity }, moved: abs(moved), nyquist: nyquist)
    }

    struct CoupletAssessment {
        var json: JSONValue
        var reliability: String
        var gateLength: Double
    }

    /// The couplet as JSON with its reliability flags: "low" for POOR dealiasing or a low-confidence gate, 125 m dual-PRF noise,
    /// weak echo, isolated detections, or no supporting couplet (`CoupletContinuity`) — on a dual-PRF sweep an extreme
    /// one unfolding step off its surroundings needs that support most; "moderate" when other caveats apply; "higher"
    /// otherwise.
    func assessCouplet(_ c: MCPCouplet, continuity: CoupletContinuity, minimumDBZ: Double) -> CoupletAssessment {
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
        // The higher-Nyquist sweep of the volume at the extremes: lowers the reliability one step when it disagrees.
        let highNyquistText = c.highNyquist.flatMap { h -> String? in
            guard h.disagrees else { return nil }
            func v(_ x: Double?) -> String { x.map { String(format: "%+.1f", $0) } ?? "none" }
            return String(format: "the %.1f° high-Nyquist sweep (%@%@) reads %@/%@ m/s at the extremes, not %+.1f/%+.1f (more than "
                          + "NI %.1f apart): a folding or noise artefact, or the couplet changed between the sweeps", h.elevation,
                          h.timeDifference.map { String(format: "%+.0f s", $0) } ?? "time unknown",
                          h.moved > 0 ? String(format: ", moved %.1f km with the storm", h.moved / 1000) : "",
                          v(h.outbound), v(h.inbound), m.outbound.velocity, m.inbound.velocity, h.limit)
        }
        let rotational = Self.isRotational(m)
        if !rotational {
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
        // The median of the extreme gates and the midpoint (what min_dbz drops on): flagged when weak but kept.
        if let r = c.reflectivity, r < max(minimumDBZ, 20) {
            flags.append(r.isFinite ? String(format: "weak echo at the couplet (%.0f dBZ < 20 dBZ): likely noise or clear air", r)
                                    : "weak or no echo at the couplet: likely noise or clear air")
        } else if c.reflectivity == nil {
            flags.append("no reflectivity on this sweep: echo at the couplet not checked")
        }
        let severe = flags.contains {
            $0.hasPrefix("dealiasing grade POOR") || $0.hasPrefix("an extreme gate has low") || $0.hasPrefix("125 m")
                || $0.hasPrefix("isolated") || $0.hasPrefix("uncorroborated") || $0.hasPrefix("weak") || $0.hasPrefix("velocity not")
                || $0.hasPrefix("noise at")
        }
        func gateJSON(_ g: CaliperGateCheck, _ check: CoupletCaliper.PeakCheck?, _ echo: CoupletGateEcho) -> JSONValue {
            var o: [String: JSONValue] = ["fold": g.fold.map { .int($0) } ?? .null, "confidence_pct": g.confidence.map { .rounded($0, 0) } ?? .null]
            if let z = echo.dbz { o["dbz"] = z.isFinite ? .rounded(z, 1) : "no echo" }
            if let r = echo.rhohv { o["rhohv"] = .rounded(r, 2) } else if let q = echo.sqi { o["sqi"] = .rounded(q, 2) }
            if let check {
                o["median_around_ms"] = .rounded(check.background, 1)
                if let step = check.dualPRFStep { o["dual_prf_step_ms"] = .rounded(step, 1) }
            }
            return .object(o)
        }
        let grade = model.analysis.analysis(c.key)?.dealias[m.sweepIndex]
        var level = severe ? 0 : flags.allSatisfy { $0.hasPrefix("continuity not checked") } ? 2 : 1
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
            "separation_km": .rounded(m.separation / 1000, 2), "shear_per_s": .rounded(m.shear, 4),
            "sense": .string(m.sense.rawValue), "rotation": .bool(rotational),
            "outbound_gate": gateJSON(gates.outbound, c.outboundCheck, c.outboundEcho),
            "inbound_gate": gateJSON(gates.inbound, c.inboundCheck, c.inboundEcho),
            "high_nyquist_check": c.highNyquist.map { h in
                ["sweep": .int(h.sweepIndex), "elevation_deg": .rounded(h.elevation, 1), "dt_s": h.timeDifference.map { .rounded($0, 0) } ?? .null,
                 "outbound_ms": h.outbound.map { .rounded($0, 1) } ?? .null, "inbound_ms": h.inbound.map { .rounded($0, 1) } ?? .null,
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
        return CoupletAssessment(json: json, reliability: reliability, gateLength: sweep.rangeStep)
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
            if a.halfDeltaV != b.halfDeltaV { return a.halfDeltaV > b.halfDeltaV }
            if a.rotational != b.rotational { return a.rotational }
            return nil
        }
        func before(_ a: CoupletRankKey, _ b: CoupletRankKey) -> Bool? {
            switch rank {
            case "vrot":
                if a.halfDeltaV != b.halfDeltaV { return a.halfDeltaV > b.halfDeltaV }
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

    /// Continuity of a couplet: other volumes (±15 min) with a couplet of the same sense within 6 km, and other sweeps
    /// of the same volume with one; and of those, the ones that support it (`CoupletContinuity`): not a suspected
    /// dual-PRF error and no noise extreme gate (`MCPCouplet.noiseGates`). `among` holds only couplets with echo
    /// (weaker ones are dropped before).
    nonisolated static func continuity(_ c: MCPCouplet, among found: [MCPCouplet], minimumDBZ: Double = 20) -> CoupletContinuity {
        var volumes = Set<String>(), sweeps = Set<Int>()
        var supportingVolumes = Set<String>(), supportingSweeps = Set<Int>()
        for o in found where o.measurement.sense == c.measurement.sense
            && abs(o.time.timeIntervalSince(c.time)) <= 900 && o.midpoint.distanceAndAzimuth(to: c.midpoint).distance <= 6000 {
            let supports = o.measurement.rotationalVelocity >= 0.5 * c.measurement.rotationalVelocity && !o.dualPRFSuspect
                && !o.noisySweep && o.noiseGates(minimumDBZ: minimumDBZ).isEmpty
            if o.key != c.key {
                volumes.insert(o.key)
                if supports { supportingVolumes.insert(o.key) }
            } else if o.measurement.sweepIndex != c.measurement.sweepIndex {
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
            let panel = try panelImage(stem: "\(loaded.siteID)-\(Self.fileTime(loaded.time))Z-vad") { url in
                try AnalysisCharts.writeImage(size: CGSize(width: 520, height: 330), to: url) { ctx, rect in
                    AnalysisCharts.drawVAD(ctx, rect: rect, series: series, current: loaded.time, siteHeight: loaded.volume.site.height,
                                           motion: analysis.motion, motionTitle: "storm motion " + analysis.motionTitle)
                }
            }
            if case .object(var o) = result { o["image"] = .string(panel.path); result = .object(o) }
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
