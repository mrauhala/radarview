import Foundation

/// A point in degrees: x = longitude, y = latitude.
typealias Point = SIMD2<Double>
typealias Polyline = [Point]

/// Longitude/latitude box.
struct Box: Sendable {
    var minLon: Double, minLat: Double, maxLon: Double, maxLat: Double

    func contains(_ p: Point) -> Bool {
        p.x >= minLon && p.x <= maxLon && p.y >= minLat && p.y <= maxLat
    }

    func intersects(_ other: Box) -> Bool {
        minLon <= other.maxLon && other.minLon <= maxLon && minLat <= other.maxLat && other.minLat <= maxLat
    }

    static func bounds(of line: Polyline) -> Box? {
        guard let first = line.first else { return nil }
        var box = Box(minLon: first.x, minLat: first.y, maxLon: first.x, maxLat: first.y)
        for p in line.dropFirst() {
            box.minLon = min(box.minLon, p.x); box.maxLon = max(box.maxLon, p.x)
            box.minLat = min(box.minLat, p.y); box.maxLat = max(box.maxLat, p.y)
        }
        return box
    }
}

enum Geometry {
    static let earthRadius = 6_371_000.0

    /// Clips a polyline to `box`, splitting it wherever it leaves the box (Liang–Barsky per segment).
    /// Polygon rings are treated as closed polylines, so the box edge never becomes an artificial outline.
    static func clip(_ line: Polyline, to box: Box) -> [Polyline] {
        guard line.count >= 2 else { return [] }
        if let bounds = Box.bounds(of: line), box.contains(Point(bounds.minLon, bounds.minLat)),
           box.contains(Point(bounds.maxLon, bounds.maxLat)) {
            return [line]
        }
        var result: [Polyline] = []
        var current: Polyline = []
        for i in 1..<line.count {
            let a = line[i - 1], b = line[i]
            guard let (t0, t1) = clipSegment(a, b, box) else {
                if current.count >= 2 { result.append(current) }
                current = []
                continue
            }
            let p0 = t0 == 0 ? a : a + (b - a) * t0
            let p1 = t1 == 1 ? b : a + (b - a) * t1
            if t0 > 0 || current.isEmpty {
                if current.count >= 2 { result.append(current) }
                current = [p0]
            }
            current.append(p1)
            if t1 < 1 {
                if current.count >= 2 { result.append(current) }
                current = []
            }
        }
        if current.count >= 2 { result.append(current) }
        return result
    }

    /// Liang–Barsky: the parameter range of segment a→b inside `box`, or nil if it misses the box.
    static func clipSegment(_ a: Point, _ b: Point, _ box: Box) -> (Double, Double)? {
        var t0 = 0.0, t1 = 1.0
        let d = b - a
        let checks: [(Double, Double)] = [
            (-d.x, a.x - box.minLon), (d.x, box.maxLon - a.x),
            (-d.y, a.y - box.minLat), (d.y, box.maxLat - a.y),
        ]
        for (p, q) in checks {
            if p == 0 {
                if q < 0 { return nil }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        return t0 <= t1 ? (t0, t1) : nil
    }

    /// Douglas–Peucker with a tolerance in metres. Distances are measured in a local equirectangular frame at
    /// the latitude of each candidate segment, which is exact enough at the scale where the tolerance matters.
    static func simplify(_ line: Polyline, tolerance: Double) -> Polyline {
        guard line.count > 2, tolerance > 0 else { return line }
        var keep = [Bool](repeating: false, count: line.count)
        keep[0] = true
        keep[line.count - 1] = true
        var stack: [(Int, Int)] = [(0, line.count - 1)]
        let metresPerDegree = earthRadius * .pi / 180
        while let (first, last) = stack.popLast() {
            guard last > first + 1 else { continue }
            let a = line[first], b = line[last]
            let scaleX = cos((a.y + b.y) * 0.5 * .pi / 180) * metresPerDegree
            let ax = a.x * scaleX, ay = a.y * metresPerDegree
            let dx = b.x * scaleX - ax, dy = b.y * metresPerDegree - ay
            let lengthSquared = dx * dx + dy * dy
            var worst = -1.0
            var worstIndex = first
            for i in (first + 1)..<last {
                let px = line[i].x * scaleX - ax, py = line[i].y * metresPerDegree - ay
                let distanceSquared: Double
                if lengthSquared == 0 {
                    distanceSquared = px * px + py * py
                } else {
                    let t = max(0, min(1, (px * dx + py * dy) / lengthSquared))
                    let ex = px - t * dx, ey = py - t * dy
                    distanceSquared = ex * ex + ey * ey
                }
                if distanceSquared > worst {
                    worst = distanceSquared
                    worstIndex = i
                }
            }
            if worst > tolerance * tolerance {
                keep[worstIndex] = true
                stack.append((first, worstIndex))
                stack.append((worstIndex, last))
            }
        }
        var result: Polyline = []
        result.reserveCapacity(line.count / 2)
        for i in line.indices where keep[i] { result.append(line[i]) }
        return result
    }

    /// Ground length of a segment in metres (equirectangular, fine for short segments).
    static func segmentLength(_ a: Point, _ b: Point) -> Double {
        let metresPerDegree = earthRadius * .pi / 180
        let dx = (b.x - a.x) * cos((a.y + b.y) * 0.5 * .pi / 180) * metresPerDegree
        let dy = (b.y - a.y) * metresPerDegree
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Removes consecutive duplicate points.
    static func deduplicated(_ line: Polyline) -> Polyline {
        var result: Polyline = []
        result.reserveCapacity(line.count)
        for p in line where result.last != p { result.append(p) }
        return result
    }

    /// True if every point lies within `metres` of the first one (a speck that would draw as a dot).
    static func isSpeck(_ line: Polyline, metres: Double) -> Bool {
        guard let first = line.first else { return true }
        return line.allSatisfy { segmentLength(first, $0) <= metres }
    }

    /// Area enclosed by a ring in square metres (equirectangular at the ring's mean latitude; the ring may be open,
    /// it is closed implicitly). Positive for counter-clockwise rings.
    static func signedArea(_ ring: Polyline) -> Double {
        guard ring.count >= 3 else { return 0 }
        var meanLat = 0.0
        for p in ring { meanLat += p.y }
        meanLat /= Double(ring.count)
        let origin = ring[0]
        var sum = 0.0
        var previous = Point(0, 0)
        for i in 1..<ring.count {
            let p = ring[i] - origin
            sum += previous.x * p.y - p.x * previous.y
            previous = p
        }
        let metresPerDegree = earthRadius * .pi / 180
        return 0.5 * sum * metresPerDegree * metresPerDegree * cos(meanLat * .pi / 180)
    }

    /// Even-odd point-in-ring test (the ring closed implicitly).
    static func contains(_ ring: Polyline, _ p: Point) -> Bool {
        guard ring.count >= 3 else { return false }
        var inside = false
        var j = ring.count - 1
        for i in ring.indices {
            let a = ring[i], b = ring[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Parameter t along a→b of the point where segment a–b meets segment c–d, or nil if they are parallel.
    static func intersection(_ a: Point, _ b: Point, _ c: Point, _ d: Point) -> Double? {
        let r = b - a, s = d - c
        let denominator = r.x * s.y - r.y * s.x
        guard denominator != 0 else { return nil }
        let t = ((c.x - a.x) * s.y - (c.y - a.y) * s.x) / denominator
        return max(0, min(1, t))
    }

    /// The point of segment a–b nearest to p (equirectangular at the segment's latitude).
    static func nearestPoint(on a: Point, _ b: Point, to p: Point) -> Point {
        let scaleX = cos((a.y + b.y) * 0.5 * .pi / 180)
        let dx = (b.x - a.x) * scaleX, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return a }
        let t = max(0, min(1, ((p.x - a.x) * scaleX * dx + (p.y - a.y) * dy) / lengthSquared))
        return t == 0 ? a : t == 1 ? b : a + (b - a) * t
    }

    /// Splits a polyline at the boundary of `box` into the pieces inside and the pieces outside. Crossing points are
    /// shared by the neighbouring inside and outside pieces and lie exactly on the box edge.
    static func split(_ line: Polyline, at box: Box) -> (inside: [Polyline], outside: [Polyline]) {
        guard line.count >= 2 else { return ([], []) }
        let grid = TileGrid(originLon: box.minLon, originLat: box.minLat,
                            tileWidth: box.maxLon - box.minLon, tileHeight: box.maxLat - box.minLat, columns: 1, rows: 1)
        var inside: [Polyline] = [], outside: [Polyline] = []
        var current: Polyline = []
        var currentInside = false
        grid.walk(line) { a, b, tile in
            let isInside = tile != nil
            if current.isEmpty || isInside != currentInside || current.last != a {
                if current.count >= 2 { if currentInside { inside.append(current) } else { outside.append(current) } }
                current = [a]
                currentInside = isInside
            }
            current.append(b)
        }
        if current.count >= 2 { if currentInside { inside.append(current) } else { outside.append(current) } }
        return (inside, outside)
    }
}

/// Square-ish lon/lat cells about `cellMeters` across (at 62° N), for bucketing segments near points of interest.
struct SegmentIndex {
    let cellLat: Double
    let cellLon: Double

    init(cellMeters: Double) {
        cellLat = cellMeters / (Geometry.earthRadius * .pi / 180)
        cellLon = cellLat / cos(62 * Double.pi / 180)
    }

    func cell(_ x: Int, _ y: Int) -> UInt64 { UInt64(UInt32(truncatingIfNeeded: y)) << 32 | UInt64(UInt32(truncatingIfNeeded: x)) }

    func cells(in box: Box) -> [UInt64] {
        let x0 = Int(((box.minLon + 360) / cellLon).rounded(.down)), x1 = Int(((box.maxLon + 360) / cellLon).rounded(.down))
        let y0 = Int(((box.minLat + 90) / cellLat).rounded(.down)), y1 = Int(((box.maxLat + 90) / cellLat).rounded(.down))
        var result: [UInt64] = []
        result.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1))
        for y in y0...y1 { for x in x0...x1 { result.append(cell(x, y)) } }
        return result
    }

    /// Cells of the box around `p` reaching `radius` metres in every direction.
    func cells(around p: Point, radius: Double) -> [UInt64] {
        let dLat = radius / (Geometry.earthRadius * .pi / 180), dLon = dLat / max(0.05, cos(p.y * .pi / 180))
        return cells(in: Box(minLon: p.x - dLon, minLat: p.y - dLat, maxLon: p.x + dLon, maxLat: p.y + dLat))
    }

    /// Cells of the segment's bounding box.
    func cells(from a: Point, to b: Point) -> [UInt64] {
        cells(in: Box(minLon: min(a.x, b.x), minLat: min(a.y, b.y), maxLon: max(a.x, b.x), maxLat: max(a.y, b.y)))
    }
}

/// A regular grid of lon/lat tiles; tile (x, y) covers [originLon + x·w, originLon + (x+1)·w] ×
/// [originLat + y·h, originLat + (y+1)·h].
struct TileGrid: Sendable {
    var originLon: Double, originLat: Double, tileWidth: Double, tileHeight: Double
    var columns: Int, rows: Int

    var bounds: Box {
        Box(minLon: originLon, minLat: originLat,
            maxLon: originLon + Double(columns) * tileWidth, maxLat: originLat + Double(rows) * tileHeight)
    }

    func tileBounds(x: Int, y: Int) -> Box {
        Box(minLon: originLon + Double(x) * tileWidth, minLat: originLat + Double(y) * tileHeight,
            maxLon: originLon + Double(x + 1) * tileWidth, maxLat: originLat + Double(y + 1) * tileHeight)
    }

    /// Walks a polyline, cutting every segment wherever it crosses a grid line, and reports each piece with the
    /// tile index (y × columns + x) it lies in, or nil outside the grid. Cut points are snapped exactly onto the
    /// grid line, so the two tiles sharing an edge get bit-identical end points (no gaps, no overlaps).
    /// Zero-length pieces are skipped.
    func walk(_ line: Polyline, _ body: (Point, Point, Int?) -> Void) {
        guard line.count >= 2 else { return }
        struct Cut { var t: Double; var p: Point; var end: Bool }
        var cuts: [Cut] = []
        for i in 1..<line.count {
            let a = line[i - 1], b = line[i]
            cuts.removeAll(keepingCapacity: true)
            let d = b - a
            if d.x != 0 {
                let lo = Swift.min(a.x, b.x), hi = Swift.max(a.x, b.x)
                var k = ((lo - originLon) / tileWidth).rounded(.down)
                while true {
                    let x = originLon + k * tileWidth
                    if x >= hi { break }
                    if x > lo {
                        let t = (x - a.x) / d.x
                        cuts.append(Cut(t: t, p: Point(x, a.y + d.y * t), end: false))
                    }
                    k += 1
                }
            }
            if d.y != 0 {
                let lo = Swift.min(a.y, b.y), hi = Swift.max(a.y, b.y)
                var k = ((lo - originLat) / tileHeight).rounded(.down)
                while true {
                    let y = originLat + k * tileHeight
                    if y >= hi { break }
                    if y > lo {
                        let t = (y - a.y) / d.y
                        cuts.append(Cut(t: t, p: Point(a.x + d.x * t, y), end: false))
                    }
                    k += 1
                }
            }
            if cuts.count > 1 { cuts.sort { $0.t < $1.t } }
            // A cut through a grid corner shows up once per axis: merge into one point snapped on both lines.
            var merged: [Cut] = [Cut(t: 0, p: a, end: true)]
            for cut in cuts {
                guard let last = merged.last else { continue }
                if cut.t - last.t < 1e-12 {
                    if !last.end {
                        let x = cut.p.x == last.p.x ? cut.p.x : (isGridLon(cut.p.x) ? cut.p.x : last.p.x)
                        let y = cut.p.y == last.p.y ? cut.p.y : (isGridLat(cut.p.y) ? cut.p.y : last.p.y)
                        merged[merged.count - 1].p = Point(x, y)
                    }
                } else {
                    merged.append(cut)
                }
            }
            if let last = merged.last, 1 - last.t < 1e-12, !last.end { merged.removeLast() }
            merged.append(Cut(t: 1, p: b, end: true))
            for k in 1..<merged.count {
                let p = merged[k - 1].p, q = merged[k].p
                guard p != q else { continue }
                body(p, q, tile(containing: (p + q) * 0.5))
            }
        }
    }

    private func isGridLon(_ x: Double) -> Bool {
        originLon + ((x - originLon) / tileWidth).rounded() * tileWidth == x
    }

    private func isGridLat(_ y: Double) -> Bool {
        originLat + ((y - originLat) / tileHeight).rounded() * tileHeight == y
    }

    /// Index of the tile containing `p`, nil outside the grid.
    func tile(containing p: Point) -> Int? {
        let fx = ((p.x - originLon) / tileWidth).rounded(.down), fy = ((p.y - originLat) / tileHeight).rounded(.down)
        guard fx >= 0, fy >= 0, fx < Double(columns), fy < Double(rows) else { return nil }
        return Int(fy) * columns + Int(fx)
    }
}
