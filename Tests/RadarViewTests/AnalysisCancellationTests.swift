import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import Synchronization
import Testing
@testable import RadarView

/// Analysis nobody will read stops (`AnalysisStore`, cancellation): released with its model, a store stops the volume
/// it is analysing and starts no other; a removed or replaced volume's analysis stops. Before, the background task
/// held the store, so a released model's volumes went on being dealiased one after another at full CPU (in the
/// test suite: every finished test's volumes, slowing every other test).
///
/// Event-based: the waits are for the work to start and to end (`AnalysisWork`), with no wall-clock bound but the
/// hang guard. A Kuopio 2009 volume takes 15–70 s to analyse in a debug build, and the computation checks its flag
/// once per sweep and pass (each at most about a second there), so it is stopped long before it could finish.
@MainActor
struct AnalysisCancellationTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5")

    /// Velocity only, eight sweeps: analysed in a few seconds.
    static let small = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/ord/2026_12_08_NO_nohur_PVOL_nohur@20261208T1816@2.6_5.2_8.6_13.0_18.6_25.8_35.0_90.0@VRADH.h5")

    static func loaded(_ key: String, _ volume: RadarVolume, context: RenderContext, url: URL = fixture) throws -> LoadedVolume {
        LoadedVolume(key: key, reference: .local(url), gpu: try GPUVolume.upload(volume, context: context),
                     timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil)
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"), .timeLimit(.minutes(3)))
    func releasedModelStopsItsAnalysis() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path), let context = try? RenderContext() else { return }
        let volume = try ODIMReader.read(url: Self.fixture)
        var model: ViewerModel? = ViewerModel(context: context, persists: false)
        weak var store = model?.analysis
        let work = try #require(model?.analysis.work)
        // Two volumes queued: the first starts, the second waits behind it.
        model?.add(try Self.loaded("a", volume, context: context), select: true)
        model?.add(try Self.loaded("b", volume, context: context), select: false)
        await work.started(atLeast: 1)
        model = nil
        await work.idle()
        #expect(store == nil, "the store is released with its model")
        #expect(work.started == 1, "nothing more started after the release")
        #expect(work.cancelled == 1, "the running analysis was stopped, not finished")
    }

    /// Replacing the volume being analysed stops its analysis and starts the new one's; removing every volume (what
    /// clearing the session does: `ViewerModel.removeAll`) stops that one and leaves nothing queued.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"), .timeLimit(.minutes(3)))
    func removedOrReplacedVolumeStopsItsAnalysis() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path), let context = try? RenderContext() else { return }
        let volume = try ODIMReader.read(url: Self.fixture)
        let store = AnalysisStore(context: context)
        let work = store.work
        store.sync([try Self.loaded("a", volume, context: context)], priority: "a")
        await work.started(atLeast: 1)
        store.sync([try Self.loaded("a", volume, context: context)], priority: "a")
        await work.started(atLeast: 2)
        #expect(work.cancelled == 1, "the replaced volume's analysis was stopped")
        store.sync([], priority: nil)
        await work.idle()
        #expect(work.cancelled == 2, "the removed volume's analysis was stopped")
        #expect(work.started == 2)
        #expect(store.pendingCount == 0 && store.analysis("a") == nil)
    }

    /// The series the cells were computed for changes while they run (a time window shortened, another site): the run
    /// stops, the new series' cells are computed and published, and the frames finished before stay cached. Before,
    /// the run went on to the end, published cells of volumes no longer shown, and only then started the new series.
    /// The run is held at its start (`cellsRunGate`) until the series has changed: four frames of three sweeps are
    /// segmented in parallel in about a second, so with the main actor busy (a full test run) the run could otherwise
    /// finish before the change, and then publishing its cells is right and nothing is cancelled. The time limit is
    /// only the hang guard.
    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"), .timeLimit(.minutes(10)))
    func cellsStopWhenTheirSeriesChanges() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path), let context = try? RenderContext() else { return }
        let volume = try ODIMReader.read(url: Self.fixture)
        let store = AnalysisStore(context: context)
        store.settings.cellsShown = true
        let gate = Latch()
        store.cellsRunGate = { await gate.wait() }
        let series = try (0..<4).map { k in
            var v = volume
            v.sweeps = Array(volume.sweeps.prefix(3))
            v.nominalTime = volume.nominalTime.addingTimeInterval(300 * Double(k))
            return try Self.loaded("v\(k)", v, context: context)
        }
        store.updateCells(series, site: nil)
        await store.work.started(atLeast: 1)
        // The same series again while it runs: left to run, not queued a second time.
        store.updateCells(series, site: nil)
        #expect(store.work.cancelled == 0)
        store.updateCells(Array(series.prefix(1)), site: nil)
        gate.open()
        await store.work.idle()
        #expect(store.work.cancelled == 1, "the run for the four volumes was stopped")
        #expect(store.work.started == 2, "then the one volume's cells were computed, once")
        #expect(store.cells?.frames.map(\.key) == ["v0"])
    }

    /// A model storm motion the environment lacks (no Bunkers right mover): SRV has no motion, and the analysis is
    /// current until the environment changes. Before, it never counted as current (the stamp was kept only when the
    /// motion came from the environment), so the store recomputed SRV without end, and a call waiting for the
    /// analysis waited until its limit.
    /// Waits by count (`settles`), not by the clock: a loop shows as a second analysis at once, while one analysis may
    /// take minutes in a loaded full suite (the store's utility-priority work, which `settles` raises as a call does).
    @Test(.requiresMetal, .timeLimit(.minutes(10)),
          .requiresFixtures("ord/2026_12_08_NO_nohur_PVOL_nohur@20261208T1816@2.6_5.2_8.6_13.0_18.6_25.8_35.0_90.0@VRADH.h5"))
    func missingModelMotionIsNotRecomputedForever() async throws {
        guard FileManager.default.fileExists(atPath: Self.small.path), let context = try? RenderContext() else { return }
        let volume = try ODIMReader.read(url: Self.small)
        let store = AnalysisStore(context: context)
        store.settings.motion = .model(.bunkersRight)
        let motions = ModelMotions(source: "ERA5 0.25°", time: volume.nominalTime, right: nil, left: nil, meanWind06: nil,
                                   method: "Bunkers et al. (2000), 0–6 km")
        store.environment["v"] = VolumeEnvironmentInputs(stamp: 7, motions: motions, windProfile: nil, windSource: "ERA5 0.25°")
        store.sync([try Self.loaded("v", volume, context: context, url: Self.small)], priority: "v")
        #expect(await Self.settles(store, startedAtMost: 1), "the store kept analysing (\(store.work.started) analyses)")
        #expect(store.work.started == 1, "one analysis, not recomputed")
        #expect(store.pendingCount == 0 && store.analysis("v") != nil && store.analysis("v")?.motion == nil)
        // A new environment: SRV is redone once (it might have the motion now).
        store.environment["v"]?.stamp = 8
        store.environmentChanged(priority: "v")
        #expect(await Self.settles(store, startedAtMost: 2), "the store kept analysing (\(store.work.started) analyses)")
        #expect(store.work.started == 2 && store.pendingCount == 0)
        store.work.cancelAll()
    }

    /// The model wind as dealiasing first guess, on a volume that cannot use it: one without velocity, and one with an
    /// empty profile. One analysis, then none. Before, the stamp of the first guess was recorded only when the
    /// dealiaser used it, while the store wanted it whenever the setting was on and a profile was there: such a volume
    /// never counted as current and was analysed again without end.
    @Test(.requiresMetal, .timeLimit(.minutes(10)),
          .requiresFixtures("ord/2026_12_08_NO_nohur_PVOL_nohur@20261208T1816@2.6_5.2_8.6_13.0_18.6_25.8_35.0_90.0@VRADH.h5"),
          arguments: [false, true])
    func unusableFirstGuessIsNotRecomputedForever(withoutVelocity: Bool) async throws {
        guard FileManager.default.fileExists(atPath: Self.small.path), let context = try? RenderContext() else { return }
        var volume = try ODIMReader.read(url: Self.small)
        if withoutVelocity {
            // The same gates as reflectivity: nothing to dealias.
            for i in volume.sweeps.indices {
                if let m = volume.sweeps[i].moments[.vradh] { volume.sweeps[i].moments = [.dbzh: m] }
            }
        }
        let profile = withoutVelocity ? WindProfile(levels: [.init(height: 500, wind: WindVector(u: 5, v: 5)),
                                                             .init(height: 5000, wind: WindVector(u: 20, v: 10))])
            : WindProfile(levels: [])
        let store = AnalysisStore(context: context)
        store.settings.dealiasFirstGuess = .fallback
        store.environment["v"] = VolumeEnvironmentInputs(stamp: 3, motions: nil, windProfile: profile, windSource: "ERA5 0.25°")
        store.sync([try Self.loaded("v", volume, context: context, url: Self.small)], priority: "v")
        #expect(await Self.settles(store, startedAtMost: 1), "the store kept analysing (\(store.work.started) analyses)")
        #expect(store.work.started == 1, "one analysis, not recomputed")
        #expect(store.analysis("v") != nil && store.analysis("v")?.dealiasFirstGuess == nil, "the first guess was not used")
        // A new environment: the dealiasing is redone once (the wind might be usable now).
        store.environment["v"]?.stamp = 4
        store.environmentChanged(priority: "v")
        #expect(await Self.settles(store, startedAtMost: 2), "the store kept analysing (\(store.work.started) analyses)")
        #expect(store.work.started == 2)
        store.work.cancelAll()
    }

    /// Waits until nothing runs and nothing is pending: false as soon as more than `startedAtMost` analyses have
    /// started (the store analyses again without end; `AnalysisWork.idle` would wait for ever), or after `seconds`.
    /// One analysis may take a minute or more under a loaded full suite: the count, not the clock, tells a loop. The
    /// store's work runs at utility priority unless a call waits for it; this waits as a call does (`beginWaiting`,
    /// as `MCPToolbox.waitForAnalysis`), so the work is not starved by the other tests.
    private static func settles(_ store: AnalysisStore, startedAtMost: Int, seconds: Int = 480) async -> Bool {
        store.beginWaiting()
        defer { store.endWaiting() }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline, store.work.started <= startedAtMost {
            if store.work.running == 0 && store.pendingCount == 0 { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

/// Holds its waiters until opened; open, it lets every later waiter through.
nonisolated private final class Latch: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let open = state.withLock { s in
                if s.open { return true }
                s.waiters.append(c)
                return false
            }
            if open { c.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        for c in waiters { c.resume() }
    }
}
