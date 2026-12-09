import Foundation
import Metal
import simd

/// Kinds of basemap lines (same raw values as RadarData's `BasemapLayer.Kind`).
public enum BasemapLineKind: String, Sendable, Hashable, CaseIterable {
    case coastline, border, lake, river, regionBorder

    /// Drawing order: minor lines first.
    static let drawOrder: [BasemapLineKind] = [.river, .regionBorder, .lake, .coastline, .border]
}

/// A run of a layer's strips with a bounding cap (RadarData's `BasemapChunk`, one 4° × 4° cell of the coarse file):
/// the unit the renderer culls by.
public struct BasemapPolylineChunk: Sendable, Hashable {
    /// Indices into the layer's `strips`.
    public var strips: Range<Int>
    /// Unit-sphere centre (`Sphere.unitVector` convention) and angular radius (radians) of a cap holding every vertex.
    public var capCentre: SIMD3<Double>
    public var capRadius: Double

    public init(strips: Range<Int>, capCentre: SIMD3<Double>, capRadius: Double) {
        self.strips = strips
        self.capCentre = capCentre
        self.capRadius = capRadius
    }
}

/// Polylines of one kind, vertices as (longitude, latitude) degrees, `strips` index runs of connected vertices.
public struct BasemapPolylines: Sendable {
    public var kind: BasemapLineKind
    public var vertices: [SIMD2<Float>]
    public var strips: [Range<Int>]
    /// The strips inside the detail coverage (RadarData makes them a suffix): left out while a detail level is drawn.
    /// A chunk counts as inside when it overlaps them (RadarData's chunks never straddle the boundary).
    public var detailCoveredStrips: Range<Int>
    /// Spatial chunks covering `strips` in order, without gaps; empty when none were given (or they did not cover the
    /// strips): `cullingChunks` then makes one per part (outside / inside the detail coverage) when the basemap is built.
    public var chunks: [BasemapPolylineChunk]

    public init(kind: BasemapLineKind, vertices: [SIMD2<Float>], strips: [Range<Int>], detailCoveredStrips: Range<Int>? = nil,
                chunks: [BasemapPolylineChunk] = []) {
        self.kind = kind
        self.vertices = vertices
        self.strips = strips
        let covered = detailCoveredStrips ?? strips.endIndex..<strips.endIndex
        self.detailCoveredStrips = covered
        let valid = !chunks.isEmpty && chunks.first?.strips.lowerBound == 0 && chunks.last?.strips.upperBound == strips.count
            && zip(chunks, chunks.dropFirst()).allSatisfy { $0.strips.upperBound == $1.strips.lowerBound }
        self.chunks = valid ? chunks : []
    }

    /// `chunks`, or without them one chunk per part (before, inside and after the detail coverage) with computed
    /// bounds. Detail tiles never need them (their cache culls by tile), so they are not made at init.
    var cullingChunks: [BasemapPolylineChunk] {
        if !chunks.isEmpty { return chunks }
        let covered = detailCoveredStrips.clamped(to: strips.indices)
        return Self.boundsChunks(vertices: vertices, strips: strips,
                                 parts: [0..<covered.lowerBound, covered, covered.upperBound..<strips.count])
    }

    /// One chunk per non-empty part of the strips, its cap from the vertices.
    static func boundsChunks(vertices: [SIMD2<Float>], strips: [Range<Int>], parts: [Range<Int>]) -> [BasemapPolylineChunk] {
        parts.compactMap { part in
            let part = part.clamped(to: strips.indices)
            guard !part.isEmpty else { return nil }
            var sum = SIMD3<Double>.zero
            var points: [SIMD3<Double>] = []
            for s in strips[part] {
                for i in max(0, s.lowerBound)..<min(vertices.count, max(s.lowerBound, s.upperBound)) {
                    let v = Sphere.unitVector(GeoPoint(latitude: Double(vertices[i].y), longitude: Double(vertices[i].x)))
                    points.append(v)
                    sum += v
                }
            }
            guard !points.isEmpty else { return BasemapPolylineChunk(strips: part, capCentre: SIMD3(0, 0, 1), capRadius: 0) }
            let length = simd_length(sum)
            guard length > 1e-9 else { return BasemapPolylineChunk(strips: part, capCentre: SIMD3(0, 0, 1), capRadius: .pi) }
            let centre = sum / length
            let radius = points.map { acos(max(-1, min(1, simd_dot($0, centre)))) }.max() ?? 0
            return BasemapPolylineChunk(strips: part, capCentre: centre, capRadius: min(.pi, radius + 1e-6))
        }
    }
}

/// A place name. Lower rank = more important (shown at smaller scales).
public struct BasemapLabel: Sendable {
    public var name: String
    public var longitude: Float
    public var latitude: Float
    public var rank: Int
    /// A lake, sea area or river rather than a populated place: drawn in the water colour, centred on its point,
    /// without a dot.
    public var isWater: Bool

    public init(name: String, longitude: Float, latitude: Float, rank: Int, isWater: Bool = false) {
        self.name = name
        self.longitude = longitude
        self.latitude = latitude
        self.rank = rank
        self.isWater = isWater
    }
}

/// Place names prepared for `Renderer.setBasemapLabels` (sorted, indexed by 4° cell, their characters collected):
/// make them off the main thread.
public struct PreparedBasemapLabels: Sendable {
    let labels: [BasemapLabel]
    let index: BasemapPlaceIndex
    public init(_ labels: [BasemapLabel]) {
        self.labels = labels
        index = BasemapPlaceIndex(labels: labels)
    }
    /// The places kept (named, at a finite position).
    public var count: Int { index.places.count }
}

/// Basemap geometry resident on the GPU, culled per view by chunk, plus the place labels indexed by 4° cell and laid
/// out when first drawn.
final class BasemapResources {
    /// A chunk's vertices in the GPU buffer.
    struct Chunk {
        var first: Int
        var count: Int
        var capCentre: SIMD3<Double>
        var capRadius: Double
        /// Inside the detail coverage: not drawn while a detail level replaces this kind.
        var covered: Bool
    }

    struct Batch {
        var kind: BasemapLineKind
        var firstVertex: Int
        var segmentCount: Int
        /// Segments of the strips outside the detail coverage (a prefix): what is drawn under a detail level.
        var outsideSegmentCount: Int
        /// In buffer order (ascending `first`, without overlap).
        var chunks: [Chunk]
    }

    typealias Place = BasemapPlaceIndex.Place

    let vertexBuffer: MTLBuffer?
    let batches: [Batch]
    let placeIndex: BasemapPlaceIndex
    /// Sorted by rank, most important first.
    var places: [Place] { placeIndex.places }
    static let cellSize = BasemapPlaceIndex.cellSize
    /// Laid-out names, made when a place is first drawn (150 000 places: laying them all out at load cost time
    /// for names never shown).
    private var runs: [TextRun?]
    private let atlas: GlyphAtlas

    /// The geometry of `other` (its GPU buffer, shared) with other places.
    init(geometryOf other: BasemapResources, placeIndex: BasemapPlaceIndex, atlas: GlyphAtlas) {
        vertexBuffer = other.vertexBuffer
        batches = other.batches
        self.placeIndex = placeIndex
        runs = Array(repeating: nil, count: placeIndex.places.count)
        self.atlas = atlas
    }

    init(device: MTLDevice, polylines: [BasemapPolylines], placeIndex: BasemapPlaceIndex, atlas: GlyphAtlas) throws {
        // Plan: where each chunk's vertices go (strips shorter than two vertices left out), per kind in drawing order,
        // every layer's chunks outside the detail coverage first, then those inside it (chunks never straddle it).
        struct Job { var layer: Int; var strips: Range<Int>; var first: Int }
        let layerChunks = polylines.map(\.cullingChunks)
        var jobs: [Job] = []
        var batches: [Batch] = []
        var total = 0
        for kind in BasemapLineKind.drawOrder {
            let first = total
            var chunks: [Chunk] = []
            var outside = first
            for covered in [false, true] {
                for (l, layer) in polylines.enumerated() where layer.kind == kind {
                    let coverage = layer.detailCoveredStrips.clamped(to: layer.strips.indices)
                    for chunk in layerChunks[l] where (!coverage.isEmpty && coverage.overlaps(chunk.strips)) == covered {
                        let strips = chunk.strips.clamped(to: layer.strips.indices)
                        var count = 0
                        for strip in layer.strips[strips] {
                            let n = min(layer.vertices.count, strip.upperBound) - max(0, strip.lowerBound)
                            if n >= 2 { count += n }
                        }
                        guard count >= 2 else { continue }
                        jobs.append(Job(layer: l, strips: strips, first: total))
                        chunks.append(Chunk(first: total, count: count, capCentre: chunk.capCentre, capRadius: chunk.capRadius,
                                            covered: covered))
                        total += count
                    }
                }
                if !covered { outside = total }
            }
            if total - first >= 2 {
                batches.append(Batch(kind: kind, firstVertex: first, segmentCount: total - first - 1,
                                     outsideSegmentCount: max(0, outside - first - 1), chunks: chunks))
            }
        }
        if total == 0 {
            vertexBuffer = nil
        } else {
            // Written in place (shared storage), chunks in parallel: a million vertices is tens of milliseconds serially.
            guard let buffer = device.makeBuffer(length: total * MemoryLayout<GeoVertex>.stride, options: .storageModeShared)
            else { throw RenderError.resource("basemap vertex buffer") }
            buffer.label = "Basemap"
            nonisolated(unsafe) let out = buffer.contents().bindMemory(to: GeoVertex.self, capacity: total)
            let groups = 16
            DispatchQueue.concurrentPerform(iterations: groups) { g in
                for j in stride(from: g, to: jobs.count, by: groups) {
                    let job = jobs[j], layer = polylines[job.layer]
                    var k = job.first
                    for strip in layer.strips[job.strips] {
                        let lower = max(0, strip.lowerBound), upper = min(layer.vertices.count, strip.upperBound)
                        guard upper - lower >= 2 else { continue }
                        for i in lower..<upper {
                            let ll = layer.vertices[i]
                            let v = Sphere.unitVector(GeoPoint(latitude: Double(ll.y), longitude: Double(ll.x)))
                            out[k] = GeoVertex(unitVector: v, startsSegment: i < upper - 1)
                            k += 1
                        }
                    }
                }
            }
            vertexBuffer = buffer
        }
        self.batches = batches
        self.placeIndex = placeIndex
        runs = Array(repeating: nil, count: placeIndex.places.count)
        self.atlas = atlas
    }

    // MARK: Culling

    /// The vertex ranges of `batch` that may be seen from a view centred at `centre` (unit vector) whose corners lie
    /// `angle` (radians of arc) away: chunks whose cap meets the view's cap, contiguous chunks merged. Without
    /// `includingCovered`, chunks inside the detail coverage are left out (a detail level draws them).
    static func visibleRanges(_ batch: Batch, centre: SIMD3<Double>, angle: Double, includingCovered: Bool) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for chunk in batch.chunks where includingCovered || !chunk.covered {
            let reach = angle + chunk.capRadius
            guard reach >= .pi || simd_dot(centre, chunk.capCentre) >= cos(reach) else { continue }
            let range = chunk.first..<(chunk.first + chunk.count)
            if let last = ranges.last, last.upperBound == range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<range.upperBound
            } else {
                ranges.append(range)
            }
        }
        return ranges
    }

    // MARK: Places

    /// Indices of the places of rank ≤ `maxRank` that may lie within `angle` of `centre`, most important first.
    func candidatePlaces(centre: SIMD3<Double>, angle: Double, maxRank: Int) -> [Int] {
        placeIndex.candidatePlaces(centre: centre, angle: angle, maxRank: maxRank)
    }

    /// The laid-out name of place `i` (made on first use).
    func run(_ i: Int) -> TextRun {
        if let run = runs[i] { return run }
        let run = atlas.layout(places[i].name)
        runs[i] = run
        return run
    }

    /// How many names have been laid out (diagnostics, tests).
    var laidOutRunCount: Int { runs.reduce(0) { $0 + ($1 == nil ? 0 : 1) } }

    /// Characters needed to draw every label.
    static func characters(in labels: [BasemapLabel]) -> Set<Character> { BasemapPlaceIndex.characters(in: labels) }
}

/// The place names of a basemap, ready to draw: sorted by rank, indexed by 4° cell, with the characters they need.
/// Built in parallel chunks (150 000 places: a few milliseconds), off the main thread when the fine tier arrives.
struct BasemapPlaceIndex: Sendable {
    struct Place: Sendable {
        var unitVector: SIMD3<Double>
        var rank: Int
        var name: String
        var isWater: Bool
    }

    /// Sorted by rank, most important first.
    let places: [Place]
    /// Place indices (ascending, so in rank order) per 4° × 4° cell: those of cell `c` (`cellIndex`) are
    /// `cellPlaces[cellStarts[c]..<cellStarts[c + 1]]`.
    private let cellStarts: [Int32]
    private let cellPlaces: [Int32]
    /// Every character of the names.
    let characters: Set<Character>
    static let cellSize = 4.0
    static let cellRows = Int(180 / cellSize) + 1, cellColumns = Int(360 / cellSize)

    init(labels: [BasemapLabel]) {
        // By rank, keeping the given order within a rank (RadarData's: population, descending). RadarData's are
        // sorted already (the check saves the sort).
        var sorted = labels.filter { !$0.name.isEmpty && $0.latitude.isFinite && $0.longitude.isFinite }
        if !zip(sorted, sorted.dropFirst()).allSatisfy({ $0.rank <= $1.rank }) {
            sorted = sorted.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
        }
        let count = sorted.count
        var cellOf = [Int32](repeating: 0, count: count)
        places = cellOf.withUnsafeMutableBufferPointer { cellBuffer in
            sorted.withUnsafeBufferPointer { labelBuffer in
                [Place](unsafeUninitializedCapacity: count) { buffer, initialized in
                    nonisolated(unsafe) let labels = labelBuffer, cells = cellBuffer, out = buffer
                    let chunk = 8192
                    DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { c in
                        for i in (c * chunk)..<min(count, (c + 1) * chunk) {
                            let label = labels[i]
                            let point = GeoPoint(latitude: Double(label.latitude), longitude: Double(label.longitude))
                            out.baseAddress!.advanced(by: i).initialize(to: Place(unitVector: Sphere.unitVector(point), rank: label.rank,
                                                                                  name: label.name, isWater: label.isWater))
                            cells[i] = Int32(Self.cellIndex(latitude: point.latitude, longitude: point.longitude))
                        }
                    }
                    initialized = count
                }
            }
        }
        // Counting sort of the indices by cell (ascending within each).
        var starts = [Int32](repeating: 0, count: Self.cellRows * Self.cellColumns + 1)
        for c in cellOf { starts[Int(c) + 1] += 1 }
        for c in 1..<starts.count { starts[c] += starts[c - 1] }
        var next = starts
        var members = [Int32](repeating: 0, count: count)
        for (i, c) in cellOf.enumerated() {
            members[Int(next[Int(c)])] = Int32(i)
            next[Int(c)] += 1
        }
        cellStarts = starts
        cellPlaces = members
        characters = Self.characters(in: sorted)
    }

    /// The 4° cell of a point: row (from the south pole) × `cellColumns` + column (from 180° W).
    static func cellIndex(latitude: Double, longitude: Double) -> Int {
        let row = max(0, min(cellRows - 1, Int(((latitude + 90) / cellSize).rounded(.down))))
        var lon = longitude.truncatingRemainder(dividingBy: 360)
        if lon < -180 { lon += 360 } else if lon >= 180 { lon -= 360 }
        let column = max(0, min(cellColumns - 1, Int(((lon + 180) / cellSize).rounded(.down))))
        return row * cellColumns + column
    }

    /// Indices of the places of rank ≤ `maxRank` that may lie within `angle` of `centre`, most important first. Small
    /// views read only the 4° cells their cap touches; large ones scan the rank-sorted list until the rank is passed.
    func candidatePlaces(centre: SIMD3<Double>, angle: Double, maxRank: Int) -> [Int] {
        let minZ = cos(min(.pi, angle))
        let latitude = asin(max(-1, min(1, centre.z))) * 180 / .pi
        let longitude = atan2(centre.y, centre.x) * 180 / .pi
        let degrees = angle * 180 / .pi
        let poleward = abs(latitude) + degrees
        guard degrees < 30, poleward < 85 else {
            var out: [Int] = []
            for (i, p) in places.enumerated() {
                if p.rank > maxRank { break }
                if simd_dot(p.unitVector, centre) >= minZ { out.append(i) }
            }
            return out
        }
        let dLon = min(180, degrees / max(0.05, cos(poleward * .pi / 180)))
        let step = Self.cellSize
        var out: [Int] = []
        var visited = Set<Int>()
        var lat = ((latitude - degrees + 90) / step).rounded(.down) * step - 90
        while lat <= latitude + degrees {
            var lon = ((longitude - dLon + 180) / step).rounded(.down) * step - 180
            while lon <= longitude + dLon {
                let cell = Self.cellIndex(latitude: lat + step / 2, longitude: lon + step / 2)
                if visited.insert(cell).inserted {
                    for i in cellPlaces[Int(cellStarts[cell])..<Int(cellStarts[cell + 1])] {
                        let p = places[Int(i)]
                        if p.rank > maxRank { break }
                        if simd_dot(p.unitVector, centre) >= minZ { out.append(Int(i)) }
                    }
                }
                lon += step
            }
            lat += step
        }
        out.sort()
        return out
    }

    /// Characters needed to draw every label. Names of Latin letters only (U+0000…U+023F: no combining marks, so
    /// each scalar is a character; most of 150 000 names) are scanned as UTF-8 bytes, in parallel chunks; the others
    /// character by character.
    static func characters(in labels: [BasemapLabel]) -> Set<Character> {
        let limit = 0x240, chunk = 8192
        let chunks = (labels.count + chunk - 1) / chunk
        var seen = [[Bool]](repeating: [], count: chunks)
        var others = [Set<Character>](repeating: [], count: chunks)
        seen.withUnsafeMutableBufferPointer { seenOut in
            others.withUnsafeMutableBufferPointer { othersOut in
                nonisolated(unsafe) let seenOut = seenOut, othersOut = othersOut
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    var used = [Bool](repeating: false, count: limit)
                    var set = Set<Character>()
                    for i in (c * chunk)..<min(labels.count, (c + 1) * chunk) {
                        var name = labels[i].name
                        let latin = name.withUTF8 { bytes -> Bool in
                            // Valid UTF-8 (a String's): only ASCII, continuation bytes and leads of U+0080…U+023F.
                            guard bytes.allSatisfy({ $0 < 0xC0 || (0xC2...0xC8).contains($0) }) else { return false }
                            var k = 0
                            while k < bytes.count {
                                let b = bytes[k]
                                if b < 0x80 {
                                    used[Int(b)] = true
                                    k += 1
                                } else {
                                    used[(Int(b & 0x1F) << 6) | Int(bytes[k + 1] & 0x3F)] = true
                                    k += 2
                                }
                            }
                            return true
                        }
                        if !latin { set.formUnion(labels[i].name) }
                    }
                    seenOut[c] = used
                    othersOut[c] = set
                }
            }
        }
        var set = others.reduce(into: Set<Character>()) { $0.formUnion($1) }
        for scalar in 0..<limit where seen.contains(where: { !$0.isEmpty && $0[scalar] }) {
            set.insert(Character(Unicode.Scalar(UInt32(scalar))!))
        }
        return set
    }
}
