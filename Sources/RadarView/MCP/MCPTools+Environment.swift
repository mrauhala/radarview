import CoreGraphics
import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender

// MCP `environment` (phase 1b): the model profile and diagnostics, the chosen source and why, the nearest soundings
// with differences and the costs. Without lat/lon it is the session's case (the shown or named radar over its loaded
// times): fetched like ⌥⇧E and applied to the viewer (freezing level, model storm motions, isotherms).

extension MCPToolbox {
    func environmentTools() -> [MCPTool] {
        [
            tool("environment", "Model environment and soundings",
                 """
                 Model profile (ERA5 1940 to ~6 days ago, Open-Meteo recent, FMI MEPS live; source chosen by \
                 coverage, reason given) and the nearest soundings beside it, never blended: 0/−10/−20 °C and wet-bulb \
                 zero, shear, Bunkers, SRH, CAPE/CIN with reliabilities; sounding differences; costs. Without lat/lon: \
                 the loaded radar's case, applied to the viewer (POH freezing level user > model > bright band; model \
                 storm motions; isotherms). fetch false: plan and cost only.
                 """,
                 input: Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "time": Schema.time("UTC (default: the shown volume)."),
                    "radar": Schema.string("Loaded radar", maxLength: 40),
                    "source": Schema.string("Model", enum: ["auto", "era5-arco", "open-meteo", "fmi-meps"], default: "auto"),
                    "soundings": Schema.boolean("Nearest soundings (IGRA: 30–80 MB once)", default: true),
                    "fetch": Schema.boolean("false: plan and cost only", default: true),
                    "image": Schema.boolean("Also the panel image (skew-T, hodograph), without lat/lon", default: false),
                 ]), annotations: ToolAnnotations(readOnly: false, idempotent: true, openWorld: true)) { box, args, ctx in
                try await box.environmentTool(args, ctx)
            },
        ]
    }

    func environmentTool(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        let source = args.string("source").flatMap { $0 == "auto" ? nil : $0 }
        let soundings = args.bool("soundings") ?? true
        let fetch = args.bool("fetch") ?? true
        let time = try parseTime(args.string("time"), name: "time")
        let point = args.point()
        // The session's case: no point given, a radar loaded, the time (if any) within its loaded span.
        var request: EnvironmentRequest
        var session = false
        if point == nil, !model.volumes.isEmpty {
            let radar = try radar(args.string("radar"))
            guard var r = model.environmentRequest(site: radar) else { throw ToolFailure("No volume of \(radar) is loaded.") }
            // A load still running: the span it plans for this radar (no wait for its volumes).
            if let job = loadJob, job.isRunning {
                let planned = job.planned.filter { SiteSearch.fold($0.site) == SiteSearch.fold(radar) }.map(\.time)
                r.times = Array(Set(r.times + planned)).sorted()
            }
            if let time, let first = r.times.first, let last = r.times.last,
               time < first.addingTimeInterval(-3600) || time > last.addingTimeInterval(3600) {
                // Outside the loaded span: the radar's place at that time, not applied to the viewer.
                r = EnvironmentRequest(site: "point", siteName: r.siteName, location: r.location, siteHeight: r.siteHeight, reachKm: 30,
                                       times: [time], focus: time, sourceID: nil, preferences: r.preferences, now: Date())
            } else {
                session = true
                if let time, let nearest = r.times.min(by: { abs($0.timeIntervalSince(time)) < abs($1.timeIntervalSince(time)) }) {
                    r.focus = nearest
                }
            }
            request = r
        } else {
            guard let point else { throw ToolFailure("Give lat and lon (and time), or load a radar volume first.") }
            let t = time ?? model.current?.time ?? Date()
            request = EnvironmentRequest(site: "point", siteName: point.description, location: point, siteHeight: 0, reachKm: 30,
                                         times: [t], focus: t, sourceID: nil, preferences: model.environment.preferences, now: Date())
        }
        request.sourceID = source
        request.preferences.soundings = soundings
        request.now = Date()

        await context.progress(0, of: nil, "Choosing the environment source")
        let planner = model.environment.planner, fetcher = model.environment.fetcher
        let planned = request
        let epoch = sessionEpoch
        // Planning and fetching touch no viewer state: other calls run meanwhile (the gate is handed back).
        let (plan, outcome) = try await context.whileGateReleased {
            let plan = await Task.detached(priority: .userInitiated) { await planner(planned) }.value
            try Task.checkCancellation()
            guard fetch && (plan.sourceID != nil || !(plan.soundings?.stations.isEmpty ?? true)) else {
                return (plan, Result<EnvironmentData?, any Error>.success(nil))
            }
            do {
                return (plan, .success(try await Self.fetchEnvironment(plan, soundings: soundings, fetcher: fetcher, context: context)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return (plan, .failure(error))
            }
        }
        try checkSession(epoch)
        var data: EnvironmentData?
        switch outcome {
        case .success(let d):
            data = d
        case .failure(let error):
            if session { model.environment.adopt(plan, data: nil) }
            throw ToolFailure("The environment could not be fetched: " + EnvironmentStore.describe(error)
                              + ". A freezing level you give (set_view_state analysis.freezing_level_km) still works.")
        }
        if session, fetch { model.environment.adopt(plan, data: data) }
        // The nearest water temperature and ΔT(water − T850): fetched only when the call fetches.
        var water: (json: JSONValue, text: String) = (["value_c": .null, "note": "not fetched (fetch false)"], "")
        if fetch {
            let profile = data.flatMap { d in
                d.environment(at: request.focus)?.profile
                    ?? d.hourly.min { abs($0.validTime.timeIntervalSince(request.focus)) < abs($1.validTime.timeIntervalSince(request.focus)) }
            }
            water = await waterTemperatureJSON(at: request.location, time: request.focus, profile: profile, context: context)
            try checkSession(epoch)
        }
        // The environment panel (skew-T, hodograph with the VAD and model winds, storm motions) of the viewer's case.
        var panel: (path: String, content: [ContentBlock])?
        if args.bool("image") ?? false, session, data != nil {
            let key = model.volumes.first { AnalysisStore.siteID($0.volume) == request.site && $0.time == request.focus }?.key
            panel = try panelImage(stem: "\(request.site)-\(Self.fileTime(request.focus))Z-environment") { url in
                try RenderPNGCommand.writeEnvironmentPanel(model, key: key, to: url)
            }
        }
        var result = environmentResult(plan: plan, data: data, session: session, fetched: fetch, water: water, image: panel?.path,
                                       imageNote: (args.bool("image") ?? false) && panel == nil
                                           ? "No image: the panel shows the loaded radar's case (call without lat/lon, fetch true)." : nil)
        result.content += panel?.content ?? []
        return result
    }

    /// Runs the fetch with progress; while no new progress arrives (a slow server, a retry) the text still changes
    /// every 10 s: what it waits on, for how long, and the estimate it is running over.
    nonisolated static func fetchEnvironment(_ plan: EnvironmentPlan, soundings: Bool,
                                             fetcher: @escaping @Sendable (EnvironmentPlan, Bool, EnvironmentProgressHandler?) async throws -> EnvironmentData,
                                             context: ToolContext) async throws -> EnvironmentData {
        let started = Date()
        let last = MCPProgressNote(started)
        await context.progress(0, of: nil, "Fetching " + plan.costText)
        let progress: EnvironmentProgressHandler = { p in
            let text = "\(p.phase) \(p.completed)/\(p.total), " + EnvironmentCost.megabytes(p.bytes)
            last.set(text, completed: Double(p.completed), total: Double(max(p.total, 1)))
            Task { await context.progress(Double(p.completed), of: Double(max(p.total, 1)), text) }
        }
        let task = Task.detached(priority: .userInitiated) { try await fetcher(plan, soundings, progress) }
        let estimate = (plan.modelCost?.seconds ?? 0) + (soundings ? plan.soundings?.cost.seconds ?? 0 : 0)
        let heartbeat = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                let now = Date(), state = last.value
                let quiet = now.timeIntervalSince(state.at)
                guard quiet >= 9 else { continue }
                var text = String(format: "%@ — nothing new for %.0f s (slow server, or a request being retried); %.0f s in", state.text, quiet,
                                  now.timeIntervalSince(started))
                // The cost text's range goes to 45 s per ERA5 hour (1.8 × the 25 s the estimate is made of).
                if estimate > 0, now.timeIntervalSince(started) > estimate * 1.8 { text += ", longer than estimated" }
                await context.progress(state.completed, of: state.total, text)
            }
        }
        defer { heartbeat.cancel() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    // MARK: Result

    private func environmentResult(plan: EnvironmentPlan, data: EnvironmentData?, session: Bool, fetched: Bool,
                                   water: (json: JSONValue, text: String)? = nil, image: String? = nil, imageNote: String? = nil) -> ToolResult {
        let request = plan.request
        var result: [String: JSONValue] = [
            "source": ["id": plan.sourceID.map { .string($0) } ?? .null, "name": .string(plan.sourceName), "reason": .string(plan.reason),
                       "label": data.map { .string($0.label) } ?? .null,
                       "ranked": .array(plan.rankings.map { ["id": .string($0.id), "usable": .bool($0.usable), "reason": .string($0.reason)] })],
            "location": ["lat": .rounded(request.location.latitude, 4), "lon": .rounded(request.location.longitude, 4)],
            "time": Self.iso(request.focus),
            "cost": Self.costJSON(plan),
            "applied_to_viewer": .bool(session && fetched && data != nil),
        ]
        var text = ""
        var focus: TimeEnvironment?
        if let data {
            result["fetched"] = ["bytes": .int(Int(data.report.bytes)), "cached_chunks": .int(data.report.cached),
                                 "fetched_chunks": .int(data.report.fetched), "seconds": .rounded(data.seconds, 1)]
            focus = data.environment(at: request.focus)
            if focus == nil, let p = data.hourly.min(by: { abs($0.validTime.timeIntervalSince(request.focus)) < abs($1.validTime.timeIntervalSince(request.focus)) }) {
                let d = EnvironmentDiagnostics(profile: p)
                focus = TimeEnvironment(time: p.validTime, profile: p, diagnostics: d, isotherms: IsothermSet(profile: p, box: nil))
            }
            if !data.notes.isEmpty { result["notes"] = .array(data.notes.prefix(6).map { .string($0) }) }
            result["attribution"] = .array(((data.hourly.isEmpty ? [] : [data.attribution]) + data.soundings.map(\.profile.attribution)).filter { !$0.isEmpty }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.map { .string($0) })
        }
        if let e = focus, let data {
            let p = e.profile
            result["profile"] = [
                "valid_time": Self.iso(p.validTime), "kind": .string(p.kind.description),
                "distance_km": .rounded(p.distance / 1000, 1), "time_offset_min": .rounded(p.timeOffset / 60, 0),
                "model_ground_m": p.groundHeight.map { .rounded($0, 0) } ?? .null,
                "grid_km": data.resolution.map { .rounded($0 / 1000, 1) } ?? .null,
                "levels": .array(Self.levelsJSON(p)),
            ]
            result["diagnostics"] = Self.diagnosticsJSON(e.diagnostics)
            if let x = e.isotherms.surfaces[0]?.extremes(around: request.location, radius: request.reachKm * 1000) {
                result["freezing_level_over_area_km"] = ["low": .rounded(x.low.height / 1000, 2), "high": .rounded(x.high.height / 1000, 2),
                                                         "note": "ERA5 0 °C surface within the radar's reach; POH uses the value at each column"]
            }
            text = data.label + " at " + request.location.description + ", " + EnvironmentFormat.hour(p.validTime) + ": " + Self.summary(e.diagnostics)
        } else if let data, data.hourly.isEmpty, plan.sourceID != nil {
            text = "No model profile (" + (data.notes.last ?? "no data") + ")."
        } else if plan.sourceID == nil {
            text = "No model source: " + plan.reason + "."
        } else {
            text = "Plan: " + plan.costText + " (not fetched; fetch true fetches it)."
        }
        if let data {
            let model = focus?.diagnostics
            result["soundings"] = .array(zip(data.soundings, data.soundingDiagnostics).map { s, d in Self.soundingJSON(s, d, model: model) })
            if !data.soundingNotes.isEmpty { result["sounding_notes"] = .array(data.soundingNotes.map { .string($0) }) }
            for (s, d) in zip(data.soundings, data.soundingDiagnostics).prefix(2) {
                text += " " + ViewerModel.soundingLabel(s) + " (" + ViewerModel.soundingOffset(s) + ")"
                if let f = d.freezingLevel {
                    text += String(format: ": 0 °C %.2f km", f.value / 1000)
                    if let m = model?.freezingLevel { text += String(format: " (%+.2f km vs the model)", (f.value - m.value) / 1000) }
                }
                text += "."
            }
        }
        if session {
            let key = model.volumes.first { AnalysisStore.siteID($0.volume) == request.site && $0.time == request.focus }?.key
            let lines = model.freezingLevelLines(key)
            result["freezing_level_used"] = .array(lines.map { .string($0) })
            if let first = lines.first { text += " POH uses " + first + "." }
        }
        if let data {
            text += String(format: " Fetched %@ in %.0f s.", EnvironmentCost.megabytes(data.report.bytes), data.seconds)
        }
        if !session, data != nil {
            text += " Not applied to the viewer (isotherms, POH, storm motions): environment without lat/lon applies the loaded radar's case."
        }
        if let water {
            result["water_temperature"] = water.json
            if !water.text.isEmpty { text += " " + water.text }
        }
        if let image { result["image"] = .string(image) }
        if let imageNote { result["image_note"] = .string(imageNote) }
        result["reliability_note"] = "Model values describe a grid box (31 km for ERA5), not a storm's inflow; CAPE/CIN are fragile; wet-bulb zero is low reliability."
        return .data(text.trimmingCharacters(in: .whitespaces), .object(result))
    }

    static func costJSON(_ plan: EnvironmentPlan) -> JSONValue {
        func one(_ c: EnvironmentCost?) -> JSONValue {
            guard let c else { return .null }
            return ["bytes": .int(Int(c.bytes)), "seconds": .rounded(c.seconds, 0), "cached": .bool(c.cached), "text": .string(c.text)]
        }
        return ["model": one(plan.modelCost), "soundings": one(plan.soundings?.cost), "text": .string(plan.costText)]
    }

    static func valueJSON(_ v: EnvironmentValue<Double>?, scale: Double = 1, digits: Int = 2) -> JSONValue {
        guard let v else { return .null }
        return ["value": .rounded(v.value / scale, digits), "reliability": .string(v.reliability.rawValue),
                "typical_error": v.typicalError.map { .rounded($0 / scale, digits) } ?? .null, "reason": .string(v.reason)]
    }

    static func windJSON(_ w: WindVector) -> JSONValue {
        ["from_deg": .rounded(w.directionFrom, 0), "speed_ms": .rounded(w.speed, 1)]
    }

    static func diagnosticsJSON(_ d: EnvironmentDiagnostics) -> JSONValue {
        func shear(_ v: EnvironmentValue<SoundingWind.BulkShear>?) -> JSONValue {
            guard let v else { return .null }
            return ["speed_ms": .rounded(v.value.speed, 1), "layer_m_agl": .array([.rounded(v.value.layer.bottom, 0), .rounded(v.value.layer.top, 0)]),
                    "reliability": .string(v.reliability.rawValue), "reason": .string(v.reason)]
        }
        func parcel(_ v: EnvironmentValue<ParcelResult>?) -> JSONValue {
            guard let v else { return .null }
            return ["cape_j_kg": .rounded(v.value.cape, 0), "cin_j_kg": v.value.cin.map { .rounded($0, 0) } ?? .null,
                    "reliability": .string(v.reliability.rawValue), "reason": .string(v.reason)]
        }
        var motion: JSONValue = .null
        if let s = d.stormMotion {
            motion = ["right": windJSON(s.value.right), "left": windJSON(s.value.left), "method": .string(s.value.method.rawValue),
                      "reliability": .string(s.reliability.rawValue)]
        }
        return [
            "freezing_level_km_msl": valueJSON(d.freezingLevel, scale: 1000),
            "zero_crossings": .int(d.zeroCrossings.crossings.count),
            "minus10_km_msl": valueJSON(d.isotherm10, scale: 1000), "minus20_km_msl": valueJSON(d.isotherm20, scale: 1000),
            "wet_bulb_zero_km_msl": valueJSON(d.wetBulbZero, scale: 1000), "lcl_km_agl": valueJSON(d.lclAGL, scale: 1000),
            "shear_0_1km": shear(d.shear01), "shear_0_3km": shear(d.shear03), "shear_0_6km": shear(d.shear06),
            "mean_wind_0_6km": d.meanWind06.map { m -> JSONValue in
                ["from_deg": .rounded(m.value.directionFrom, 0), "speed_ms": .rounded(m.value.speed, 1), "reliability": .string(m.reliability.rawValue)]
            } ?? .null,
            "bunkers": motion,
            "srh_0_1km_m2s2": valueJSON(d.srh01, digits: 0), "srh_0_3km_m2s2": valueJSON(d.srh03, digits: 0),
            "surface_based": parcel(d.surfaceBased), "mixed_layer": parcel(d.mixedLayer), "most_unstable": parcel(d.mostUnstable),
            "lapse_700_500_k_km": valueJSON(d.lapseRate700500, digits: 1),
            "notes": .array(d.notes.prefix(6).map { .string($0) }),
        ]
    }

    /// At most ~16 levels up to 12 km (the standard pressure levels where present).
    static func levelsJSON(_ p: AtmosphericProfile) -> [JSONValue] {
        let standard: Set<Double> = [1000, 925, 850, 700, 600, 500, 400, 300, 250, 200]
        let column = p.thermodynamicColumn.filter { $0.height <= 12_000 }
        let picked = column.count <= 16 ? column : column.filter { $0.pressure.map { standard.contains($0.rounded()) } ?? false }
        return picked.map { l in
            var o: [String: JSONValue] = ["p_hpa": l.pressure.map { .rounded($0, 0) } ?? .null, "z_km": .rounded(l.height / 1000, 2), "t_c": .rounded(l.temperature, 1),
                                          "td_c": l.dewPoint.map { .rounded($0, 1) } ?? .null]
            if let w = l.wind { o["wind_from_deg"] = .rounded(w.directionFrom, 0); o["wind_ms"] = .rounded(w.speed, 1) }
            return .object(o)
        }
    }

    static func soundingJSON(_ s: SoundingMatch, _ d: EnvironmentDiagnostics, model m: EnvironmentDiagnostics?) -> JSONValue {
        func diff(_ a: Double?, _ b: Double?, _ scale: Double, _ digits: Int) -> JSONValue {
            guard let a, let b else { return .null }
            return .rounded((a - b) / scale, digits)
        }
        let station = s.profile.station
        return [
            "station": .string(station?.name ?? s.profile.model), "wmo": station?.wmo.map { .string($0) } ?? .null,
            "source": .string(s.sourceID), "valid_time": Self.iso(s.profile.validTime),
            "distance_km": .rounded(s.distance / 1000, 0), "time_offset_h": .rounded(s.timeOffset / 3600, 1),
            "freezing_level_km_msl": valueJSON(d.freezingLevel, scale: 1000),
            "minus10_km_msl": valueJSON(d.isotherm10, scale: 1000), "minus20_km_msl": valueJSON(d.isotherm20, scale: 1000),
            "shear_0_6km_ms": d.shear06.map { .rounded($0.value.speed, 1) } ?? .null,
            "bunkers_right": d.stormMotion.map { windJSON($0.value.right) } ?? .null,
            "mu_cape_j_kg": d.mostUnstable.map { .rounded($0.value.cape, 0) } ?? .null,
            "minus_model": [
                "freezing_level_km": diff(d.freezingLevel?.value, m?.freezingLevel?.value, 1000, 2),
                "minus10_km": diff(d.isotherm10?.value, m?.isotherm10?.value, 1000, 2),
                "minus20_km": diff(d.isotherm20?.value, m?.isotherm20?.value, 1000, 2),
                "shear_0_6km_ms": diff(d.shear06?.value.speed, m?.shear06?.value.speed, 1, 1),
                "mu_cape_j_kg": diff(d.mostUnstable?.value.cape, m?.mostUnstable?.value.cape, 1, 0),
            ],
        ]
    }

    static func summary(_ d: EnvironmentDiagnostics) -> String {
        var parts: [String] = []
        if let f = d.freezingLevel { parts.append(String(format: "0 °C %.2f km (%@)", f.value / 1000, f.reliability.rawValue)) }
        if let f = d.isotherm10 { parts.append(String(format: "−10 °C %.2f km", f.value / 1000)) }
        if let f = d.isotherm20 { parts.append(String(format: "−20 °C %.2f km", f.value / 1000)) }
        if let s = d.shear06 { parts.append(String(format: "shear 0–6 km %.1f m/s", s.value.speed)) }
        if let b = d.stormMotion { parts.append(String(format: "Bunkers right from %.0f° at %.1f m/s", b.value.right.directionFrom, b.value.right.speed)) }
        if let m = d.mostUnstable { parts.append(String(format: "MU CAPE %.0f J/kg (%@)", m.value.cape, m.reliability.rawValue)) }
        return parts.joined(separator: ", ") + "."
    }

    /// The freezing level (precedence: user > model or sounding > bright band) and the −10/−20 °C heights at
    /// `point` for volume `key` (the model's surfaces there when it has them), with the source of each.
    func environmentAt(_ key: String, point: LatLon) -> JSONValue {
        var o: [String: JSONValue] = [:]
        let choice = model.analysis.freezingChoice(key)
        var freezing = choice?.height
        var where_ = "the value in use"
        if choice?.used.origin == .model, let h = model.analysis.freezingField(key)?.height(at: point) {
            freezing = h
            where_ = "the model's 0 °C surface at this point"
        }
        o["freezing_level_km_msl"] = freezing.map { .rounded($0 / 1000, 2) } ?? .null
        o["freezing_level_used"] = .array((choice == nil ? ["freezing level: " + model.freezingLevelTitle(key)] : model.freezingLevelLines(key)).map { .string($0) })
        o["freezing_level_here"] = .string(where_)
        if let (data, e) = model.environment(for: key) {
            for (t, name) in [(-10.0, "minus10_km_msl"), (-20.0, "minus20_km_msl")] {
                if let h = e.isotherms.height(t, at: point) { o[name] = .rounded(h / 1000, 2) }
            }
            o["isotherm_source"] = .string(data.label + (e.isotherms.surfaces[-10] != nil ? " surfaces at this point" : " profile at the radar"))
        } else {
            o["minus10_km_msl"] = .null
            o["minus20_km_msl"] = .null
            o["isotherm_source"] = .string("no environment applied to the viewer: environment without lat/lon fetches and applies the "
                + "loaded radar's case (a lat/lon fetch is not applied); POH uses the 0 °C level only")
        }
        return .object(o)
    }

    /// `session_status.environment`.
    func environmentStatus() -> JSONValue {
        guard let c = model.environmentCase else { return .null }
        var o: [String: JSONValue] = [
            "radar": .string(c.request.site), "status": .string(model.environmentStatusText ?? "—"),
            "policy": .string(model.environment.preferences.policy.rawValue),
            "source": c.plan.map { .string($0.sourceName) } ?? .null, "reason": c.plan.map { .string($0.reason) } ?? .null,
            "cost": c.plan.map { .string($0.costText) } ?? .null,
            "isotherms_shown": .bool(model.environment.preferences.isotherms),
            "freezing_level_used": .string(model.freezingLevelLines().first ?? model.freezingLevelTitle()),
        ]
        // An agent driving the app: the prompt bar waits for a click, and how to load it without one.
        if c.status == .awaitingConsent || c.status == .notFetched {
            o["not_loaded"] = .string((c.status == .awaitingConsent ? "awaiting consent at the prompt bar" : "not fetched")
                                      + ": call environment without lat/lon to fetch and apply it")
        }
        if let d = c.data {
            o["label"] = .string(d.label)
            o["soundings"] = .array(d.soundings.map { .string(ViewerModel.soundingLabel($0)) })
            o["hours"] = .int(d.hourly.count)
        }
        return .object(o)
    }
}

/// One isotherm across a time–height image: its height at the point per volume time.
struct MCPIsothermLine {
    var temperature: Double
    var points: [(time: Date, height: Double)]
    var label: String
}

extension MCPToolbox {
    /// The isotherms at `point` for each column's volume: 0 °C by precedence (user > model or sounding > bright
    /// band; the model's surface at the point when the model is used), −10/−20 °C from the environment. `json` is
    /// nil when there is nothing (no freezing level and no environment).
    func columnIsotherms(_ columns: [ColumnHistory.Column], radar: String, point: LatLon)
        -> (lines: [MCPIsothermLine], json: JSONValue?, credit: String?) {
        var series: [Double: [(Date, Double)]] = [:]
        var rows: [JSONValue] = []
        var label = ""
        var credit: String?
        var used = ""
        for c in columns {
            guard let key = model.volumes.first(where: { $0.siteID == radar && $0.time == c.time })?.key else { continue }
            var o: [String: JSONValue] = ["time": Self.iso(c.time)]
            if let choice = model.analysis.freezingChoice(key) {
                var h = choice.height
                if choice.used.origin == .model, let here = model.analysis.freezingField(key)?.height(at: point) { h = here }
                series[0, default: []].append((c.time, h))
                o["freezing_level_km_msl"] = .rounded(h / 1000, 2)
                if used.isEmpty { used = choice.text }
            }
            if let (data, e) = model.environment(for: key) {
                for t in [-10.0, -20.0] {
                    if let h = e.isotherms.height(t, at: point) {
                        series[t, default: []].append((c.time, h))
                        o[t == -10 ? "minus10_km_msl" : "minus20_km_msl"] = .rounded(h / 1000, 2)
                    }
                }
                label = data.label
                credit = credit ?? ViewerModel.environmentCredit(data)
            }
            rows.append(.object(o))
        }
        guard !series.isEmpty else { return ([], nil, nil) }
        let lines = series.sorted { $0.key > $1.key }.map { t, points in
            MCPIsothermLine(temperature: t, points: points,
                            label: String(format: "%.0f °C", t) + (t == 0 ? " (freezing level in use)" : (label.isEmpty ? "" : " (" + label + ")")))
        }
        let json: JSONValue = ["per_volume": .array(rows), "freezing_level_rule": .string(used.isEmpty ? "none" : used),
                               "note": "0 °C by precedence (user > model or sounding > bright band); −10/−20 °C from the environment only"]
        return (lines, json, credit)
    }

    /// Translucent isotherm lines with a label at the right end (time–height images).
    func drawIsotherms(_ lines: [MCPIsothermLine], x: (Date) -> Double, y: (Double) -> Double, plotRight: Double, in ctx: CGContext) {
        for line in lines where !line.points.isEmpty {
            let c = ViewerModel.isothermColours[line.temperature] ?? RGBA8(hex: 0xffffff)
            let colour = CGColor(srgbRed: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255, alpha: 0.85)
            ctx.setStrokeColor(colour)
            ctx.setLineWidth(2)
            ctx.setLineDash(phase: 0, lengths: [8, 5])
            let pts = line.points.map { CGPoint(x: x($0.time), y: y($0.height)) }
            if pts.count == 1, let p = pts.first {
                ctx.strokeLineSegments(between: [CGPoint(x: p.x - 20, y: p.y), CGPoint(x: p.x + 20, y: p.y)])
            } else {
                ctx.addLines(between: pts)
                ctx.strokePath()
            }
            ctx.setLineDash(phase: 0, lengths: [])
            if let last = line.points.last {
                let text = line.label + String(format: " %.2f km", last.height / 1000)
                let origin = CGPoint(x: max(0, min(plotRight - 330, x(last.time) - 330)), y: y(last.height) + 5)
                // A dark plate under the label keeps it readable over the coloured bands.
                let plateWidth = min(330, Double(text.count) * 7.8 + 10)
                ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.78))
                ctx.fill(CGRect(x: origin.x - 4, y: origin.y - 3, width: plateWidth, height: 18))
                MCPImaging.draw(text, at: origin, size: 12, bold: true, color: colour, maxWidth: 330, in: ctx)
            }
        }
    }
}
