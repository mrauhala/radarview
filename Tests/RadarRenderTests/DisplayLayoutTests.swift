import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// What the overlays on a viewport keep clear of: the export credit, the caliper's readout panel, the gate loupe,
/// and labels in a short viewport.
@Suite(.serialized) struct DisplayLayoutTests {
    static func viewport(_ rect: CGRect, camera: Camera = Camera(centre: GeoPoint(latitude: 65, longitude: 25.5), metresPerPixel: 100))
        -> Viewport {
        var v = Viewport(rect: rect, camera: camera)
        v.overlays = OverlayOptions()
        v.overlays.basemap = false
        v.overlays.placeLabels = false
        v.overlays.rangeRings = false
        v.overlays.siteMarker = false
        v.overlays.colorBar = false
        return v
    }

    // MARK: Credit

    /// A credit part wider than the view (the ERA5 licence sentence in half of a PPI + section layout) is broken
    /// between its words, so no line runs into the next viewport.
    @Test func creditWrapsAWidePartBetweenItsWords() {
        let credit = "Data: Finnish Meteorological Institute, local file · Isotherms: ERA5 2009-06-28 14–15 UTC (CC BY 4.0); "
            + "Contains modified Copernicus Climate Change Service information 2026 · Map © OpenStreetMap contributors"
        let measure = { (s: String) in Float(s.count) * 6 }
        let lines = Renderer.wrapCredit(credit, width: 480, measure: measure)
        #expect(lines.allSatisfy { measure($0) <= 480 }, "\(lines)")
        #expect(lines.joined(separator: " ").split(separator: " ") == credit.split(separator: " "), "nothing lost, in order")
        // Only a single word wider than the line runs past it.
        #expect(Renderer.wrapCredit("a · abcdefghijklmnop", width: 60, measure: measure) == ["a ·", "abcdefghijklmnop"])
    }

    /// The credit goes in the map view the scene asks for (the velocity view its dimming statement is about), else
    /// the first map view; never in a section.
    @Test func creditGoesInThePreferredMapView() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        var map = Self.viewport(rect)
        map.overlays.basemap = true
        var section = map
        section.content = .verticalSection(VerticalSectionParameters(start: GeoPoint(latitude: 65, longitude: 25),
                                                                     end: GeoPoint(latitude: 65, longitude: 26)))
        var scene = Scene(viewports: [map, map, section, map], theme: .dark)
        #expect(Renderer.creditViewport(scene) == 0)
        scene.creditViewport = 1
        #expect(Renderer.creditViewport(scene) == 1)
        scene.creditViewport = 2
        #expect(Renderer.creditViewport(scene) == 0, "a section: the first map view instead")
        scene.creditViewport = 9
        #expect(Renderer.creditViewport(scene) == 0)
    }

    /// The credit's lines sit on bands as wide as each line, stacked without gaps from the top of its box to the map's
    /// foot, every line's text inside its band (no halo: a dark halo over light data looked blotchy).
    @Test func creditBandsCoverTheirLines() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 2)
        let lines = ["Low-confidence dealiased gates (VCONF < 50 %) not dimmed in B · Data: local file ·", "Map © OpenStreetMap contributors"]
        let measure = { (text: String) in renderer.textCache.run(text, atlas: renderer.labelAtlas) }
        let box = SIMD4<Float>(800, 1000, 800 + 24 + lines.map { measure($0).width }.max()!, 1100)
        let placed = Renderer.creditLines(lines, box: box, bottom: 1100, scale: 2, measure: measure)
        #expect(placed.count == 2)
        #expect(placed[0].band.y == box.y.rounded() && placed[1].band.w == 1100)
        #expect(placed[0].band.w == placed[1].band.y, "no gap between the bands")
        for line in placed {
            #expect(line.band.x == box.x && line.band.z <= box.z + 1)
            #expect(line.origin.x - line.band.x >= 12 && line.band.z - (line.origin.x + line.run.width) >= 11)
            #expect(line.origin.y - line.run.ascent >= line.band.y && line.origin.y + line.run.descent <= line.band.w, "text inside its band")
        }
        #expect(placed[0].band.z > placed[1].band.z, "each band as wide as its own line")
    }

    /// An observer ray's label (the 215° of Figure 11.15) takes the first candidate whose label keeps clear of the
    /// credit, instead of one under it.
    @Test func rayLabelKeepsClearOfTheCredit() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        var v = Self.viewport(rect)
        let centre = v.centrePixel
        // Candidates along a ray to the bottom of the view, outermost first (as `ObserverRays` gives them).
        let candidates = stride(from: 280.0, through: 100, by: -30).map {
            v.camera.geoPoint(atPixel: SIMD2(centre.x - 40, centre.y + $0), centrePixel: centre)
        }
        v.annotations = [MapAnnotation(color: RGBA8(hex: 0xffffff), label: ["215°"], labelCandidates: candidates)]
        let credit = SIMD4<Float>(0, 540, 700, 600)
        let free = try #require(renderer.annotationLabelLayout(v, clip: rect, avoiding: nil).first)
        let placed = try #require(renderer.annotationLabelLayout(v, clip: rect, avoiding: credit).first)
        #expect(Renderer.overlaps(free.box, credit), "the test's first candidate is under the credit")
        #expect(!Renderer.overlaps(placed.box, credit), "\(placed.box)")
    }

    // MARK: Readout panel and place names

    /// Place names under the caliper's readout panel are left out: the panel is translucent, so a name under it
    /// showed through ("Moore" in Figure 6.7). The panel is placed off its label point (beside the gate pair), and
    /// its lines are wrapped: the names keep clear of where it is drawn, not of where its label point is.
    @Test func placeNamesKeepClearOfTheReadoutPanel() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let width = 800, height = 600
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let camera = Camera(centre: GeoPoint(latitude: 65, longitude: 25.5), metresPerPixel: 100)
        let out = GeoPoint(latitude: 65.02, longitude: 25.53), inbound = GeoPoint(latitude: 64.98, longitude: 25.49)
        func render(panel: Bool, places: Bool) throws -> ImagePixels {
            var v = Self.viewport(rect, camera: camera)
            v.overlays.basemap = true
            v.overlays.placeLabels = places
            let mid = GeoPoint(latitude: 65, longitude: 25.51)
            var readout = MapAnnotation(color: RGBA8(hex: 0xffc04a), width: 0, label: CaliperReadoutTests.lines, labelPoint: mid,
                                        labelPanel: true)
            readout.labelAvoid = [out, inbound]
            readout.labelClearance = 28
            readout.labelWrapWidth = 250
            v.annotations = [MapAnnotation(points: [inbound, out], color: RGBA8(hex: 0xffffff), width: 1.6)] + (panel ? [readout] : [])
            return try ImagePixels(try renderer.renderImage(Scene(viewports: [v], theme: .dark), width: width, height: height))
        }
        try renderer.setBasemap(polylines: [], labels: [])
        let bare = try render(panel: false, places: false), withPanel = try render(panel: true, places: false)
        // Where the panel is drawn.
        var lo = SIMD2(Int.max, Int.max), hi = SIMD2(0, 0)
        for y in 0..<height { for x in 0..<width where bare[x, y] != withPanel[x, y] {
            lo = pointwiseMin(lo, SIMD2(x, y)); hi = pointwiseMax(hi, SIMD2(x, y))
        } }
        #expect(hi.x - lo.x > 100 && hi.y - lo.y > 60, "the panel is drawn")
        // A name just inside the panel's top left corner.
        let name = camera.geoPoint(atPixel: SIMD2(Double(lo.x) + 12, Double(lo.y) + 14), centrePixel: SIMD2(Double(width) / 2, Double(height) / 2))
        try renderer.setBasemap(polylines: [], labels: [BasemapLabel(name: "Moore", longitude: Float(name.longitude),
                                                                     latitude: Float(name.latitude), rank: 4)])
        let nameAlone = try render(panel: false, places: true)
        var namePixels = 0
        for y in lo.y...hi.y { for x in lo.x...hi.x where nameAlone[x, y] != bare[x, y] { namePixels += 1 } }
        #expect(namePixels > 20, "without the panel the name is drawn there")
        let both = try render(panel: true, places: true)
        var through = 0
        for y in lo.y...hi.y { for x in lo.x...hi.x where both[x, y] != withPanel[x, y] { through += 1 } }
        #expect(through == 0, "\(through) pixels of the name inside the panel")
    }

    // MARK: Annotation labels

    /// A plain label stays beside its marker or is left out. The waterspout case (24 Aug 2023, 16:9 two-panel loop at
    /// 6 km): Kalasatama's marker sat at the panel's right edge behind the colour bar; its label, flipped left and
    /// then pushed left of the bar, landed beside the Lehtisaari marker 6 km away and read as naming it.
    @Test func labelsStayBesideTheirMarkers() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rect = CGRect(x: 0, y: 0, width: 640, height: 575)
        let kalasatama = GeoPoint(latitude: 60.187, longitude: 24.977), lehtisaari = GeoPoint(latitude: 60.1847, longitude: 24.869)
        func layout(metresPerPixel: Double) -> (Viewport, [Renderer.AnnotationLabelPlacement]) {
            var v = Self.viewport(rect, camera: Camera(centre: GeoPoint(latitude: 60.195, longitude: 24.86), metresPerPixel: metresPerPixel))
            v.overlays.colorBar = true
            let grid = ProductGrid(site: GeoPoint(latitude: 60.5562, longitude: 24.4956), spacing: 1000, nx: 1, ny: 1,
                                   originX: 0, originY: 0, values: [0])!
            v.productGrids = [ProductGridLayer(grid: grid, scale: ColorScales.scale(for: .dbzh))]
            v.annotations = [
                MapAnnotation(color: RGBA8(hex: 0xffffff), markers: [kalasatama], label: ["Kalasatama (obs)"], labelPoint: kalasatama),
                MapAnnotation(color: RGBA8(hex: 0xffffff), markers: [lehtisaari], label: ["Lehtisaari"], labelPoint: lehtisaari),
                // East of the panel: its marker is not shown, so neither is its label.
                MapAnnotation(color: RGBA8(hex: 0xffffff), markers: [GeoPoint(latitude: 60.19, longitude: 25.2)], label: ["Vuosaari"],
                              labelPoint: GeoPoint(latitude: 60.19, longitude: 25.2)),
            ]
            return (v, renderer.annotationLabelLayout(v, clip: rect, avoiding: nil))
        }
        func pixel(_ p: GeoPoint, _ v: Viewport) -> SIMD2<Float> {
            let q = v.camera.pixel(for: p, centrePixel: v.centrePixel)
            return SIMD2(Float(q.x), Float(q.y))
        }
        // 6 km over the half-height (20.9 m per pixel): Kalasatama at the right edge, behind the colour bar.
        let (near, placed) = layout(metresPerPixel: 6000 / 287.5)
        let bar = try #require(renderer.colorBarPanel(near, clip: rect))
        let k = pixel(kalasatama, near)
        #expect(k.x > bar.x && k.x < Float(rect.maxX), "the case: marker \(k) right of the colour bar's left edge \(bar.x)")
        for p in placed {
            let point = pixel(near.annotations[p.annotation].labelPoint!, near)
            #expect(Renderer.distance(point, to: p.box) <= Renderer.labelLeader, "label \(p.annotation) \(Renderer.distance(point, to: p.box)) px off")
        }
        #expect(!placed.contains { $0.annotation == 0 }, "no room beside Kalasatama: left out, not put beside Lehtisaari")
        #expect(placed.contains { $0.annotation == 1 })
        #expect(!placed.contains { $0.annotation == 2 }, "marker outside the panel")
        let leftOut = renderer.annotationLabels(near, clip: rect, avoiding: nil).leftOut
        #expect(leftOut.map(\.annotation) == [0], "reported as left out: \(leftOut)")
        // 12 km: Kalasatama well inside, labelled beside its marker.
        let (wide, widePlaced) = layout(metresPerPixel: 12_000 / 287.5)
        let label = try #require(widePlaced.first { $0.annotation == 0 })
        #expect(Renderer.distance(pixel(kalasatama, wide), to: label.box) <= Renderer.labelLeader)
    }

    /// The gap audit's case (Helsinki, 1×2 layout at 20 km): the two markers 90 points apart, Kalasatama's label
    /// pushed left by the colour bar. Before, it ran under the Lehtisaari marker and "Lehtisaari" was drawn over it; now
    /// both are beside their own markers, clear of each other and of the other marker.
    @Test func closeMarkersKeepTheirLabelsApart() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let rect = CGRect(x: 0, y: 0, width: 300, height: 270)
        let kalasatama = GeoPoint(latitude: 60.187, longitude: 24.977), lehtisaari = GeoPoint(latitude: 60.1847, longitude: 24.869)
        var v = Self.viewport(rect, camera: Camera(centre: GeoPoint(latitude: 60.2, longitude: 24.9), metresPerPixel: 20_000 / 135))
        v.overlays.colorBar = true
        let grid = ProductGrid(site: GeoPoint(latitude: 60.5562, longitude: 24.4956), spacing: 1000, nx: 1, ny: 1,
                               originX: 0, originY: 0, values: [0])!
        v.productGrids = [ProductGridLayer(grid: grid, scale: ColorScales.scale(for: .dbzh))]
        v.annotations = [
            MapAnnotation(color: RGBA8(hex: 0xffffff), markers: [kalasatama], markerSize: 4, label: ["Kalasatama (obs)"], labelPoint: kalasatama),
            MapAnnotation(color: RGBA8(hex: 0xffffff), markers: [lehtisaari], markerSize: 4, label: ["Lehtisaari"], labelPoint: lehtisaari),
        ]
        let result = renderer.annotationLabels(v, clip: rect, avoiding: nil)
        try #require(result.placements.count == 2, "\(result.leftOut)")
        let points = [kalasatama, lehtisaari].map { p -> SIMD2<Float> in
            let q = v.camera.pixel(for: p, centrePixel: v.centrePixel)
            return SIMD2(Float(q.x).rounded(), Float(q.y).rounded())
        }
        // Each marker as drawn (4 points and the outline).
        let markers = points.map { SIMD4($0.x - 5, $0.y - 5, $0.x + 5, $0.y + 5) }
        let bar = try #require(renderer.colorBarPanel(v, clip: rect))
        for p in result.placements {
            let other = 1 - p.annotation
            #expect(Renderer.distance(points[p.annotation], to: p.box) <= Renderer.labelLeader, "label \(p.annotation) off its marker")
            #expect(!Renderer.overlaps(p.box, markers[other]), "label \(p.annotation) \(p.box) over marker \(other) \(markers[other])")
            #expect(!Renderer.overlaps(p.box, bar))
        }
        #expect(!Renderer.overlaps(result.placements[0].box, result.placements[1].box))
        #expect(result.leftOut.isEmpty)
    }

    // MARK: Gate loupe

    /// The loupe keeps its usual corner (below right of the pointer) unless a readout panel is there; then the first
    /// other corner clear of it.
    @Test func loupeKeepsClearOfReadoutPanels() {
        let clip = CGRect(x: 0, y: 0, width: 1600, height: 1100)
        let anchor = SIMD2<Float>(700, 500), size = SIMD2<Float>(420, 330)
        let usual = Renderer.loupeFrame(anchor: anchor, size: size, offset: 24, clip: clip, right: 1480, top: 24, obstacles: [])
        #expect(usual == SIMD4(724, 524, 1144, 854))
        #expect(Renderer.loupeFrame(anchor: anchor, size: size, offset: 24, clip: clip, right: 1480, top: 24,
                                    obstacles: [SIMD4(100, 100, 200, 200)]) == usual, "a panel elsewhere changes nothing")
        let panel = SIMD4<Float>(818, 494, 1288, 764)   // the caliper readout of Figure 6.7
        let moved = Renderer.loupeFrame(anchor: anchor, size: size, offset: 24, clip: clip, right: 1480, top: 24, obstacles: [panel])
        #expect(!Renderer.overlaps(moved, panel), "\(moved)")
        #expect(moved.x >= 2 && moved.z <= 1480 && moved.y >= 24 && moved.w <= 1100)
    }

    /// The header says what the table holds: the sweep's gate values of the quantity shown (for VRADDH, dealiased),
    /// not "raw gates".
    @Test func loupeHeaderNamesGateValues() {
        var loupe = GateLoupe(quantity: Quantity("VRADDH"), scale: ColorScales.velocity(nyquist: 32, set: .conventional), rays: [1], rayAzimuths: [1],
                              bins: [1], binRanges: [1000], cells: [[nil]], anchor: .zero)
        #expect(Renderer.loupeTitle(loupe) == "VRADDH gate values · rows: rays, columns: bins")
        loupe.dim = PPIDim(quantity: Quantity("VCONF"), below: 50)
        #expect(Renderer.loupeTitle(loupe) == "VRADDH gate values · rows: rays, columns: bins · 2nd line: VCONF %, < 50 dimmed")
        #expect(!Renderer.loupeTitle(loupe).contains("raw"))
    }

    // MARK: Short viewports

    /// Labels at positions closer than a label's height: every other one is left out, from the top, so none overlap.
    @Test func crowdedLabelsAreThinned() {
        #expect(Renderer.spacedLabels([0, 40, 80], minimumGap: 14) == [0, 1, 2])
        #expect(Renderer.spacedLabels([0, 10, 20, 30, 40], minimumGap: 14) == [0, 2, 4])
        // Bottom-up input (a colour bar's values ascend as y descends): the same rows kept, indices in input order.
        #expect(Renderer.spacedLabels([40, 30, 20, 10, 0], minimumGap: 14) == [0, 2, 4])
        let kept = Renderer.spacedLabels([300, 292, 284, 276, 268, 260, 252], minimumGap: 14)
        let ys = kept.map { [300, 292, 284, 276, 268, 260, 252][$0] }.sorted()
        #expect(zip(ys, ys.dropFirst()).allSatisfy { $1 - $0 >= 14 })
        #expect(Renderer.spacedLabels([], minimumGap: 14).isEmpty)
    }

    /// The radar's id over a section is centred on its marker but kept inside the plot, so it never runs into the
    /// height labels left of it ("0.5 krfikuo").
    @Test func sectionSiteLabelStaysInsideThePlot() {
        let plot = CGRect(x: 58, y: 34, width: 600, height: 400)
        let atLeftEdge = Renderer.sectionSiteLabelOrigin(marker: SIMD2(58, 420), width: 30, plot: plot, scale: 1)
        #expect(atLeftEdge.x >= 61, "\(atLeftEdge)")
        let inside = Renderer.sectionSiteLabelOrigin(marker: SIMD2(300, 420), width: 30, plot: plot, scale: 1)
        #expect(inside == SIMD2(285, 408))
        let atRightEdge = Renderer.sectionSiteLabelOrigin(marker: SIMD2(658, 420), width: 30, plot: plot, scale: 1)
        #expect(atRightEdge.x + 30 <= 655)
    }
}
