import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// The environment (model profiles, soundings) in the viewer: one case per radar, refreshed when the loaded list
/// changes, applied to the analysis (freezing level by precedence, model storm motions, the dealiasing first
/// guess), drawn as isotherms, shown in the environment panel.
extension ViewerModel {
    // MARK: Cases

    /// The site id of the shown volume.
    var environmentSite: String? { current.map { AnalysisStore.siteID($0.volume) } }

    /// The case of the shown radar.
    var environmentCase: EnvironmentCase? { environment.environmentCase(environmentSite) }

    /// What the loaded volumes of `site` (default: the shown radar's) need.
    func environmentRequest(site: String? = nil) -> EnvironmentRequest? {
        guard let site = site ?? environmentSite else { return nil }
        let list = volumes.filter { AnalysisStore.siteID($0.volume) == site }
        guard let first = list.first else { return nil }
        let s = first.volume.site
        let times = Array(Set(list.map(\.time))).sorted()
        guard let last = times.last else { return nil }
        let focus = current.flatMap { AnalysisStore.siteID($0.volume) == site ? $0.time : nil } ?? last
        let reach = (list.map { $0.volume.sweeps.map(\.maxRange).max() ?? 250_000 }.max() ?? 250_000) / 1000
        return EnvironmentRequest(site: site, siteName: s.name, location: LatLon(s), siteHeight: s.height, reachKm: reach,
                                  times: times, focus: focus, sourceID: environment.forcedSource, preferences: environment.preferences,
                                  now: Date())
    }

    /// Brings the shown radar's case up to date (a no-op when nothing changed); called when the loaded list changes
    /// and when another radar is shown. Never per frame.
    func refreshEnvironment(force: Bool = false) {
        guard let request = environmentRequest() else { return }
        environment.refresh(request, force: force)
        // New volumes inside a fetched span get their inputs at once.
        if let c = environment.cases[request.site], c.data != nil {
            let keys = volumes.filter { AnalysisStore.siteID($0.volume) == request.site }.map(\.key)
            if keys.contains(where: { analysis.environment[$0] == nil && analysis.environmentFreezing[$0] == nil }) {
                applyEnvironment(site: request.site)
            }
        }
    }

    /// The store reports a change of `site`'s case: new data is applied to the analysis; the views refresh.
    func environmentChanged(site: String, dataChanged: Bool) {
        if dataChanged { applyEnvironment(site: site) }
        notify([.scene, .info])
    }

    /// Writes the case's per-volume inputs into the analysis (storm motions, wind profile, freezing-level
    /// candidates) and lets it recompute what depends on them.
    func applyEnvironment(site: String) {
        let c = environment.cases[site]
        let loaded = Set(volumes.map(\.key))
        analysis.environment = analysis.environment.filter { loaded.contains($0.key) }
        analysis.environmentFreezing = analysis.environmentFreezing.filter { loaded.contains($0.key) }
        for v in volumes where AnalysisStore.siteID(v.volume) == site {
            guard let c, let data = c.data else {
                analysis.environment[v.key] = nil
                analysis.environmentFreezing[v.key] = nil
                continue
            }
            var freezing = VolumeFreezingInputs()
            if let sounding = data.soundings.first, let d = data.soundingDiagnostics.first, let f = d.freezingLevel {
                freezing.sounding = FreezingLevelCandidate(origin: .sounding, height: f.value, label: Self.soundingLabel(sounding),
                                                           reliability: f.reliability, typicalError: f.typicalError,
                                                           caveat: Self.soundingOffset(sounding))
                if let m20 = d.isotherm20 {
                    freezing.minus20Sounding = FreezingLevelCandidate(origin: .sounding, height: m20.value, label: Self.soundingLabel(sounding),
                                                                      reliability: m20.reliability, typicalError: m20.typicalError,
                                                                      caveat: Self.soundingOffset(sounding))
                }
            }
            if let e = data.environment(at: v.time) {
                let d = e.diagnostics
                let motions = ModelMotions(source: data.label, time: v.time, right: d.stormMotion?.value.right,
                                           left: d.stormMotion?.value.left, meanWind06: d.meanWind06?.value,
                                           method: d.stormMotion?.value.method.rawValue ?? "",
                                           bunkersReliability: d.stormMotion?.reliability, meanReliability: d.meanWind06?.reliability)
                let wind = e.profile.windProfile
                analysis.environment[v.key] = VolumeEnvironmentInputs(stamp: c.generation, motions: motions,
                                                                      windProfile: wind.isEmpty ? nil : wind,
                                                                      windSource: data.label + " at the radar, " + ModelMotions.hhmm(v.time) + "Z")
                if let f = d.freezingLevel {
                    freezing.model = .model(f, label: data.label + " " + ModelMotions.hhmm(v.time) + "Z", atSite: e.isotherms.surfaces[0] == nil)
                }
                freezing.field = e.isotherms.surfaces[0]
                if let m20 = d.isotherm20 {
                    freezing.minus20Model = .model(m20, label: data.label + " " + ModelMotions.hhmm(v.time) + "Z",
                                                   atSite: e.isotherms.surfaces[-20] == nil)
                }
                freezing.minus20Field = e.isotherms.surfaces[-20]
            } else {
                analysis.environment[v.key] = nil
            }
            analysis.environmentFreezing[v.key] = freezing.model == nil && freezing.sounding == nil ? nil : freezing
        }
        analysis.preferSoundingFreezingLevel = environment.preferences.preferSounding
        analysis.environmentChanged(priority: current?.key)
        analysis.updateCells(volumes, site: environmentSite)
        rebuildDerived()
    }

    /// The environment of volume `key` (the model interpolated to its time); nil without one.
    func environment(for key: String?) -> (data: EnvironmentData, time: TimeEnvironment)? {
        guard let key, let v = volumes.first(where: { $0.key == key }),
              let data = environment.cases[AnalysisStore.siteID(v.volume)]?.data, let e = data.environment(at: v.time) else { return nil }
        return (data, e)
    }

    /// "Jokioinen 12Z sounding".
    static func soundingLabel(_ s: SoundingMatch) -> String {
        let name = s.profile.station?.name ?? s.profile.model
        let hour = EnvironmentFormat.hour(s.profile.validTime)
        return name + " " + String(hour.dropFirst(11)) + " sounding"
    }

    /// "112 km away, 1.5 h earlier".
    static func soundingOffset(_ s: SoundingMatch) -> String {
        let t = s.timeOffset
        let when = abs(t) < 600 ? "on time" : (abs(t) >= 3600 ? String(format: "%.1f h", abs(t) / 3600) : String(format: "%.0f min", abs(t) / 60))
            + (abs(t) < 600 ? "" : (t < 0 ? " earlier" : " later"))
        return EnvironmentFormat.distance(s.distance) + " away, " + when
    }

    // MARK: Commands

    /// Fetch Environment (⌥⇧E, the prompt's button, MCP): the shown radar's case now, soundings included.
    func fetchEnvironment() {
        guard let request = environmentRequest() else {
            note("Load a volume first: the environment is fetched for the loaded radar and times", isError: true)
            return
        }
        if environment.cases[request.site] == nil { environment.refresh(request) }
        environment.fetch(site: request.site)
        note("Fetching the environment for \(request.siteName): " + (environment.cases[request.site]?.plan?.costText ?? "planning…"))
        notify(.info)
    }

    func declineEnvironment() {
        guard let site = environmentSite else { return }
        environment.decline(site: site)
        note("Environment not fetched (Analysis ▸ Environment ▸ Fetch, ⌥⇧E, fetches it)")
    }

    func cancelEnvironment() {
        guard let site = environmentSite else { return }
        environment.cancel(site: site)
        note("Environment fetch cancelled")
    }

    func saveEnvironmentPreferences() {
        if persists { Preferences.environment = environment.preferences }
    }

    func toggleEnvironmentPanel() {
        environment.preferences.panel.toggle()
        saveEnvironmentPreferences()
        if environment.preferences.panel { refreshEnvironment() }
        notify(.info)
    }

    func toggleIsotherms() {
        environment.preferences.isotherms.toggle()
        saveEnvironmentPreferences()
        if environment.preferences.isotherms {
            refreshEnvironment()
            note(environmentCase?.data == nil ? "Isotherms 0/−10/−20 °C: no environment yet (⌥⇧E fetches it)"
                 : "Isotherms 0/−10/−20 °C from " + (environmentCase?.data?.label ?? "the model") + " in sections, 3D and time–height images")
        } else {
            note("Isotherms off")
        }
        notify([.scene, .info])
    }

    func setEnvironmentPolicy(_ policy: EnvironmentFetchPolicy) {
        environment.preferences.policy = policy
        saveEnvironmentPreferences()
        note("Environment fetch: " + policy.title)
        if policy != .never { refreshEnvironment(force: environmentCase?.data == nil) }
        notify(.info)
    }

    /// Switches a provider ("era5-arco", "open-meteo", "fmi-meps", "fmi-sounding", "igra") on or off.
    func toggleEnvironmentSource(_ id: String) {
        if environment.preferences.sources.disabledSources.contains(id) {
            environment.preferences.sources.disabledSources.remove(id)
        } else {
            environment.preferences.sources.disabledSources.insert(id)
        }
        saveEnvironmentPreferences()
        refreshEnvironment()
        notify(.info)
    }

    func toggleSoundings() {
        environment.preferences.soundings.toggle()
        saveEnvironmentPreferences()
        refreshEnvironment()
        notify(.info)
    }

    /// The freezing level from the nearest sounding (the user's pick) or the model.
    func togglePreferSounding() {
        environment.preferences.preferSounding.toggle()
        saveEnvironmentPreferences()
        analysis.preferSoundingFreezingLevel = environment.preferences.preferSounding
        analysis.updateCells(volumes, site: environmentSite)
        note("Freezing level for POH: " + freezingLevelTitle())
        rebuildDerived()
        notify([.scene, .info])
    }

    /// The dealiasing first guess from the model wind (off, fallback, override); recomputes the dealiasing.
    func setDealiasFirstGuess(_ mode: EnvironmentFirstGuess) {
        analysis.settings.dealiasFirstGuess = mode
        saveAnalysisSettings()
        analysis.environmentChanged(priority: current?.key)
        note("Dealiasing first guess from the environment's wind: " + mode.title
             + (environmentCase?.data == nil && mode != .off ? " (no environment loaded yet)" : " — recomputing"))
        notify(.info)
    }

    // MARK: Freezing level

    /// The freezing level in use and every cross-check, one line each (panels, MCP).
    func freezingLevelLines(_ key: String? = nil) -> [String] {
        let key = key ?? current?.key
        guard let choice = analysis.freezingChoice(key) else { return ["freezing level: " + freezingLevelTitle(key)] }
        var lines = [choice.text]
        if choice.used.origin == .model, let field = analysis.freezingField(key) {
            let v = volumes.first { $0.key == key }
            let reach = v?.volume.sweeps.map(\.maxRange).max() ?? 250_000
            if let x = field.extremes(around: v.map { LatLon($0.volume.site) }, radius: reach) {
                lines.append(String(format: "POH takes the model's 0 °C surface at each column (%.2f–%.2f km MSL within the radar's reach)",
                                    x.low.height / 1000, x.high.height / 1000))
            }
        }
        if let m = analysis.minus20(key) {
            lines.append("−20 °C level for MESH/POSH " + m.candidate.text + (m.field != nil ? "; per column from the model's surface" : ""))
        }
        for c in choice.crossChecks {
            lines.append(String(format: "cross-check: %@ (%+.2f km)", c.candidate.text, c.difference / 1000))
        }
        return lines
    }

    /// A given freezing level (`height`, m MSL: the user's or a tool caller's) against the environment's and the
    /// bright band of `key`: "cross-check: …" lines with the differences.
    func freezingCrossChecks(_ key: String?, against height: Double) -> [String] {
        let inputs = key.flatMap { analysis.environmentFreezing[$0] }
        guard let choice = FreezingLevel.choose(user: height, model: inputs?.model, sounding: inputs?.sounding,
                                                preferSounding: analysis.preferSoundingFreezingLevel,
                                                brightBand: analysis.analysis(key)?.freezingLevel) else { return [] }
        return choice.crossChecks.map { String(format: "cross-check: %@ (%+.2f km)", $0.candidate.text, $0.difference / 1000) }
    }

    // MARK: Isotherms

    static let isothermColours: [Double: RGBA8] = [
        0: RGBA8(hex: 0xffe066, alpha: 235), -10: RGBA8(hex: 0xc7a6ff, alpha: 235), -20: RGBA8(hex: 0x7ee0c8, alpha: 235),
    ]

    /// The isotherms of viewport `i`'s time (nil while the overlay is off or without an environment).
    func isotherms(_ i: Int) -> (set: IsothermSet, label: String)? {
        guard environment.preferences.isotherms, let key = viewports[safe: i]?.volumeKey ?? current?.key,
              let (data, e) = environment(for: key) else { return nil }
        return (e.isotherms, data.label)
    }

    /// Flat isotherms as height localizers (sections without a sloping surface, 3D views).
    func isothermLocalizers(_ i: Int) -> [Localizer] {
        guard let kind = viewports[safe: i]?.content.kind, kind == .verticalSection || kind == .volume3D,
              let (set, label) = isotherms(i) else { return [] }
        return IsothermSet.temperatures.compactMap { t in
            if kind == .verticalSection, set.surfaces[t] != nil { return nil }
            guard let h = set.flat[t] else { return nil }
            return Localizer(trace: .height(h), color: Self.isothermColours[t] ?? RGBA8(hex: 0xffffff, alpha: 220),
                             label: String(format: "%.0f °C %.2f km (%@)", t, h / 1000, label), sourceViewport: i)
        }
    }

    /// Sloping isotherms along viewport `i`'s section (the model's grid sampled every ~2 km).
    func sectionIsotherms(_ i: Int) -> [SectionIsotherm] {
        guard case .verticalSection(let p)? = viewports[safe: i]?.content, let (set, label) = isotherms(i) else { return [] }
        let length = p.length
        guard length > 0 else { return [] }
        let n = max(2, min(200, Int(length / 2000) + 1))
        var out: [SectionIsotherm] = []
        for t in IsothermSet.temperatures {
            guard let surface = set.surfaces[t] else { continue }
            var points: [SIMD2<Double>] = []
            for k in 0..<n {
                let d = length * Double(k) / Double(n - 1)
                let g = p.point(atDistance: d)
                if let h = surface.height(at: LatLon(latitude: g.latitude, longitude: g.longitude)) { points.append(SIMD2(d, h)) }
            }
            guard points.count >= 2, let lo = points.map(\.y).min(), let hi = points.map(\.y).max() else { continue }
            let text = abs(hi - lo) < 50 ? String(format: "%.2f km", (lo + hi) / 2000) : String(format: "%.2f–%.2f km", lo / 1000, hi / 1000)
            out.append(SectionIsotherm(points: points, color: Self.isothermColours[t] ?? RGBA8(hex: 0xffffff, alpha: 220),
                                       label: String(format: "%.0f °C ", t) + text + " (" + label + ", sloping)"))
        }
        return out
    }

    /// Credits of what the environment overlays show (exported images add them to their credit line).
    var environmentCredits: [String] {
        guard environment.preferences.isotherms, let data = environmentCase?.data, !data.hourly.isEmpty else { return [] }
        return [Self.environmentCredit(data)]
    }

    /// The short credit of an environment source: ERA5's licence wording, the others' attribution. ERA5's notice
    /// carries the year the image is made (the licence's "[Year]"), so the fields' own date goes first: on an old
    /// case the notice's year is not mistaken for the data's.
    static func environmentCredit(_ data: EnvironmentData) -> String {
        guard data.sourceID == ERA5Source.sourceID else { return "Isotherms: " + data.attribution }
        let times = data.hourly.map(\.validTime).sorted()
        guard let first = times.first, let last = times.last else { return "Isotherms: ERA5 (CC BY 4.0); " + ERA5Source.licenceNotice }
        let day = DateFormatter(), hour = DateFormatter()
        for f in [day, hour] {
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
        }
        day.dateFormat = "yyyy-MM-dd HH"
        hour.dateFormat = "HH"
        let sameDay = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: first).day
            == Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: last).day
        let span = first == last ? day.string(from: first)
            : day.string(from: first) + "–" + (sameDay && last.timeIntervalSince(first) < 86_400 ? hour : day).string(from: last)
        return "Isotherms: ERA5 " + span + " UTC (CC BY 4.0); " + ERA5Source.licenceNotice
    }

    // MARK: Prompt and status

    /// The non-modal offer under the "ask" policy: what would be fetched and its cost; nil when nothing is asked.
    var environmentPrompt: String? {
        guard let c = environmentCase, c.status == .awaitingConsent, let plan = c.plan else { return nil }
        if c.data != nil, let s = plan.soundings, !s.cost.cheap {
            return "Fetch soundings for \(c.request.siteName): " + s.cost.text
        }
        return "Fetch environment for \(c.request.siteName): " + plan.costText
    }

    /// One line for the status bar and the panel: source, state, progress.
    var environmentStatusText: String? {
        guard let c = environmentCase else { return nil }
        switch c.status {
        case .planning: return "Environment: choosing the source…"
        case .awaitingConsent: return environmentPrompt
        case .notFetched: return "Environment not fetched (⌥⇧E)"
        case .fetching:
            if let p = c.progress {
                var text = String(format: "Environment: %@ %@ %d/%d, %@", c.sourceLabel, p.phase, p.completed, p.total,
                                  EnvironmentCost.megabytes(p.bytes))
                // A stalled or retried request: say how long nothing has changed.
                if let at = c.progressAt, let started = c.startedAt, Date().timeIntervalSince(at) >= 10 {
                    text += String(format: " (nothing new for %.0f s; %.0f s in)", Date().timeIntervalSince(at), Date().timeIntervalSince(started))
                }
                return text
            }
            return "Environment: fetching " + c.sourceLabel + "…"
        case .ready:
            guard let d = c.data else { return nil }
            return "Environment: " + d.label + (d.soundings.isEmpty ? "" : " + \(d.soundings.count) sounding\(d.soundings.count == 1 ? "" : "s")")
        case .unavailable(let why): return "No model environment: " + why
        case .failed(let why): return "Environment fetch failed: " + why
        }
    }

    // MARK: Command table

    /// The environment commands of the binding table (keys, menus, MCP run_command).
    func performEnvironmentCommand(_ command: ViewerCommand) {
        switch command {
        case .fetchEnvironment: fetchEnvironment()
        case .environmentPanel: toggleEnvironmentPanel()
        case .toggleIsotherms: toggleIsotherms()
        case .environmentPolicy(let word):
            if let policy = EnvironmentFetchPolicy(rawValue: word) { setEnvironmentPolicy(policy) }
        case .environmentSource(let id): toggleEnvironmentSource(id)
        case .environmentSoundings: toggleSoundings()
        case .freezingLevelFromSounding: togglePreferSounding()
        case .dealiasFirstGuess(let word):
            if let mode = EnvironmentFirstGuess(rawValue: word) { setDealiasFirstGuess(mode) }
        case .stormMotionModel(let word):
            if let kind = ModelMotionKind(rawValue: word) {
                setStormMotion(.model(kind))
                if environmentCase?.data == nil { refreshEnvironment() }
            }
        default: break
        }
    }

    /// Menu state of an environment command: checked when on; false when it cannot act.
    func environmentCommandState(_ command: ViewerCommand) -> (on: Bool, enabled: Bool) {
        let p = environment.preferences
        switch command {
        case .fetchEnvironment: return (false, current != nil && environmentCase?.status != .fetching)
        case .environmentPanel: return (p.panel, true)
        case .toggleIsotherms: return (p.isotherms, true)
        case .environmentPolicy(let word): return (p.policy.rawValue == word, true)
        case .environmentSource(let id): return (!p.sources.disabledSources.contains(id), true)
        case .environmentSoundings: return (p.soundings, true)
        case .freezingLevelFromSounding: return (p.preferSounding, true)
        case .dealiasFirstGuess(let word): return (analysis.settings.dealiasFirstGuess.rawValue == word, true)
        case .stormMotionModel(let word): return (analysis.settings.motion == .model(ModelMotionKind(rawValue: word) ?? .bunkersRight), true)
        default: return (false, true)
        }
    }
}
