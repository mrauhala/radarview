import Foundation
import RadarCore
import RadarData
import RadarModel
import Synchronization
import Testing
@testable import RadarView

/// Phase 1b on the app side: the fetch policy ("ask once per case", always, never) with injected planners and
/// fetchers (no network), the model storm motions and the CLI's freezing level with a unit.
@MainActor
struct EnvironmentStoreTests {
    nonisolated static let t0 = Date(timeIntervalSince1970: 1_246_201_200)   // 2009-06-28 15:00Z

    final class Calls: Sendable {
        let plans = Mutex(0)
        let fetches = Mutex<[Bool]>([])
    }

    nonisolated static func request(site: String = "fikuo", times: [Date] = [t0], policy: EnvironmentFetchPolicy = .ask) -> EnvironmentRequest {
        var p = EnvironmentPreferences()
        p.policy = policy
        return EnvironmentRequest(site: site, siteName: "Kuopio", location: LatLon(latitude: 62.86, longitude: 27.38), siteHeight: 268,
                                  reachKm: 250, times: times, focus: times.last ?? t0, sourceID: nil, preferences: p, now: t0)
    }

    /// A 2 × 2 box whose 0 °C level is near 2.9 km, its profile at the radar.
    nonisolated static func profile(at time: Date) -> AtmosphericProfile? {
        let lats = [62.75, 63.0], lons = [27.25, 27.5], pressures = [1000.0, 850, 700, 500, 400]
        var t: [Float] = [], z: [Float] = [], u: [Float] = [], v: [Float] = []
        for k in 0..<5 {
            for _ in 0..<4 {
                t.append([18, 8, -2, -18, -28][k])
                z.append([100, 1500, 3100, 5700, 7200][k])
                u.append([2, 6, 10, 16, 20][k])
                v.append([4, 6, 6, 4, 2][k])
            }
        }
        let box = AtmosphericBox(latitudes: lats, longitudes: lons, pressures: pressures, temperature: t, height: z, u: u, v: v,
                                 surfaceElevation: [100, 100, 100, 100], surfacePressure: [1005, 1005, 1005, 1005],
                                 surfaceTemperature: [20, 20, 20, 20],
                                 validTime: time, sourceID: ERA5Source.sourceID, model: "ERA5", kind: .reanalysis,
                                 horizontalResolution: 31_000, attribution: "ERA5 test")
        return box.profile(at: LatLon(latitude: 62.86, longitude: 27.38), requestedTime: time)
    }

    nonisolated static func plan(_ request: EnvironmentRequest, cheap: Bool, soundingCost: EnvironmentCost? = nil) -> EnvironmentPlan {
        let cost = cheap ? EnvironmentCost(bytes: 250_000, seconds: 1, cached: false, cheap: true, text: "about 0.3 MB")
            : EnvironmentCost(bytes: 45_000_000, seconds: 25, cached: false, cheap: false, text: "about 45 MB, ~25 s")
        let soundings = soundingCost.map {
            SoundingPlan(stations: [.init(station: AtmosphericProfile.Station(id: "02935", name: "Jyvaskyla", wmo: "02935", latitude: 62.4,
                                                                              longitude: 25.67, elevation: 139),
                                          sourceID: "igra", distance: 102_000, cost: $0)],
                         cost: $0, notes: [])
        }
        return EnvironmentPlan(request: request, sourceID: ERA5Source.sourceID, sourceName: "ERA5", reason: "ERA5: only source",
                               rankings: [], box: LatLonBox(centre: request.location, radiusKm: 250),
                               interval: DateInterval(start: t0, duration: 0), modelCost: cost, soundings: soundings)
    }

    nonisolated static func data(_ plan: EnvironmentPlan, soundings: Bool) -> EnvironmentData {
        let hourly = [profile(at: t0)].compactMap { $0 }
        var times: [Date: TimeEnvironment] = [:]
        for t in plan.request.times {
            if let e = EnvironmentData.interpolate(hourly: hourly, surfaces: [:], at: t) { times[t] = e }
        }
        return EnvironmentData(sourceID: ERA5Source.sourceID, sourceName: "ERA5", label: "ERA5 0.25°", attribution: "ERA5 test",
                               resolution: 31_000, hourly: hourly, hourlySurfaces: [:], times: times, soundings: [], soundingDiagnostics: [],
                               soundingNotes: [], report: EnvironmentFetchReport(), notes: [], seconds: 0, fetchedAt: t0,
                               soundingsFetched: soundings)
    }

    static func store(cheap: Bool, soundingCost: EnvironmentCost? = nil, policy: EnvironmentFetchPolicy, calls: Calls) -> EnvironmentStore {
        var p = EnvironmentPreferences()
        p.policy = policy
        let store = EnvironmentStore(preferences: p)
        store.synchronous = true
        store.planner = { r in
            calls.plans.withLock { $0 += 1 }
            return Self.plan(r, cheap: cheap, soundingCost: soundingCost)
        }
        store.fetcher = { plan, soundings, _ in
            calls.fetches.withLock { $0.append(soundings) }
            return Self.data(plan, soundings: soundings)
        }
        return store
    }

    @Test func askFetchesCheapSourcesAtOnceAndOffersCostlyOnesOnce() {
        let calls = Calls()
        let cheap = Self.store(cheap: true, policy: .ask, calls: calls)
        cheap.refresh(Self.request())
        #expect(cheap.cases["fikuo"]?.status == .ready && calls.fetches.withLock { $0 } == [true])

        let costly = Calls()
        let store = Self.store(cheap: false, policy: .ask, calls: costly)
        store.refresh(Self.request())
        let c = store.cases["fikuo"]
        #expect(c?.status == .awaitingConsent && c?.plan?.costText.contains("45 MB") == true)
        #expect(costly.fetches.withLock { $0 }.isEmpty)
        // One click: fetched; the same case (site and day) is not offered again, also with more volumes.
        store.fetch(site: "fikuo")
        #expect(store.cases["fikuo"]?.status == .ready && store.cases["fikuo"]?.data?.label == "ERA5 0.25°")
        store.refresh(Self.request(times: [Self.t0, Self.t0.addingTimeInterval(300)]))
        #expect(store.cases["fikuo"]?.status != .awaitingConsent)

        // "Not now": not offered again that day.
        let declined = Self.store(cheap: false, policy: .ask, calls: Calls())
        declined.refresh(Self.request())
        declined.decline(site: "fikuo")
        #expect(declined.cases["fikuo"]?.status == .notFetched)
    }

    @Test func aCheapModelIsFetchedWhileACostlySoundingWaitsToBeAsked() {
        let calls = Calls()
        let igra = EnvironmentCost(bytes: 31_000_000, seconds: 20, cached: false, cheap: false, text: "31 MB IGRA archive")
        let store = Self.store(cheap: true, soundingCost: igra, policy: .ask, calls: calls)
        store.refresh(Self.request())
        #expect(calls.fetches.withLock { $0 } == [false])
        #expect(store.cases["fikuo"]?.data != nil && store.cases["fikuo"]?.status == .awaitingConsent)
        store.fetch(site: "fikuo")
        #expect(calls.fetches.withLock { $0 } == [false, true] && store.cases["fikuo"]?.status == .ready)
    }

    @Test func neverPlansNothingAndAlwaysFetchesEverything() {
        let never = Calls()
        let store = Self.store(cheap: false, policy: .never, calls: never)
        store.refresh(Self.request(policy: .never))
        #expect(store.cases["fikuo"]?.status == .notFetched && never.plans.withLock { $0 } == 0)
        // Asked explicitly: planned and fetched.
        store.fetch(site: "fikuo")
        #expect(store.cases["fikuo"]?.status == .ready && never.plans.withLock { $0 } == 1)

        let always = Calls()
        let a = Self.store(cheap: false, policy: .always, calls: always)
        a.refresh(Self.request(policy: .always))
        #expect(a.cases["fikuo"]?.status == .ready && always.fetches.withLock { $0 }.count == 1)
    }

    /// A count tests await: `wait(for:)` returns once `increment()` has brought it to `n`, or when the waiting task
    /// is cancelled (the test's time limit). No clock: beside the full parallel suite it waits for the event itself.
    nonisolated final class Events: Sendable {
        private struct State {
            var count = 0
            var waiters: [UUID: (n: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
        }
        private let state = Mutex(State())

        var count: Int { state.withLock { $0.count } }

        func increment() {
            let due = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.count += 1
                let ready = s.waiters.filter { $0.value.n <= s.count }
                for key in ready.keys { s.waiters[key] = nil }
                return ready.values.map(\.continuation)
            }
            for c in due { c.resume() }
        }

        func wait(for n: Int) async {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let now = state.withLock { s -> Bool in
                        if s.count >= n || Task.isCancelled { return true }
                        s.waiters[id] = (n, c)
                        return false
                    }
                    if now { c.resume() }
                }
            } onCancel: {
                state.withLock { $0.waiters.removeValue(forKey: id) }?.continuation.resume()
            }
        }
    }

    /// More volumes loaded while the environment is fetched (an open_event load) do not restart the fetch: it
    /// finishes, then the grown span is checked (covered here, so no second fetch). Before, every loaded volume
    /// cancelled and restarted it, and it sat at its first step ("metadata 0/1") for the whole load.
    @Test(.timeLimit(.minutes(5))) func aGrowingSpanDoesNotRestartARunningFetch() async throws {
        let started = Events(), release = Events(), finished = Events(), ready = Events()
        var p = EnvironmentPreferences()
        p.policy = .always
        let store = EnvironmentStore(preferences: p)
        store.planner = { Self.plan($0, cheap: true) }
        store.fetcher = { plan, soundings, progress in
            started.increment()
            await release.wait(for: 1)   // held until the span has grown
            finished.increment()
            var d = Self.data(plan, soundings: soundings)
            d.hourly = [Self.profile(at: Self.t0), Self.profile(at: Self.t0.addingTimeInterval(3600))].compactMap { $0 }
            return d
        }
        store.onChange = { [weak store] site, _ in
            if site == "fikuo", store?.cases[site]?.status == .ready { ready.increment() }
        }
        store.refresh(Self.request(policy: .always))
        await started.wait(for: 1)
        try #require(store.cases["fikuo"]?.status == .fetching)
        for k in 1...5 {
            store.refresh(Self.request(times: (0...k).map { Self.t0.addingTimeInterval(Double($0) * 300) }, policy: .always))
        }
        #expect(store.cases["fikuo"]?.status == .fetching)
        release.increment()
        await ready.wait(for: 1)
        #expect(store.cases["fikuo"]?.status == .ready)
        #expect(started.count == 1 && finished.count == 1, "one fetch, not restarted")
        #expect(store.cases["fikuo"]?.request.times.count == 6, "the grown span, covered by the data")
    }

    @Test func aFailedFetchSaysOfflineAndKeepsTheUsersValue() {
        let store = EnvironmentStore(preferences: EnvironmentPreferences())
        store.synchronous = true
        store.preferences.policy = .always
        store.planner = { Self.plan($0, cheap: true) }
        store.fetcher = { _, _, _ in throw URLError(.notConnectedToInternet) }
        store.refresh(Self.request(policy: .always))
        guard case .failed(let why)? = store.cases["fikuo"]?.status else {
            Issue.record("expected a failed state")
            return
        }
        #expect(why.contains("offline") && why.contains("a value you enter still works"))
        // The precedence still takes the user's value (nothing from the model).
        let choice = FreezingLevel.choose(user: 2900, model: nil, sounding: nil, brightBand: nil)
        #expect(choice?.used.origin == .user)
    }

    @Test func diagnosticsOfTheTestProfileAreSane() throws {
        let p = try #require(Self.profile(at: Self.t0))
        let d = EnvironmentDiagnostics(profile: p)
        let f = try #require(d.freezingLevel)
        // 0 °C between 850 hPa (8 °C, 1500 m) and 700 hPa (−2 °C, 3100 m).
        #expect(f.value > 2600 && f.value < 3000)
        #expect(d.meanWind06 != nil)
    }
}

struct ModelStormMotionTests {
    private static func motions() -> ModelMotions {
        ModelMotions(source: "ERA5 0.25°", time: Date(timeIntervalSince1970: 1_246_201_200), right: WindVector(speed: 11.5, directionFrom: 0),
                     left: WindVector(speed: 8.6, directionFrom: 264), meanWind06: WindVector(speed: 6.9, directionFrom: 321),
                     method: "effectiveLayer", bunkersReliability: .moderate, meanReliability: .higher)
    }

    private static func vad(top km: Double) -> VADMeanWind? {
        VADMeanWind(levels: stride(from: 0.3, through: km, by: 0.3).map { (height: $0 * 1000, wind: WindVector(u: 8, v: 6)) })
    }

    @Test func modelMotionsAreLabelledWithTheirSource() throws {
        let (w, title, fromModel) = VolumeAnalyzer.stormMotion(.model(.bunkersRight), meanWind: nil, environment: Self.motions())
        #expect(fromModel && w.map { abs($0.speed - 11.5) < 1e-9 } == true)
        #expect(title.contains("Bunkers right (") && title.contains("ERA5 0.25°") && title.contains("15:00Z"))
        #expect(title.contains("moderate") && title.hasSuffix("at 11.5 m/s"))
        let (none, why, _) = VolumeAnalyzer.stormMotion(.model(.bunkersLeft), meanWind: nil, environment: nil)
        #expect(none == nil && why.contains("needs an environment"))
    }

    @Test func theModelMeanWindReplacesAShallowVADOnlyWithAnEnvironment() throws {
        let shallow = try #require(Self.vad(top: 2.0))
        let (w, title, fromModel) = VolumeAnalyzer.stormMotion(.vad, meanWind: shallow, environment: Self.motions())
        #expect(fromModel && w.map { abs($0.directionFrom - 321) < 1e-6 } == true)
        #expect(title.contains("model") || title.contains("ERA5"))
        #expect(title.contains("VAD default not usable") && title.contains("too shallow"))
        // Without an environment: none, as before.
        let (none, _, _) = VolumeAnalyzer.stormMotion(.vad, meanWind: shallow, environment: nil)
        #expect(none == nil)
        // A deep VAD stays the default.
        let deep = try #require(Self.vad(top: 4.5))
        let (vad, vadTitle, model) = VolumeAnalyzer.stormMotion(.vad, meanWind: deep, environment: Self.motions())
        #expect(!model && vad.map { abs($0.u - 8) < 1e-9 } == true && vadTitle.hasPrefix("VAD mean"))
    }
}

struct EnvironmentCommandLineTests {
    @Test func freezingLevelTakesAUnit() {
        #expect(CommandLineOptions.freezingLevelMetres("2.9km") == 2900)
        #expect(CommandLineOptions.freezingLevelMetres("2.9 km") == 2900)
        #expect(CommandLineOptions.freezingLevelMetres("2900m") == 2900)
        // Bare numbers: ≥ 100 are metres (the old form), below 100 km.
        #expect(CommandLineOptions.freezingLevelMetres("2900") == 2900)
        #expect(CommandLineOptions.freezingLevelMetres("2.9") == 2900)
        #expect(CommandLineOptions.freezingLevelMetres("150") == 150)
        #expect(CommandLineOptions.freezingLevelMetres("12km") == nil)
        #expect(CommandLineOptions.freezingLevelMetres("high") == nil)
        let o = CommandLineOptions.parse(["RadarView", "--render-png", "o.png", "--environment", "era5-arco", "--isotherms",
                                          "--analysis", "freezing-level=2.92km,dealias-first-guess=fallback", "--motion", "bunkers-right", "a.h5"])
        #expect(o.errors.isEmpty && o.environment == "era5-arco" && o.isotherms)
        #expect(o.analysisSettings == ["freezing-level=2.92km", "dealias-first-guess=fallback"])
        #expect(o.motion == .model(.bunkersRight))
        #expect(!CommandLineOptions.parse(["RadarView", "--render-png", "o.png", "--analysis", "freezing-level=2.9x", "a.h5"]).errors.isEmpty)
        // A bare --environment is the ranked choice; the next argument stays a file.
        let auto = CommandLineOptions.parse(["RadarView", "--render-png", "o.png", "--environment", "a.h5"])
        #expect(auto.environment == "auto" && auto.files.map(\.lastPathComponent) == ["a.h5"])
    }
}
