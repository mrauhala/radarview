import Foundation
import RadarCore
import RadarData
import RadarModel

// The environment of the loaded volumes (phase 1b): per radar site and loaded span, the chosen model source and
// why, its profiles interpolated to every volume time with their diagnostics, the 0/−10/−20 °C isotherms (sloping
// over the area when the source has a grid), and the nearest soundings beside them (never blended). Fetched off
// the main thread, cancellable, by a persisted policy: cached and cheap data at once, a larger fetch asked once
// per case.

/// How the environment's wind profile serves the dealiasing.
nonisolated enum EnvironmentFirstGuess: String, Codable, Hashable, Sendable, CaseIterable {
    /// Not used (the volume's own VAD references only).
    case off
    /// Where the volume has no reference of its own: no validated high-Nyquist sweep (the whole profile), else
    /// heights more than 1 km beyond the VAD reference profile.
    case fallback
    /// Replaces the VAD references (every sweep anchored to the model wind).
    case override

    var title: String {
        switch self {
        case .off: "off"
        case .fallback: "where the VAD has no reference"
        case .override: "instead of the VAD references"
        }
    }
}

/// When the environment is fetched.
nonisolated enum EnvironmentFetchPolicy: String, Codable, Hashable, Sendable, CaseIterable {
    /// Cached data and cheap sources (MEPS, Open-Meteo, FMI soundings) at once; a larger fetch (ERA5, an IGRA
    /// archive) is offered once per case with its cost.
    case ask
    /// Everything, without asking.
    case always
    /// Nothing until asked (Fetch Environment).
    case never

    var title: String {
        switch self {
        case .ask: "Ask Once per Case (Cheap and Cached at Once)"
        case .always: "Always"
        case .never: "Never (Only When Asked)"
        }
    }
}

/// Persisted environment settings.
nonisolated struct EnvironmentPreferences: Codable, Hashable, Sendable {
    var policy: EnvironmentFetchPolicy = .ask
    /// Per-source switches (`EnvironmentSettings.disabledSources`: "era5-arco", "open-meteo", "fmi-meps",
    /// "fmi-sounding", "igra").
    var sources = EnvironmentSettings()
    /// Nearest soundings beside the model values.
    var soundings = true
    var soundingRadiusKm = 300.0
    var soundingWindowHours = 6.0
    var maximumSoundings = 3
    /// The environment panel.
    var panel = false
    /// 0/−10/−20 °C isotherms in sections, 3D and time–height images.
    var isotherms = false
    /// The freezing level from the nearest sounding instead of the model (the user's pick).
    var preferSounding = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EnvironmentPreferences()
        policy = try c.decodeIfPresent(EnvironmentFetchPolicy.self, forKey: .policy) ?? d.policy
        sources = try c.decodeIfPresent(EnvironmentSettings.self, forKey: .sources) ?? d.sources
        soundings = try c.decodeIfPresent(Bool.self, forKey: .soundings) ?? d.soundings
        soundingRadiusKm = try c.decodeIfPresent(Double.self, forKey: .soundingRadiusKm) ?? d.soundingRadiusKm
        soundingWindowHours = try c.decodeIfPresent(Double.self, forKey: .soundingWindowHours) ?? d.soundingWindowHours
        maximumSoundings = try c.decodeIfPresent(Int.self, forKey: .maximumSoundings) ?? d.maximumSoundings
        panel = try c.decodeIfPresent(Bool.self, forKey: .panel) ?? d.panel
        isotherms = try c.decodeIfPresent(Bool.self, forKey: .isotherms) ?? d.isotherms
        preferSounding = try c.decodeIfPresent(Bool.self, forKey: .preferSounding) ?? d.preferSounding
    }
}

extension Preferences {
    /// Environment settings (policy, sources, soundings, panel, isotherms), as JSON.
    static var environment: EnvironmentPreferences {
        get {
            guard let data = UserDefaults.standard.data(forKey: "environmentSettings"),
                  let settings = try? JSONDecoder().decode(EnvironmentPreferences.self, from: data) else { return EnvironmentPreferences() }
            return settings
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: "environmentSettings") }
        }
    }
}

/// The freezing-level candidates of one volume (`AnalysisStore.freezingChoice`).
nonisolated struct VolumeFreezingInputs: Sendable, Hashable {
    /// The model at the radar at the volume time.
    var model: FreezingLevelCandidate?
    /// The 0 °C surface over the area (sloping; POH takes it at each column).
    var field: IsothermSurface?
    /// The nearest sounding's.
    var sounding: FreezingLevelCandidate?
    /// The −20 °C height for the hail indices (`ColumnProducts.HailIndices`): the model's at the radar, its sloping
    /// surface, and the nearest sounding's (`FreezingLevelCandidate` carries the label, reliability and error).
    var minus20Model: FreezingLevelCandidate? = nil
    var minus20Field: IsothermSurface? = nil
    var minus20Sounding: FreezingLevelCandidate? = nil
}

/// What a case needs: one radar, its volume times, and the settings.
nonisolated struct EnvironmentRequest: Sendable, Hashable {
    var site: String
    var siteName: String
    var location: LatLon
    var siteHeight: Double
    var reachKm: Double
    /// Sorted, unique.
    var times: [Date]
    /// The shown volume's time (soundings are matched to it; long spans are cut around it).
    var focus: Date
    /// Forced provider id; nil: the ranked choice.
    var sourceID: String?
    var preferences: EnvironmentPreferences
    var now: Date

    /// The provider steps (whole hours) the volume times need.
    var hours: [Date] {
        guard let interval = EnvironmentPlanner.interval(times: times, focus: focus) else { return [] }
        let first = (interval.start.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        let last = (interval.end.timeIntervalSince1970 / 3600).rounded(.up) * 3600
        return stride(from: first, through: last, by: 3600).map { Date(timeIntervalSince1970: $0) }
    }
}

/// What fetching a case will take: the provider chosen and why, the area and span, the costs.
nonisolated struct EnvironmentPlan: Sendable {
    struct Ranking: Sendable, Hashable {
        var id: String
        var name: String
        var usable: Bool
        var reason: String
    }

    var request: EnvironmentRequest
    var sourceID: String?
    var sourceName: String
    /// "ERA5: FMI keeps only the current MEPS runs …; also available: Open-Meteo".
    var reason: String
    var rankings: [Ranking]
    var box: LatLonBox
    var interval: DateInterval?
    var modelCost: EnvironmentCost?
    var soundings: SoundingPlan?

    /// A plan without a source (planning failed).
    static func none(_ request: EnvironmentRequest, reason: String) -> EnvironmentPlan {
        EnvironmentPlan(request: request, sourceID: nil, sourceName: "none", reason: reason, rankings: [],
                        box: EnvironmentPlanner.box(around: request.location, reachKm: request.reachKm),
                        interval: EnvironmentPlanner.interval(times: request.times, focus: request.focus), modelCost: nil, soundings: nil)
    }

    /// Fetched without asking under the "ask" policy.
    var cheap: Bool { (modelCost?.cheap ?? true) && (soundings?.cost.cheap ?? true) }

    /// "ERA5, about 180 MB, ~2 min (4 hours not cached) + Norman sounding (IGRA archive, 82 MB)".
    var costText: String {
        var parts: [String] = []
        if let c = modelCost { parts.append(sourceName + ", " + c.text) }
        if let s = soundings, !s.stations.isEmpty, !s.cost.cheap { parts.append("soundings: " + s.cost.text) }
        return parts.joined(separator: " + ")
    }
}

/// The environment of one time: the model profile interpolated to it, its diagnostics and isotherms.
nonisolated struct TimeEnvironment: Sendable {
    var time: Date
    var profile: AtmosphericProfile
    var diagnostics: EnvironmentDiagnostics
    var isotherms: IsothermSet
}

/// A fetched case.
nonisolated struct EnvironmentData: Sendable {
    var sourceID: String
    var sourceName: String
    /// "ERA5 0.25°", "MEPS 2.5 km", "Open-Meteo (ECMWF IFS 0.25°)".
    var label: String
    var attribution: String
    var resolution: Double?
    /// The provider's profiles at whole hours (sorted), and the isotherm surfaces of its grid at those hours.
    var hourly: [AtmosphericProfile]
    var hourlySurfaces: [Date: [Double: IsothermSurface]]
    /// Per requested volume time.
    var times: [Date: TimeEnvironment]
    var soundings: [SoundingMatch]
    var soundingDiagnostics: [EnvironmentDiagnostics]
    var soundingNotes: [String]
    var report: EnvironmentFetchReport
    var notes: [String]
    var seconds: Double
    var fetchedAt: Date
    /// Whether the soundings were asked for (false: left out by the policy or the settings).
    var soundingsFetched: Bool

    /// The environment at `time`: precomputed for the volume times, else interpolated between the hourly profiles
    /// (nil outside them by more than 30 min).
    func environment(at time: Date) -> TimeEnvironment? {
        if let t = times[time] { return t }
        return Self.interpolate(hourly: hourly, surfaces: hourlySurfaces, at: time)
    }

    nonisolated static func interpolate(hourly: [AtmosphericProfile], surfaces: [Date: [Double: IsothermSurface]], at time: Date) -> TimeEnvironment? {
        guard let first = hourly.first, let last = hourly.last,
              time >= first.validTime.addingTimeInterval(-1800), time <= last.validTime.addingTimeInterval(1800) else { return nil }
        let after = hourly.firstIndex { $0.validTime >= time } ?? hourly.count - 1
        let b = hourly[after], a = after > 0 ? hourly[after - 1] : b
        var profile: AtmosphericProfile
        var fraction = 0.0
        if a.validTime == b.validTime || b.validTime == time {
            profile = b
            fraction = 1
        } else if time < a.validTime || time > b.validTime {
            profile = abs(a.validTime.timeIntervalSince(time)) < abs(b.validTime.timeIntervalSince(time)) ? a : b
            fraction = profile == a ? 0 : 1
        } else {
            fraction = time.timeIntervalSince(a.validTime) / b.validTime.timeIntervalSince(a.validTime)
            profile = AtmosphericProfile.interpolate(a, b, at: time) ?? (fraction < 0.5 ? a : b)
        }
        profile.requestedTime = time
        profile.timeOffset = profile.validTime.timeIntervalSince(time)
        var set = IsothermSet(profile: profile)
        let sa = surfaces[a.validTime] ?? [:], sb = surfaces[b.validTime] ?? [:]
        for t in IsothermSet.temperatures {
            if let x = sa[t], let y = sb[t] {
                set.surfaces[t] = x.mixed(with: y, fraction: fraction) ?? (fraction < 0.5 ? x : y)
            } else if let x = sa[t] ?? sb[t] {
                set.surfaces[t] = x
            }
        }
        return TimeEnvironment(time: time, profile: profile, diagnostics: EnvironmentDiagnostics(profile: profile), isotherms: set)
    }
}

/// Where a case stands.
enum EnvironmentStatus: Equatable {
    /// Choosing the source and estimating the cost.
    case planning
    /// Waiting for the user (the "ask" policy and a costly fetch): the prompt shows the cost.
    case awaitingConsent
    /// The user said not now, or the policy is "never": nothing fetched until asked.
    case notFetched
    case fetching
    case ready
    /// No provider covers the place and time (the reason says which and why).
    case unavailable(String)
    case failed(String)
}

/// One radar's environment.
struct EnvironmentCase {
    var request: EnvironmentRequest
    var plan: EnvironmentPlan?
    var status = EnvironmentStatus.planning
    var data: EnvironmentData?
    var progress: EnvironmentProgress?
    var task: Task<Void, Never>?
    /// Bumped when `data` changes (the analysis inputs' stamp).
    var generation = 0
    /// Parts fetched without asking under "ask": the cheap model source and FMI soundings; a costly part waits.
    var startedAt: Date?
    /// When the last progress arrived (a stalled or retried request shows as no news for a while).
    var progressAt: Date?
    /// The span grew while this fetch ran (more volumes loaded): fetched when it ends. Restarting the fetch on every
    /// volume of a load kept it at its first step ("metadata 0/1") until the load ended.
    var grownTo: EnvironmentRequest?

    /// "ERA5 0.25°" or the planned source.
    var sourceLabel: String { data?.label ?? plan?.sourceName ?? "—" }
}

/// The environment of every radar in the session, fetched and kept here; the model applies it to the analysis.
final class EnvironmentStore {
    var preferences: EnvironmentPreferences
    /// A provider asked for by id (MCP `source`, `--environment era5-arco`); nil: the ranked choice.
    var forcedSource: String?
    private(set) var cases: [String: EnvironmentCase] = [:]
    /// Cases the user answered (fetch or not now) under "ask": not asked again (site|day).
    private(set) var answered: Set<String> = []
    /// The whole fetch path replaced (tests): plan and fetch functions.
    var planner: @Sendable (EnvironmentRequest) async -> EnvironmentPlan = { await EnvironmentStore.plan($0) }
    var fetcher: @Sendable (EnvironmentPlan, Bool, EnvironmentProgressHandler?) async throws -> EnvironmentData = {
        try await EnvironmentStore.fetch($0, soundings: $1, progress: $2)
    }
    /// Called on the main thread when a case changes (status, progress, data).
    var onChange: ((String, Bool) -> Void)?
    /// Offscreen renders and tests: `refresh` and `fetch` complete before they return (the caller blocks).
    var synchronous = false
    /// How many fetches were started (diagnostics, tests).
    private(set) var fetchCount = 0
    private var counter = 0

    init(preferences: EnvironmentPreferences = EnvironmentPreferences()) {
        self.preferences = preferences
    }

    func environmentCase(_ site: String?) -> EnvironmentCase? { site.flatMap { cases[$0] } }

    /// "fikan|2026-08-16": the unit asked once under "ask".
    nonisolated static func answerKey(_ request: EnvironmentRequest) -> String {
        request.site + "|" + String(EnvironmentFormat.hour(request.focus).prefix(10))
    }

    // MARK: Refresh

    /// Brings the case of `request.site` up to date: a new case (another span or settings) is planned, then
    /// fetched by the policy; an unchanged one is left alone.
    func refresh(_ request: EnvironmentRequest, force: Bool = false) {
        if let existing = cases[request.site], !force {
            if Self.sameCase(existing.request, request) { return }
            // The span grew (live, more volumes) within what was fetched: keep the data, extend the times.
            if let data = existing.data, Self.covers(data, request) {
                cases[request.site]?.request = request
                return
            }
            // A fetch of the same case is running: it finishes (what it downloads stays in the cache), then the
            // grown span is fetched, which reads only the hours not cached yet.
            if existing.status == .fetching, Self.sameSettings(existing.request, request) {
                cases[request.site]?.grownTo = request
                return
            }
        }
        cases[request.site]?.task?.cancel()
        var c = EnvironmentCase(request: request)
        c.generation = (cases[request.site]?.generation ?? 0) + 1
        c.data = force ? nil : cases[request.site].flatMap { Self.covers($0.data, request) ? $0.data : nil }
        // "Never": nothing is planned (no network) until asked.
        if preferences.policy == .never && !force {
            c.status = c.data != nil ? .ready : .notFetched
            cases[request.site] = c
            onChange?(request.site, false)
            return
        }
        cases[request.site] = c
        startPlan(request.site)
    }

    /// Fetches the case of `site` now (the prompt's button, the command, the MCP tool), soundings included unless
    /// switched off.
    func fetch(site: String) {
        guard let c = cases[site] else { return }
        answered.insert(Self.answerKey(c.request))
        if let plan = c.plan, c.status != .fetching {
            startFetch(site, plan: plan, soundings: preferences.soundings)
        } else if c.plan == nil {
            cases[site]?.status = .planning
            startPlan(site, thenFetch: true)
        }
    }

    /// "Not now": the case is not offered again.
    func decline(site: String) {
        guard let c = cases[site] else { return }
        answered.insert(Self.answerKey(c.request))
        cases[site]?.status = c.data != nil ? .ready : .notFetched
        onChange?(site, false)
    }

    func cancel(site: String) {
        cases[site]?.task?.cancel()
        cases[site]?.task = nil
        cases[site]?.grownTo = nil
        if cases[site]?.status == .fetching || cases[site]?.status == .planning {
            let hasData = cases[site]?.data != nil
            cases[site]?.status = hasData ? .ready : .notFetched
        }
        onChange?(site, false)
    }

    /// Takes a plan (and its data) fetched elsewhere (the MCP `environment` tool) as the case of `request.site`:
    /// any running fetch of the site stops, the data is applied like a fetch of the store's own.
    func adopt(_ plan: EnvironmentPlan, data: EnvironmentData?) {
        let site = plan.request.site
        cases[site]?.task?.cancel()
        var c = EnvironmentCase(request: plan.request)
        c.generation = (cases[site]?.generation ?? 0) + 1
        c.plan = plan
        c.data = data ?? cases[site].flatMap { Self.covers($0.data, plan.request) ? $0.data : nil }
        c.status = c.data != nil ? .ready : (plan.sourceID == nil ? .unavailable(plan.reason) : .notFetched)
        if let data, data.hourly.isEmpty { c.status = plan.sourceID == nil ? .unavailable(plan.reason) : .failed(data.notes.first ?? "no profile") }
        cases[site] = c
        answered.insert(Self.answerKey(plan.request))
        if data != nil { fetchCount += 1 }
        onChange?(site, data != nil)
    }

    /// Forgets everything (settings changed, session closed).
    func reset() {
        for c in cases.values { c.task?.cancel() }
        cases.removeAll()
    }

    nonisolated static func sameCase(_ a: EnvironmentRequest, _ b: EnvironmentRequest) -> Bool {
        a.times == b.times && sameSettings(a, b)
    }

    /// The same radar, sources and sounding settings (the span may differ).
    nonisolated static func sameSettings(_ a: EnvironmentRequest, _ b: EnvironmentRequest) -> Bool {
        a.site == b.site && a.sourceID == b.sourceID && a.preferences.sources == b.preferences.sources
            && a.preferences.soundings == b.preferences.soundings && a.preferences.soundingRadiusKm == b.preferences.soundingRadiusKm
            && a.preferences.soundingWindowHours == b.preferences.soundingWindowHours
    }

    /// Whether `data` (fetched for an earlier request of the site) answers `request`: same source wanted, every
    /// volume time within its hourly profiles.
    nonisolated static func covers(_ data: EnvironmentData?, _ request: EnvironmentRequest) -> Bool {
        guard let data, let first = data.hourly.first?.validTime, let last = data.hourly.last?.validTime else { return false }
        if let forced = request.sourceID, forced != data.sourceID { return false }
        if request.preferences.sources.disabledSources.contains(data.sourceID) { return false }
        return request.times.allSatisfy { $0 >= first.addingTimeInterval(-60) && $0 <= last.addingTimeInterval(60) }
    }

    private func startPlan(_ site: String, thenFetch: Bool = false) {
        guard let request = cases[site]?.request else { return }
        let planner = planner
        if synchronous {
            let plan = (try? Self.blocking(timeout: 300) { await planner(request) })
                ?? EnvironmentPlan.none(request, reason: "Planning the environment fetch timed out")
            installPlan(site, plan, request: request, thenFetch: thenFetch)
            return
        }
        // Above the analysis (.utility), which can fill those threads for a whole load: the plan and the fetch it
        // starts are short and wait on the network, so they are scheduled ahead of it.
        cases[site]?.task = Task { [weak self] in
            let plan = await Task.detached(priority: .userInitiated) { await planner(request) }.value
            guard !Task.isCancelled else { return }
            self?.installPlan(site, plan, request: request, thenFetch: thenFetch)
        }
        onChange?(site, false)
    }

    private func installPlan(_ site: String, _ plan: EnvironmentPlan, request: EnvironmentRequest, thenFetch: Bool) {
        guard cases[site]?.request == request else { return }
        cases[site]?.plan = plan
        cases[site]?.task = nil
        guard plan.sourceID != nil else {
            cases[site]?.status = .unavailable(plan.reason)
            // Soundings alone are still worth showing.
            if preferences.soundings, preferences.policy != .never, plan.soundings?.cost.cheap == true, !(plan.soundings?.stations.isEmpty ?? true) {
                startFetch(site, plan: plan, soundings: true)
            } else {
                onChange?(site, false)
            }
            return
        }
        if let data = cases[site]?.data, Self.covers(data, request) {
            cases[site]?.status = .ready
            onChange?(site, true)
            return
        }
        let asked = answered.contains(Self.answerKey(request))
        let automatic: Bool
        switch preferences.policy {
        case .always: automatic = true
        case .never: automatic = false
        case .ask: automatic = plan.cheap || asked
        }
        if thenFetch || automatic {
            startFetch(site, plan: plan, soundings: preferences.soundings)
        } else if preferences.policy == .ask, plan.modelCost?.cheap ?? true {
            // The model part is cheap: fetch it with the cheap soundings; the costly sounding waits to be asked.
            startFetch(site, plan: plan, soundings: false)
        } else {
            cases[site]?.status = preferences.policy == .ask ? .awaitingConsent : .notFetched
            onChange?(site, false)
        }
    }

    private func startFetch(_ site: String, plan: EnvironmentPlan, soundings: Bool) {
        guard cases[site] != nil else { return }
        cases[site]?.task?.cancel()
        cases[site]?.status = .fetching
        cases[site]?.progress = nil
        cases[site]?.startedAt = Date()
        cases[site]?.progressAt = nil
        fetchCount += 1
        let fetcher = fetcher
        let request = plan.request
        // Progress from any thread, thinned to ~10 per second on the main thread.
        let gate = ProgressGate()
        let progress: EnvironmentProgressHandler = { [weak self] p in
            guard gate.pass() else { return }
            Task { @MainActor in
                guard let self, self.cases[site]?.request == request, self.cases[site]?.status == .fetching else { return }
                self.cases[site]?.progress = p
                self.cases[site]?.progressAt = Date()
                self.onChange?(site, false)
            }
        }
        if synchronous {
            do {
                let data = try Self.blocking(timeout: 600) { try await fetcher(plan, soundings, nil) }
                install(site, data, request: request)
            } catch {
                failed(site, error, request: request)
            }
            return
        }
        cases[site]?.task = Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) { try await fetcher(plan, soundings, progress) }.value
                guard !Task.isCancelled else { return }
                self?.install(site, data, request: request)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(site, error, request: request)
            }
        }
        onChange?(site, false)
    }

    private func install(_ site: String, _ data: EnvironmentData, request: EnvironmentRequest) {
        guard cases[site]?.request.site == request.site else { return }
        cases[site]?.data = data
        cases[site]?.task = nil
        cases[site]?.progress = nil
        cases[site]?.generation += 1
        if data.hourly.isEmpty {
            let plan = cases[site]?.plan
            cases[site]?.status = plan?.sourceID == nil
                ? .unavailable(plan?.reason ?? "no model source") : .failed(data.notes.first ?? "no profile")
        } else {
            cases[site]?.status = .ready
        }
        // Under "ask", a costly sounding left out of an automatic fetch is offered next.
        if preferences.policy == .ask, preferences.soundings, !data.soundingsFetched, let plan = cases[site]?.plan,
           !(plan.soundings?.stations.isEmpty ?? true), !answered.contains(Self.answerKey(request)) {
            cases[site]?.status = .awaitingConsent
        }
        onChange?(site, true)
        if let grown = cases[site]?.grownTo {
            cases[site]?.grownTo = nil
            refresh(grown)
        }
    }

    private func failed(_ site: String, _ error: any Error, request: EnvironmentRequest) {
        cases[site]?.task = nil
        cases[site]?.grownTo = nil
        cases[site]?.progress = nil
        cases[site]?.status = .failed(Self.describe(error))
        onChange?(site, false)
    }

    /// A readable error: offline says so (the user's freezing level and storm motion still work).
    nonisolated static func describe(_ error: any Error) -> String {
        if unreachable(error), let u = error as? URLError {
            return "offline or unreachable (\(u.localizedDescription)); a value you enter still works"
        }
        return error.localizedDescription
    }

    /// The network or the service cannot be reached (not a missing hour): the remaining hours are not tried.
    nonisolated static func unreachable(_ error: any Error) -> Bool {
        guard let u = error as? URLError else { return false }
        switch u.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut:
            return true
        default:
            return false
        }
    }

    // MARK: Planning and fetching (off the main thread)

    /// Chooses the provider (ranked, or the forced one) and estimates the costs; soundings are planned too
    /// (station lists; an IGRA archive's size from a HEAD request).
    nonisolated static func plan(_ request: EnvironmentRequest) async -> EnvironmentPlan {
        let box = EnvironmentPlanner.box(around: request.location, reachKm: request.reachKm)
        let interval = EnvironmentPlanner.interval(times: request.times, focus: request.focus)
        let choice = EnvironmentSources.choose(at: request.location, time: request.focus, now: request.now,
                                               settings: request.preferences.sources)
        let rankings = choice.rankings.map {
            EnvironmentPlan.Ranking(id: $0.source.id, name: $0.source.name, usable: $0.coverage.isCovered && !$0.disabled,
                                    reason: $0.disabled ? "switched off in the settings" : $0.coverage.reason)
        }
        var source = choice.source
        var reason = choice.reason
        if let forced = request.sourceID {
            if let s = EnvironmentSources.source(id: forced) {
                let coverage = s.coverage(at: request.location, time: request.focus, now: request.now)
                source = coverage.isCovered ? s : nil
                reason = coverage.isCovered ? "\(s.name): asked for (\(coverage.reason))" : "\(s.name) asked for but not available: \(coverage.reason)"
            } else {
                source = nil
                reason = "Unknown environment source '\(forced)'"
            }
        }
        var cost: EnvironmentCost?
        if let source, let interval {
            cost = EnvironmentPlanner.modelCost(source, box: box, interval: interval, now: request.now)
        }
        var soundings: SoundingPlan?
        if request.preferences.soundings {
            soundings = await SoundingPlan.make(near: request.location, time: request.focus, radiusKm: request.preferences.soundingRadiusKm,
                                                window: request.preferences.soundingWindowHours * 3600,
                                                maximumStations: request.preferences.maximumSoundings,
                                                settings: request.preferences.sources, now: request.now)
        }
        return EnvironmentPlan(request: request, sourceID: source?.id, sourceName: source?.name ?? "none", reason: reason,
                               rankings: rankings, box: box, interval: interval, modelCost: cost, soundings: soundings)
    }

    /// "ERA5 0.25°", "MEPS 2.5 km", "Open-Meteo 0.25°".
    nonisolated static func label(_ source: any EnvironmentSource) -> String {
        switch source.id {
        case ERA5Source.sourceID: "ERA5 0.25°"
        case FMIMEPSSource.sourceID: "MEPS 2.5 km"
        default:
            source.horizontalResolution >= 10_000 ? String(format: "%@ %.0f km", source.name, source.horizontalResolution / 1000)
                : String(format: "%@ %.1f km", source.name, source.horizontalResolution / 1000)
        }
    }

    /// Fetches the plan: the provider's area over the span in one pass where it has a planner (ERA5), its column
    /// at the radar at every whole hour and its isotherm surfaces, then every volume time interpolated; the
    /// soundings when `soundings`. A time the provider has no data for is left out (noted); nothing at all throws.
    nonisolated static func fetch(_ plan: EnvironmentPlan, soundings: Bool, progress: EnvironmentProgressHandler?) async throws -> EnvironmentData {
        let counter = EnvironmentByteCounter()
        var data = try await EnvironmentByteCounter.$current.withValue(counter) {
            try await fetchCounted(plan, soundings: soundings, progress: progress)
        }
        // ERA5's report counts its chunk downloads; the counter adds the other sources and the soundings.
        data.report.bytes = max(data.report.bytes, counter.bytes)
        return data
    }

    nonisolated private static func fetchCounted(_ plan: EnvironmentPlan, soundings: Bool,
                                                 progress: EnvironmentProgressHandler?) async throws -> EnvironmentData {
        let start = Date()
        let request = plan.request
        var notes: [String] = []
        var report = EnvironmentFetchReport()
        var hourly: [AtmosphericProfile] = []
        var surfaces: [Date: [Double: IsothermSurface]] = [:]
        var source: (any EnvironmentSource)?
        if let id = plan.sourceID { source = EnvironmentSources.source(id: id) }
        if let source {
            if let interval = plan.interval, source is ERA5Source {
                report = try await source.prepare(plan.box, during: interval, progress: progress)
            }
            var firstError: (any Error)?
            for hour in request.hours {
                try Task.checkCancellation()
                do {
                    var p = try await source.profile(at: request.location, time: hour, progress: progress)
                    p.requestedTime = hour
                    hourly.append(p)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    firstError = firstError ?? error
                    notes.append("\(EnvironmentFormat.hour(hour)): \(describe(error))")
                    if unreachable(error) {
                        // Every further hour would wait for the same timeouts.
                        if hour != request.hours.last { notes.append("the remaining hours were not tried") }
                        break
                    }
                }
                if source is ERA5Source, let box = try? await source.box(plan.box, time: hour) {
                    var set: [Double: IsothermSurface] = [:]
                    for t in IsothermSet.temperatures { set[t] = IsothermSurface(box: box, temperature: t) }
                    surfaces[hour] = set
                }
            }
            if hourly.isEmpty, let firstError, !soundings { throw firstError }
            if !(source is ERA5Source) { report.fetched = hourly.count }
        }
        hourly.sort { $0.validTime < $1.validTime }
        var times: [Date: TimeEnvironment] = [:]
        for t in request.times {
            if let e = EnvironmentData.interpolate(hourly: hourly, surfaces: surfaces, at: t) { times[t] = e }
        }
        var matches: [SoundingMatch] = []
        var soundingNotes: [String] = []
        if soundings, let plan = plan.soundings {
            do {
                let r = try await plan.fetch(near: request.location, time: request.focus, window: request.preferences.soundingWindowHours * 3600,
                                             progress: progress)
                matches = r.matches
                soundingNotes = r.notes
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                soundingNotes.append("soundings: \(describe(error))")
            }
        }
        let label = source.map(label) ?? "no model"
        return EnvironmentData(sourceID: source?.id ?? "", sourceName: source?.name ?? "none", label: label,
                               attribution: source?.attribution ?? "", resolution: source?.horizontalResolution,
                               hourly: hourly, hourlySurfaces: surfaces, times: times, soundings: matches,
                               soundingDiagnostics: matches.map { EnvironmentDiagnostics(profile: $0.profile) },
                               soundingNotes: soundingNotes, report: report, notes: notes,
                               seconds: Date().timeIntervalSince(start), fetchedAt: Date(), soundingsFetched: soundings)
    }

    /// Runs `body` on another thread and waits for it (offscreen renders and tests only: the caller blocks).
    nonisolated static func blocking<T: Sendable>(timeout: TimeInterval = 120, _ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = BlockingResult<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let result = box.result else {
            throw EnvironmentError.noData("environment fetch timed out after \(Int(timeout)) s")
        }
        return try result.get()
    }
}

/// Lets through at most one progress report per 100 ms (reports come from many threads).
nonisolated final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast

    func pass() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) >= 0.1 else { return false }
        last = now
        return true
    }
}

/// The result slot of `EnvironmentStore.blocking` (written by the task, read after the semaphore).
nonisolated final class BlockingResult<T: Sendable>: @unchecked Sendable {
    var result: Result<T, any Error>?
}
