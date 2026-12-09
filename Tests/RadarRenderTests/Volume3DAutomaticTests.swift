import Foundation
import RadarModel
@testable import RadarRender
import Testing

/// Data-driven 3D defaults: preset, box top and exaggeration, and the empty-view hint.
@Suite("3D automatic defaults")
struct Volume3DAutomaticTests {
    /// A volume of reflectivity `field(height m above the radar, ground range m)` (nil: undetect) on sweeps at
    /// 0.5…20° (500 m gates to 150 km).
    static func volume(_ field: (Double, Double, Int) -> Double?) -> RadarVolume {
        let beam = BeamGeometry.standard
        let gain = 0.5, offset = -32.0
        let sweeps = [0.5, 1.5, 3, 5, 8, 12, 20].map { el in
            let plane = PlaneBuffer(rays: 360, bins: 300) { out in
                for b in 0..<300 {
                    let r = (Double(b) + 0.5) * 500
                    let h = beam.heightAboveAntenna(range: r, elevation: el)
                    let s = beam.groundDistance(range: r, elevation: el)
                    for ray in 0..<360 {
                        out[ray * 300 + b] = field(h, s, ray).map { UInt16(min(65534, max(1, (($0 - offset) / gain).rounded()))) } ?? 0
                    }
                }
            }
            let m = Moment(quantity: .dbzh, sourceName: "DBZH", encoding: MomentEncoding(gain: gain, offset: offset),
                           sourceEncoding: SourceEncoding(dataType: "uint8", gain: gain, offset: offset, nodata: 255, undetect: 0),
                           plane: plane)
            return Synthetic.sweep(rays: 360, bins: 300, rangeStep: 500, elevation: el, moments: [.dbzh: m])
        }
        return Synthetic.volume(sweeps, site: RadarSite(id: "t", name: "T", latitude: 60, longitude: 25, height: 0))
    }

    /// Snow: 5–22 dBZ below 2.5 km, a few 35 dBZ clutter gates near the radar (two rays).
    static let snow = volume { h, s, ray in
        if s < 3_000 && h < 300 && ray < 2 { return 35 }
        return h < 2_500 ? 5 + 17 * (1 - h / 2_500) : nil
    }
    /// Convection: 25 dBZ stratiform below 4 km, cores of 50 dBZ to 10 km between 40 and 60 km range.
    static let storm = volume { h, s, _ in
        if (40_000...60_000).contains(s) && h < 10_000 { return 50 }
        return h < 4_000 ? 25 : nil
    }
    static let coverage = VolumeRegion.coverage(reach: 150_000)

    @Test func snowGetsWinterAndAShallowBox() throws {
        let summary = Volume3DAutomatic.summary(volume: Self.snow, quantity: .dbzh)
        #expect(summary.echoGates > 10_000)
        #expect((summary.echoHeightPercentile(0.99) ?? 0) <= 2_750)
        let d = Volume3DAutomatic.defaults(summary: summary, quantity: .dbzh, coverage: Self.coverage)
        #expect(d.preset == TransferPreset.winter.id, "\(d.reason)")
        #expect(d.top == 4_000)   // 99 % below 2.5 km, + 1.5 km, rounded up to the km
        let e = try #require(d.exaggeration)
        #expect(e > Self.coverage.automaticExaggeration && e <= 20)

        var p = Volume3DParameters()
        p.automatic = d
        #expect(p.transferPreset(for: .dbzh).id == "winter" && p.presetIsAutomatic)
        #expect(p.resolvedRegion(coverage: Self.coverage).top == 4_000)
        #expect(p.resolvedExaggeration(coverage: Self.coverage) == e)
        // Other quantities keep their own presets; the box still follows the echo.
        #expect(p.transferPreset(for: .zdr).id == TransferPreset.zdrColumns.id)
        // The user's choices win.
        p.preset = TransferPreset.hail.id
        #expect(p.transferPreset(for: .dbzh).id == "hail" && !p.presetIsAutomatic)
        p.region = .around(.zero)
        #expect(p.resolvedRegion(coverage: Self.coverage).top == 15_000)
        #expect(p.resolvedExaggeration(coverage: Self.coverage) == VolumeRegion.around(.zero).automaticExaggeration)
        p.exaggeration = 3
        #expect(p.resolvedExaggeration(coverage: Self.coverage) == 3)
    }

    @Test func convectionKeepsCoresAndTheFullBox() {
        let summary = Volume3DAutomatic.summary(volume: Self.storm, quantity: .dbzh)
        let d = Volume3DAutomatic.defaults(summary: summary, quantity: .dbzh, coverage: Self.coverage)
        #expect(d.preset == nil && d.top == nil && d.exaggeration == nil, "\(d.reason)")
        var p = Volume3DParameters()
        p.automatic = d
        #expect(p.transferPreset(for: .dbzh).id == TransferPreset.cores.id && !p.presetIsAutomatic)
        #expect(Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: .dbzh) == nil)
    }

    @Test func noEchoChangesNothing() {
        let empty = Self.volume { _, _, _ in nil }
        let summary = Volume3DAutomatic.summary(volume: empty, quantity: .dbzh)
        #expect(summary.echoGates == 0)
        let d = Volume3DAutomatic.defaults(summary: summary, quantity: .dbzh, coverage: Self.coverage)
        #expect(d.preset == nil && d.top == nil)
        #expect(Volume3DAutomatic.emptyHint(summary: summary, parameters: Volume3DParameters(), quantity: .dbzh) == nil)
    }

    @Test func emptyViewHint() throws {
        let summary = Volume3DAutomatic.summary(volume: Self.snow, quantity: .dbzh)
        var p = Volume3DParameters()
        p.preset = TransferPreset.hail.id
        let hint = try #require(Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: .dbzh))
        #expect(hint.contains("dBZ") && hint.contains("U: next preset"))
        p.preset = TransferPreset.winter.id
        #expect(Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: .dbzh) == nil)
        // The opacity window moved far up: nothing shows any more.
        p.opacityShift = 60
        #expect(Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: .dbzh) != nil)
        // Isosurfaces: the lowest level decides.
        p = Volume3DParameters(mode: .isosurface, preset: TransferPreset.shellAndCores.id)
        #expect(Volume3DAutomatic.visibilityThreshold(p, quantity: .dbzh) == 30)
        // MIP always shows something.
        p.mode = .mip
        #expect(Volume3DAutomatic.emptyHint(summary: summary, parameters: p, quantity: .dbzh) == nil)
    }

    @Test func regionLimitsTheSummary() {
        // The storm's cores lie 40–60 km out: a box elsewhere sees only the stratiform 25 dBZ.
        let away = VolumeRegion(centre: SIMD2(-100_000, 0), halfSize: 20_000, bottom: 0, top: 15_000)
        let s = Volume3DAutomatic.summary(volume: Self.storm, quantity: .dbzh, region: away)
        #expect(s.echoGates > 0 && s.count(atLeast: 40) == 0)
        let d = Volume3DAutomatic.defaults(summary: s, quantity: .dbzh, coverage: Self.coverage)
        #expect(d.preset == TransferPreset.winter.id)
        // Altitude limits: above 12 km nothing.
        let high = VolumeRegion(centre: .zero, halfSize: 150_000, bottom: 12_000, top: 16_000)
        #expect(Volume3DAutomatic.summary(volume: Self.storm, quantity: .dbzh, region: high).echoGates == 0)
    }
}
