import Foundation
import RadarCore
import RadarRender
import Testing
@testable import RadarView

/// The automatic fit of the map when a radar opens: a volume whose shown sweep is vertical or short must not start
/// zoomed in on an empty map.
@Suite("Automatic view fit")
struct AutoFitTests {
    static let kuopio = HailMapTests.kuopio

    /// A model with a 800 × 600 drawable, the Kuopio volume as read, and a function that loads a variant of it.
    static func setUp() throws -> (ViewerModel, RadarVolume, (RadarVolume) throws -> LoadedVolume)? {
        guard FileManager.default.fileExists(atPath: kuopio.path), let context = try? RenderContext() else { return nil }
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(800, 600), scale: 1)
        let volume = try ODIMReader.read(url: kuopio)
        return (model, volume, { variant in
            LoadedVolume(key: kuopio.path, reference: .local(kuopio), gpu: try GPUVolume.upload(variant, context: context),
                         timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil)
        })
    }

    /// The radius (metres) the viewport's shorter side shows.
    static func shownRadius(_ model: ViewerModel) -> Double {
        (model.viewports[0].camera?.metresPerPixel ?? 0) * 600 / 2
    }

    static func vertical(_ sweep: Sweep) -> Sweep {
        var s = sweep
        s.elevation = 90
        return s
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func aVolumeOpenedOnAVerticalSweepShowsItsWholeReach() throws {
        let (model, volume, load) = try #require(try Self.setUp())
        var first = volume
        first.sweeps.insert(Self.vertical(volume.sweeps[0]), at: 0)
        model.add(try load(first), select: true)
        #expect(Self.shownRadius(model) > 200_000, "shows \(Self.shownRadius(model)) m")
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func aGrowingVolumeIsFittedAgainUntilTheViewIsMoved() throws {
        let (model, volume, load) = try #require(try Self.setUp())
        var birdbath = volume
        birdbath.sweeps = [Self.vertical(volume.sweeps[0])]
        model.add(try load(birdbath), select: true)
        // Nothing but a vertical sweep: 100 km, not a few metres.
        #expect(abs(Self.shownRadius(model) - 100_000) < 10_000, "shows \(Self.shownRadius(model)) m")

        model.replaceVolume(try load(volume), follow: true)
        #expect(Self.shownRadius(model) > 200_000, "shows \(Self.shownRadius(model)) m")

        // Once the user has zoomed, a later update leaves the view alone.
        var camera = try #require(model.viewports[0].camera)
        camera.metresPerPixel = 50
        for i in model.viewports.indices { model.setCamera(camera, viewport: i) }
        model.replaceVolume(try load(birdbath), follow: true)
        model.replaceVolume(try load(volume), follow: true)
        #expect(model.viewports[0].camera?.metresPerPixel == 50)
    }
}
