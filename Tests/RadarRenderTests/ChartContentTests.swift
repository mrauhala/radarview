import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// A chart viewport (`ViewportContent.hodograph`): the app's Core Graphics chart is drawn below the title strip,
/// kept until its key or size changes, and without one the placeholder shows.
@Suite(.serialized) struct ChartContentTests {
    final class Counter: @unchecked Sendable { var draws = 0 }

    static func viewport(_ rect: CGRect, chart: ViewportChart?) -> Viewport {
        var v = DisplayLayoutTests.viewport(rect)
        v.content = .hodograph
        v.title = "Hodograph"
        v.chart = chart
        return v
    }

    /// Fills the chart area red, with a white square at its top left corner (where y down puts it).
    static func chart(key: Int, counter: Counter) -> ViewportChart {
        ViewportChart(key: key) { ctx, rect in
            counter.draws += 1
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(rect)
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: 20, height: 20))
        }
    }

    @Test func theChartIsDrawnBelowTheTitleStripOnceUntilItsKeyChanges() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let width = 400, height = 300
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let counter = Counter()
        func render(_ chart: ViewportChart?) throws -> ImagePixels {
            try ImagePixels(renderer.renderImage(Scene(viewports: [Self.viewport(rect, chart: chart)], theme: .dark), width: width, height: height))
        }
        let image = try render(Self.chart(key: 1, counter: counter))
        let red = RGBA8(255, 0, 0, 255), white = RGBA8(255, 255, 255, 255)
        #expect(image[width / 2, height / 2].close(to: red, tolerance: 8))
        let top = Int(titleStripPoints)
        #expect(image[5, top + 5].close(to: white, tolerance: 8), "y down: the chart's top left is under the title strip")
        #expect(!image[width / 2, top / 2].close(to: red, tolerance: 40), "the title strip is not covered")
        #expect(counter.draws == 1)
        _ = try render(Self.chart(key: 1, counter: counter))
        #expect(counter.draws == 1, "the same key: the image is kept")
        _ = try render(Self.chart(key: 2, counter: counter))
        #expect(counter.draws == 2, "a new key: drawn again")
        let none = try render(nil)
        #expect(!none[width / 2, height / 2].close(to: red, tolerance: 40), "no chart: the placeholder")
    }
}
