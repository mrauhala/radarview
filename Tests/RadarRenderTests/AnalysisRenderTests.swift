import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

/// RadarRender's side of the analysis tools: families and scales of derived and uncorrected quantities, the
/// augmented GPU volume, the sweep table's terrain-following rule, the echo-top guards, and the bindings.
@Suite struct AnalysisRenderTests {
    @Test func derivedAndUncorrectedQuantitiesHaveTheirFamilies() {
        #expect(QuantityFamily(Quantity("SRV")) == .velocity)
        #expect(QuantityFamily(Quantity("VRADDH")) == .velocity)
        #expect(QuantityFamily(Quantity("ASHR")) == .shear)
        #expect(QuantityFamily(Quantity("RSHR")) == .shear)
        #expect(QuantityFamily(Quantity("VFOLD")) == .foldNumber)
        #expect(QuantityFamily(Quantity("THMDBZH")) == .clutterCorrection)
        let uncorrected = [("UZDR", "ZDR"), ("URHOHV", "RHOHV"), ("UPHIDP", "PHIDP"), ("UKDP", "KDP"), ("UDBZH", "DBZH"),
                           ("UVRADH", "VRADH"), ("UWRADH", "WRADH"), ("USQIH", "SQIH"), ("ULDR", "LDR"), ("USNR", "SNR")]
        for (u, base) in uncorrected {
            #expect(QuantityFamily(Quantity(u)) == QuantityFamily(Quantity(base)), "\(u)")
            #expect(QuantityFamily(Quantity(u)) != .other, "\(u)")
        }
        #expect(QuantityFamily(Quantity("UNKNOWN")) == .other)
        #expect(QuantityFamily(Quantity("U")) == .other)
        // Fold numbers are categorical: never interpolated between sweeps, never smoothed.
        #expect(VolumeSamplingRules.defaults(for: Quantity("VFOLD")).interpolable == false)
        #expect(!ColorScales.scale(for: Quantity("VFOLD")).allowsSmoothing)
        #expect(ColorScales.scale(for: Quantity("ASHR")).range == -10...10)
        #expect(ColorScales.scale(for: Quantity("SRV"), nyquist: 8).range == -8...8)
        let names = Set(ColorScales.allLUTScales.map(\.name))
        for scale in [ColorScales.shear, ColorScales.foldNumber, ColorScales.clutterCorrection] { #expect(names.contains(scale.name)) }
    }

    @Test func terrainFollowingSweepsAreNotPartOfTheVolumeTable() {
        var tilted = Synthetic.sweep(elevation: 0.8)
        // DWD's precipitation scan: the elevation follows the terrain, 0.5–1.8° around the circle.
        tilted.rayElevationStart = (0..<360).map { Float(0.5 + 1.3 * Double($0) / 359) }
        tilted.rayElevationStop = tilted.rayElevationStart
        #expect(tilted.isTerrainFollowing)
        let volume = Synthetic.volume([Synthetic.sweep(elevation: 0.5), tilted, Synthetic.sweep(elevation: 1.5)])
        let table = VolumeSweepTable(volume: volume, quantity: .dbzh)
        #expect(table.entries.map(\.sweepIndex) == [0, 2])
        #expect(table.excludedSweeps == [1])
    }

    /// Echo top: a single-gate point target never sets the top, nor does a gate whose beam top is above 20 km.
    @Test func echoTopIgnoresPointTargetsAndImpossibleHeights() {
        func volume(elevation: Double, gates: [Int]) -> RadarVolume {
            let encoding = MomentEncoding(gain: 0.5, offset: -32)
            let empty = Synthetic.plane(rays: 360, bins: 400) { _, _ in 0 }
            let target = Synthetic.plane(rays: 360, bins: 400) { ray, bin in ray == 10 && gates.contains(bin) ? 228 : 0 }   // 82 dBZ
            func moment(_ plane: PlaneBuffer) -> Moment { Synthetic.moment(.dbzh, plane: plane, gain: encoding.gain, offset: encoding.offset) }
            return Synthetic.volume([
                Synthetic.sweep(bins: 400, rangeStep: 250, elevation: 0.5, moments: [.dbzh: moment(empty)]),
                Synthetic.sweep(bins: 400, rangeStep: 250, elevation: elevation, moments: [.dbzh: moment(target)]),
            ])
        }
        func top(_ v: RadarVolume, bin: Int, elevation: Double) -> (state: VolumeSampleState, top: Double?) {
            let reference = VolumeSamplerReference(volume: v, quantity: .dbzh)
            let range = 250 * (Double(bin) + 0.5)
            let s = BeamGeometry.standard.groundDistance(range: range, elevation: elevation)
            let r = reference.echoTop(groundDistance: s, azimuth: 10.5, threshold: 45)
            return (r.state, r.top)
        }
        // A 3-gate echo at 4°: a top.
        let real = top(volume(elevation: 4, gates: [200, 201, 202]), bin: 201, elevation: 4)
        #expect(real.state == .value)
        #expect((real.top ?? 0) > 3_000 && (real.top ?? 0) < 6_000)
        // One gate alone: no top (the column is measured, so undetect).
        let point = top(volume(elevation: 4, gates: [201]), bin: 201, elevation: 4)
        #expect(point.state == .undetect)
        // A real-looking echo at 40° and 75 km: tops near 50 km are not weather.
        let high = top(volume(elevation: 40, gates: [299, 300, 301]), bin: 300, elevation: 40)
        #expect(high.state == .undetect)
        #expect(VolumeSamplerReference.echoTopCeiling == 20_000)
    }

    @Test(.requiresMetal)
    func augmentedVolumeSharesPlanesAndAddsDerivedOnes() throws {
        let context = try #require(PPIRenderTests.context)
        let base = Synthetic.volume([Synthetic.sweep(), Synthetic.sweep(elevation: 1.5)])
        let gpu = try GPUVolume.upload(base, context: context)
        var derived = base
        let srv = Synthetic.moment(Quantity("SRV"), plane: Synthetic.plane(rays: 360, bins: 500) { r, b in UInt16(1 + r + b) })
        derived.sweeps[1].moments[Quantity("SRV")] = srv
        let augmented = try GPUVolume.augmenting(gpu, with: derived, context: context)
        #expect(augmented.volume.quantities.contains(Quantity("SRV")))
        #expect(augmented.sweeps[1].planes[Quantity("SRV")] != nil)
        #expect(augmented.sweeps[0].planes[Quantity("SRV")] == nil)
        // The base planes and the azimuth tables are the same objects (no copy, no new upload).
        #expect(augmented.sweeps[0].planes[.dbzh]?.buffer === gpu.sweeps[0].planes[.dbzh]?.buffer)
        #expect(augmented.sweeps[1].azimuthTexture === gpu.sweeps[1].azimuthTexture)
        #expect(augmented.byteCount == gpu.byteCount + 360 * 500 * 2)
        let other = Synthetic.volume([Synthetic.sweep()])
        #expect(throws: (any Error).self) { try GPUVolume.augmenting(gpu, with: other, context: context) }
    }

    @Test func analysisCommandsAreBound() {
        #expect(KeyBindings.command(for: .char("v", .shift)) == .toggleDealiased)
        #expect(KeyBindings.command(for: .char("s")) == .derived("SRV"))
        #expect(KeyBindings.command(for: .char("a", .shift)) == .derived("ASHR"))
        #expect(KeyBindings.command(for: .char("d", .shift)) == .derived("RSHR"))
        #expect(KeyBindings.command(for: .char("f", .shift)) == .derived("VFOLD"))
        #expect(KeyBindings.command(for: .char("t", .shift)) == .derived("THMDBZH"))
        #expect(KeyBindings.command(for: .char("r", .shift)) == .caliper)
        #expect(KeyBindings.command(for: .char("c", .shift)) == .toggleCells)
        #expect(KeyBindings.command(for: .char("v")) == .quantity("v"), "⇧V must not shadow V")
        let commands: [ViewerCommand] = [.toggleDealiased, .stormMotionFromCell, .stormMotionFromVAD, .stormMotionEntry, .toggleCells,
                                         .cycleCellThreshold, .toggleCellPanel, .likeWithLike, .followCell, .caliper, .clearCalipers,
                                         .vadPanel, .qvpPanel]
        for command in commands {
            #expect(KeyBindings.binding(for: command)?.section == .analysis, "\(command)")
        }
    }

    @Test(.requiresMetal)
    func annotationsDrawOnPlanViews() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let centre = GeoPoint(latitude: 60, longitude: 25)
        var viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 200, height: 200), camera: Camera(centre: centre, metresPerPixel: 200))
        viewport.overlays = OverlayOptions()
        viewport.overlays.basemap = false
        viewport.overlays.placeLabels = false
        viewport.overlays.rangeRings = false
        viewport.overlays.siteMarker = false
        viewport.overlays.titleStrip = false
        viewport.overlays.colorBar = false
        let ring = (0..<24).map { k -> GeoPoint in
            let a = Double(k) / 24 * 2 * .pi
            return GeoPoint(latitude: 60 + 0.05 * sin(a), longitude: 25 + 0.1 * cos(a))
        }
        viewport.annotations = [MapAnnotation(points: ring, closed: true, color: RGBA8(hex: 0xffd84a), width: 3,
                                              markers: [centre], label: ["7"], labelPoint: centre)]
        let image = try renderer.renderImage(Scene(viewports: [viewport]), width: 200, height: 200)
        // The ring crosses the row through the centre twice.
        let pixels = try ImagePixels(image)
        var yellow = 0
        for x in 0..<200 {
            let c = pixels[x, 100]
            if c.r > 200 && c.g > 170 && c.b < 140 { yellow += 1 }
        }
        #expect(yellow >= 2)
    }
}
