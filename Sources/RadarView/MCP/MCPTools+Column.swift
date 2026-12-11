import CoreGraphics
import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import UniformTypeIdentifiers

// MARK: MCP (M7)

/// A value of `column_history`: its volume (index in the columns) and sweep.
nonisolated struct ColumnEdgeKey: Hashable, Sendable {
    var column: Int
    var sweep: Int
}

/// `column_history` (time–height history of a point), `sweep_data` (numbers of a sweep region as CSV) and
/// `local_wind_profile` (VVP over a circle).
extension MCPToolbox {
    func columnTools() -> [MCPTool] {
        [
            tool("column_history", "Time–height history of a point",
                 """
                 Per loaded volume and PPI sweep (repeated elevations too): stat of a quantity over the gates near a \
                 point (radius_km), with the beam-centre height (km MSL; beams ~1 km wide at 60 km), gate length \
                 and where the maximum is. first_echo_aloft: echo aloft before it reaches the lowest beam (a new \
                 updraft). Values within half a beam width of the circle's edge are marked edge_sensitive (*).
                 """,
                 input: Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Gate centres within this distance", minimum: 0.25, maximum: 30, default: 3),
                    "start": Self.utcTime("First time (default: all loaded)."),
                    "end": Schema.string("Last time, as start", maxLength: 40),
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "quantity": Schema.string("Quantity (default DBZH)", maxLength: 20),
                    "azimuths": Schema.string("measured: ODIM startazA/stopazA; nominal: ray i = [i, i+1]°, as simple scripts "
                                              + "assume", enum: ["measured", "nominal"],
                                              default: "measured"),
                    "stat": Schema.string("max: the largest value (with its position); p90: the 90th percentile", enum: ["max", "p90"],
                                          default: "max"),
                    "first_echo_dbz": Schema.number("Reflectivity that counts as echo for first_echo_aloft", minimum: 5, maximum: 60, default: 30),
                    "nearest_echo_dbz": Schema.number("Distance/bearing to nearest gate ≥ this (and stroke)"),
                    "nearest_echo_elevation": Schema.number("Its sweep (default lowest 500 m)"),
                    "image": Schema.boolean("Also render a time–height image", default: false),
                    "filename": Schema.string("Image file name in the output folder", pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", maxLength: 100),
                    "detail": Schema.string("full adds per-sweep gate positions and edge.values", enum: ["summary", "table", "full"], default: "table"),
                 ], required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.columnHistory(args, ctx)
            },
            tool("sweep_data", "Export a sweep region as numbers",
                 """
                 Writes one sweep's gates in a box or circle around a point to CSV in the output folder: lat, lon, ground and slant range, azimuth, beam height (km MSL), ray, bin, one \
                 column per quantity (empty = no data, "undetect" = no echo). Returns the path and per-quantity \
                 statistics.
                 """,
                 input: Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "width_km": Schema.number("Box width (east–west, in the radar's map plane)", minimum: 0.5, maximum: 400),
                    "height_km": Schema.number("Box height (north–south; default the width)", minimum: 0.5, maximum: 400),
                    "radius_km": Schema.number("Circle instead of a box", minimum: 0.5, maximum: 200),
                    "time": Self.utcTime("Nearest volume (default: the one shown)."),
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "sweep": Schema.integer("Sweep index (file order; see sweep_summary)", minimum: 0, maximum: 60),
                    "elevation": Schema.number("Or the PPI sweep nearest this elevation (default: the lowest)", minimum: -2, maximum: 90),
                    "quantities": Schema.array(["type": "string", "maxLength": .number(20)],
                                               "Quantities (default DBZH, VRADH, VRADDH, VCONF, VFOLD)", maxItems: 16),
                    "max_gates": Schema.integer("Refuse larger regions", minimum: 100, maximum: 500_000, default: 250_000),
                    "filename": Schema.string("CSV file name in the output folder", pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", maxLength: 100),
                 ], required: ["lat", "lon"]),
                 annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false)) { box, args, ctx in
                try await box.sweepData(args, ctx)
            },
            tool("local_wind_profile", "Wind profile over a circle (VVP)",
                 """
                 Per layer over a circle: a VVP fit of the dealiased velocity of every PPI sweep to a uniform (or, \
                 with linear, linear) wind: from, speed, u, v with standard errors, along- and across-beam components, and divergence and deformation (1e-4 s⁻¹). \
                 Failed layers say why. The across-beam component carries a vorticity bias: trust \
                 the along-beam one more.
                 """,
                 input: Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Circle radius", minimum: 2, maximum: 100, default: 20),
                    "time": Self.utcTime("Nearest volume (default: the one shown)."),
                    "radar": Schema.string("Radar id", maxLength: 40),
                    "top_km": Schema.number("Highest layer top (km MSL)", minimum: 1, maximum: 15, default: 8),
                    "layer_km": Schema.number("Layer thickness", minimum: 0.25, maximum: 2, default: 0.5),
                    "linear": Schema.boolean("Try the linear model", default: true),
                    "min_dbz": Schema.number("Echo mask: only gates with at least this reflectivity (omit: all)", minimum: -20, maximum: 40),
                 ], required: ["lat", "lon"]),
                 annotations: .reading) { box, args, ctx in
                try await box.localWindProfile(args, ctx)
            },
        ]
    }

    // MARK: New updrafts (list_cells, cell_track)

    /// Where to look for a new updraft: a cell (or track point) at a time.
    struct UpdraftProbe: Sendable {
        var key: Int
        var time: Date
        var centre: LatLon
        /// Footprint, km².
        var area: Double
    }

    /// A new updraft found in a cell: the column point and `ColumnHistory.firstEchoAloft` there.
    struct UpdraftFinding: Sendable {
        var point: LatLon
        var result: ColumnHistory.FirstEchoAloft
    }

    /// Echo aloft before low-level echo anywhere in a cell (also inside a cell that already exists, or that a new
    /// cell merged into): 3 km columns on a 3 km grid over the cell's footprint (equivalent radius + 3 km, at least
    /// 4 km) in the volumes from 30 min before to 15 min after the probe's time, at `threshold` (the cell threshold
    /// − 5 dBZ, at least 15: the first echo precedes the cell), through `ColumnHistory.firstEchoAloft` with
    /// `updraftGrowth`: the echo must grow over the next two volumes. The first echo must be at or before the probe's
    /// time, and no weak overhang: no grid neighbour (3 km, diagonals included) had more than `overhangMargin` dB more
    /// on that sweep then (the overhang of a core next to it falls off steeply away from the core; trombi's 13:15
    /// first echo, 38 dBZ, had 40–42 dBZ 3 km west and is kept). Findings within 10 min and 8 km of each other are
    /// one updraft (`merge`); each probe keeps its `maximumUpdrafts` latest, by time.
    nonisolated static func scanUpdrafts(_ probes: [UpdraftProbe], frames: [(time: Date, volume: RadarVolume)],
                                         threshold: Double, isCancelled: () -> Bool = { false }) -> [Int: [UpdraftFinding]] {
        var out: [Int: [UpdraftFinding]] = [:]
        let spacing = 3000.0, columnRadius = 3000.0
        for probe in probes where !isCancelled() {
            let window = frames.filter { $0.time >= probe.time.addingTimeInterval(-1800) && $0.time <= probe.time.addingTimeInterval(900) }
            guard window.count >= 3 else { continue }
            let reach = max(4000, (max(0, probe.area) * 1e6 / .pi).squareRoot() + 3000)
            let steps = Int((reach / spacing).rounded(.down))
            func point(_ i: Int, _ j: Int) -> LatLon {
                let dx = Double(i) * spacing, dy = Double(j) * spacing
                let distance = (dx * dx + dy * dy).squareRoot()
                return distance == 0 ? probe.centre : probe.centre.destination(azimuth: atan2(dx, dy) * 180 / .pi, distance: distance)
            }
            // One frame's column at a grid point, sampled once.
            var cache: [SIMD3<Int>: [ColumnHistory.SweepSample]] = [:]
            func samples(_ i: Int, _ j: Int, frame f: Int) -> [ColumnHistory.SweepSample] {
                let key = SIMD3(i, j, f)
                if let cached = cache[key] { return cached }
                let sampled = ColumnHistory.sample(volume: window[f].volume, centre: point(i, j), radius: columnRadius)
                cache[key] = sampled
                return sampled
            }
            var found: [UpdraftFinding] = []
            for i in -steps...steps {
                for j in -steps...steps {
                    let dx = Double(i) * spacing, dy = Double(j) * spacing
                    guard (dx * dx + dy * dy).squareRoot() <= reach else { continue }
                    let columns = window.indices.map { f in ColumnHistory.Column(time: window[f].time, sweeps: samples(i, j, frame: f)) }
                    guard let r = ColumnHistory.firstEchoAloft(columns, threshold: threshold, minimumGrowth: updraftGrowth),
                          r.time <= probe.time, let f = window.firstIndex(where: { $0.time == r.time }) else { continue }
                    let neighbours = [(-1, -1), (-1, 0), (-1, 1), (0, -1), (0, 1), (1, -1), (1, 0), (1, 1)]
                    let isMaximum = neighbours.allSatisfy { d in
                        let v = samples(i + d.0, j + d.1, frame: f).first { $0.sweepIndex == r.sweepIndex }?.weatherValue
                        return (v ?? -.infinity) <= r.value + overhangMargin
                    }
                    guard isMaximum else { continue }
                    found = merge(found, [UpdraftFinding(point: point(i, j), result: r)])
                }
            }
            if !found.isEmpty { out[probe.key] = Array(found.suffix(maximumUpdrafts)) }
        }
        return out
    }

    /// The growth a first echo aloft must show (dB over the next two volumes, `ColumnHistory.firstEchoAloft`).
    nonisolated static let updraftGrowth = 5.0
    /// How much more a neighbouring column may have on the first echo's sweep (dB) before the echo counts as the
    /// overhang of a core beside it.
    nonisolated static let overhangMargin = 6.0
    /// Distinct updrafts kept per cell (the latest).
    nonisolated static let maximumUpdrafts = 3

    /// `a` and `b` as one list of distinct updrafts: first echoes within 10 min and 8 km of each other are one
    /// updraft, the earliest kept (the stronger at the same time); by time. A later first echo is a new updraft when
    /// the earlier one's echo had already reached the lowest beam by then (trombi: 13:05 reached it at 13:10, 5 km
    /// from the first echo aloft of 13:15).
    nonisolated static func merge(_ a: [UpdraftFinding], _ b: [UpdraftFinding]) -> [UpdraftFinding] {
        var out: [UpdraftFinding] = []
        for f in (a + b).sorted(by: { $0.result.time < $1.result.time }) {
            if let k = out.firstIndex(where: { o in
                f.result.time.timeIntervalSince(o.result.time) <= 600
                    && (o.result.lowestBeamTime.map { f.result.time < $0 } ?? true)
                    && o.point.distanceAndAzimuth(to: f.point).distance <= 8000 }) {
                let o = out[k].result
                if f.result.time < o.time || (f.result.time == o.time && f.result.value > o.value) { out[k] = f }
            } else {
                out.append(f)
            }
        }
        return out.sorted { ($0.result.time, -$0.result.value) < ($1.result.time, -$1.result.value) }
    }

    /// `scanUpdrafts` off the main actor for the probes, keyed by probe key; `json(_:threshold:)` describes one.
    func newUpdrafts(run: MCPCellRun, probes: [UpdraftProbe]) async throws -> (found: [Int: [UpdraftFinding]], threshold: Double) {
        guard !probes.isEmpty else { return ([:], 0) }
        let byKey = Dictionary(model.volumes.map { ($0.key, $0.volume) }, uniquingKeysWith: { a, _ in a })
        let frames = run.keys.indices.compactMap { i in byKey[run.keys[i]].map { (time: run.times[i], volume: $0) } }
        let echo = max(15, run.threshold - 5)
        // A cancelled call stops scanning at the next probe (`offMain` then throws).
        let found = try await Self.offMain { flag in Self.scanUpdrafts(probes, frames: frames, threshold: echo, isCancelled: { flag.isSet }) }
        return (found, echo)
    }

    static func updraftJSON(_ finding: UpdraftFinding, threshold echo: Double) -> JSONValue {
            let f = finding.result
            var text = String(format: "new updraft near %@: first echo ≥ %.0f dBZ at %.1f km at %@", finding.point.description, echo,
                              f.height / 1000, ISOTime.string(f.time))
            if let t = f.lowestBeamTime, let d = f.delay {
                text += String(format: ", reached the lowest beam (%.1f km) %.0f min later (%@)", (f.lowestBeamHeight ?? 0) / 1000, d / 60, ISOTime.string(t))
            } else {
                text += "; not at the lowest beam by the last volume"
            }
            return [
                "at": finding.point.json, "first_echo_time": Self.iso(f.time), "first_echo_height_km_msl": .rounded(f.height / 1000, 2),
                "first_echo_dbz": .rounded(f.value, 1), "first_echo_elevation_deg": .rounded(f.elevation, 1), "threshold_dbz": .number(echo),
                "lowest_beam_time": Self.iso(f.lowestBeamTime), "delay_min": f.delay.map { .rounded($0 / 60, 0) } ?? .null, "text": .string(text),
            ]
    }

    // MARK: local_wind_profile

    func localWindProfile(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        guard let point = args.point() else { throw ToolFailure("lat and lon are required.") }
        let loaded = try await analysisVolume(args, context, analysed: true)
        var options = LocalVVP.Options()
        options.top = (args.double("top_km") ?? 8) * 1000
        options.layerThickness = (args.double("layer_km") ?? 0.5) * 1000
        options.fitLinear = args.bool("linear") ?? true
        if let z = args.double("min_dbz") {
            options.maskQuantity = .dbzh
            options.maskMinimum = z
        }
        let radius = (args.double("radius_km") ?? 20) * 1000
        let volume = loaded.volume
        let opts = options
        await context.progress(0.3, of: 1, "Fitting the wind over the circle")
        // One fit, not interruptible: a cancelled call still ends when it does, then throws.
        let result = try await Self.offMain { _ in LocalVVP.profile(volume: volume, centre: point, radius: radius, options: opts) }
        func e4(_ v: Double?) -> JSONValue { v.map { .rounded($0 * 1e4, 2) } ?? .null }
        let layers: [JSONValue] = result.layers.map { l in
            var o: [String: JSONValue] = [
                "bottom_km": .rounded(l.bottom / 1000, 2), "top_km": .rounded(l.top / 1000, 2), "height_km_msl": .rounded(l.height / 1000, 2),
                "model": .string(l.model.rawValue),
                "from_deg": .rounded(l.wind.directionFrom, 0), "speed_ms": .rounded(l.wind.speed, 1),
                "u_ms": .rounded(l.wind.u, 1), "v_ms": .rounded(l.wind.v, 1),
                "se_u_ms": .rounded(l.standardErrorU, 2), "se_v_ms": .rounded(l.standardErrorV, 2),
                "along_beam_ms": .rounded(l.radial, 1), "se_along_beam_ms": .rounded(l.standardErrorRadial, 2),
                "across_beam_ms": .rounded(l.crossBeam, 1), "se_across_beam_ms": .rounded(l.standardErrorCrossBeam, 2),
                "rms_ms": .rounded(l.rms, 2), "gates": .int(l.gates), "rejected_gates": .int(l.rejectedGates),
                "independent_samples": .int(l.independentSamples), "sweeps": .array(l.sweeps.map { .int($0) }),
                "azimuth_span_deg": .rounded(l.azimuthSpan, 0),
            ]
            if l.model == .linear {
                o["divergence_1e4_per_s"] = e4(l.divergence)
                o["se_divergence_1e4_per_s"] = e4(l.divergenceError)
                o["stretching_deformation_1e4_per_s"] = e4(l.stretchingDeformation)
                o["shearing_deformation_1e4_per_s"] = e4(l.shearingDeformation)
            }
            if !l.notes.isEmpty { o["notes"] = .array(l.notes.map { .string($0) }) }
            return .object(o)
        }
        let rejected: [JSONValue] = result.rejected.map {
            ["bottom_km": .rounded($0.bottom / 1000, 2), "top_km": .rounded($0.top / 1000, 2), "gates": .int($0.gates),
             "azimuth_span_deg": .rounded($0.azimuthSpan, 0), "reason": .string($0.reason)]
        }
        let smallest = Self.smallestVVPRadius(result, radius: radius, minimumSpan: options.minimumAzimuthSpan,
                                              beamWidth: volume.beamWidthH ?? volume.beamWidthV ?? 1)
        let object: JSONValue = [
            "radar": .string(loaded.siteID), "time": Self.iso(loaded.time), "centre": point.json, "radius_km": .rounded(radius / 1000, 1),
            "smallest_radius_km": smallest.map { .rounded($0 / 1000, 1) } ?? .null,
            "range_from_radar_km": .rounded(result.groundRange / 1000, 1), "azimuth_from_radar_deg": .rounded(result.azimuth, 0),
            "velocity_quantities": .array(result.velocityQuantities.map { .string($0.name) }),
            "layers": .array(layers), "rejected_layers": .array(rejected), "notes": .array(result.notes.map { .string($0) }),
            "method": .string("VVP (Waldteufel & Corbin 1979): least-squares fit of the radial velocity of the gates inside the circle and layer "
                              + "to a uniform wind or a linear field (u, v at the centre; ∂u/∂x, ∂v/∂y and the shearing deformation), with outlier "
                              + "rejection; standard errors inflated for correlated neighbouring gates. Vertical motion and fall speed are ignored."),
            "caveats": .array([
                "Single-Doppler data cannot see vorticity: the across-beam component is biased by ζ·d/2 (3 m/s per 1e-4 s⁻¹ at 60 km). The along-beam component is not.",
                "Errors across the beam are much larger than along it; upper layers often see only part of the circle.",
                "The fit mixes several minutes of sweeps and the whole layer depth.",
                "RadarView is decision support, not a warning product.",
            ].map { .string($0) }),
        ]
        var summary = String(format: "VVP over %.0f km around %@ (%.0f km from %@ at %@): ", radius / 1000, point.description, result.groundRange / 1000,
                             loaded.siteID, ISOTime.string(loaded.time))
        if result.layers.isEmpty {
            summary += "no layer could be fitted" + (result.rejected.first.map { " (e.g. \($0.reason))" } ?? "") + "."
        }
        if let smallest {
            summary += String(format: " At %.0f km from the radar a %.0f° azimuth span needs radius_km ≥ %.1f (smallest_radius_km)%@.",
                              result.groundRange / 1000, options.minimumAzimuthSpan, smallest / 1000,
                              smallest <= radius ? "; here echo does not fill the circle, so a larger radius may not help" : "")
        }
        if !result.layers.isEmpty {
            summary += result.layers.prefix(8).map { l in
                String(format: "%.1f km %03.0f°/%.0f m/s", l.height / 1000, l.wind.directionFrom, l.wind.speed)
                    + (l.divergence.map { String(format: " div %+.1f", $0 * 1e4) } ?? "")
            }.joined(separator: "; ") + (result.layers.count > 8 ? " …" : "") + " (divergence in 1e-4 s⁻¹)."
        }
        return .data(summary, object)
    }

    /// The smallest circle radius (m, up in 0.5 km steps) whose gates would span `minimumSpan` degrees as seen from the
    /// radar, when layers failed for a narrow span: the larger of the filled circle's need at this range
    /// (R·sin((span + beam width)/2): gate centres stop half a ray inside the edge) and the radius scaled by the widest
    /// span the rejected layers reached (echo that fills only part of the circle). Nil when no layer failed for it.
    nonisolated static func smallestVVPRadius(_ result: LocalVVP.Result, radius: Double, minimumSpan: Double, beamWidth: Double) -> Double? {
        let narrow = result.rejected.filter { $0.azimuthSpan > 0 && $0.azimuthSpan < minimumSpan }
        guard !narrow.isEmpty, result.groundRange > 0 else { return nil }
        let filled = result.groundRange * sin((minimumSpan + beamWidth) / 2 * .pi / 180)
        let widest = narrow.map(\.azimuthSpan).max() ?? minimumSpan
        let scaled = radius * sin(minimumSpan / 2 * .pi / 180) / sin(max(1, widest) / 2 * .pi / 180)
        return min(100_000, (max(filled, scaled) / 500).rounded(.up) * 500)
    }

    // MARK: column_history

    func columnHistory(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        guard let point = args.point() else { throw ToolFailure("lat and lon are required.") }
        let start = try parseTime(args.string("start"), name: "start")
        let end = try parseTime(args.string("end"), name: "end", relativeTo: start)
        try await waitForLoad(.range(start, end), context: context)
        let radar = try radar(args.string("radar"))
        let list = volumes(of: radar).filter { v in (start.map { v.time >= $0.addingTimeInterval(-60) } ?? true)
            && (end.map { v.time <= $0.addingTimeInterval(60) } ?? true) }
        guard !list.isEmpty else { throw ToolFailure("No volume of \(radar) in that range (loaded: \(timeSpan(volumes(of: radar)))).") }
        let radius = (args.double("radius_km") ?? 3) * 1000
        let detail = args.string("detail") ?? "table"
        var options = ColumnHistory.Options()
        options.quantity = Quantity((args.string("quantity") ?? "DBZH").uppercased())
        options.statistic = ColumnHistory.Statistic(rawValue: args.string("stat") ?? "max") ?? .max
        options.nominalAzimuths = args.string("azimuths") == "nominal"
        // Low-confidence dimming (⌥⇧V) on: the samples say whether they rest on a low-confidence gate (the image dims them).
        let dim = model.lowConfidenceDim(options.quantity)
        options.confidence = dim.map { ($0.quantity, $0.below) }
        if [Quantity.dealiasedVelocity, .velocityFoldNumber, .dealiasingConfidence].contains(options.quantity) {
            try await waitForAnalysis(list.map(\.key), context: context, releasingGate: true)
        }
        let inputs = list.compactMap { v in model.volumes.first { $0.key == v.key } }.map { (time: $0.time, volume: $0.volume) }
        await context.progress(0, of: 1, "Sampling \(inputs.count) volumes")
        let opts = options
        // A cancelled call stops at the next volume (`offMain` then throws).
        let columns = try await Self.offMain { flag in
            Array(inputs.lazy.prefix { _ in !flag.isSet }
                .map { ColumnHistory.Column(time: $0.time, sweeps: ColumnHistory.sample(volume: $0.volume, centre: point, radius: radius, options: opts)) })
        }
        guard columns.contains(where: { !$0.sweeps.isEmpty }) else {
            throw ToolFailure("No PPI sweep of \(radar) carries \(options.quantity.name) in that range.")
        }
        let site = LatLon(list[0].volume.site)
        let polar = site.distanceAndAzimuth(to: point)
        let isReflectivity = QuantityFamily(options.quantity) == .reflectivity
        let threshold = args.double("first_echo_dbz") ?? 30
        let first = isReflectivity ? ColumnHistory.firstEchoAloft(columns, threshold: threshold) : nil
        // A short-gate sweep sharing the lowest 500 m sweep's beam is not the lowest beam: say when it would have blocked the rule.
        let shortGateBlock: String? = isReflectivity && first != nil
            && ColumnHistory.firstEchoAloft(columns, threshold: threshold, shortGateLowest: true)?.time != first?.time
            ? columns.lazy.compactMap { c -> String? in
                guard let s = ColumnHistory.lowestBeam(c, shortGate: true), let l = ColumnHistory.lowestBeam(c), s.sweepIndex != l.sweepIndex,
                      let v = s.weatherValue, v >= threshold, (l.weatherValue ?? -.infinity) < threshold else { return nil }
                return String(format: "the %.1f° %.0f m sweep (%.0f dBZ at %@, %.1f° %.0f m %@) would have blocked it as the lowest beam",
                              s.elevation, s.gateLength, v, ISOTime.string(c.time), l.elevation, l.gateLength,
                              l.weatherValue.map { String(format: "%.0f", $0) } ?? "no echo")
            }.first : nil

        // Edge sensitivity: a value whose gate lies within half a beam width (across the beam, at the point's range) of
        // the circle's edge depends on where each beam is taken to point (the azimuth convention, the beam width): it
        // is flagged, with the same statistic over the circle shrunk by that half width (`inner`).
        let beamWidth = list[0].volume.beamWidthH ?? list[0].volume.beamWidthV ?? 1.0
        let halfBeam = polar.distance * tan(beamWidth / 2 * .pi / 180)
        let innerRadius = radius - halfBeam
        let inner: [[ColumnHistory.SweepSample]]? = innerRadius >= 100
            ? try await Self.offMain { flag in
                Array(inputs.lazy.prefix { _ in !flag.isSet }.map { ColumnHistory.sample(volume: $0.volume, centre: point, radius: innerRadius, options: opts) })
            } : nil
        let edge = Self.edgeSensitive(columns, inner: inner, site: site, centre: point, radius: radius, halfBeam: halfBeam)
        let offset = columns.lazy.compactMap { c in c.sweeps.first.map { (c.time, $0.sweepIndex) } }.first.flatMap { t, s in
            inputs.first { $0.time == t }.flatMap { Self.azimuthOffset($0.volume.sweeps[s]) }
        }

        func km(_ m: Double?) -> JSONValue { m.map { .rounded($0 / 1000, 2) } ?? .null }
        let volumesJSON: [JSONValue] = columns.enumerated().map { k, c in
            ["time": Self.iso(c.time), "sweeps": .array(c.sweeps.map { s in
                var o: [String: JSONValue] = [
                    "sweep": .int(s.sweepIndex), "elevation_deg": .rounded(s.elevation, 2), "gate_length_m": .rounded(s.gateLength, 0),
                    "nyquist_ms": .finite(s.nyquist), "beam_height_km_msl": km(s.centreHeight),
                    "value": s.value.map { .rounded($0, 1) } ?? .null,
                    "gates": .int(s.gates), "value_gates": .int(s.valueGates), "no_echo_gates": .int(s.noEchoGates),
                ]
                if let r = s.heightRange { o["height_range_km_msl"] = [km(r.lowerBound), km(r.upperBound)] }
                if options.statistic != .max { o["max"] = s.maximum.map { .rounded($0, 1) } ?? .null }
                if let at = s.maximumLocation {
                    o["max_at"] = at.json
                    o["max_height_km_msl"] = km(s.maximumHeight)
                    o["max_range_km"] = km(s.maximumGroundRange)
                }
                if let d = s.sameElevationAs { o["same_elevation_as_sweep"] = .int(d) }
                if let low = s.lowConfidence { o["low_confidence"] = .bool(low) }
                if s.pointTargetGates > 0 {
                    o["point_target_gates"] = .int(s.pointTargetGates)
                    o["value_without_point_targets"] = s.weatherValue.map { .rounded($0, 1) } ?? .null
                }
                if (s.highPRF ?? 0) > 0, (s.lowPRF ?? 0) > 0, s.highPRF != s.lowPRF { o["dual_prf"] = true }
                if let t = s.startTime { o["start"] = Self.iso(t) }
                if let e = edge[ColumnEdgeKey(column: k, sweep: s.sweepIndex)] {
                    o["edge_sensitive"] = true
                    o["edge_margin_km"] = .rounded(e.margin / 1000, 2)
                    o["inner_value"] = e.inner.map { .rounded($0, 1) } ?? "none"
                }
                return .object(o)
            })]
        }
        // A table like the case study's: one row per sweep type (elevation and gate length), one value per time.
        struct RowKey: Hashable { var elevation: Double; var gate: Double }
        var rowKeys: [RowKey] = []
        for c in columns {
            for s in c.sweeps {
                let k = RowKey(elevation: (s.elevation * 10).rounded() / 10, gate: s.gateLength)
                if !rowKeys.contains(k) { rowKeys.append(k) }
            }
        }
        rowKeys.sort { ($0.elevation, $0.gate) < ($1.elevation, $1.gate) }
        let hhmm = DateFormatter()
        hhmm.locale = Locale(identifier: "en_US_POSIX")
        hhmm.timeZone = TimeZone(identifier: "UTC")
        hhmm.dateFormat = "HH:mm"
        var tableLines: [String] = ["times (UTC): " + columns.map { hhmm.string(from: $0.time) }.joined(separator: " ")]
        var tableJSON: [JSONValue] = []
        var pointTargetValues: [(time: Date, sample: ColumnHistory.SweepSample)] = []
        for k in rowKeys {
            var heights: [Double] = []
            var flagged: [Bool] = []
            let values: [String] = columns.enumerated().map { n, c in
                guard let s = c.sweeps.first(where: { (($0.elevation * 10).rounded() / 10, $0.gateLength) == (k.elevation, k.gate) }) else {
                    flagged.append(false)
                    return "·"
                }
                heights.append(s.centreHeight)
                let sensitive = edge[ColumnEdgeKey(column: n, sweep: s.sweepIndex)] != nil
                flagged.append(sensitive)
                if s.valueIsPointTarget { pointTargetValues.append((c.time, s)) }
                return s.value.map { String(format: "%.0f", $0) + (sensitive ? "*" : "") + (s.valueIsPointTarget ? "†" : "") } ?? "–"
            }
            let h = heights.isEmpty ? 0 : heights.reduce(0, +) / Double(heights.count)
            tableLines.append(String(format: "%4.1f° %3.0f m %4.1f km: ", k.elevation, k.gate, h / 1000) + values.joined(separator: " "))
            var row: [String: JSONValue] = [
                "elevation_deg": .rounded(k.elevation, 1), "gate_length_m": .rounded(k.gate, 0), "beam_height_km_msl": .rounded(h / 1000, 2),
                "values": .array(columns.map { c in
                    c.sweeps.first { (($0.elevation * 10).rounded() / 10, $0.gateLength) == (k.elevation, k.gate) }?.value
                        .map { .rounded($0, 1) } ?? .null
                }),
            ]
            if flagged.contains(true) { row["edge_sensitive"] = .array(flagged.map { .bool($0) }) }
            tableJSON.append(.object(row))
        }
        let convention = options.nominalAzimuths ? "nominal" : "measured"
        let offsetText = offset.map { o in
            String(format: "this radar's measured ray centres are %.2f° %@ of the nominal ones", abs(o), o < 0 ? "counter-clockwise" : "clockwise")
        }
        let edgeList: [JSONValue] = edge.keys.sorted { ($0.column, $0.sweep) < ($1.column, $1.sweep) }.compactMap { key in
            guard let e = edge[key], let s = columns[key.column].sweeps.first(where: { $0.sweepIndex == key.sweep }), let v = s.value else { return nil }
            return ["time": Self.iso(columns[key.column].time), "sweep": .int(s.sweepIndex), "elevation_deg": .rounded(s.elevation, 2),
                    "gate_length_m": .rounded(s.gateLength, 0), "value": .rounded(v, 1), "edge_margin_km": .rounded(e.margin / 1000, 2),
                    "inner_value": e.inner.map { .rounded($0, 1) } ?? "none"]
        }
        // The edge values in short (all a `table` or `summary` call gets of them): when, and by how much the shrunk
        // circle's value differs.
        let edgeTimes = edgeList.compactMap { $0["time"]?.stringValue }
        let edgeChanges = edgeList.compactMap { e in e["value"]?.doubleValue.flatMap { v in e["inner_value"]?.doubleValue.map { v - $0 } } }
        var result: [String: JSONValue] = [
            "radar": .string(radar), "point": point.json, "radius_km": .rounded(radius / 1000, 2),
            "range_from_radar_km": .rounded(polar.distance / 1000, 1), "azimuth_from_radar_deg": .rounded(polar.azimuth, 0),
            "quantity": .string(options.quantity.name), "stat": .string(options.statistic.rawValue),
            "azimuths": .string(options.nominalAzimuths ? "nominal (ray i = [i, i+1]°)" : "measured (ODIM startazA/stopazA)"),
            "azimuth_convention": [
                "used": .string(convention),
                "measured": "the ray azimuths the file states (ODIM startazA/stopazA): where the antenna pointed; the default and the truthful one",
                "nominal": "ray i taken as [i, i+1]°, as simple scripts assume; for comparing with them",
                "measured_minus_nominal_deg": offset.map { .rounded($0, 2) } ?? .null,
                "note": .string((offsetText.map { $0.prefix(1).uppercased() + $0.dropFirst() + ". " } ?? "")
                                + "An offset moves gates sideways by range × offset (0.5 km for 0.44° at 70 km), so echo near the "
                                + "circle's edge can fall in or out with the convention: see edge_sensitive."),
            ],
            "detail": .string(detail),
            "edge": [
                "half_beam_km": .rounded(halfBeam / 1000, 2), "inner_radius_km": innerRadius >= 100 ? .rounded(innerRadius / 1000, 2) : .null,
                "count": .int(edgeList.count),
                "first": edgeTimes.first.map { .string($0) } ?? .null, "last": edgeTimes.last.map { .string($0) } ?? .null,
                "value_minus_inner": edgeChanges.isEmpty ? .null : [.rounded(edgeChanges.min()!, 1), .rounded(edgeChanges.max()!, 1)],
                "inner_none": .int(edgeList.count - edgeChanges.count),
                "rule": .string("A value whose gate (the maximum's) lies within half a beam width of the circle's edge (across the beam at the "
                                + "point's range) is edge_sensitive (* in the table): it depends on where the beam is taken to point. "
                                + "inner_value is the same statistic within radius − half a beam width (\"none\": no value there)."),
                "values": .array(edgeList),
            ],
            "times": .array(columns.map { Self.iso($0.time) }),
            "table": .array(tableJSON), "volumes": .array(volumesJSON),
            "method": .string("Gate centres (\(convention) ray azimuths, 4/3-earth beam) within radius_km of the point in the radar's map plane; "
                              + "no echo and no data are not values. Heights: beam centre at the point, km MSL. Every PPI sweep is listed; "
                              + "same_elevation_as_sweep marks a second sweep at an elevation (another gate length or PRF)."),
            "caveats": .array([
                "Beam-centre heights: the beam is about 1 km wide at 60 km and the gaps between elevations are not sampled.",
                "A cell moving through the circle changes the column; use a radius that covers the cell, or follow it with cell_track.",
                "RadarView is decision support, not a warning product.",
            ].map { .string($0) }),
        ]
        var summary = "Column within \(Self.kilometresText(radius)) of \(point) (\(String(format: "%.0f km", polar.distance / 1000)) from \(radar)), "
            + "\(options.statistic.rawValue) \(options.quantity.name) per sweep (\(convention) ray azimuths"
            + (offsetText.map { "; " + $0 } ?? "") + "):\n" + tableLines.joined(separator: "\n")
        if !edgeList.isEmpty {
            // The summary names the values that change by 3 dB or more (or vanish) inside the shrunk circle; the
            // result lists them all.
            let changed = edgeList.compactMap { e -> String? in
                guard let t = e["time"]?.stringValue, let el = e["elevation_deg"]?.doubleValue, let v = e["value"]?.doubleValue else { return nil }
                let inner = e["inner_value"]?.doubleValue
                guard inner.map({ v - $0 >= 3 }) ?? true else { return nil }
                return String(format: "%@ %.1f° %.0f (%@ within %.1f km)", String(t.dropFirst(11).prefix(5)) + "Z", el, v,
                              inner.map { String(format: "%.0f", $0) } ?? "none", innerRadius / 1000)
            }
            summary += String(format: "\n* edge-sensitive: %d value(s) whose gate is within half a beam width (%.1f km) of the circle's edge",
                              edgeList.count, halfBeam / 1000)
                + (changed.isEmpty ? "; none changes by 3 dB or more inside." : "; changing by 3 dB or more inside: " + changed.joined(separator: ", ") + ".")
        }
        if !pointTargetValues.isEmpty {
            // A point target (ship, clutter) is a sweep's maximum: first_echo_aloft reads that sweep without it.
            let listed = pointTargetValues.prefix(6).map { p in
                String(format: "%@ %.1f° %.0f m %.0f → %@", String(ISOTime.string(p.time).dropFirst(11).prefix(5)) + "Z", p.sample.elevation,
                       p.sample.gateLength, p.sample.value ?? 0, p.sample.weatherValue.map { String(format: "%.0f", $0) } ?? "none")
            }
            summary += "\n† point target (rule in point_targets), the value without it: " + listed.joined(separator: ", ")
                + (pointTargetValues.count > 6 ? " …" : "") + "; first_echo_aloft uses the values without point targets."
            result["point_targets"] = [
                "rule": .string(PointTargetFilter.rule),
                "values": .array(pointTargetValues.map { p in
                    ["time": Self.iso(p.time), "elevation_deg": .rounded(p.sample.elevation, 2), "gate_length_m": .rounded(p.sample.gateLength, 0),
                     "value": p.sample.value.map { .rounded($0, 1) } ?? .null, "gates": .int(p.sample.pointTargetGates),
                     "without": p.sample.weatherValue.map { .rounded($0, 1) } ?? .null]
                }),
            ]
        }
        if isReflectivity {
            if let f = first {
                var text = String(format: "first echo ≥ %.0f dBZ aloft at %.1f km (%.1f°, %.0f dBZ) at %@, none aloft at %@", threshold,
                                  f.height / 1000, f.elevation, f.value, ISOTime.string(f.time), f.previousTime.map { ISOTime.string($0) } ?? "?")
                if let t = f.lowestBeamTime, let h = f.lowestBeamHeight, let d = f.delay {
                    text += String(format: "; reached the lowest beam (%.1f km) at %@, %.0f min later: a new updraft", h / 1000, ISOTime.string(t), d / 60)
                } else {
                    text += "; the lowest beam had not reached it by the last volume"
                }
                if let shortGateBlock { text += "; " + shortGateBlock }
                result["first_echo_aloft"] = [
                    "time": Self.iso(f.time), "height_km_msl": .rounded(f.height / 1000, 2), "elevation_deg": .rounded(f.elevation, 2),
                    "value": .rounded(f.value, 1), "previous_time": Self.iso(f.previousTime),
                    "lowest_beam_time": Self.iso(f.lowestBeamTime), "lowest_beam_height_km_msl": km(f.lowestBeamHeight),
                    "lowest_beam_value": f.lowestBeamValue.map { .rounded($0, 1) } ?? .null,
                    "delay_min": f.delay.map { .rounded($0 / 60, 0) } ?? .null, "text": .string(text),
                ]
                summary += "\nNew updraft: " + text + "."
            } else {
                result["first_echo_aloft"] = .null
            }
            result["first_echo_rule"] = .string(String(format: "Echo ≥ %.0f dBZ on a sweep whose beam centre at the point is ≥ 2 km above the lowest "
                                                       + "beam's, while the lowest beam is below %.0f dBZ, after a volume without it aloft; then the "
                                                       + "first volume whose lowest beam reaches %.0f dBZ. Lowest beam: the lowest sweep, a 125 m one "
                                                       + "only when no 500 m sweep shares its beam; point targets left out.", threshold, threshold, threshold))
        }
        if let echo = args.double("nearest_echo_dbz") {
            let (json, text) = try await nearestEchoJSON(inputs, point: point, threshold: echo, elevation: args.double("nearest_echo_elevation"))
            result["nearest_echo"] = json
            summary += "\n" + text
        }
        var content: [ContentBlock] = []
        if args.bool("image") ?? false {
            let shown = columnIsotherms(columns, radar: radar, point: point)
            let drawn = model.environment.preferences.isotherms
            let image = try timeHeightImage(columns, quantity: options.quantity, dimStrength: dim?.strength, title: "\(radar) \(options.statistic.rawValue) \(options.quantity.name) within "
                                            + "\(Self.kilometresText(radius)) of \(point) (\(convention) azimuths)", groundRange: polar.distance,
                                            first: first, edge: Set(edge.keys), isotherms: drawn ? shown.lines : [],
                                            isothermCredit: drawn ? shown.credit : nil)
            let url = try outputURL(filename: args.string("filename"),
                                    stem: "\(radar)-\(hhmm.string(from: columns[0].time).replacingOccurrences(of: ":", with: ""))Z-column-\(options.quantity.name)",
                                    extension: "png", allowed: ["png"])
            let data = try MCPImaging.encode(image, type: .png)
            try data.write(to: url, options: .atomic)
            result["image"] = .string(url.path)
            content.append(.image(data.count <= 900_000 ? data : try MCPImaging.encode(image, type: .jpeg, quality: 0.85),
                                  mimeType: data.count <= 900_000 ? "image/png" : "image/jpeg"))
            content.append(.resourceLink(uri: url.absoluteString, name: url.lastPathComponent, description: "Time–height image", mimeType: "image/png"))
        }
        if let iso = columnIsotherms(columns, radar: radar, point: point).json { result["isotherms"] = iso }
        // detail: "full" keeps everything; "table" (default) drops the per-sweep records (gate positions) and the
        // edge values (one record per flagged value, half the output: the table marks them, `edge` sums them up);
        // "summary" also the table and the long notes (the summary text has the table).
        if detail != "full" {
            result["volumes"] = nil
            if case .object(var e) = result["edge"] {
                e["values"] = nil
                if !edgeList.isEmpty { e["more"] = "each value with its inner_value and edge_margin_km: detail \"full\" (edge.values)" }
                result["edge"] = .object(e)
            }
        }
        if detail == "summary" {
            for key in ["table", "times", "azimuth_convention", "method", "isotherms"] { result[key] = nil }
        }
        let object = JSONValue.object(result)
        return ToolResult(content: [.text(summary + "\n\n" + object.prettyText)] + content, structured: ToolResult.withSummary(summary, object))
    }

    /// column_history's `nearest_echo_dbz`: per volume the nearest gate at or above `threshold` on one sweep (the
    /// lowest 500 m one, or the one nearest `elevation`; point targets left out) and, when lightning is loaded (the
    /// overlay's strokes: nothing is fetched here), the nearest stroke within the overlay's window. The JSON and a
    /// summary line.
    func nearestEchoJSON(_ inputs: [(time: Date, volume: RadarVolume)], point: LatLon, threshold: Double,
                         elevation: Double?) async throws -> (JSONValue, String) {
        // A cancelled call stops at the next volume (`offMain` then throws).
        let found = try await Self.offMain { flag in
            Array(inputs.lazy.prefix { _ in !flag.isSet }.map { input -> NearestEcho.Result? in
                NearestEcho.sweep(input.volume, elevation: elevation).flatMap {
                    NearestEcho.search(volume: input.volume, sweep: $0, point: point, threshold: threshold)
                }
            })
        }
        let hhmm = { (t: Date) in String(ISOTime.string(t).dropFirst(11).prefix(5)) }
        let sweepRule = elevation.map { String(format: "the sweep nearest %.1f° (a 500 m one where two share it)", $0) }
            ?? "the lowest 500 m sweep (else the lowest)"
        var rows: [JSONValue] = []
        var parts: [String] = []
        var sweepsUsed: [String] = []
        for (input, r) in zip(inputs, found) {
            guard let r else {
                let s = NearestEcho.sweep(input.volume, elevation: elevation).map { input.volume.sweeps[$0] }
                rows.append(["time": Self.iso(input.time), "distance_km": .null,
                             "elevation_deg": s.map { .rounded($0.elevation, 2) } ?? .null,
                             "note": .string(s.map { String(format: "no gate ≥ %.0f dBZ on %.1f°", threshold, $0.elevation) } ?? "no DBZH sweep")])
                parts.append(hhmm(input.time) + " none")
                continue
            }
            var o: [String: JSONValue] = [
                "time": Self.iso(input.time), "distance_km": .rounded(r.distance / 1000, 2), "bearing_deg": .rounded(r.bearing, 0),
                "value": .rounded(r.value, 1), "at": r.location.json, "height_km_msl": .rounded(r.height / 1000, 2),
                "elevation_deg": .rounded(r.elevation, 2), "gate_length_m": .rounded(r.gateLength, 0),
                "ray_width_km": .rounded(r.rayWidth / 1000, 2), "at_point": .bool(r.isAtPoint),
            ]
            if r.pointTargetsNearer > 0 { o["point_targets_nearer"] = .int(r.pointTargetsNearer) }
            rows.append(.object(o))
            let sweepText = String(format: "%.1f° %.0f m", r.elevation, r.gateLength)
            if !sweepsUsed.contains(sweepText) { sweepsUsed.append(sweepText) }
            parts.append(hhmm(input.time) + (r.isAtPoint ? " at the point" : String(format: " %.1f km %.0f°", r.distance / 1000, r.bearing)))
        }
        let widths = found.compactMap { $0?.rayWidth }
        let gates = Set(found.compactMap { $0?.gateLength })
        let precision = gates.isEmpty ? "no echo found" : String(
            format: "to gate centres: ± half a gate (%@ m) along the beam and ± half the ray's width (%.1f–%.1f km here) across it",
            gates.sorted().map { String(format: "%.0f", $0 / 2) }.joined(separator: "/"), (widths.min() ?? 0) / 2000, (widths.max() ?? 0) / 2000)
        var json: [String: JSONValue] = [
            "threshold_dbz": .number(threshold), "sweep": .string(sweepRule), "precision": .string(precision),
            "rule": .string(String(format: "Per volume the gate ≥ %.0f dBZ nearest to the point on %@; distance and bearing (° from north) "
                                   + "from the point to the gate centre; point targets (max_dbz_rule) left out; at_point: the point is "
                                   + "within the gate's half diagonal.", threshold, sweepRule)),
            "volumes": .array(rows),
        ]
        var text = String(format: "Nearest echo ≥ %.0f dBZ (%@; %@): ", threshold, sweepsUsed.joined(separator: ", "), precision)
            + parts.prefix(13).joined(separator: ", ") + (parts.count > 13 ? " …" : "") + "."
        // The nearest stroke, from the lightning already loaded (the overlay's fetch).
        if let data = model.lightning.data, data.coverage.hasData {
            let (strokes, strokeText) = Self.nearestStrokeJSON(data, times: inputs.map(\.time), point: point,
                                                               minutes: model.lightningWindowMinutes)
            json["lightning"] = strokes
            text += strokeText
        } else {
            json["lightning"] = "not loaded (turn the lightning overlay on to add the nearest stroke)"
        }
        return (.object(json), text)
    }

    /// column_history's nearest stroke: per volume time the stroke of `data` (the lightning overlay's) nearest to
    /// `point` within ±`minutes`, its distance, bearing, kind and location accuracy; `beyond_loaded_area` when it lies
    /// farther than the edge of the loaded box (a nearer one outside it would not be seen). The JSON and a text
    /// line to append to the summary.
    static func nearestStrokeJSON(_ data: LightningData, times: [Date], point: LatLon, minutes: Double) -> (JSONValue, String) {
        let hhmm = { (t: Date) in String(ISOTime.string(t).dropFirst(11).prefix(5)) }
        let b = data.box
        let mLat = 111_195.0, mLon = 111_195.0 * cos(point.latitude * .pi / 180)
        let toEdge = min((point.latitude - b.south) * mLat, (b.north - point.latitude) * mLat,
                         (point.longitude - b.west) * mLon, (b.east - point.longitude) * mLon)
        var strokeRows: [JSONValue] = []
        var strokeParts: [String] = []
        for time in times {
            guard data.interval.contains(time) else {
                strokeRows.append(["time": Self.iso(time), "distance_km": .null, "note": "lightning not loaded for this time"])
                strokeParts.append(hhmm(time) + " not loaded")
                continue
            }
            let nearest = data.strokes(around: time, minutes: minutes)
                .map { (stroke: $0, polar: point.distanceAndAzimuth(to: LatLon(latitude: $0.latitude, longitude: $0.longitude))) }
                .min { $0.polar.distance < $1.polar.distance }
            guard let nearest else {
                strokeRows.append(["time": Self.iso(time), "distance_km": .null,
                                   "note": .string(String(format: "no stroke within ±%g min in the loaded area", minutes))])
                strokeParts.append(hhmm(time) + " none")
                continue
            }
            var o: [String: JSONValue] = [
                "time": Self.iso(time), "stroke_time": Self.iso(nearest.stroke.time),
                "distance_km": .rounded(nearest.polar.distance / 1000, 1), "bearing_deg": .rounded(nearest.polar.azimuth, 0),
                "type": .string(nearest.stroke.isCloudToGround ? "ground" : "cloud"),
                "location_accuracy_km": nearest.stroke.locationAccuracyKm.map { .rounded($0, 1) } ?? .null,
            ]
            if nearest.polar.distance > toEdge { o["beyond_loaded_area"] = true }
            strokeRows.append(.object(o))
            strokeParts.append(hhmm(time) + String(format: " %.1f km %.0f° %@", nearest.polar.distance / 1000, nearest.polar.azimuth,
                                                   nearest.stroke.isCloudToGround ? "ground" : "cloud"))
        }
        let json: JSONValue = [
            "window_minutes": .rounded(minutes, 1), "attribution": .string(data.attribution),
            "rule": .string(String(format: "The stroke nearest to the point within ±%g min of each volume, among the strokes loaded "
                                   + "for the lightning overlay; beyond_loaded_area: farther than the loaded area's edge, so a "
                                   + "nearer stroke outside it would not be seen. Positions as the provider gives them "
                                   + "(location_accuracy_km: its 50 %% ellipse).", minutes)),
            "volumes": .array(strokeRows),
        ]
        let text = String(format: "\nNearest stroke within ±%g min: ", minutes)
            + strokeParts.prefix(13).joined(separator: ", ") + (strokeParts.count > 13 ? " …" : "") + ". " + data.attribution + "."
        return (json, text)
    }

    /// The values of `columns` whose gate (the maximum's) lies within `halfBeam` of the circle's edge: how far inside
    /// the edge (m) and the value of `inner` (the circle shrunk by `halfBeam`; nil there: no value or not sampled).
    /// Distances in the radar's map plane, where the gates were selected.
    nonisolated static func edgeSensitive(_ columns: [ColumnHistory.Column], inner: [[ColumnHistory.SweepSample]]?, site: LatLon,
                                          centre: LatLon, radius: Double, halfBeam: Double) -> [ColumnEdgeKey: (margin: Double, inner: Double?)] {
        let c = site.planeCoordinates(of: centre)
        var out: [ColumnEdgeKey: (margin: Double, inner: Double?)] = [:]
        for (k, column) in columns.enumerated() {
            for s in column.sweeps {
                guard s.value != nil, let at = s.maximumLocation else { continue }
                let p = site.planeCoordinates(of: at)
                let margin = radius - hypot(p.x - c.x, p.y - c.y)
                guard margin < halfBeam else { continue }
                let innerValue = inner.flatMap { k < $0.count ? $0[k] : nil }?.first { $0.sweepIndex == s.sweepIndex }?.value
                out[ColumnEdgeKey(column: k, sweep: s.sweepIndex)] = (margin, innerValue)
            }
        }
        return out
    }

    /// The mean of (measured − nominal) ray-centre azimuth over a sweep's rays (degrees, −180…180); nominal is ray
    /// i = [i, i+1]° (360 / rays wide). Positive: the measured rays are clockwise of the nominal ones.
    nonisolated static func azimuthOffset(_ sweep: Sweep) -> Double? {
        let geometry = SweepGeometry(sweep)
        let rays = min(sweep.rayCount, geometry.azimuthCenter.count)
        guard rays > 0 else { return nil }
        var sum = 0.0
        for ray in 0..<rays {
            sum += remainder(geometry.azimuthCenter[ray] - (Double(ray) + 0.5) * 360 / Double(rays), 360)
        }
        return sum / Double(rays)
    }

    static func kilometresText(_ m: Double) -> String {
        m >= 10_000 || m.truncatingRemainder(dividingBy: 1000) == 0 ? String(format: "%.0f km", m / 1000) : String(format: "%.1f km", m / 1000)
    }

    /// Time (x) against height (y): each sweep's beam (half-power width at the point) as a bar for its volume's
    /// time step, coloured by the value; grey for no echo.
    func timeHeightImage(_ columns: [ColumnHistory.Column], quantity: Quantity, dimStrength: Double? = nil, title: String, groundRange: Double,
                         first: ColumnHistory.FirstEchoAloft?, edge: Set<ColumnEdgeKey> = [],
                         isotherms: [MCPIsothermLine] = [], isothermCredit: String? = nil) throws -> CGImage {
        // The isotherms' credit gets a footer line of its own.
        let creditLine = isothermCredit == nil ? 0.0 : 22.0
        let width = 1400, height = 820 + Int(creditLine)
        let ctx = try MCPImaging.context(width: width, height: height)
        ctx.setFillColor(MCPImaging.background)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let left = 70.0, right = 120.0, bottom = 110.0 + creditLine, top = 50.0
        let plotW = Double(width) - left - right, plotH = Double(height) - bottom - top
        let times = columns.map(\.time)
        let gaps = zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }.sorted()
        let step = gaps.isEmpty ? 300 : gaps[gaps.count / 2]
        let t0 = times.first!.addingTimeInterval(-step / 2), t1 = times.last!.addingTimeInterval(step / 2)
        let maxHeight = min(16_000, max(6000, (columns.flatMap(\.sweeps).map(\.centreHeight).max() ?? 8000) + 1000))
        func x(_ t: Date) -> Double { left + plotW * t.timeIntervalSince(t0) / max(1, t1.timeIntervalSince(t0)) }
        func y(_ h: Double) -> Double { bottom + plotH * max(0, min(1, h / maxHeight)) }
        let scale = ColorScales.scale(for: quantity, nyquist: columns.flatMap(\.sweeps).compactMap(\.nyquist).max(), set: model.palettes)
        let volumesByTime = Dictionary(columns.compactMap { c in model.volumes.first { $0.time == c.time }.map { (c.time, $0.volume) } },
                                       uniquingKeysWith: { a, _ in a })
        var firstRect: CGRect?
        for (ci, c) in columns.enumerated() {
            let beamWidth = volumesByTime[c.time]?.beamWidthV ?? volumesByTime[c.time]?.beamWidthH ?? 1
            // One band per elevation (duplicates at one elevation share it side by side), from the half-power beam
            // at the point but never past half-way to the neighbouring elevations, so no band hides another.
            let groups = Dictionary(grouping: c.sweeps) { ($0.elevation * 10).rounded() / 10 }.sorted { $0.key < $1.key }
            let centres = groups.map { g in g.value.map(\.centreHeight).reduce(0, +) / Double(g.value.count) }
            let slotLeft = x(c.time.addingTimeInterval(-step / 2)) + 1
            let slotWidth = max(2, x(c.time.addingTimeInterval(step / 2)) - x(c.time.addingTimeInterval(-step / 2)) - 2)
            for (k, group) in groups.enumerated() {
                let elevation = group.key, centre = centres[k]
                let rangeHere = BeamGeometry.standard.slantRange(groundDistance: max(1, groundRange), elevation: elevation) ?? groundRange
                let half = max(150, rangeHere * tan(beamWidth / 2 * .pi / 180))
                let lower = k > 0 ? max(centre - half, (centres[k - 1] + centre) / 2) : centre - half
                let upper = k + 1 < centres.count ? min(centre + half, (centre + centres[k + 1]) / 2) : centre + half
                let members = group.value.sorted { $0.gateLength > $1.gateLength }
                for (m, s) in members.enumerated() {
                let w = slotWidth / Double(members.count)
                let rect = CGRect(x: slotLeft + w * Double(m), y: y(lower) + 0.5, width: max(2, w - (m + 1 < members.count ? 1 : 0)),
                                  height: max(2, y(upper) - y(lower) - 1))
                if let f = first, f.time == c.time, abs(f.elevation - s.elevation) < 0.05 { firstRect = rect }
                if let v = s.value {
                    var col = scale.color(for: v)
                    // A value resting on a low-confidence gate: towards the background, as in the views.
                    if let dimStrength, s.lowConfidence == true { col = RGBA8.mix(col, MCPImaging.backgroundRGBA, dimStrength) }
                    ctx.setFillColor(CGColor(srgbRed: Double(col.r) / 255, green: Double(col.g) / 255, blue: Double(col.b) / 255, alpha: 1))
                } else if s.gates > 0 {
                    ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.27, blue: 0.3, alpha: 1))
                } else {
                    continue
                }
                ctx.fill(rect)
                if let v = s.value, rect.height >= 11, rect.width >= 22 {
                    let size = min(13, max(9, rect.height * 0.55))
                    let text = String(format: "%.0f", v) + (edge.contains(ColumnEdgeKey(column: ci, sweep: s.sweepIndex)) ? "*" : "")
                        + (members.count > 1 ? String(format: " (%.0f m)", s.gateLength) : "")
                    MCPImaging.draw(text, at: CGPoint(x: rect.midX - size * Double(text.count) * 0.3, y: rect.midY - size * 0.38), size: size,
                                    bold: true, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85), maxWidth: rect.width, in: ctx)
                }
                }
            }
        }
        drawIsotherms(isotherms, x: x, y: y, plotRight: left + plotW, in: ctx)
        // Axes, ticks and labels.
        let axis = CGColor(srgbRed: 0.75, green: 0.78, blue: 0.82, alpha: 1)
        ctx.setStrokeColor(axis)
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: left, y: bottom, width: plotW, height: plotH))
        let hhmm = DateFormatter()
        hhmm.locale = Locale(identifier: "en_US_POSIX")
        hhmm.timeZone = TimeZone(identifier: "UTC")
        hhmm.dateFormat = "HH:mm"
        let every = max(1, columns.count / 14)
        for (k, c) in columns.enumerated() where k % every == 0 {
            MCPImaging.draw(hhmm.string(from: c.time), at: CGPoint(x: x(c.time) - 16, y: bottom - 18), size: 12, bold: false, color: axis,
                            maxWidth: 60, in: ctx)
        }
        for km in stride(from: 0, through: Int(maxHeight / 1000), by: maxHeight > 10_000 ? 2 : 1) {
            let yy = y(Double(km) * 1000)
            ctx.setStrokeColor(CGColor(srgbRed: 0.75, green: 0.78, blue: 0.82, alpha: 0.18))
            ctx.strokeLineSegments(between: [CGPoint(x: left, y: yy), CGPoint(x: left + plotW, y: yy)])
            MCPImaging.draw("\(km) km", at: CGPoint(x: 18, y: yy - 4), size: 12, bold: false, color: axis, maxWidth: 50, in: ctx)
        }
        if let r = firstRect {
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(2.5)
            ctx.stroke(r.insetBy(dx: 1, dy: 1))
        }
        // Colour bar on the right.
        let barX = left + plotW + 30
        for k in 0..<200 {
            let t = Double(k) / 199
            let col = scale.colorAt(position: t)
            ctx.setFillColor(CGColor(srgbRed: Double(col.r) / 255, green: Double(col.g) / 255, blue: Double(col.b) / 255, alpha: 1))
            ctx.fill(CGRect(x: barX, y: bottom + plotH * t, width: 18, height: plotH / 199 + 1))
        }
        for tick in scale.ticks {
            let t = scale.position(of: tick)
            guard (0...1).contains(t) else { continue }
            MCPImaging.draw(String(format: "%.0f", tick), at: CGPoint(x: barX + 24, y: bottom + plotH * t - 4), size: 11, bold: false, color: axis,
                            maxWidth: 60, in: ctx)
        }
        MCPImaging.draw(scale.units, at: CGPoint(x: barX, y: bottom + plotH + 12), size: 12, bold: true, color: axis, maxWidth: 100, in: ctx)
        MCPImaging.draw(title, at: CGPoint(x: left, y: Double(height) - 32), size: 16, bold: true,
                        color: CGColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1), maxWidth: plotW + right - 10, in: ctx)
        var foot = "Bands: each elevation's half-power beam at the point (km MSL), cut half-way to its neighbours; duplicate "
            + "elevations side by side with their gate length; grey: no echo. "
        if let f = first { foot += "White box: first echo aloft (\(ISOTime.string(f.time)))." }
        if dimStrength != nil, columns.contains(where: { $0.sweeps.contains { $0.lowConfidence != nil } }) {
            foot += " Dimmed: the value's gate has VCONF < 50 % (" + ViewerModel.lowConfidenceNote + ")."
        }
        MCPImaging.draw(foot, at: CGPoint(x: left, y: 62 + creditLine), size: 12, bold: false, color: axis, maxWidth: Double(width) - left - 20, in: ctx)
        if let isothermCredit {
            MCPImaging.draw(isothermCredit, at: CGPoint(x: left, y: 62), size: 12, bold: false, color: axis, maxWidth: Double(width) - left - 20, in: ctx)
        }
        // The edge note goes on the shorter data line.
        let edgeNote = edge.isEmpty ? "" : " · * edge-sensitive: the value's gate is within half a beam width of the circle's edge"
        MCPImaging.draw(((attribution().map { "Data: " + $0 + " · " } ?? "") + "UTC times" + edgeNote), at: CGPoint(x: left, y: 40), size: 12,
                        bold: false, color: axis, maxWidth: Double(width) - left - 20, in: ctx)
        MCPImaging.draw(Self.disclaimer, at: CGPoint(x: left, y: 18), size: 12, bold: false, color: axis, maxWidth: Double(width) - left - 20, in: ctx)
        guard let image = ctx.makeImage() else { throw ToolFailure("Could not draw the time–height image.") }
        return image
    }

    // MARK: sweep_data

    func sweepData(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        guard let point = args.point() else { throw ToolFailure("lat and lon are required.") }
        let width = args.double("width_km").map { $0 * 1000 }, height = (args.double("height_km") ?? args.double("width_km")).map { $0 * 1000 }
        let radius = args.double("radius_km").map { $0 * 1000 }
        guard width != nil || radius != nil else { throw ToolFailure("Give width_km (and height_km) for a box, or radius_km for a circle.") }
        let loaded = try await analysisVolume(args, context, analysed: true)
        let volume = loaded.volume
        let sweepIndex: Int
        if let s = args.int("sweep") {
            guard volume.sweeps.indices.contains(s) else { throw ToolFailure("Sweep \(s) does not exist (see sweep_summary).") }
            sweepIndex = s
        } else {
            let ppi = Self.ppiSweeps(volume)
            let e = args.double("elevation") ?? volume.sweeps[ppi.first ?? 0].elevation
            guard let best = ppi.min(by: { abs(volume.sweeps[$0].elevation - e) < abs(volume.sweeps[$1].elevation - e) }) else {
                throw ToolFailure("No PPI sweep.")
            }
            sweepIndex = best
        }
        let sweep = volume.sweeps[sweepIndex]
        let requested = args.strings("quantities") ?? ["DBZH", "VRADH", "VRADDH", "VCONF", "VFOLD"]
        let quantities = requested.map { Quantity($0.uppercased()) }
        let present = quantities.filter { sweep.moments[$0] != nil }
        let missing = quantities.filter { sweep.moments[$0] == nil }.map(\.name)
        guard !present.isEmpty else {
            throw ToolFailure("Sweep \(sweepIndex) carries none of " + requested.joined(separator: ", ") + "; it has "
                              + sweep.moments.keys.map(\.name).sorted().joined(separator: ", ") + ".")
        }
        let maxGates = args.int("max_gates") ?? 250_000
        let url = try outputURL(filename: args.string("filename"),
                                stem: "\(loaded.siteID)-\(Self.fileTime(loaded.time))Z-\(String(format: "%.1f", sweep.elevation))deg-sweepdata",
                                extension: "csv", allowed: ["csv"])
        let site = volume.site
        let header = [
            "# RadarView sweep_data: \(site.name) (\(loaded.siteID)), volume \(ISOTime.string(loaded.time)), sweep \(sweepIndex) "
                + String(format: "elevation %.2f deg, gate %.0f m, Nyquist %@", sweep.elevation, sweep.rangeStep,
                         sweep.nyquistVelocity.map { String(format: "%.2f m/s", $0) } ?? "n/a"),
            "# Region: " + (radius.map { String(format: "within %.1f km of %.4f N %.4f E", $0 / 1000, point.latitude, point.longitude) }
                ?? String(format: "box %.1f x %.1f km centred on %.4f N %.4f E (radar map plane)", (width ?? 0) / 1000, (height ?? 0) / 1000,
                          point.latitude, point.longitude)),
            "# Gate centres; heights: beam centre, 4/3-earth model, km above sea level. Empty = no data; undetect = measured, no echo.",
            "# VRADDH: dealiased radial velocity (m/s, + away); VCONF: dealiasing confidence (%); VFOLD: Nyquist fold number.",
            "# Data: \(loaded.attribution ?? "see the provider's terms"). RadarView is decision support, not a warning product.",
        ] + (sweep.isTerrainFollowing
            ? ["# Terrain-following sweep: the elevation varies by azimuth (the one above is nominal); heights use each ray's measured elevation."]
            : [])
        let columnsLine = (["lat", "lon", "ground_range_km", "slant_range_km", "azimuth_deg", "beam_height_km_msl", "ray", "bin"]
            + present.map(\.name)).joined(separator: ",")
        await context.progress(0.2, of: 1, "Writing sweep \(sweepIndex) gates")
        let shape = (width: width, height: height, radius: radius)
        let written = try await Task.detached(priority: .userInitiated) { () throws -> SweepExport in
            try Self.writeSweepCSV(volume: volume, sweepIndex: sweepIndex, centre: point, shape: shape, quantities: present,
                                   maxGates: maxGates, header: header + [columnsLine], to: url)
        }.value
        var stats: [String: JSONValue] = [:]
        for (q, s) in zip(present, written.stats) {
            stats[q.name] = ["values": .int(s.count), "undetect": .int(s.undetect), "nodata": .int(s.nodata),
                             "min": s.count > 0 ? .rounded(s.min, 2) : .null, "max": s.count > 0 ? .rounded(s.max, 2) : .null,
                             "mean": s.count > 0 ? .rounded(s.sum / Double(s.count), 2) : .null]
        }
        var result: JSONValue = [
            "path": .string(url.path), "rows": .int(written.rows), "bytes": .int(written.bytes),
            "radar": .string(loaded.siteID), "time": Self.iso(loaded.time), "sweep": .int(sweepIndex),
            "elevation_deg": .rounded(sweep.elevation, 2), "gate_length_m": .rounded(sweep.rangeStep, 0), "nyquist_ms": .finite(sweep.nyquistVelocity),
            "columns": .array(columnsLine.split(separator: ",").map { .string(String($0)) }),
            "missing_quantities": .array(missing.map { .string($0) }), "statistics": .object(stats),
            "format": "CSV, comment lines start with #; empty = no data, undetect = measured with no echo",
        ]
        if sweep.isTerrainFollowing, case .object(var o) = result {
            o["terrain_following"] = .bool(true)
            o["note"] = "Terrain-following sweep: elevation varies by azimuth; elevation_deg is nominal, beam_height_km_msl uses each ray's elevation."
            result = .object(o)
        }
        let summary = "Wrote \(written.rows) gates of sweep \(sweepIndex) (\(String(format: "%.1f°", sweep.elevation)), \(Int(sweep.rangeStep)) m) "
            + "at \(ISOTime.string(loaded.time)) to \(url.path)" + (missing.isEmpty ? "." : "; not on this sweep: " + missing.joined(separator: ", ") + ".")
        return .data(summary, result)
    }

    nonisolated struct SweepExport: Sendable {
        struct Stat: Sendable {
            var count = 0, undetect = 0, nodata = 0
            var min = Double.infinity, max = -Double.infinity, sum = 0.0
        }
        var rows: Int
        var bytes: Int
        var stats: [Stat]
    }

    /// Writes the gates of a sweep region as CSV (streamed in chunks). Throws when the region holds more than
    /// `maxGates` gates (nothing is written then).
    nonisolated static func writeSweepCSV(volume: RadarVolume, sweepIndex: Int, centre: LatLon,
                                          shape: (width: Double?, height: Double?, radius: Double?), quantities: [Quantity],
                                          maxGates: Int, header: [String], to url: URL) throws -> SweepExport {
        let sweep = volume.sweeps[sweepIndex]
        let geometry = SweepGeometry(sweep)
        let site = LatLon(volume.site)
        let c = site.planeCoordinates(of: centre)
        let beam = BeamGeometry.standard
        // A terrain-following sweep's declared elevation is a placeholder: each ray's own elevation for its gates.
        let terrainFollowing = sweep.isTerrainFollowing
        func elevation(_ ray: Int) -> Double { terrainFollowing ? sweep.rayElevation(ray) : sweep.elevation }
        let reach = shape.radius ?? 0.5 * hypot(shape.width ?? 0, shape.height ?? 0)
        func inside(_ x: Double, _ y: Double) -> Bool {
            if let r = shape.radius { return (x - c.x) * (x - c.x) + (y - c.y) * (y - c.y) <= r * r }
            return abs(x - c.x) <= (shape.width ?? 0) / 2 && abs(y - c.y) <= (shape.height ?? 0) / 2
        }
        let d = hypot(c.x, c.y)
        let bins = sweep.binCount, rays = min(sweep.rayCount, geometry.azimuthCenter.count)
        // Candidate gates (cheap test first), counted before anything is written.
        var gates: [(ray: Int, bin: Int, ground: Double)] = []
        for ray in 0..<rays {
            let az = geometry.azimuthCenter[ray] * .pi / 180
            let sinA = sin(az), cosA = cos(az)
            let e = elevation(ray)
            for bin in 0..<bins {
                let r = geometry.rangeCenter(bin: bin)
                let g = beam.groundDistance(range: r, elevation: e)
                if g < d - reach - 1000 { continue }
                if g > d + reach + 1000 { break }
                if inside(g * sinA, g * cosA) { gates.append((ray, bin, g)) }
            }
            if gates.count > maxGates {
                throw ToolFailure("The region holds more than \(maxGates) gates; make it smaller or raise max_gates (at most 500000).")
            }
        }
        guard !gates.isEmpty else { throw ToolFailure("No gate of sweep \(sweepIndex) lies in that region (it may be beyond the sweep's range).") }
        // Written to a new temporary file beside the target and renamed over it at the end: never through an existing
        // entry (a hard link to another file would be overwritten in place), and no half-written CSV on failure.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw ToolFailure("Could not write \(url.lastPathComponent).") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var finished = false
        defer {
            try? handle.close()
            if !finished { try? FileManager.default.removeItem(at: temporary) }
        }
        var stats = [SweepExport.Stat](repeating: SweepExport.Stat(), count: quantities.count)
        var buffer = header.joined(separator: "\n") + "\n"
        var bytes = 0
        let moments = quantities.map { sweep.moments[$0] }
        func flush() throws {
            let data = Data(buffer.utf8)
            try handle.write(contentsOf: data)
            bytes += data.count
            buffer.removeAll(keepingCapacity: true)
        }
        for g in gates {
            let az = geometry.azimuthCenter[g.ray]
            let r = geometry.rangeCenter(bin: g.bin)
            let p = site.destination(azimuth: az, distance: g.ground)
            let h = beam.heightAboveAntenna(range: r, elevation: elevation(g.ray)) + volume.site.height
            var line = String(format: "%.5f,%.5f,%.3f,%.3f,%.2f,%.3f,%d,%d", p.latitude, p.longitude, g.ground / 1000, r / 1000, az, h / 1000,
                              g.ray, g.bin)
            for (k, m) in moments.enumerated() {
                line += ","
                guard let m, g.ray < m.plane.rays, g.bin < m.plane.bins else {
                    stats[k].nodata += 1
                    continue
                }
                let code = m.plane[g.ray, g.bin]
                if let v = m.encoding.value(code) {
                    line += String(format: "%.2f", v)
                    stats[k].count += 1
                    stats[k].min = Swift.min(stats[k].min, v)
                    stats[k].max = Swift.max(stats[k].max, v)
                    stats[k].sum += v
                } else if code == MomentEncoding.undetectCode {
                    line += "undetect"
                    stats[k].undetect += 1
                } else {
                    stats[k].nodata += 1
                }
            }
            buffer += line + "\n"
            if buffer.utf8.count > 1 << 20 { try flush() }
        }
        try flush()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw ToolFailure("Could not write \(url.lastPathComponent).") }
        finished = true
        return SweepExport(rows: gates.count, bytes: bytes, stats: stats)
    }

    /// "202608161330" for file names.
    static func fileTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: date)
    }
}
