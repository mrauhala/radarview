import CoreGraphics
import Foundation
import RadarModel
import simd
import Testing
@testable import RadarRender

/// Station plots: thinning, the barb's rounding and geometry, and the layout that keeps the plots clear of each other
/// and of the title strip, colour bar, legend and credit.
@Suite(.serialized) struct StationPlotTests {
    static let site = ProductGridTests.site
    static let time = Date(timeIntervalSince1970: 1_786_887_600)

    static func plot(_ id: Int, _ lat: Double, _ lon: Double, direction: Double? = 270, speed: Double? = 7.7) -> StationPlot {
        StationPlot(id: "\(id)", name: "Station \(id)", position: GeoPoint(latitude: lat, longitude: lon), windDirection: direction,
                    windSpeed: speed, gust: speed.map { $0 * 1.6 }, temperature: 18.4, dewPoint: -3.2, precipitation: 0.4,
                    time: time, offset: id % 3 == 0 ? -300 : 0)
    }

    // MARK: Thinning

    @Test func thinningKeepsTheSpacingInPriorityOrder() {
        // A 10-pixel grid: every kept pair is at least the spacing apart in x or in y, and the first point is kept.
        let points = (0..<40).flatMap { y in (0..<40).map { x in SIMD2(Double(x) * 10, Double(y) * 10) } }
        let kept = StationLayer.thin(points, spacing: 52)
        #expect(kept.first == 0)
        for (n, i) in kept.enumerated() {
            for j in kept[(n + 1)...] {
                let d = abs(points[i] - points[j])
                #expect(d.x >= 52 || d.y >= 52, "\(points[i]) and \(points[j]) are closer than the spacing")
            }
        }
        // Every point left out has a kept one within the spacing (nothing is dropped without a reason).
        let keptSet = Set(kept)
        for i in points.indices where !keptSet.contains(i) {
            #expect(kept.contains { abs(points[$0].x - points[i].x) < 52 && abs(points[$0].y - points[i].y) < 52 })
        }
        // Zoomed out (the same stations twice as close together on screen): fewer of them.
        let zoomedOut = StationLayer.thin(points.map { $0 / 2 }, spacing: 52)
        #expect(zoomedOut.count < kept.count)
        #expect(StationLayer.thin(points, spacing: 5).count == points.count, "sparse enough: all kept")
        // Panning moves every point alike: the same stations are kept.
        #expect(StationLayer.thin(points.map { $0 + SIMD2(137.5, -61.25) }, spacing: 52) == kept)
    }

    // MARK: Barbs

    @Test func barbsRoundToHalfBarbsOfTwoAndAHalfMetresPerSecond() {
        // The Nordic convention: half barb 2.5 m/s, full barb 5 m/s, pennant 25 m/s, so the barb and the gust share
        // a unit.
        #expect(StationLayer.barb(metresPerSecond: 0.4) == (true, 0, 0, false), "calm")
        #expect(StationLayer.barb(metresPerSecond: 1.2) == (false, 0, 0, false), "a staff alone")
        #expect(StationLayer.barb(metresPerSecond: 1.3) == (false, 0, 0, true))
        #expect(StationLayer.barb(metresPerSecond: 2.5) == (false, 0, 0, true))
        #expect(StationLayer.barb(metresPerSecond: 3.7) == (false, 0, 0, true))
        #expect(StationLayer.barb(metresPerSecond: 3.8) == (false, 0, 1, false))
        #expect(StationLayer.barb(metresPerSecond: 7.7) == (false, 0, 1, true))
        #expect(StationLayer.barb(metresPerSecond: 24) == (false, 1, 0, false))
        #expect(StationLayer.barb(metresPerSecond: 32.5) == (false, 1, 1, true))
        #expect(StationLayer.barb(metresPerSecond: 52) == (false, 2, 0, true))
        #expect(StationLayer.degrees(-3.2) == "−3" && StationLayer.degrees(18.5) == "19" && StationLayer.degrees(-0.2) == "0")
        #expect(StationLayer.intensity(0.44) == "0.4" && StationLayer.intensity(12.3) == "12")
        #expect(StationLayer.age(-300) == "−5 min" && StationLayer.age(600) == "+10 min")
    }

    @Test func unitsListOnlyWhatIsDrawn() {
        func station(direction: Double? = nil, speed: Double? = nil, gust: Double? = nil, t: Double? = nil, td: Double? = nil,
                     precipitation: Double? = nil, offset: TimeInterval = 0) -> StationPlot {
            StationPlot(id: "1", name: "1", position: GeoPoint(latitude: 61, longitude: 24), windDirection: direction, windSpeed: speed,
                        gust: gust, temperature: t, dewPoint: td, precipitation: precipitation, time: Self.time, offset: offset)
        }
        #expect(StationLayer.units([]) == nil)
        #expect(StationLayer.units([station()]) == nil, "a circle alone")
        #expect(StationLayer.units([station(t: 18)]) == "T °C")
        #expect(StationLayer.units([station(td: 9), station(gust: 0.3)]) == "Td °C", "no G0 is written")
        // A speed without a direction draws nothing (the readout has it); a calm draws its circle.
        #expect(StationLayer.units([station(speed: 4), station(t: 18, td: 9)]) == "T Td °C")
        #expect(StationLayer.units([station(speed: 0.2)]) == "barb m/s (full 5)")
        #expect(StationLayer.units([station(direction: 200, speed: 6, gust: 9, t: 18), station(td: 9, precipitation: 0.02)])
                == "barb m/s (full 5) · G gust m/s · T Td °C", "trace precipitation is not written")
        #expect(StationLayer.units([station(t: 18, precipitation: 1.2, offset: -300)]) == "T °C · precip mm/h · grey: obs − volume time")
    }

    /// The segments' end points (pixels) of one plot at the origin, north up.
    static func segments(_ plot: StationPlot, north: SIMD2<Float> = SIMD2(0, -1)) -> [(SIMD2<Float>, SIMD2<Float>)] {
        var result: [(SIMD2<Float>, SIMD2<Float>)] = []
        Renderer.forEachBarbSegment(plot, centre: .zero, north: north, scale: 1) { result.append(($0, $1)) }
        return result
    }

    @Test func barbsPointIntoTheWindWithBarbsOnTheLowPressureSide() throws {
        // North wind, 7.5 m/s: the staff goes up; its barbs lean right (east) in the northern hemisphere.
        let north = Self.segments(Self.plot(1, 62, 25, direction: 0, speed: 7.5))
        #expect(north.count == 12 + 1 + 2, "circle, staff, a full and a half barb")
        let staff = north[12]
        #expect(abs(staff.1.x) < 1e-3 && staff.1.y < -18, "staff up: \(staff)")
        for barb in north[13...] { #expect(barb.1.x > barb.0.x + 3, "barb to the east: \(barb)") }
        // West wind: the staff goes west, the barbs lean north (up).
        let west = Self.segments(Self.plot(1, 62, 25, direction: 270, speed: 7.5))
        #expect(west[12].1.x < -18 && abs(west[12].1.y) < 1e-3)
        for barb in west[13...] { #expect(barb.1.y < barb.0.y - 3, "barb to the north: \(barb)") }
        // The southern hemisphere: the other side.
        let south = Self.segments(Self.plot(1, -35, 150, direction: 0, speed: 7.5))
        for barb in south[13...] { #expect(barb.1.x < barb.0.x - 3) }
        // North turned 10° by the projection: the staff turns with it.
        let turned = SIMD2<Float>(sin(10 * .pi / 180), -cos(10 * .pi / 180))
        let staffTurned = Self.segments(Self.plot(1, 62, 25, direction: 0, speed: 8), north: turned)[12]
        let direction = simd_normalize(staffTurned.1 - staffTurned.0)
        #expect(abs(direction.x - turned.x) < 1e-3 && abs(direction.y - turned.y) < 1e-3)
        // Calm: a second circle, no staff; 25 m/s: a filled pennant (a fan of five lines).
        #expect(Self.segments(Self.plot(1, 62, 25, speed: 0.2)).count == 24)
        #expect(Self.segments(Self.plot(1, 62, 25, speed: 25)).count == 12 + 1 + 5)
        // Without a direction there is no barb (the speed alone is in the readout).
        #expect(Self.segments(Self.plot(1, 62, 25, direction: nil, speed: 5)).count == 12)
    }

    // MARK: Layout

    /// A dense field of stations (every 0.05° × 0.1°) over a view with a colour bar, the title strip and a credit.
    static func viewport(stations: Bool) throws -> Viewport {
        var v = Viewport(rect: CGRect(x: 0, y: 0, width: 800, height: 600), camera: Camera(centre: site, metresPerPixel: 250))
        v.overlays = OverlayOptions()
        v.overlays.placeLabels = false
        v.overlays.rangeRings = false
        v.overlays.colorBar = true
        v.productGrids = [ProductGridLayer(grid: try #require(ProductGridTests.grid(reliability: false)), scale: ProductGridTests.scale)]
        if stations {
            var plots: [StationPlot] = []
            for row in -16...16 {
                for column in -16...16 {
                    plots.append(Self.plot(plots.count, site.latitude + Double(row) * 0.05, site.longitude + Double(column) * 0.1,
                                           direction: Double((row * 37 + column * 53) % 360 + 360).truncatingRemainder(dividingBy: 360),
                                           speed: Double(abs(row * column) % 30)))
                }
            }
            v.stations = StationLayer(plots: plots, legend: ["Stations ±10 min: 1089 in view (thinned)", "barb m/s (full 5) · G gust m/s · T Td °C"])
        }
        return v
    }

    @Test func plotsKeepClearOfEachOtherAndTheChrome() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let v = try Self.viewport(stations: true)
        let credit = SIMD4<Float>(0, 560, 420, 600)
        let label = SIMD4<Float>(300, 250, 420, 290)
        let placement = Renderer.AnnotationLabelPlacement(annotation: 0, runs: [], lineHeight: 12, origin: SIMD2(300, 250), box: label,
                                                           isPanel: true)
        let layout = renderer.stationPlotLayout(v, clip: v.rect, avoiding: credit, labels: [placement])
        #expect(layout.count > 20, "\(layout.count) plots")
        let bar = try #require(renderer.colorBarPanel(v, clip: v.rect))
        let legend = try #require(renderer.stationLegendBox(v, clip: v.rect, uiScale: 1))
        #expect(legend.w <= 600 - 8 && legend.z <= 800 - 10, "lower right")
        for (k, a) in layout.enumerated() {
            #expect(a.box.y >= Float(titleStripPoints), "below the title strip")
            #expect(a.box.x >= 0 && a.box.z <= 800 && a.box.w <= 600, "inside the map")
            for chrome in [bar, legend, credit, label] { #expect(!Renderer.overlaps(a.box, chrome), "\(a.box) over \(chrome)") }
            for b in layout[(k + 1)...] { #expect(!Renderer.overlaps(a.box, b.box), "\(a.box) over \(b.box)") }
            // The numbers are inside the plot's box.
            for text in a.texts {
                #expect(text.origin.x >= a.box.x && text.origin.x + text.run.width <= a.box.z)
                #expect(text.origin.y - text.run.ascent >= a.box.y && text.origin.y + text.run.descent <= a.box.w)
            }
        }
        // Only the not-exact observations carry their time (grey, under the station).
        let timed = layout.filter { a in a.texts.contains { $0.color == Renderer.stationTimeColor } }
        #expect(!timed.isEmpty && timed.allSatisfy { v.stations!.plots[$0.plot].offset != 0 })
    }

    /// Drawn: the plots and the legend change the image, never the title strip or the colour bar.
    @Test func drawingStaysOffTheTitleStripAndColourBar() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        func render(_ stations: Bool) throws -> ImagePixels {
            let image = try renderer.renderImage(Scene(viewports: [try Self.viewport(stations: stations)], theme: .dark), width: 800, height: 600)
            if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
                try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("stations-\(stations).png"))
            }
            return try ImagePixels(image)
        }
        let with = try render(true), without = try render(false)
        let bar = try #require(renderer.colorBarPanel(try Self.viewport(stations: true), clip: CGRect(x: 0, y: 0, width: 800, height: 600)))
        var changed = 0, inStrip = 0, inBar = 0
        for y in 0..<600 {
            for x in 0..<800 where with[x, y] != without[x, y] {
                changed += 1
                if y < Int(titleStripPoints) { inStrip += 1 }
                // Antialiased edges may touch the panel's outermost pixel.
                if Float(x) >= bar.x + 1, Float(x) < bar.z - 1, Float(y) >= bar.y + 1, Float(y) < bar.w - 1 { inBar += 1 }
            }
        }
        #expect(changed > 5_000, "plots drawn: \(changed) pixels")
        #expect(inStrip == 0 && inBar == 0, "\(inStrip) pixels in the title strip, \(inBar) in the colour bar")
    }
}

/// The lightning and station legends in the lower right keep clear of the colour bar: left of it where they share
/// rows (a short map's bar reaches the corner; the lightning legend was cut off under it), wrapped to the room left.
/// On small maps they take their compact forms, and neither covers more than `legendMaximumFraction` of the map.
@Suite struct LegendLayoutTests {
    static let lightningCompact = ["Lightning ±15 min: 12 ×, 140 +", "Lightning ±15 min"]
    static let stationsCompact = [["Stations ±10 min: 31 (thinned)", "barb G m/s · T Td °C · mm/h"], ["Stations ±10 min: 31 (thinned)"],
                                  ["Stations ±10 min"]]

    static func viewport(width: Double, height: Double, compact: Bool = true) throws -> Viewport {
        var v = try StationPlotTests.viewport(stations: false)
        v.rect = CGRect(x: 0, y: 0, width: width, height: height)
        var lightning = LightningLayer(marks: [], ageColours: true, legend: "Lightning ±15 min: 12 × ground, 140 + cloud in view")
        if compact { lightning.compactLegends = lightningCompact }
        v.lightning = lightning
        v.stations = StationLayer(plots: [], legend: ["Stations ±10 min: 31 in view (thinned)", "barb m/s (full 5) · G gust m/s · T Td °C · precip mm/h"],
                                  compactLegends: compact ? stationsCompact : [])
        return v
    }

    static func area(_ box: SIMD4<Float>) -> Float { (box.z - box.x) * (box.w - box.y) }

    @Test(arguments: [(395.0, 465.0), (545.0, 600.0), (800.0, 600.0), (1600.0, 1000.0), (260.0, 300.0), (150.0, 300.0)])
    func legendsKeepClearOfTheColourBar(size: (Double, Double)) throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let v = try Self.viewport(width: size.0, height: size.1)
        let bar = try #require(renderer.colorBarPanel(v, clip: v.rect))
        let lightning = renderer.lightningLegendPanel(v, clip: v.rect, uiScale: 1)
        let stations = renderer.stationLegendPanel(v, clip: v.rect, uiScale: 1)
        print("[legends] \(size): bar \(bar) lightning \(lightning.map { "\($0.box) \($0.lines.map(\.text))" } ?? "none") "
              + "stations \(stations.map { "\($0.box) \($0.lines.map(\.text))" } ?? "none")")
        let map = v.mapRect
        for panel in [lightning, stations].compactMap({ $0 }) {
            #expect(Self.area(panel.box) <= Float(map.width * map.height) * Renderer.legendMaximumFraction, "\(panel.box) in \(map)")
        }
        if size.0 >= 260 {
            let l = try #require(lightning), s = try #require(stations)
            #expect(!Renderer.overlaps(l.box, bar) && !Renderer.overlaps(s.box, bar) && !Renderer.overlaps(l.box, s.box))
            #expect(l.box.x >= 4 && s.box.x >= 4 && l.box.w <= Float(size.1) - 8)
            // A count stays with what it counts: no line starts with what was split from its number.
            #expect(!l.lines.contains { line in ["×", "+", "ground", "cloud", "min"].contains { line.text.hasPrefix($0) } }, "\(l.lines.map(\.text))")
            // Every line fits its box.
            for panel in [l, s] {
                for line in panel.lines {
                    let run = renderer.textCache.run(line.text, atlas: renderer.labelAtlas)
                    #expect(panel.box.x + panel.pad + panel.leading + run.width <= panel.box.z + 0.5, "\(line.text)")
                }
            }
        } else {
            // Too narrow left of the bar: left out rather than drawn under it.
            for panel in [lightning, stations].compactMap({ $0 }) { #expect(!Renderer.overlaps(panel.box, bar)) }
        }
    }

    /// The form taken: the full legend on a wide map; below `legendCompactWidth` the shortened one, then without the
    /// units line, then without the count.
    @Test func smallMapsTakeTheCompactForms() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        func forms(_ width: Double, _ height: Double, compact: Bool = true) throws -> (lightning: [String]?, stations: [String]?) {
            let v = try Self.viewport(width: width, height: height, compact: compact)
            return (renderer.lightningLegendPanel(v, clip: v.rect, uiScale: 1)?.lines.map(\.text),
                    renderer.stationLegendPanel(v, clip: v.rect, uiScale: 1)?.lines.map(\.text))
        }
        let wide = try forms(800, 600)
        #expect(wide.lightning == ["Lightning ±15 min: 12 × ground, 140 + cloud in view"])
        #expect(wide.stations == ["Stations ±10 min: 31 in view (thinned)", "barb m/s (full 5) · G gust m/s · T Td °C · precip mm/h"])
        let quad = try forms(500, 420)
        print("[legends] 500 × 420: \(quad)")
        #expect(quad.lightning == [Self.lightningCompact[0]] && quad.stations == Self.stationsCompact[0], "\(quad)")
        let small = try forms(300, 260)
        print("[legends] 300 × 260: \(small)")
        #expect(small.lightning == [Self.lightningCompact[1]] && small.stations == Self.stationsCompact[1], "\(small)")
        // Without compact forms a small map wraps the full legend, and leaves it out when that covers too much.
        let none = try forms(300, 260, compact: false)
        #expect(none.lightning == nil && none.stations == nil, "\(none)")
    }
}
