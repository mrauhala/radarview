import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// A readout panel (the station overlay's wind-shift label) keeps clear of the station and lightning legends in the
/// lower right, as it does of the colour bar and other panels.
@Suite struct AnnotationPanelLegendTests {
    @Test func readoutPanelKeepsClearOfTheLegends() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        var v = try LegendLayoutTests.viewport(width: 800, height: 600)
        let legends = [renderer.stationLegendBox(v, clip: v.rect, uiScale: 1), renderer.lightningLegendBox(v, clip: v.rect, uiScale: 1)]
            .compactMap { $0 }
        #expect(legends.count == 2)
        // The panel's point just above the station legend, a little left of its right edge: below it, the panel
        // would cover the legends.
        let legend = try #require(renderer.stationLegendBox(v, clip: v.rect, uiScale: 1))
        let point = v.camera.geoPoint(atPixel: SIMD2(Double(legend.x) + 40, Double(legend.y) - 20), centrePixel: v.centrePixel)
        let label = ["wind shift 12:18–15:20Z, from 351° at 2.5 m/s, 7 stations, high"]
        v.annotations = [MapAnnotation(color: RGBA8(hex: 0xd9a6ff), width: 0, label: label, labelPoint: point, labelPanel: true)]
        let placed = try #require(renderer.annotationLabelLayout(v, clip: v.rect, avoiding: nil).first)
        #expect(placed.isPanel)
        for box in legends { #expect(!Renderer.overlaps(placed.box, box), "\(placed.box) over \(box)") }
        // Without the legends it goes below its point, where they are.
        v.lightning = nil
        v.stations = nil
        let free = try #require(renderer.annotationLabelLayout(v, clip: v.rect, avoiding: nil).first)
        #expect(legends.contains { Renderer.overlaps(free.box, $0) }, "the test's first choice is over a legend")
    }
}
