import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// Product grids over a plan view: the nearest grid point under each pixel (against the double-precision
/// lookup), and the per-point reliability dimmed or hatched, with its note under the colour bar.
@Suite(.serialized) struct ProductGridTests {
    static let site = GeoPoint(latitude: 62.86, longitude: 27.38)
    static let scale = VolumeColorScales.probabilityOfHail

    /// 1 km points ±60 km around the site; the value rises with x (10…90 %); reliability 0.2 west of the radar, 0.9 east.
    static func grid(reliability: Bool) -> ProductGrid? {
        let n = 121, spacing = 1000.0, origin = -60_000.0
        var values = [Float](repeating: .nan, count: n * n), rel = values
        for row in 0..<n {
            for column in 0..<n {
                let x = origin + Double(column) * spacing, y = origin + Double(row) * spacing
                guard (x * x + y * y).squareRoot() <= 55_000 else { continue }
                values[row * n + column] = Float(10 + 80 * (x + 60_000) / 120_000)
                rel[row * n + column] = x < 0 ? 0.2 : 0.9
            }
        }
        return ProductGrid(site: site, spacing: spacing, nx: n, ny: n, originX: origin, originY: origin, values: values,
                           reliability: reliability ? rel : nil)
    }

    static func render(_ layer: ProductGridLayer?, width: Int = 400, height: Int = 400, colourBar: Bool = false,
                       name: String) throws -> ImagePixels {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        var v = Viewport(rect: CGRect(x: 0, y: 0, width: width, height: height), camera: Camera(centre: site, metresPerPixel: 300))
        v.overlays = OverlayOptions()
        v.overlays.titleStrip = false
        v.overlays.rangeRings = false   // drawn around the grid's site; this suite reads the grid's own pixels
        v.overlays.siteMarker = false
        v.overlays.colorBar = colourBar
        v.productGrids = layer.map { [$0] } ?? []
        let image = try renderer.renderImage(Scene(viewports: [v], theme: .dark), width: width, height: height)
        if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
            try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("product-grid-\(name).png"))
        }
        return try ImagePixels(image)
    }

    @Test func eachPixelShowsTheNearestGridPoint() throws {
        let grid = try #require(Self.grid(reliability: false))
        let layer = ProductGridLayer(grid: grid, scale: Self.scale)
        let image = try Self.render(layer, name: "nearest")
        let camera = Camera(centre: Self.site, metresPerPixel: 300)
        var checked = 0, wrong = 0
        for y in stride(from: 40, to: 360, by: 7) {
            for x in stride(from: 40, to: 360, by: 7) {
                let point = camera.geoPoint(atPixel: SIMD2(Double(x) + 0.5, Double(y) + 0.5), centrePixel: SIMD2(200, 200))
                guard let p = grid.index(at: point) else { continue }
                // Skip pixels within 30 m of a point boundary (fp32 on the GPU).
                let (d, b) = Sphere.distanceAndBearing(from: Self.site, to: point)
                let px = (d * sin(b * .pi / 180) - grid.originX) / grid.spacing, py = (d * cos(b * .pi / 180) - grid.originY) / grid.spacing
                if abs(px - px.rounded(.down) - 0.5) < 0.03 || abs(py - py.rounded(.down) - 0.5) < 0.03 { continue }
                let v = grid.values[p]
                let got = image[x, y]
                if v.isNaN {
                    continue
                }
                let want = Self.scale.color(for: Double(v))
                checked += 1
                if abs(Int(got.r) - Int(want.r)) > 2 || abs(Int(got.g) - Int(want.g)) > 2 || abs(Int(got.b) - Int(want.b)) > 2 { wrong += 1 }
            }
        }
        #expect(checked > 1000)
        #expect(wrong == 0, "\(wrong) of \(checked) pixels show another point's colour")
    }

    @Test(arguments: [LowReliabilityStyle.dim(strength: 0.7), .hatch])
    func lowReliabilityPointsAreDimmedOnly(style: LowReliabilityStyle) throws {
        let plain = try #require(Self.grid(reliability: false)), rated = try #require(Self.grid(reliability: true))
        let name = style == .hatch ? "hatch" : "dim"
        let off = try Self.render(ProductGridLayer(grid: plain, scale: Self.scale, lowReliability: style), name: "\(name)-off")
        let on = try Self.render(ProductGridLayer(grid: rated, scale: Self.scale, lowReliability: style), name: "\(name)-on")
        // West of the radar (reliability 0.2): darker; east (0.9): unchanged. The colour bar (top right) is left out.
        let west = CGRect(x: 60, y: 120, width: 100, height: 160), east = CGRect(x: 240, y: 120, width: 100, height: 160)
        let westOff = ConfidenceDimTests.meanLuminance(off, west), westOn = ConfidenceDimTests.meanLuminance(on, west)
        let eastOff = ConfidenceDimTests.meanLuminance(off, east), eastOn = ConfidenceDimTests.meanLuminance(on, east)
        #expect(westOn < westOff * 0.75, "west \(westOff) → \(westOn)")
        #expect(abs(eastOn - eastOff) < 0.5, "east \(eastOff) → \(eastOn)")
        if style == .hatch {
            // Stripes: the dimmed half is not one flat colour per point.
            var seen = Set<Int>()
            for x in 100..<120 { seen.insert(ConfidenceDimTests.luminance(on[x, 200])) }
            #expect(seen.count > 2)
        }
    }

    @Test func legendNoteSaysWhatTheDimmingMeans() throws {
        let plain = try #require(Self.grid(reliability: false)), rated = try #require(Self.grid(reliability: true))
        #expect(ProductGridLayer(grid: plain, scale: Self.scale).legendNote == nil, "no reliability, no claim")
        #expect(ProductGridLayer(grid: rated, scale: Self.scale).legendNote == "reliability < 0.5 dimmed")
        #expect(ProductGridLayer(grid: rated, scale: Self.scale, lowReliability: .hatch).legendNote == "reliability < 0.5 hatched")
        var v = Viewport(rect: CGRect(x: 0, y: 0, width: 100, height: 100), camera: Camera(centre: Self.site, metresPerPixel: 300))
        v.productGrids = [ProductGridLayer(grid: rated, scale: Self.scale)]
        #expect(v.primaryScale?.lutKey == Self.scale.lutKey)
        #expect(v.legendNote == "reliability < 0.5 dimmed")
        // The note is drawn under the colour bar: pixels there differ from a grid without reliability.
        let off = try Self.render(ProductGridLayer(grid: plain, scale: Self.scale), colourBar: true, name: "legend-off")
        let on = try Self.render(ProductGridLayer(grid: rated, scale: Self.scale), colourBar: true, name: "legend-on")
        // (Rows above the map's data only: the dimmed west half is not in columns 300…399.)
        var differ = 0
        for y in 0..<400 { for x in 300..<400 where on[x, y] != off[x, y] { differ += 1 } }
        #expect(differ > 50)
        #expect(ProductGrid(site: Self.site, spacing: 1000, nx: 2, ny: 2, originX: 0, originY: 0, values: [1, 2, 3]) == nil)
    }

    /// A view showing only a product grid (a hail map) has range rings and the radar marker around the grid's site, and
    /// the colour bar's panel reaches over the legend note (the credit line and map labels keep clear of both).
    @Test func ringsAndSiteMarkerFollowTheGrid() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rated = try #require(Self.grid(reliability: true))
        var v = Viewport(rect: CGRect(x: 0, y: 0, width: 400, height: 400), camera: Camera(centre: Self.site, metresPerPixel: 300))
        v.overlays = OverlayOptions()
        v.overlays.titleStrip = false
        v.overlays.colorBar = false
        v.productGrids = [ProductGridLayer(grid: rated, scale: Self.scale)]
        let geometry = try #require(renderer.rangeRings(for: v))
        #expect(geometry.key.latitude == Self.site.latitude && geometry.key.longitude == Self.site.longitude)
        #expect(geometry.key.maxRange == 60_500 && !geometry.key.showsHeight)
        let with = try ImagePixels(renderer.renderImage(Scene(viewports: [v], theme: .dark), width: 400, height: 400))
        #expect(Int(with[200, 200].r) > 240 && Int(with[200, 200].g) > 240 && Int(with[200, 200].b) > 240, "white marker at the site")
        v.overlays.rangeRings = false
        v.overlays.siteMarker = false
        let without = try ImagePixels(renderer.renderImage(Scene(viewports: [v], theme: .dark), width: 400, height: 400))
        var differ = 0
        for y in stride(from: 0, to: 400, by: 2) { for x in stride(from: 0, to: 400, by: 2) where with[x, y] != without[x, y] { differ += 1 } }
        #expect(differ > 200, "\(differ) pixels changed by the rings and the marker")
        v.overlays.colorBar = true
        let bar = try #require(renderer.colorBarPanel(v, clip: v.rect))
        v.productGrids = [ProductGridLayer(grid: try #require(Self.grid(reliability: false)), scale: Self.scale)]
        let barWithoutNote = try #require(renderer.colorBarPanel(v, clip: v.rect))
        #expect(bar.w > barWithoutNote.w + 10 && bar.x <= barWithoutNote.x)
    }
}
