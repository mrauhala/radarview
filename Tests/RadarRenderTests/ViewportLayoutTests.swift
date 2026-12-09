import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

@Suite struct ViewportLayoutTests {
    static let bounds = CGRect(x: 0, y: 0, width: 2561, height: 1599)   // odd sizes on purpose

    @Test(arguments: ViewportLayout.allCases)
    func rectsTileTheDrawable(layout: ViewportLayout) {
        let gap = 2.0
        let rects = layout.rects(in: Self.bounds, gap: gap)
        #expect(rects.count == layout.viewportCount)
        for r in rects {
            #expect(Self.bounds.contains(r), "\(layout): \(r) outside")
            #expect(r.width > 100 && r.height > 100)
            for v in [r.minX, r.minY, r.maxX, r.maxY] { #expect(v == v.rounded(), "\(layout): \(r) not on whole pixels") }
        }
        for (i, a) in rects.enumerated() {
            for b in rects[(i + 1)...] { #expect(!a.intersects(b), "\(layout): \(a) overlaps \(b)") }
        }
        // Viewports and dividers cover the drawable exactly.
        let dividers = layout.dividers(in: Self.bounds, gap: gap)
        let area = rects.reduce(0) { $0 + $1.width * $1.height } + dividers.reduce(0) { $0 + $1.width * $1.height }
        #expect(abs(area - Self.bounds.width * Self.bounds.height) < 1, "\(layout): coverage \(area)")
        for d in dividers {
            #expect(Double(min(d.width, d.height)) == gap, "\(layout): divider \(d) not \(gap) px thick")
            for r in rects { #expect(!d.intersects(r)) }
        }
    }

    @Test func onePlusThreeProportions() {
        let rects = ViewportLayout.onePlusThree.rects(in: Self.bounds, gap: 2)
        #expect(abs(Double(rects[0].width) / Double(Self.bounds.width) - 2.0 / 3.0) < 0.01)
        #expect(rects[0].height == Self.bounds.height)
        let heights = rects[1...].map(\.height)
        #expect((heights.max() ?? 0) - (heights.min() ?? 0) <= 1)
        #expect(rects[1].minX == rects[2].minX && rects[2].minX == rects[3].minX)
    }

    @Test func readingOrder() {
        let r = ViewportLayout.twoByTwo.rects(in: Self.bounds, gap: 2)
        #expect(r[0].minX < r[1].minX && r[0].minY == r[1].minY)
        #expect(r[2].minY > r[0].minY && r[2].minX == r[0].minX)
        let side = ViewportLayout.oneByTwo.rects(in: Self.bounds, gap: 2)
        #expect(side[0].maxX < side[1].minX)
        let stacked = ViewportLayout.twoByOne.rects(in: Self.bounds, gap: 2)
        #expect(stacked[0].maxY < stacked[1].minY)
    }

    @Test(arguments: ViewportLayout.allCases)
    func hitTesting(layout: ViewportLayout) {
        let rects = layout.rects(in: Self.bounds, gap: 2)
        for (i, r) in rects.enumerated() {
            #expect(layout.viewportIndex(at: SIMD2(Double(r.midX), Double(r.midY)), in: Self.bounds, gap: 2) == i)
            #expect(layout.viewportIndex(at: SIMD2(Double(r.minX) + 0.5, Double(r.minY) + 0.5), in: Self.bounds, gap: 2) == i)
        }
        for d in layout.dividers(in: Self.bounds, gap: 2) {
            #expect(layout.viewportIndex(at: SIMD2(Double(d.midX), Double(d.midY)), in: Self.bounds, gap: 2) == nil)
        }
    }

    @Test func hangingProtocols() {
        #expect(HangingProtocol.all.count == 9)
        #expect(HangingProtocol.all.map(\.layout) == [.single, .twoByTwo, .twoByTwo, .onePlusThree, .oneByTwo, .twoByTwo, .twoByTwo, .single,
                                                     .twoByTwo])
        // Multi-radar: radar A | radar B | composite | 3D composite.
        #expect(HangingProtocol.multiRadar.slots.map(\.content) == [.ppi, .ppi, .ppi, .volume3D])
        #expect(HangingProtocol.mpr.slots.map(\.content) == [.ppi, .cappi, .verticalSection, .verticalSection])
        #expect(HangingProtocol.mpr.slots.map(\.sectionBearing) == [nil, nil, 90, 0])
        #expect(HangingProtocol.mpr.sectionsFollowCursor && !HangingProtocol.interrogation.sectionsFollowCursor)
        for p in HangingProtocol.all { #expect(p.slots.count == p.layout.viewportCount, "\(p.name)") }
        #expect(HangingProtocol.interrogation.slots.map(\.content) == [.ppi, .cappi, .verticalSection, .max])
        #expect(HangingProtocol.ppiAndSection.slots.map(\.content) == [.ppi, .verticalSection])
        // Fallbacks: QC uses SNR where SQI is missing; dual-pol takes VRAD where VRADH is missing.
        let qc = HangingProtocol.qualityControl.slots[2].quantities
        #expect(HangingProtocol.firstAvailable(qc, in: [.dbzh, Quantity("SNR")]) == Quantity("SNR"))
        let v = HangingProtocol.dualPol.slots[1].quantities
        #expect(HangingProtocol.firstAvailable(v, in: [Quantity("VRAD")]) == Quantity("VRAD"))
        #expect(HangingProtocol.firstAvailable(v, in: [.dbzh]) == nil)
    }
}
