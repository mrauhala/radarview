import Dispatch
import Foundation

/// Douglas–Peucker or Visvalingam–Whyatt over many lines at once, followed by a topology repair: wherever two
/// simplified segments cross (in the same line or in different lines) and the crossing is not in the source data,
/// the farthest dropped vertex of each crossing segment is put back, and the check repeats until nothing fixable is
/// left. Simplified shorelines therefore do not self-intersect and neighbouring islands and lakes do not cut into
/// each other.
enum TopologySimplifier {
    struct Result {
        /// Per line, the indices of the vertices kept, ascending.
        var kept: [[Int32]]
        var iterations: Int
        var repairedSegments: Int
        /// Crossings left that exist in the source data itself (both segments are original segments).
        var sourceCrossings: Int
    }

    enum Method: Sendable {
        /// Keeps every vertex farther than this many metres from the simplified line: preserves extremes (spikes).
        case douglasPeucker(toleranceMeters: Double)
        /// Drops the vertex spanning the smallest triangle with its neighbours until every remaining triangle spans
        /// at least this many m²: preserves areas and overall shape, drops narrow spikes first.
        case visvalingamWhyatt(areaSquareMeters: Double)

        /// A length comparable to a Douglas–Peucker tolerance, for sizing search cells.
        var scaleMeters: Double {
            switch self {
            case .douglasPeucker(let tolerance): tolerance
            case .visvalingamWhyatt(let area): area.squareRoot()
            }
        }
    }

    /// `tolerances[i]` is line i's Douglas–Peucker tolerance in metres.
    static func simplify(_ lines: [Polyline], tolerances: [Double], maxIterations: Int = 25) -> Result {
        simplify(lines, methods: tolerances.map { .douglasPeucker(toleranceMeters: $0) }, maxIterations: maxIterations)
    }

    /// `methods[i]` simplifies line i. `maxIterations: 0` skips the topology repair.
    static func simplify(_ lines: [Polyline], methods: [Method], maxIterations: Int = 25) -> Result {
        precondition(methods.count == lines.count)
        var kept = [[Int32]](repeating: [], count: lines.count)
        kept.withUnsafeMutableBufferPointer { output in
            let out = SendableBuffer(output)
            let chunk = 256
            DispatchQueue.concurrentPerform(iterations: (lines.count + chunk - 1) / chunk) { c in
                for i in (c * chunk)..<min(lines.count, (c + 1) * chunk) {
                    switch methods[i] {
                    case .douglasPeucker(let tolerance):
                        out.base[i] = douglasPeucker(lines[i], tolerance: tolerance)
                    case .visvalingamWhyatt(let area):
                        out.base[i] = visvalingamWhyatt(lines[i], area: area)
                    }
                }
            }
        }

        // Cells about four (smallest) tolerances wide: most simplified segments touch one or two cells.
        let cellLat = max(methods.map(\.scaleMeters).min() ?? 5, 5) * 4 / (Geometry.earthRadius * .pi / 180)
        let cellLon = cellLat / cos(62 * Double.pi / 180)
        var fresh: [[Bool]] = kept.map { [Bool](repeating: true, count: max(0, $0.count - 1)) }
        var repaired = 0
        var sourceCrossings = Set<SourcePair>()
        var iteration = 0
        while iteration < maxIterations {
            iteration += 1
            let crossings = findCrossings(lines: lines, kept: kept, fresh: fresh, cellLon: cellLon, cellLat: cellLat)
            sourceCrossings.formUnion(crossings.unfixable)
            if crossings.marked.isEmpty { break }
            // Refine every marked segment by its farthest dropped vertex.
            var byLine: [Int32: [Int32]] = [:]
            for segment in crossings.marked { byLine[segment.line, default: []].append(segment.k) }
            for line in fresh.indices { for k in fresh[line].indices { fresh[line][k] = false } }
            for (line, ks) in byLine.sorted(by: { $0.key < $1.key }) {
                let l = Int(line)
                let marked = Set(ks)
                var newKept: [Int32] = []
                var newFresh: [Bool] = []
                newKept.reserveCapacity(kept[l].count + marked.count)
                for k in 0..<(kept[l].count - 1) {
                    let i = Int(kept[l][k]), j = Int(kept[l][k + 1])
                    newKept.append(Int32(i))
                    if marked.contains(Int32(k)), j - i > 1 {
                        newKept.append(Int32(farthest(lines[l], i, j)))
                        newFresh.append(contentsOf: [true, true])
                        repaired += 1
                    } else {
                        newFresh.append(false)
                    }
                }
                newKept.append(kept[l][kept[l].count - 1])
                kept[l] = newKept
                fresh[l] = newFresh
            }
        }
        return Result(kept: kept, iterations: iteration, repairedSegments: repaired, sourceCrossings: sourceCrossings.count)
    }

    // MARK: Douglas–Peucker

    /// Kept indices for one line. Closed rings (first == last) are split at the vertex farthest from the start
    /// and always keep at least three distinct vertices, so a small island never collapses into a sliver.
    static func douglasPeucker(_ line: Polyline, tolerance: Double) -> [Int32] {
        let n = line.count
        guard n > 2 else { return (0..<n).map(Int32.init) }
        var keep = [Bool](repeating: false, count: n)
        keep[0] = true
        keep[n - 1] = true
        var stack: [(Int, Int)] = []
        if line[0] == line[n - 1], n >= 4 {
            var far = 1, best = -1.0
            for i in 1..<(n - 1) {
                let d = Geometry.segmentLength(line[0], line[i])
                if d > best { best = d; far = i }
            }
            keep[far] = true
            // The vertex farthest from the chord on either side makes the ring at least a triangle.
            let a = farthest(line, 0, far), b = farthest(line, far, n - 1)
            if a > 0, b > 0 {
                let da = distance(line[a], line[0], line[far]), db = distance(line[b], line[far], line[n - 1])
                keep[da >= db ? a : b] = true
            } else if a > 0 {
                keep[a] = true
            } else if b > 0 {
                keep[b] = true
            }
            stack = [(0, far), (far, n - 1)]
        } else {
            stack = [(0, n - 1)]
        }
        let toleranceSquared = tolerance * tolerance
        while let (first, last) = stack.popLast() {
            guard last > first + 1 else { continue }
            var worst = -1.0, worstIndex = first
            let frame = Frame(line[first], line[last])
            for i in (first + 1)..<last {
                let d = frame.distanceSquared(line[i])
                if d > worst { worst = d; worstIndex = i }
            }
            if worst > toleranceSquared {
                keep[worstIndex] = true
                stack.append((first, worstIndex))
                stack.append((worstIndex, last))
            } else {
                // Forced vertices (closed rings) inside this span still split it.
                if let forced = (first + 1..<last).first(where: { keep[$0] }) {
                    stack.append((first, forced))
                    stack.append((forced, last))
                }
            }
        }
        var result: [Int32] = []
        result.reserveCapacity(n / 4 + 2)
        for i in 0..<n where keep[i] { result.append(Int32(i)) }
        return result
    }

    // MARK: Visvalingam–Whyatt

    /// Area in m² of the triangle a–b–c (equirectangular at b's latitude).
    @inline(__always)
    static func triangleArea(_ a: Point, _ b: Point, _ c: Point) -> Double {
        let cross = (a.x - b.x) * (c.y - b.y) - (a.y - b.y) * (c.x - b.x)
        return abs(cross) * 0.5 * Frame.metresPerDegree * Frame.metresPerDegree * cos(b.y * .pi / 180)
    }

    /// Min-heap entry: a vertex's current triangle area; stale when `stamp` no longer matches the vertex's.
    private struct HeapEntry {
        var area: Double
        var index: Int32
        var stamp: Int32
        @inline(__always) func precedes(_ other: HeapEntry) -> Bool {
            area < other.area || (area == other.area && index < other.index)
        }
    }

    private struct MinHeap {
        var items: [HeapEntry] = []
        mutating func push(_ e: HeapEntry) {
            items.append(e)
            var i = items.count - 1
            while i > 0 {
                let parent = (i - 1) / 2
                guard items[i].precedes(items[parent]) else { break }
                items.swapAt(i, parent)
                i = parent
            }
        }
        mutating func pop() -> HeapEntry? {
            guard let top = items.first else { return nil }
            let last = items.removeLast()
            if !items.isEmpty {
                items[0] = last
                var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var m = i
                    if l < items.count, items[l].precedes(items[m]) { m = l }
                    if r < items.count, items[r].precedes(items[m]) { m = r }
                    if m == i { break }
                    items.swapAt(i, m)
                    i = m
                }
            }
            return top
        }
    }

    /// Visvalingam–Whyatt elimination, kept flags. With `cyclic`, the line is a closed ring without its closing
    /// vertex and every vertex may go; otherwise the end points stay. Stops when every remaining triangle spans at
    /// least `area` m², or when only `minimum` vertices are left. Ties go to the lower index: deterministic.
    private static func eliminate(_ line: ArraySlice<Point>, area: Double, cyclic: Bool, minimum: Int) -> [Bool] {
        let n = line.count
        let base = line.startIndex
        var keep = [Bool](repeating: true, count: n)
        guard n > (cyclic ? minimum : 2) else { return keep }
        var prev = [Int32](repeating: 0, count: n), next = [Int32](repeating: 0, count: n)
        var stamp = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            prev[i] = Int32(cyclic ? (i + n - 1) % n : i - 1)
            next[i] = Int32(cyclic ? (i + 1) % n : i + 1)
        }
        func current(_ i: Int) -> Double {
            triangleArea(line[base + Int(prev[i])], line[base + i], line[base + Int(next[i])])
        }
        var heap = MinHeap()
        heap.items.reserveCapacity(n * 2)
        for i in (cyclic ? 0 : 1)..<(cyclic ? n : n - 1) {
            heap.push(HeapEntry(area: current(i), index: Int32(i), stamp: 0))
        }
        var remaining = n
        while remaining > minimum, let top = heap.pop() {
            let i = Int(top.index)
            guard keep[i], top.stamp == stamp[i] else { continue }
            if top.area >= area { break }
            keep[i] = false
            remaining -= 1
            let p = Int(prev[i]), q = Int(next[i])
            next[p] = Int32(q)
            prev[q] = Int32(p)
            for j in [p, q] where cyclic || (j != 0 && j != n - 1) {
                stamp[j] &+= 1
                heap.push(HeapEntry(area: current(j), index: Int32(j), stamp: stamp[j]))
            }
        }
        return keep
    }

    /// Kept indices for one line. A closed ring (first == last) is simplified with its first vertex fixed: rotate it
    /// with `rotatedForVisvalingamWhyatt` first so that vertex is one the ring keeps anyway. Rings keep at least
    /// three distinct vertices.
    static func visvalingamWhyatt(_ line: Polyline, area: Double) -> [Int32] {
        let n = line.count
        guard n > 2 else { return (0..<n).map(Int32.init) }
        let closed = n >= 4 && line[0] == line[n - 1]
        let keep = eliminate(line[...], area: area, cyclic: false, minimum: closed ? 4 : 2)
        var result: [Int32] = []
        result.reserveCapacity(n / 4 + 2)
        for i in 0..<n where keep[i] { result.append(Int32(i)) }
        return result
    }

    /// A closed ring restarted at the vertex that cyclic Visvalingam–Whyatt with this area keeps longest, so that
    /// fixing the first vertex (as `visvalingamWhyatt` does) changes nothing. Other lines are returned unchanged.
    static func rotatedForVisvalingamWhyatt(_ ring: Polyline, area: Double) -> Polyline {
        let n = ring.count
        guard n >= 5, ring[0] == ring[n - 1] else { return ring }
        let keep = eliminate(ring[..<(n - 1)], area: area, cyclic: true, minimum: 3)
        // Among the survivors, the one spanning the largest triangle with its surviving neighbours.
        let survivors = (0..<(n - 1)).filter { keep[$0] }
        guard survivors.count >= 3 else { return ring }
        var best = survivors[0], bestArea = -1.0
        for (k, i) in survivors.enumerated() {
            let a = survivors[(k + survivors.count - 1) % survivors.count], c = survivors[(k + 1) % survivors.count]
            let t = triangleArea(ring[a], ring[i], ring[c])
            if t > bestArea { bestArea = t; best = i }
        }
        guard best > 0 else { return ring }
        return Array(ring[best..<(n - 1)]) + Array(ring[0...best])
    }

    /// Local equirectangular frame of a chord, for point-to-segment distances in metres.
    struct Frame {
        let ax: Double, ay: Double, dx: Double, dy: Double, scaleX: Double, lengthSquared: Double
        static let metresPerDegree = Geometry.earthRadius * .pi / 180

        init(_ a: Point, _ b: Point) {
            scaleX = cos((a.y + b.y) * 0.5 * .pi / 180) * Frame.metresPerDegree
            ax = a.x * scaleX
            ay = a.y * Frame.metresPerDegree
            dx = b.x * scaleX - ax
            dy = b.y * Frame.metresPerDegree - ay
            lengthSquared = dx * dx + dy * dy
        }

        func distanceSquared(_ p: Point) -> Double {
            let px = p.x * scaleX - ax, py = p.y * Frame.metresPerDegree - ay
            guard lengthSquared > 0 else { return px * px + py * py }
            let t = max(0, min(1, (px * dx + py * dy) / lengthSquared))
            let ex = px - t * dx, ey = py - t * dy
            return ex * ex + ey * ey
        }
    }

    static func distance(_ p: Point, _ a: Point, _ b: Point) -> Double {
        Frame(a, b).distanceSquared(p).squareRoot()
    }

    /// Index of the vertex strictly between i and j farthest from the chord i–j, or -1 if there is none.
    static func farthest(_ line: Polyline, _ i: Int, _ j: Int) -> Int {
        guard j > i + 1 else { return -1 }
        let frame = Frame(line[i], line[j])
        var best = -1.0, index = i + 1
        for k in (i + 1)..<j {
            let d = frame.distanceSquared(line[k])
            if d > best { best = d; index = k }
        }
        return index
    }

    // MARK: Crossing search

    struct Segment: Hashable { var line: Int32; var k: Int32 }
    /// Two crossing source segments, each identified by (line, index of its first vertex in the source line).
    struct SourcePair: Hashable { var a: Segment; var b: Segment }

    private struct CellEntry { var cell: UInt64; var segment: Int32 }

    /// Proper crossings between simplified segments (touching at end points does not count). Only pairs with at
    /// least one fresh segment are tested; older pairs were tested in an earlier round.
    private static func findCrossings(lines: [Polyline], kept: [[Int32]], fresh: [[Bool]],
                                      cellLon: Double, cellLat: Double) -> (marked: Set<Segment>, unfixable: Set<SourcePair>) {
        // Every segment with the cells it passes through, walked in half-cell steps (a long straight segment
        // touches a thin band of cells, not its whole bounding box).
        var segLine: [Int32] = [], segK: [Int32] = [], segFresh: [Bool] = []
        var segCells: [UInt64] = [], segCellStart: [Int] = [0]
        var local: [UInt64] = []
        for (l, indices) in kept.enumerated() where indices.count >= 2 {
            let line = lines[l]
            for k in 0..<(indices.count - 1) {
                let a = line[Int(indices[k])], b = line[Int(indices[k + 1])]
                segLine.append(Int32(l)); segK.append(Int32(k)); segFresh.append(fresh[l][k])
                let ua = (a.x + 360) / cellLon, va = (a.y + 90) / cellLat
                let ub = (b.x + 360) / cellLon, vb = (b.y + 90) / cellLat
                let steps = max(1, Int((max(abs(ub - ua), abs(vb - va)) * 2).rounded(.up)))
                local.removeAll(keepingCapacity: true)
                for step in 0..<steps {
                    let t0 = Double(step) / Double(steps), t1 = Double(step + 1) / Double(steps)
                    let u0 = ua + (ub - ua) * t0, u1 = ua + (ub - ua) * t1
                    let v0 = va + (vb - va) * t0, v1 = va + (vb - va) * t1
                    for y in Int(min(v0, v1))...Int(max(v0, v1)) {
                        for x in Int(min(u0, u1))...Int(max(u0, u1)) { local.append(UInt64(y) << 32 | UInt64(x)) }
                    }
                }
                if local.count > 1 { local.sort() }
                var previous: UInt64?
                for cell in local where cell != previous { segCells.append(cell); previous = cell }
                segCellStart.append(segCells.count)
            }
        }
        // After the first round only cells touched by a fresh segment can hold an untested pair.
        let anyStale = segFresh.contains(false)
        var freshCells = Set<UInt64>()
        if anyStale {
            for s in segFresh.indices where segFresh[s] {
                for c in segCellStart[s]..<segCellStart[s + 1] { freshCells.insert(segCells[c]) }
            }
        }
        var entries: [CellEntry] = []
        entries.reserveCapacity(anyStale ? freshCells.count * 4 : segCells.count)
        for s in segFresh.indices {
            for c in segCellStart[s]..<segCellStart[s + 1] where !anyStale || segFresh[s] || freshCells.contains(segCells[c]) {
                entries.append(CellEntry(cell: segCells[c], segment: Int32(s)))
            }
        }
        entries.sort { ($0.cell, $0.segment) < ($1.cell, $1.segment) }

        // Group boundaries, then test groups in parallel chunks.
        var groupStarts: [Int] = []
        var i = 0
        while i < entries.count {
            groupStarts.append(i)
            var j = i + 1
            while j < entries.count, entries[j].cell == entries[i].cell { j += 1 }
            i = j
        }
        groupStarts.append(entries.count)
        let groupCount = groupStarts.count - 1
        let starts = groupStarts, lineOf = segLine, kOf = segK
        let chunks = max(1, min(256, groupCount / 64))
        var results = [(marked: [Segment], unfixable: [SourcePair])](repeating: ([], []), count: chunks)
        results.withUnsafeMutableBufferPointer { output in
            let out = SendableBuffer(output)
            entries.withUnsafeBufferPointer { entryBuffer in
                let entriesRef = SendableConstBuffer(entryBuffer)
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    var marked: [Segment] = [], unfixable: [SourcePair] = []
                    let g0 = groupCount * c / chunks, g1 = groupCount * (c + 1) / chunks
                    for g in g0..<g1 {
                        let lo = starts[g], hi = starts[g + 1]
                        guard hi - lo >= 2 else { continue }
                        for p in lo..<(hi - 1) {
                            let s = Int(entriesRef.base[p].segment)
                            let sl = Int(lineOf[s]), sk = Int(kOf[s])
                            let sFresh = fresh[sl][sk]
                            let a = lines[sl][Int(kept[sl][sk])], b = lines[sl][Int(kept[sl][sk + 1])]
                            for q in (p + 1)..<hi {
                                let t = Int(entriesRef.base[q].segment)
                                let tl = Int(lineOf[t]), tk = Int(kOf[t])
                                guard sFresh || fresh[tl][tk] else { continue }
                                let c = lines[tl][Int(kept[tl][tk])], d = lines[tl][Int(kept[tl][tk + 1])]
                                guard properlyCross(a, b, c, d) else { continue }
                                let sRefinable = kept[sl][sk + 1] - kept[sl][sk] > 1
                                let tRefinable = kept[tl][tk + 1] - kept[tl][tk] > 1
                                if sRefinable { marked.append(Segment(line: Int32(sl), k: Int32(sk))) }
                                if tRefinable { marked.append(Segment(line: Int32(tl), k: Int32(tk))) }
                                if !sRefinable && !tRefinable {
                                    // Both are original segments: identify them by their first source vertex.
                                    unfixable.append(SourcePair(a: Segment(line: Int32(sl), k: kept[sl][sk]),
                                                                b: Segment(line: Int32(tl), k: kept[tl][tk])))
                                }
                            }
                        }
                    }
                    out.base[c] = (marked, unfixable)
                }
            }
        }
        var marked = Set<Segment>()
        var unfixable = Set<SourcePair>()
        for result in results {
            marked.formUnion(result.marked)
            unfixable.formUnion(result.unfixable)
        }
        return (marked, unfixable)
    }

    /// True if segments ab and cd cross at a point interior to both.
    static func properlyCross(_ a: Point, _ b: Point, _ c: Point, _ d: Point) -> Bool {
        guard max(a.x, b.x) >= min(c.x, d.x), max(c.x, d.x) >= min(a.x, b.x),
              max(a.y, b.y) >= min(c.y, d.y), max(c.y, d.y) >= min(a.y, b.y) else { return false }
        func orient(_ p: Point, _ q: Point, _ r: Point) -> Double {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        let o1 = orient(a, b, c), o2 = orient(a, b, d), o3 = orient(c, d, a), o4 = orient(c, d, b)
        return ((o1 > 0 && o2 < 0) || (o1 < 0 && o2 > 0)) && ((o3 > 0 && o4 < 0) || (o3 < 0 && o4 > 0))
    }
}

/// Lets concurrent workers write disjoint slots of one buffer.
struct SendableBuffer<Element>: @unchecked Sendable {
    let base: UnsafeMutableBufferPointer<Element>
    init(_ base: UnsafeMutableBufferPointer<Element>) { self.base = base }
}

struct SendableConstBuffer<Element>: @unchecked Sendable {
    let base: UnsafeBufferPointer<Element>
    init(_ base: UnsafeBufferPointer<Element>) { self.base = base }
}
