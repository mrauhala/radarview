import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel

// MARK: MCP (M7)

/// `lightning_summary` and `surface_obs` (FMI open data, CC BY 4.0), and the per-cell lightning of `list_cells` /
/// `cell_track`. Requests carry no personal data (RadarData's generic User-Agent).
extension MCPToolbox {
    func observationTools() -> [MCPTool] {
        let area = { (radius: Double) -> [String: JSONValue] in [
            "lat": Schema.latitude(), "lon": Schema.longitude(),
            "radius_km": Schema.number("Circle around lat/lon", minimum: 1, maximum: 300, default: radius),
            "bbox": Schema.object([
                "south": Schema.latitude("°N"), "west": Schema.longitude("°E"), "north": Schema.latitude("°N"), "east": Schema.longitude("°E"),
            ], required: ["south", "west", "north", "east"], description: "Or a box"),
        ] }
        return [
            tool("lightning_summary", "Lightning near a point",
                 """
                 Located lightning (FMI open data; strokes and cloud pulses) in a circle or box over a UTC time range, \
                 in time bins (default 5 min, labelled by their start): total, cloud-to-ground (CG) and intra-cloud \
                 counts and the largest peak current per bin, the first stroke, the first active bin and the peak bin, \
                 and the CG share. Says when the area lies outside the network (no coverage is not "no lightning"). \
                 Decision support, not a warning product.
                 """,
                 input: Schema.object(area(12).merging([
                    "start": Schema.time("Start."), "end": Schema.time("End (at most 24 h)."),
                    "bin_min": Schema.integer("Bin length in minutes", minimum: 1, maximum: 60, default: 5),
                    "include_strokes": Schema.boolean("Also list the strokes (at most 2000)", default: false),
                 ]) { a, _ in a }, required: ["start", "end"]),
                 annotations: ToolAnnotations(readOnly: true, idempotent: true, openWorld: true)) { box, args, ctx in
                try await box.lightningSummary(args, ctx)
            },
            tool("surface_obs", "Weather-station observations",
                 """
                 Surface station observations (FMI open data) in a circle or box over a UTC time range: per station \
                 the 10-minute gust, mean wind and direction and temperature (or the parameters asked for), its \
                 largest gust and when, the window's precipitation total, and gust-front passages (gust rise with a temperature drop or a wind shift; \
                 the rule is in the result). Times are UTC; a gust covers the 10 minutes ending at its time. Decision \
                 support, not a warning product.
                 """,
                 input: Schema.object(area(30).merging([
                    "start": Schema.time("Start."), "end": Schema.time("End (at most 24 h)."),
                    "parameters": Schema.array(Schema.string("Parameter", enum: SurfaceObsParameter.allCases.map(\.rawValue)),
                                               "Parameters (default wind_gust, wind_direction, wind_speed, temperature)", maxItems: 8),
                    "resolution": Schema.string("10min, or every step the provider gives", enum: ["10min", "native"], default: "10min"),
                    "station": Schema.string("Only stations whose name or id contains this", maxLength: 60),
                    "max_stations": Schema.integer("At most this many stations in full (nearest first)", minimum: 1, maximum: 60, default: 15),
                 ]) { a, _ in a }, required: ["start", "end"]),
                 annotations: ToolAnnotations(readOnly: true, idempotent: true, openWorld: true)) { box, args, ctx in
                try await box.surfaceObs(args, ctx)
            },
        ]
    }

    /// The circle or box of the area arguments.
    func observationArea(_ args: MCPArguments, defaultRadiusKm: Double) throws -> (area: LatLonArea, text: String, centre: LatLon?) {
        if let b = args["bbox"], let s = b["south"]?.doubleValue, let w = b["west"]?.doubleValue,
           let n = b["north"]?.doubleValue, let e = b["east"]?.doubleValue {
            let box = LatLonBox(south: s, west: w, north: n, east: e)
            guard box.isValid, box.north > box.south, box.east > box.west else { throw ToolFailure("bbox is not a valid box.") }
            return (.box(box), box.description, box.centre)
        }
        guard let p = args.point() else { throw ToolFailure("Give lat and lon (with radius_km), or bbox.") }
        let r = args.double("radius_km") ?? defaultRadiusKm
        return (.circle(centre: p, radiusKm: r), String(format: "%.0f km around %@", r, p.description), p)
    }

    func observationInterval(_ args: MCPArguments) throws -> DateInterval {
        guard let start = try parseTime(args.string("start"), name: "start"),
              let end = try parseTime(args.string("end"), name: "end", relativeTo: start, isEnd: true) else {
            throw ToolFailure("start and end are required.")
        }
        guard end > start, end.timeIntervalSince(start) <= 86_400 else { throw ToolFailure("end must be after start and at most 24 h later.") }
        return DateInterval(start: start, end: end)
    }

    static func countsJSON(_ c: LightningCounts) -> [String: JSONValue] {
        ["total": .int(c.total), "cg": .int(c.cloudToGround), "ic": .int(c.intraCloud),
         "max_abs_peak_current_ka": c.maxAbsPeakCurrent.map { .rounded($0, 1) } ?? .null]
    }

    // MARK: lightning_summary

    func lightningSummary(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let (area, areaText, _) = try observationArea(args, defaultRadiusKm: 12)
        let interval = try observationInterval(args)
        let box = area.boundingBox
        guard let source = LightningSources.best(for: box) else {
            throw ToolFailure("No lightning provider covers \(box) (FMI covers the Nordic region and its surroundings).")
        }
        await context.progress(0, of: nil, "Fetching lightning from \(source.name)")
        let data: LightningData
        do {
            data = try await source.strokes(in: box, during: interval)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolFailure("Lightning could not be fetched: " + RadarErrorText.describe(error))
        }
        let binMinutes = args.int("bin_min") ?? 5
        let summary = LightningSummary.compute(data, area: area, interval: interval, binMinutes: binMinutes)
        let bins: [JSONValue] = summary.bins.map { b in
            var o = Self.countsJSON(b.counts)
            o["start"] = Self.iso(b.start)
            return .object(o)
        }
        var result: [String: JSONValue] = [
            "source": .string(source.id), "area": .string(areaText), "start": Self.iso(interval.start), "end": Self.iso(interval.end),
            "bin_min": .int(summary.binMinutes), "bins": .array(bins), "totals": .object(Self.countsJSON(summary.totals)),
            "cg_fraction": summary.totals.cloudToGroundFraction.map { .rounded($0, 3) } ?? .null,
            "first_stroke": Self.iso(summary.firstStrokeTime), "first_active_bin": Self.iso(summary.firstActiveBin?.start),
            "peak_bin": summary.peakBin.map { b in .object(Self.countsJSON(b.counts).merging(["start": Self.iso(b.start)]) { a, _ in a }) } ?? .null,
            "coverage": .string(data.coverage.note ?? "covered"),
            "attribution": .string(data.attribution),
            "notes": .array([
                "Counts are located strokes and cloud pulses (FMI records), not flashes; CG = cloud_indicator 0.",
                "Bins are half-open [start, start + bin) and labelled by their start (UTC).",
                "RadarView is decision support, not a warning product.",
            ].map { .string($0) }),
        ]
        if args.bool("include_strokes") ?? false {
            let strokes = data.strokes(from: interval.start, to: interval.end).filter { area.contains(latitude: $0.latitude, longitude: $0.longitude) }
            result["strokes"] = .array(strokes.prefix(2000).map { s in
                ["time": Self.iso(s.time), "lat": .rounded(s.latitude, 4), "lon": .rounded(s.longitude, 4),
                 "cg": .bool(s.isCloudToGround), "peak_current_ka": s.peakCurrent.map { .rounded($0, 1) } ?? .null]
            })
            if strokes.count > 2000 { result["strokes_truncated"] = .int(strokes.count) }
        }
        var text = "Lightning \(areaText), \(ISOTime.string(interval.start)) – \(ISOTime.string(interval.end)): "
        if !data.coverage.hasData {
            text += "no coverage (\(data.coverage.note ?? "")): this is not \"no lightning\"."
        } else if summary.totals.total == 0 {
            text += "no strokes."
        } else {
            text += "\(summary.totals.total) strokes (\(summary.totals.cloudToGround) CG)"
            if let f = summary.firstActiveBin { text += "; first \(binMinutes)-min bin with strokes \(ISOTime.string(f.start))" }
            if let p = summary.peakBin {
                text += "; peak \(p.counts.total) (\(p.counts.cloudToGround) CG) in the \(ISOTime.string(p.start)) bin"
            }
            text += "."
            if let note = data.coverage.note { text += " " + note + "." }
        }
        return .data(text + " " + data.attribution + ".", .object(result))
    }

    // MARK: Per-cell lightning

    /// Lightning per track point (counts in the volume's 5-min period within the cell's radius + 5 km) and the
    /// lightning-jump cue, for the tracks named. Nil (with a reason) when lightning cannot be fetched.
    func cellLightning(run: MCPCellRun, trackIDs: [Int], context: ToolContext) async -> (byTrack: [Int: JSONValue], note: String?) {
        let tracks = run.tracking.tracks.filter { trackIDs.contains($0.id) && !$0.points.isEmpty }
        guard !tracks.isEmpty else { return ([:], nil) }
        let points = tracks.flatMap(\.points)
        let lats = points.map(\.centroid.position.latitude), lons = points.map(\.centroid.position.longitude)
        let box = LatLonBox(south: lats.min()! - 0.3, west: lons.min()! - 0.6, north: lats.max()! + 0.3, east: lons.max()! + 0.6)
        guard let source = LightningSources.best(for: box) else { return ([:], "no lightning provider covers these cells") }
        let start = tracks.map(\.start).min()!, end = tracks.map(\.end).max()!.addingTimeInterval(300)
        await context.progress(0, of: nil, "Fetching lightning for \(tracks.count) cell track(s)")
        let data: LightningData
        do {
            data = try await source.strokes(in: box, during: DateInterval(start: start, end: end))
        } catch {
            return ([:], "lightning could not be fetched (" + RadarErrorText.describe(error) + ")")
        }
        guard data.coverage.hasData else { return ([:], "no lightning coverage here: " + (data.coverage.note ?? "")) }
        var out: [Int: JSONValue] = [:]
        for track in tracks {
            let trackPoints = track.points.map { p in
                LightningTrackPoint(time: p.time, area: .circle(centre: p.centroid.position,
                                                                 radiusKm: max(8, (p.footprintArea / .pi).squareRoot() + 5)))
            }
            let samples = data.rateSamples(track: trackPoints, periodMinutes: 5)
            let jumps = LightningJump.evaluate(samples)
            out[track.id] = [
                "per_volume": .array(zip(samples, jumps).map { s, j in
                    ["time": Self.iso(s.time), "total": .int(s.counts.total), "cg": .int(s.counts.cloudToGround),
                     "rate_per_min": .rounded(s.ratePerMinute, 1), "jump": .bool(j.isJump)]
                }),
                "total": .int(samples.reduce(0) { $0 + $1.counts.total }),
                "cg": .int(samples.reduce(0) { $0 + $1.counts.cloudToGround }),
                "jumps": .array(jumps.filter(\.isJump).map { Self.iso($0.time) }),
                "rule": "strokes in [volume time, +5 min) within the cell's radius + 5 km (≥ 8 km); jump: rate change > 2σ of the previous 5 changes at ≥ 10/min (Schultz et al. 2009, on strokes)",
                "attribution": .string(data.attribution),
            ]
        }
        return (out, data.coverage.note)
    }

    // MARK: surface_obs

    func surfaceObs(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let (area, areaText, centre) = try observationArea(args, defaultRadiusKm: 30)
        let interval = try observationInterval(args)
        guard let source = SurfaceObsSources.best(for: area.boundingBox) else {
            throw ToolFailure("No observation provider covers \(area.boundingBox) (FMI: Finland).")
        }
        let asked = (args.strings("parameters") ?? []).compactMap(SurfaceObsParameter.init(rawValue:))
        // Precipitation is always fetched for the window's total; its 10-min series is listed only when asked for.
        var parameters = asked.isEmpty ? SurfaceObsParameter.standard : asked
        if !parameters.contains(.precipitationIntensity) { parameters.append(.precipitationIntensity) }
        let listed = { (p: SurfaceObsParameter) in p != .precipitationIntensity || asked.contains(.precipitationIntensity) }
        let resolution: SurfaceObsResolution = args.string("resolution") == "native" ? .native : .tenMinutes
        await context.progress(0, of: nil, "Fetching observations from \(source.name)")
        var data: SurfaceObsData
        do {
            data = try await source.observations(in: area, during: interval, parameters: parameters,
                                                 resolution: resolution)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolFailure("Observations could not be fetched: " + RadarErrorText.describe(error))
        }
        if let q = args.string("station") {
            let folded = SiteSearch.fold(q)
            data.series = data.series.filter { $0.station.id == q || ($0.station.name.map { SiteSearch.fold($0).contains(folded) } ?? false) }
        }
        func distance(_ s: SurfaceObsStation) -> Double {
            centre.map { $0.distanceAndAzimuth(to: LatLon(latitude: s.latitude, longitude: s.longitude)).distance } ?? 0
        }
        let ordered = data.series.sorted { distance($0.station) < distance($1.station) }
        let shown = ordered.prefix(args.int("max_stations") ?? 15)
        let fronts = data.gustFronts()
        let stations: [JSONValue] = shown.map { s in
            var o: [String: JSONValue] = [
                "id": .string(s.station.id), "name": .string(s.station.name), "lat": .rounded(s.station.latitude, 4),
                "lon": .rounded(s.station.longitude, 4),
            ]
            if centre != nil { o["distance_km"] = .rounded(distance(s.station) / 1000, 1) }
            if let g = s.maximum(.windGust) { o["max_gust"] = ["ms": .rounded(g.value, 1), "time": Self.iso(g.time)] }
            o["times"] = .array(s.times.map { Self.iso($0) })
            var values: [String: JSONValue] = [:]
            for (p, column) in s.values where listed(p) { values[p.rawValue] = .array(column.map { $0.map { .rounded($0, 1) } ?? .null }) }
            o["values"] = .object(values)
            if let f = fronts.first(where: { $0.station.id == s.station.id }) { o["gust_front"] = Self.gustFrontJSON(f) }
            if let p = s.precipitationTotal(during: interval) {
                o["precipitation_total_mm"] = .rounded(p.millimetres, 1)
                if p.missing > 0 { o["precipitation_missing_steps"] = .int(p.missing) }
            }
            return .object(o)
        }
        let result: JSONValue = [
            "source": .string(data.sourceID), "area": .string(areaText), "start": Self.iso(interval.start), "end": Self.iso(interval.end),
            "parameters": .array(data.parameters.filter(listed).map { .string($0.rawValue) }),
            "units": .object(Dictionary(uniqueKeysWithValues: data.parameters.filter(listed).map { ($0.rawValue, JSONValue.string($0.unit)) })),
            "stations_found": .int(data.series.count), "stations": .array(stations),
            "gust_fronts": .array(fronts.map(Self.gustFrontJSON)),
            "precipitation_total_rule": "precipitation_total_mm: the 10-min mean intensities (mm/h) of the window's whole 10-min steps × 1/6 h, summed; absent where the station has no precipitation sensor.",
            "gust_front_rule": "Largest gust ≥ 8 m/s that rose ≥ 5 m/s over the median of 60–20 min before, with a temperature drop ≥ 2 K or a wind turn ≥ 45°; time = first time of that gust (end of its 10 minutes).",
            "coverage": .string(data.coverage.note ?? "covered"), "notes": .array(data.notes.map { .string($0) }),
            "attribution": .string(data.attribution),
        ]
        var text = "\(data.series.count) station(s) \(areaText), \(ISOTime.string(interval.start)) – \(ISOTime.string(interval.end))."
        let wettest = shown.compactMap { s in s.precipitationTotal(during: interval).map { (s, $0) } }.sorted { $0.1.millimetres > $1.1.millimetres }
        if !wettest.isEmpty {
            text += " Precipitation over the window (sum of 10-min intensities): " + wettest.prefix(4).map { s, p in
                String(format: "%@ %.1f mm", s.station.name ?? s.station.id, p.millimetres) + (p.missing > 0 ? " (\(p.missing) steps missing)" : "")
            }.joined(separator: "; ") + "."
        }
        if !fronts.isEmpty {
            text += " Gust fronts: " + fronts.prefix(6).map { f in
                String(format: "%@ %@ %.1f m/s", f.station.name ?? f.station.id, ISOTime.string(f.time), f.maxGust)
            }.joined(separator: "; ") + "."
        }
        return .data(text + " " + data.attribution + ".", result)
    }

    static func gustFrontJSON(_ f: GustFrontPassage) -> JSONValue {
        ["station": .string(f.station.name ?? f.station.id), "time": Self.iso(f.time), "max_gust_ms": .rounded(f.maxGust, 1),
         "gust_rise_ms": f.gustRise.map { .rounded($0, 1) } ?? .null, "direction_shift_deg": f.directionShift.map { .rounded($0, 0) } ?? .null,
         "temperature_drop_c": f.temperatureDrop.map { .rounded($0, 1) } ?? .null, "evidence": .array(f.evidence.map { .string($0) })]
    }
}
