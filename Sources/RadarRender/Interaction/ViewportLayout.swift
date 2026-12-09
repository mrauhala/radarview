// View-state logic shared by the app and the tests: layouts, links, window/level, the time loop and the
// key-binding table. Pure value types, no AppKit, so they are unit-tested in RadarRenderTests.
import CoreGraphics
import Foundation

/// How the drawable is divided into viewports.
public enum ViewportLayout: String, Hashable, Sendable, CaseIterable, Codable {
    case single
    /// Two side by side.
    case oneByTwo
    /// Two stacked.
    case twoByOne
    case twoByTwo
    /// One large on the left, three stacked on the right.
    case onePlusThree

    public var viewportCount: Int {
        switch self {
        case .single: 1
        case .oneByTwo, .twoByOne: 2
        case .twoByTwo, .onePlusThree: 4
        }
    }

    public var title: String {
        switch self {
        case .single: "Single"
        case .oneByTwo: "1 × 2 (side by side)"
        case .twoByOne: "2 × 1 (stacked)"
        case .twoByTwo: "2 × 2"
        case .onePlusThree: "1 + 3"
        }
    }

    /// Width of the large left viewport in `.onePlusThree`, as a fraction of the drawable.
    public static let primaryFraction = 2.0 / 3.0

    /// Viewport rectangles inside `bounds` (framebuffer pixels), separated by `gap` pixels, on whole pixels.
    /// Order: reading order (left to right, top to bottom); in `.onePlusThree` the large one first.
    public func rects(in bounds: CGRect, gap: Double) -> [CGRect] {
        let x0 = Double(bounds.minX), y0 = Double(bounds.minY), x1 = Double(bounds.maxX), y1 = Double(bounds.maxY)
        let g = max(0, gap.rounded())
        func split(_ a: Double, _ b: Double, at fraction: Double) -> (Double, Double) {
            let cut = (a + (b - a - g) * fraction).rounded()
            return (cut, cut + g)
        }
        func rect(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> CGRect {
            CGRect(x: ax, y: ay, width: max(0, bx - ax), height: max(0, by - ay))
        }
        switch self {
        case .single:
            return [rect(x0, y0, x1, y1)]
        case .oneByTwo:
            let (a, b) = split(x0, x1, at: 0.5)
            return [rect(x0, y0, a, y1), rect(b, y0, x1, y1)]
        case .twoByOne:
            let (a, b) = split(y0, y1, at: 0.5)
            return [rect(x0, y0, x1, a), rect(x0, b, x1, y1)]
        case .twoByTwo:
            let (ax, bx) = split(x0, x1, at: 0.5)
            let (ay, by) = split(y0, y1, at: 0.5)
            return [rect(x0, y0, ax, ay), rect(bx, y0, x1, ay), rect(x0, by, ax, y1), rect(bx, by, x1, y1)]
        case .onePlusThree:
            let (ax, bx) = split(x0, x1, at: Self.primaryFraction)
            let rowHeight = (y1 - y0 - 2 * g) / 3
            let r1 = (y0 + rowHeight).rounded(), r2 = (y0 + 2 * rowHeight + g).rounded()
            return [rect(x0, y0, ax, y1), rect(bx, y0, x1, r1), rect(bx, r1 + g, x1, r2), rect(bx, r2 + g, x1, y1)]
        }
    }

    /// The gaps between the viewports, for the divider colour.
    public func dividers(in bounds: CGRect, gap: Double) -> [CGRect] {
        let rects = rects(in: bounds, gap: gap)
        guard rects.count > 1, gap > 0 else { return [] }
        var result: [CGRect] = []
        // Vertical strips run the full height of the column they bound (covering any crossing); horizontal
        // strips fill the gaps between the rects of one column.
        let xs = Set(rects.map(\.maxX)).filter { $0 < bounds.maxX }
        for x in xs.sorted() {
            let right = rects.filter { $0.minX > x }.map(\.minX).min() ?? x
            let column = rects.filter { $0.maxX == x }
            guard let top = column.map(\.minY).min(), let bottom = column.map(\.maxY).max() else { continue }
            result.append(CGRect(x: x, y: top, width: right - x, height: bottom - top))
        }
        let ys = Set(rects.map(\.maxY)).filter { $0 < bounds.maxY }
        for y in ys {
            for r in rects where r.maxY == y {
                let below = rects.filter { $0.minY > y && $0.minX < r.maxX && $0.maxX > r.minX }.map(\.minY).min() ?? y
                result.append(CGRect(x: r.minX, y: y, width: r.width, height: below - y))
            }
        }
        return result.filter { $0.width > 0 && $0.height > 0 }
    }

    /// Index of the viewport containing pixel `p`, if any.
    public func viewportIndex(at p: SIMD2<Double>, in bounds: CGRect, gap: Double) -> Int? {
        rects(in: bounds, gap: gap).firstIndex { $0.contains(CGPoint(x: p.x, y: p.y)) }
    }
}
