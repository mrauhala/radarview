import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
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

    @Test(.timeLimit(.minutes(3))) func releasedModelStopsItsAnalysis() async throws {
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
    @Test(.timeLimit(.minutes(3))) func removedOrReplacedVolumeStopsItsAnalysis() async throws {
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

    /// A model storm motion the environment lacks (no Bunkers right mover): SRV has no motion, and the analysis is
    /// current until the environment changes. Before, it never counted as current (the stamp was kept only when the
    /// motion came from the environment), so the store recomputed SRV without end, and a call waiting for the
    /// analysis waited until its limit.
    @Test(.timeLimit(.minutes(3))) func missingModelMotionIsNotRecomputedForever() async throws {
        guard FileManager.default.fileExists(atPath: Self.small.path), let context = try? RenderContext() else { return }
        let volume = try ODIMReader.read(url: Self.small)
        let store = AnalysisStore(context: context)
        store.settings.motion = .model(.bunkersRight)
        let motions = ModelMotions(source: "ERA5 0.25°", time: volume.nominalTime, right: nil, left: nil, meanWind06: nil,
                                   method: "Bunkers et al. (2000), 0–6 km")
        store.environment["v"] = VolumeEnvironmentInputs(stamp: 7, motions: motions, windProfile: nil, windSource: "ERA5 0.25°")
        store.sync([try Self.loaded("v", volume, context: context, url: Self.small)], priority: "v")
        await store.work.idle()
        #expect(store.work.started == 1, "one analysis, not recomputed")
        #expect(store.pendingCount == 0 && store.analysis("v") != nil && store.analysis("v")?.motion == nil)
        // A new environment: SRV is redone once (it might have the motion now).
        store.environment["v"]?.stamp = 8
        store.environmentChanged(priority: "v")
        await store.work.idle()
        #expect(store.work.started == 2 && store.pendingCount == 0)
    }
}
