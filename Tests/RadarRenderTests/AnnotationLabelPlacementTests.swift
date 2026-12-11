import Foundation
import Testing
@testable import RadarRender

/// Plain annotation labels beside close markers (`Renderer.placePlainLabels`, pure: sizes and points in pixels): no
/// label covers another or another annotation's marker or lies nearer to one than to its own point (from its edge or
/// its middle), and each stays within `labelLeader` of its point. The gap audit's
/// case: at 20 km in a 1×2 layout, "Kalasatama (obs)" flipped left of its marker (the colour bar on its right) and ran
/// under the Lehtisaari marker, with "Lehtisaari" drawn over it.
@Suite struct AnnotationLabelPlacementTests {
    static let s: Float = 2
    static let pad: Float = 8
    static let area = SIMD4<Float>(0, 60, 1180, 1000)
    /// The colour bar on the right.
    static let bar = SIMD4<Float>(950, 130, 1060, 1000)

    static func label(_ owner: Int, at p: SIMD2<Float>, size: SIMD2<Float>, preferred: SIMD2<Float>? = nil) -> Renderer.PlainLabel {
        Renderer.PlainLabel(owner: owner, point: p, size: size, preferred: preferred ?? SIMD2(p.x + 8 * s, p.y + 8 * s),
                            markerHalf: 8, above: false)
    }

    /// Each label's marker box as `annotationLabels` passes them (half-size 8 plus a point of space).
    static func markers(_ labels: [Renderer.PlainLabel]) -> [Renderer.LabelMarker] {
        labels.map { l in Renderer.LabelMarker(owner: l.owner, box: SIMD4(l.point.x - 10, l.point.y - 10, l.point.x + 10, l.point.y + 10),
                                               named: true) }
    }

    static func box(_ o: SIMD2<Float>, _ l: Renderer.PlainLabel) -> SIMD4<Float> {
        SIMD4(o.x - pad, o.y - pad, o.x + l.size.x + pad, o.y + l.size.y + pad)
    }

    /// Every label placed; no box over another box, a foreign marker or an obstacle; each near its point.
    static func check(_ labels: [Renderer.PlainLabel], _ spots: [SIMD2<Float>?], obstacles: [SIMD4<Float>]) throws {
        try #require(!labels.isEmpty && spots.count == labels.count)
        let boxes = try labels.indices.map { k in box(try #require(spots[k], "label \(k) left out"), labels[k]) }
        let marks = markers(labels)
        try #require(marks.count == labels.count)
        for k in labels.indices {
            #expect(Renderer.distance(labels[k].point, to: boxes[k]) <= Renderer.labelLeader * s, "label \(k) off its point")
            #expect(boxes[k].x >= area.x && boxes[k].z <= area.z && boxes[k].y >= area.y && boxes[k].w <= area.w, "label \(k) outside")
            for j in labels.indices where j != k {
                #expect(!Renderer.overlaps(boxes[k], boxes[j]), "labels \(k) and \(j) overlap: \(boxes[k]) \(boxes[j])")
            }
            for m in marks where m.owner != labels[k].owner {
                #expect(!Renderer.overlaps(boxes[k], m.box), "label \(k) covers marker of \(m.owner)")
                let centre = SIMD2((m.box.x + m.box.z) / 2, (m.box.y + m.box.w) / 2)
                #expect(Renderer.distance(centre, to: boxes[k]) >= Renderer.distance(labels[k].point, to: boxes[k]),
                        "label \(k) nearer to marker \(m.owner) than to its own")
                let middle = SIMD2((boxes[k].x + boxes[k].z) / 2, (boxes[k].y + boxes[k].w) / 2)
                func length(_ v: SIMD2<Float>) -> Float { (v * v).sum().squareRoot() }
                #expect(length(centre - middle) >= length(labels[k].point - middle),
                        "label \(k)'s middle nearer to marker \(m.owner) than to its own")
            }
            for o in obstacles { #expect(!Renderer.overlaps(boxes[k], o), "label \(k) under \(o)") }
        }
    }

    /// Two markers 200 px apart on a row, the right one near the colour bar so that its usual spot is flipped to the
    /// left, below the point, over the other marker (the audit's case): both labels go where each reads as its own.
    @Test func twoCloseMarkers() throws {
        let kalasatama = Self.label(0, at: SIMD2(800, 600), size: SIMD2(220, 34), preferred: SIMD2(800 - 16 - 220, 616))
        let lehtisaari = Self.label(1, at: SIMD2(600, 610), size: SIMD2(180, 34))
        let labels = [kalasatama, lehtisaari]
        #expect(Renderer.overlaps(Self.box(kalasatama.preferred, kalasatama), Self.markers(labels)[1].box),
                "the case: the usual spot covers the other marker")
        let spots = Renderer.placePlainLabels(labels, markers: Self.markers(labels), obstacles: [Self.bar], area: Self.area,
                                              pad: Self.pad, scale: Self.s)
        try Self.check(labels, spots, obstacles: [Self.bar])
        // Lehtisaari's usual spot (below right) has its middle nearer the Kalasatama marker: it goes left of its own.
        #expect(spots[1].map { $0.x + lehtisaari.size.x <= lehtisaari.point.x } == true, "\(String(describing: spots[1]))")
        // Deterministic.
        let again = Renderer.placePlainLabels(labels, markers: Self.markers(labels), obstacles: [Self.bar], area: Self.area,
                                              pad: Self.pad, scale: Self.s)
        #expect(again.map { $0.map { [$0.x, $0.y] } } == spots.map { $0.map { [$0.x, $0.y] } })
    }

    /// Three markers 60 px apart on a row, labels wider than the spacing: each label above, below or beside its own
    /// marker, none over another.
    @Test func threeCloseMarkers() throws {
        let labels = [Self.label(0, at: SIMD2(500, 500), size: SIMD2(200, 34)), Self.label(1, at: SIMD2(560, 500), size: SIMD2(160, 34)),
                      Self.label(2, at: SIMD2(620, 500), size: SIMD2(220, 34))]
        let spots = Renderer.placePlainLabels(labels, markers: Self.markers(labels), obstacles: [Self.bar], area: Self.area,
                                              pad: Self.pad, scale: Self.s)
        try Self.check(labels, spots, obstacles: [Self.bar])
        // Three in a column 40 px apart, too.
        let column = [Self.label(0, at: SIMD2(500, 400), size: SIMD2(200, 34)), Self.label(1, at: SIMD2(500, 440), size: SIMD2(160, 34)),
                      Self.label(2, at: SIMD2(500, 480), size: SIMD2(220, 34))]
        let stacked = Renderer.placePlainLabels(column, markers: Self.markers(column), obstacles: [Self.bar], area: Self.area,
                                                pad: Self.pad, scale: Self.s)
        try Self.check(column, stacked, obstacles: [Self.bar])
    }

    /// A label whose only free spot the first label's usual spot covers: placed first instead, the first moves.
    @Test func aLabelWithOneSpotIsPlacedFirst() throws {
        let area = SIMD4<Float>(0, 0, 400, 300)
        // In the bottom-left corner: only right of and above its point is inside the area.
        let corner = Renderer.PlainLabel(owner: 1, point: SIMD2(10, 290), size: SIMD2(100, 20), preferred: SIMD2(18, 262), markerHalf: 4,
                                         above: true)
        let open = Renderer.PlainLabel(owner: 0, point: SIMD2(170, 262), size: SIMD2(100, 20), preferred: SIMD2(62, 258), markerHalf: 4,
                                       above: false)
        let labels = [open, corner]
        let marks = labels.map { l in
            Renderer.LabelMarker(owner: l.owner, box: SIMD4(l.point.x - 5, l.point.y - 5, l.point.x + 5, l.point.y + 5), named: true)
        }
        let spots = Renderer.placePlainLabels(labels, markers: marks, obstacles: [], area: area, pad: 4, scale: 1)
        try #require(spots.count == 2)
        let a = try #require(spots[0]), b = try #require(spots[1])
        #expect(b == corner.preferred && a != open.preferred, "\(a) \(b)")
        let boxA = SIMD4(a.x - 4, a.y - 4, a.x + 104, a.y + 24), boxB = SIMD4(b.x - 4, b.y - 4, b.x + 104, b.y + 24)
        #expect(!Renderer.overlaps(boxA, boxB))
        #expect(Renderer.distance(open.point, to: boxA) <= Renderer.labelLeader)
    }

    /// No free spot within the leader (the point boxed in by other markers): left out, not drawn far off.
    @Test func noRoomLeavesTheLabelOut() throws {
        let centre = SIMD2<Float>(500, 500)
        let label = Renderer.PlainLabel(owner: 0, point: centre, size: SIMD2(120, 30), preferred: centre + 16, markerHalf: 8, above: false)
        // Other markers in a ring of 3 rows around it, 24 px apart: every spot within the leader covers one.
        var marks: [Renderer.LabelMarker] = []
        for dy in stride(from: Float(-96), through: 96, by: 24) {
            for dx in stride(from: Float(-160), through: 160, by: 24) where abs(dx) >= 24 || abs(dy) >= 24 {
                marks.append(Renderer.LabelMarker(owner: 1, box: SIMD4(centre.x + dx - 4, centre.y + dy - 4, centre.x + dx + 4, centre.y + dy + 4),
                                                  named: false))
            }
        }
        try #require(!marks.isEmpty)
        let spots = Renderer.placePlainLabels([label], markers: marks, obstacles: [], area: Self.area, pad: Self.pad, scale: Self.s)
        try #require(spots.count == 1)
        #expect(spots[0] == nil)
    }
}
