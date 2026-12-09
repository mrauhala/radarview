import CoreGraphics
import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

/// GPU time per frame of the volume views at full display resolution (7680 × 3240), on a 13-sweep FMI-like
/// volume (360 rays, 230–748 bins) and a 720 × 2000 worst case. Prints a table; asserts only a loose ceiling.
@Suite(.serialized) struct VolumePerformanceTests {
    static let width = 7680, height = 3240

    struct Case {
        var name: String
        var layouts: [VolumeSynthetic.Layout]
        var rays: Int
    }

    static let cases = [Case(name: "FMI 13×360", layouts: VolumeSynthetic.fmi, rays: 360),
                        Case(name: "worst 13×720×2000", layouts: VolumeSynthetic.worstCase, rays: 720)]

    @Test(arguments: [0, 1])
    func frameTimes(caseIndex: Int) throws {
        let c = Self.cases[caseIndex]
        let volume = VolumeSynthetic.volume(c.layouts, rays: c.rays, field: VolumeGPUTests.tilted)
        let gpu = try VolumeSynthetic.gpu(volume)
        let sampler = try VolumeSynthetic.sampler(gpu)
        let renderer = try VolumeSynthetic.renderer()
        let context = try #require(VolumeSynthetic.context)
        let style = VolumeStyle(scale: ColorScales.reflectivity, context: context)
        let size = SIMD2(Self.width, Self.height)
        let full = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        let site = VolumeSynthetic.site
        let section = try #require(VolumeSection.pseudoRHI(site: site, azimuth: 140, maxRange: 250_000))
        let view = SectionView(section: section, rect: full, altitudeRange: 0...12_000)
        let camera = Camera(centre: VolumeSynthetic.sitePoint, metresPerPixel: 80)
        let centre = SIMD2(Double(Self.width) / 2, Double(Self.height) / 2)

        var rows: [(String, Double)] = []
        // Best of three medians: other GPU clients (the running app, other test processes) add noise.
        func time(_ name: String, _ draw: (MTLRenderCommandEncoder) -> Void) throws {
            let ms = try (0..<3).map { _ in try renderer.measureGPUTime(width: Self.width, height: Self.height, frames: 10, draw: draw) }.min()!
            rows.append((name, ms))
        }
        for mode in VolumeSamplingMode.allCases {
            try time("section \(mode)") { e in
                renderer.encodeSection(view, options: SectionOptions(mode: mode), sampler: sampler, style: style, targetSize: size, encoder: e)
            }
        }
        for adaptive in [false, true] {
            try time("section slab 10 km N=16 max interp\(adaptive ? " adaptive" : "")") { e in
                let options = SectionOptions(mode: .interpolated, slab: SectionSlab(halfWidth: 10_000, operator: .max, maxSamples: 16, adaptive: adaptive))
                renderer.encodeSection(view, options: options, sampler: sampler, style: style, targetSize: size, encoder: e)
            }
        }
        // At rest a slab is refined to one per pixel a band of rows per frame (into a cached image, then only blitted).
        let bandRows = VolumeContentEncoder.refinePixels / Self.width
        try time("section slab at rest: per-pixel band of \(bandRows) rows") { e in
            let options = SectionOptions(mode: .interpolated, slab: SectionSlab(halfWidth: 10_000, operator: .max, maxSamples: 16,
                                                                                adaptive: true, perPixel: true))
            e.setScissorRect(MTLScissorRect(x: 0, y: Self.height / 2, width: Self.width, height: bandRows))
            renderer.encodeSection(view, options: options, sampler: sampler, style: style, targetSize: size, encoder: e)
        }
        for mode in [VolumeSamplingMode.beam, .interpolated] {
            try time("CAPPI 1.5 km \(mode) pseudo") { e in
                renderer.encodePlan(.cappi(altitude: 1_500, mode: mode, pseudoFill: true), sampler: sampler, style: style,
                                    camera: camera, centrePixel: centre, rect: full, targetSize: size, encoder: e)
            }
        }
        let products: [(String, PlanProduct)] = [("layer MAX 0–20 km", .layer(bottom: 0, top: 20_000, operator: .max)),
                                                 ("echo top 20 dBZ", .echoTop(threshold: 20, output: .height)),
                                                 ("VIL", .vil(cap: 56))]
        for (name, product) in products {
            try time(name) { e in
                renderer.encodePlan(product, sampler: sampler, style: style, camera: camera, centrePixel: centre, rect: full,
                                    targetSize: size, encoder: e)
            }
        }
        // Side panels: compute (once per change of volume / box / options), then drawing both every frame.
        let box = MaxProjectionBox.covering(camera: camera, centrePixel: centre, rect: full, altitudeRange: 0...12_000)
        let resolved = MaxPanelOptions().resolved(for: box)
        let cache = MaxPanelCache()
        var compute: [Double] = []
        for _ in 0..<5 {
            cache.invalidate()
            compute.append(try renderer.measureComputeTime { cb in
                renderer.prepareMaxPanels(cache, sampler: sampler, box: box, commandBuffer: cb)
            })
        }
        rows.append(("side panels compute \(resolved.cellsAlong)×\(resolved.cellsHeight)×\(resolved.steps ?? 0) (both, once)", compute.dropFirst().min()!))
        try time("side panels draw (both, 7680×600 + 600×3240)") { e in
            renderer.encodeMaxPanel(.eastWest, cache: cache, style: style, rect: CGRect(x: 0, y: 2_640, width: 7_680, height: 600),
                                    targetSize: size, encoder: e)
            renderer.encodeMaxPanel(.northSouth, cache: cache, style: style, rect: CGRect(x: 7_080, y: 0, width: 600, height: 3_240),
                                    transposed: true, targetSize: size, encoder: e)
        }

        var report = "Volume views at \(Self.width)×\(Self.height), \(c.name) (GPU ms/frame):\n"
        for (name, ms) in rows { report += "  " + name.padding(toLength: 60, withPad: " ", startingAt: 0) + String(format: "%7.2f\n", ms) }
        report += String(format: "  (a full-window slab at rest takes %d refinement frames)\n", (Self.height + bandRows - 1) / bandRows)
        report += "  sampler table + argument buffer: \(sampler.byteCount) B; panel cache: \(cache.byteCount) B\n"
        print(report)
        // Loose ceilings (regressions, not targets): per-frame draws, and the one-off side-panel computation.
        for (name, ms) in rows { #expect(ms < (name.contains("compute") ? 250 : name.contains("band") ? 6 : 40), "\(name): \(ms) ms") }
    }
}
