import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// The caliper's readout panel: beside the gate pair, never over it, and compact (long lines wrapped).
@Suite(.serialized) struct CaliperReadoutTests {
    static let lines = [
        "Vrot 16.1 m/s · ΔV 32.2 m/s",
        "separation 6.31 km · shear 5.1 m/s/km",
        "range 44.7 km · beam centre 0.47 km MSL",
        "cyclonic · VRADDH 0.3°",
        "out +12.3 m/s · fold +1 · conf 78 %",
        "in -19.9 m/s · fold -1 · conf 48 %",
        "! an extreme gate has low dealiasing confidence (48 %): it may be off by 2·NI",
    ]

    @Test func longLinesWrapBetweenWords() {
        let measure = { (s: String) in Float(s.count) * 6 }
        let wrapped = Renderer.wrapLabel(Self.lines, width: 250, measure: measure)
        #expect(wrapped.allSatisfy { measure($0) <= 250 })
        #expect(wrapped.count > Self.lines.count)
        // Nothing lost: the words in order.
        #expect(wrapped.joined(separator: " ").split(separator: " ") == Self.lines.joined(separator: " ").split(separator: " "))
        #expect(wrapped.first == Self.lines.first)
        // A number keeps its unit.
        #expect(!wrapped.contains { $0.hasSuffix("(48") })
        #expect(Renderer.wrapLabel(["aaaa 48 %"], width: 40, measure: measure) == ["aaaa", "  48 %"])
        // A single word longer than the width stays whole.
        #expect(Renderer.wrapLabel(["abcdefghijklmnopqrstuvwxyz"], width: 30, measure: measure) == ["abcdefghijklmnopqrstuvwxyz"])
    }

    /// The panel's pixels (the image with the readout minus the one without) stay `clearance` points clear of both
    /// gates, wherever the pair lies in the view.
    @Test(arguments: [(-0.05, 0.0), (0.0, 0.12), (0.06, -0.15), (-0.11, 0.18)])
    func panelStaysClearOfThePair(offset: (Double, Double)) throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let centre = GeoPoint(latitude: 65, longitude: 25.5)
        let camera = Camera(centre: centre, metresPerPixel: 100)
        let width = 800, height = 600
        let out = GeoPoint(latitude: 65 + offset.0 + 0.02, longitude: 25.5 + offset.1 + 0.03)
        let inbound = GeoPoint(latitude: 65 + offset.0 - 0.02, longitude: 25.5 + offset.1 - 0.01)
        func render(readout: Bool) throws -> ImagePixels {
            var v = Viewport(rect: CGRect(x: 0, y: 0, width: width, height: height), camera: camera)
            v.overlays = OverlayOptions()
            v.overlays.basemap = false
            v.overlays.placeLabels = false
            v.overlays.rangeRings = false
            v.overlays.siteMarker = false
            v.overlays.colorBar = false
            let mid = GeoPoint(latitude: (out.latitude + inbound.latitude) / 2, longitude: (out.longitude + inbound.longitude) / 2)
            var panel = MapAnnotation(color: RGBA8(hex: 0xffc04a), width: 0, label: Self.lines, labelPoint: mid, labelPanel: true)
            panel.labelAvoid = [out, inbound]
            panel.labelClearance = 28
            panel.labelWrapWidth = 250
            v.annotations = [MapAnnotation(points: [inbound, out], color: RGBA8(hex: 0xffffff), width: 1.6)] + (readout ? [panel] : [])
            let image = try renderer.renderImage(Scene(viewports: [v], theme: .dark), width: width, height: height)
            if let dir = ProcessInfo.processInfo.environment["RADARVIEW_TEST_PNG"] {
                try writePNG(image, to: URL(fileURLWithPath: dir).appendingPathComponent("caliper-\(offset.0)-\(offset.1)-\(readout).png"))
            }
            return try ImagePixels(image)
        }
        let with = try render(readout: true), without = try render(readout: false)
        let centrePixel = SIMD2(Double(width) / 2, Double(height) / 2)
        let gates = [out, inbound].map { camera.pixel(for: $0, centrePixel: centrePixel) }
        var panelPixels = 0, tooClose = 0, minX = Int.max, maxX = 0
        for y in 0..<height {
            for x in 0..<width where with[x, y] != without[x, y] {
                panelPixels += 1
                minX = min(minX, x); maxX = max(maxX, x)
                let near = gates.contains { abs(Double(x) + 0.5 - $0.x) < 26 && abs(Double(y) + 0.5 - $0.y) < 26 }
                if near { tooClose += 1 }
            }
        }
        #expect(panelPixels > 2_000, "the readout is drawn")
        #expect(tooClose == 0, "\(tooClose) panel pixels within 26 px of a gate")
        #expect(maxX - minX < 290, "compact: \(maxX - minX) px wide")
    }
}
