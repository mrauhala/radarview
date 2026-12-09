import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
@testable import RadarData

@Suite struct BasemapDetailTests {
    static let helsinki50km = (minLon: 24.49, minLat: 59.95, maxLon: 25.39, maxLat: 60.40)
    static let archipelagoSea = (minLon: 21.0, minLat: 59.8, maxLon: 22.5, maxLat: 60.5)

    // MARK: Format

    /// A one-level, 2×1-tile file written by hand from the documented layout. Version 3 adds the level extension
    /// table after the strip block.
    static func handWrittenFile(version: UInt32 = 2) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func f32(_ v: Float) { u32(v.bitPattern) }
        func pad() { while data.count % 8 != 0 { data.append(0) } }
        let attribution = Array("© test".utf8)
        // Header.
        data.append(contentsOf: Array("RVBD".utf8))
        u32(version); u32(1); u32(UInt32(attribution.count))
        u64(128)                                    // attribution offset
        f32(10); f32(60); f32(12); f32(61)          // coverage
        u64(0)                                      // file size, patched below
        u64(0); u64(0)                              // level extension offset (version 3, patched below), reserved
        // Level 0: 2×1 tiles of 1°×1°.
        f32(25); f32(80); f32(0.01); f32(0.1)
        f32(10); f32(60); f32(1); f32(1)
        u32(2); u32(1)
        u64(136)                                    // tile table
        u32(5); f32(40); u32(2); u32(1)             // vertices, lake tolerance, strips, encoding
        precondition(data.count == 128)
        data.append(contentsOf: attribution); pad()  // 128 + 6 → 136
        // Tile table: tile (0,0) at 168, tile (1,0) empty.
        u64(168); u32(5); u32(1)
        u64(0); u32(0); u32(0)
        // Tile (0,0): one coastline layer, two strips (3 + 2 vertices).
        precondition(data.count == 168)
        u32(0); u32(2); u32(5); u32(0); u64(200); u64(224)
        for (x, y) in [(0, 0), (32768, 0), (32768, 32768), (16384, 8192), (0, 32768)] as [(UInt32, UInt32)] {
            u32(x | y << 16)
        }
        pad()
        precondition(data.count == 224)
        u32(0); u32(3); u32(5); pad()
        if version >= 3 {
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { data.replaceSubrange(48..<56, with: $0) }
            u32(1); f32(15_000); f32(25_000)          // Visvalingam–Whyatt, coast and lake area thresholds
            f32(150); f32(120); f32(100)              // border and river tolerances, minimum river length
            u32(1 << 0 | 1 << 1 | 1 << 3); u32(0)    // kinds: coastline, border, river
        }
        let size = UInt64(data.count)
        withUnsafeBytes(of: size.littleEndian) { data.replaceSubrange(40..<48, with: $0) }
        return data
    }

    @Test func roundTripsAHandWrittenFile() throws {
        let detail = try Basemap.decodeDetail(Self.handWrittenFile())
        #expect(detail.attribution == "© test")
        #expect(detail.coverage == (10, 60, 12, 61))
        let level = try #require(detail.levels.first)
        #expect(detail.levels.count == 1)
        #expect(level.toleranceMeters == 25 && level.lakeToleranceMeters == 40 && level.maxViewWidthKm == 80)
        #expect(level.vertexCount == 5 && level.stripCount == 2)
        #expect(level.columns == 2 && level.rows == 1 && level.tileWidth == 1 && level.tileHeight == 1)
        #expect(abs(level.minIslandAreaKm2 - 0.01) < 1e-6 && abs(level.minLakeAreaKm2 - 0.1) < 1e-6)

        #expect(detail.tiles(level: 0, minLon: 9, minLat: 59, maxLon: 13, maxLat: 62) == [BasemapTileID(level: 0, x: 0, y: 0)])
        let tile = BasemapTileID(level: 0, x: 0, y: 0)
        #expect(detail.vertexCount(of: tile) == 5)
        let layers = detail.layers(for: tile)
        let layer = try #require(layers.first)
        #expect(layers.count == 1 && layer.kind == .coastline)
        #expect(layer.strips == [0..<3, 3..<5])
        #expect(layer.vertices[0] == SIMD2(10, 60))
        #expect(layer.vertices[1] == SIMD2(11, 60))          // q = 32768 decodes to the tile edge exactly
        #expect(layer.vertices[2] == SIMD2(11, 61))
        #expect(layer.vertices[3] == SIMD2(10.5, 60.25))
        #expect(layer.vertices[4] == SIMD2(10, 61))
        #expect(detail.layers(for: BasemapTileID(level: 0, x: 1, y: 0)).isEmpty)
        #expect(detail.layers(for: BasemapTileID(level: 3, x: 0, y: 0)).isEmpty)
        #expect(detail.layers(for: BasemapTileID(level: 0, x: 5, y: 0)).isEmpty)
    }

    @Test func readsVersion3LevelExtensions() throws {
        let v2 = try #require(try Basemap.decodeDetail(Self.handWrittenFile()).levels.first)
        #expect(v2.shoreSimplification == .douglasPeucker && v2.kinds == [.coastline, .lake])
        #expect(v2.coastAreaThresholdM2 == 0 && v2.borderToleranceMeters == 0 && v2.minRiverLengthKm == 0)

        let detail = try Basemap.decodeDetail(Self.handWrittenFile(version: 3))
        let level = try #require(detail.levels.first)
        #expect(level.shoreSimplification == .visvalingamWhyatt)
        #expect(level.coastAreaThresholdM2 == 15_000 && level.lakeAreaThresholdM2 == 25_000)
        #expect(level.borderToleranceMeters == 150 && level.riverToleranceMeters == 120 && level.minRiverLengthKm == 100)
        #expect(level.kinds == [.coastline, .border, .river])
        #expect(level.toleranceMeters == 25 && level.vertexCount == 5 && level.columns == 2)
        let tile = BasemapTileID(level: 0, x: 0, y: 0)
        let old = try Basemap.decodeDetail(Self.handWrittenFile())
        #expect(detail.layers(for: tile).map(\.vertices) == old.layers(for: tile).map(\.vertices))

        // An extension table running past the end of the file is rejected.
        var bad = Self.handWrittenFile(version: 3)
        withUnsafeBytes(of: UInt64(bad.count - 16).littleEndian) { bad.replaceSubrange(48..<56, with: $0) }
        #expect(throws: RadarDataError.self) { try Basemap.decodeDetail(bad) }
    }

    /// `quantizedTile` serves the same vertices and strips as `layers(for:)`, bit for bit once decoded.
    static func expectQuantizedMatches(_ detail: BasemapDetail, _ tiles: [BasemapTileID]) throws {
        for tile in tiles {
            let layers = detail.layers(for: tile)
            let q = try #require(detail.quantizedTile(tile))
            #expect(q.id == tile)
            #expect(q.vertices.count == detail.vertexCount(of: tile))
            #expect(q.layers.map(\.kind) == layers.map(\.kind))
            let b = detail.bounds(of: tile)
            #expect(q.origin == SIMD2(Float(b.minLon), Float(b.minLat)))
            for (ql, layer) in zip(q.layers, layers) {
                let base = ql.vertexRange.lowerBound
                #expect(ql.strips.map { ($0.lowerBound - base)..<($0.upperBound - base) } == layer.strips)
                #expect(q.vertices[ql.vertexRange].map(q.decode) == layer.vertices, "\(tile) \(layer.kind)")
            }
        }
    }

    @Test func quantizedTilesMatchDecodedLayers() throws {
        let small = try Basemap.decodeDetail(Self.handWrittenFile(version: 3))
        try Self.expectQuantizedMatches(small, [BasemapTileID(level: 0, x: 0, y: 0)])
        #expect(small.quantizedTile(BasemapTileID(level: 0, x: 1, y: 0)) == nil)   // empty
        #expect(small.quantizedTile(BasemapTileID(level: 2, x: 0, y: 0)) == nil)   // no such level

        let detail = try Basemap.loadDetail()
        for level in detail.levels {
            // The Archipelago Sea to Helsinki: every kind, many strips per tile.
            let tiles = detail.tiles(level: level.index, minLon: 21, minLat: 59.8, maxLon: 25.5, maxLat: 60.5)
            #expect(!tiles.isEmpty)
            try Self.expectQuantizedMatches(detail, tiles)
        }
    }

    @Test func rejectsDamagedFiles() throws {
        let good = Self.handWrittenFile()
        #expect(throws: RadarDataError.self) { try Basemap.decodeDetail(Data()) }
        #expect(throws: RadarDataError.self) { try Basemap.decodeDetail(Data("RVBM".utf8) + good.dropFirst(4)) }
        #expect(throws: RadarDataError.self) { try Basemap.decodeDetail(good.prefix(good.count - 8)) }
        var badVersion = good
        badVersion[4] = 7
        #expect(throws: RadarDataError.self) { try Basemap.decodeDetail(badVersion) }
        // A tile record pointing outside the file yields no layers rather than a crash.
        var badRecord = good
        withUnsafeBytes(of: UInt64(1 << 40).littleEndian) { badRecord.replaceSubrange(136..<144, with: $0) }
        let detail = try Basemap.decodeDetail(badRecord)
        #expect(detail.layers(for: BasemapTileID(level: 0, x: 0, y: 0)).isEmpty)
    }

    // MARK: Bundled file

    @Test func bundledDetailOpens() throws {
        let detail = try Basemap.loadDetail()
        #expect(detail.levels.count >= 2)
        #expect(detail.coverage.minLon <= 3 && detail.coverage.maxLon >= 33)
        #expect(detail.coverage.minLat <= 53 && detail.coverage.maxLat >= 71.5)
        #expect(detail.attribution.contains("OpenStreetMap contributors"))
        #expect(Basemap.attribution.contains("© OpenStreetMap contributors"))
        #expect(Basemap.attribution.contains("Natural Earth"))
        #expect(Basemap.attribution.contains("GeoNames"))
        #expect(Basemap.attribution.contains("Nimistö © Maanmittauslaitos (CC BY 4.0)"))
        for (i, level) in detail.levels.enumerated() {
            #expect(level.index == i)
            #expect(level.vertexCount > 0 && level.stripCount > 0)
            #expect(level.originLon + Double(level.columns) * level.tileWidth == detail.coverage.maxLon)
            #expect(level.originLat + Double(level.rows) * level.tileHeight == detail.coverage.maxLat)
            #expect(level.lakeToleranceMeters >= level.toleranceMeters)
            // Every level carries borders and rivers; they replace the Natural Earth ones inside the coverage.
            #expect(level.kinds == Set(BasemapLayer.Kind.allCases), "level \(i): \(level.kinds)")
            #expect(level.borderToleranceMeters > 0 && level.riverToleranceMeters > 0 && level.minRiverLengthKm > 0)
            if i > 0 {
                #expect(level.toleranceMeters < detail.levels[i - 1].toleranceMeters)
                #expect(level.lakeToleranceMeters < detail.levels[i - 1].lakeToleranceMeters)
                #expect(level.maxViewWidthKm < detail.levels[i - 1].maxViewWidthKm)
            }
        }
        // The two coarser levels simplify shores by area (Visvalingam–Whyatt), the finest by distance.
        #expect(detail.levels.dropLast().allSatisfy { $0.shoreSimplification == .visvalingamWhyatt && $0.coastAreaThresholdM2 > 0 })
        #expect(detail.levels.last?.shoreSimplification == .douglasPeucker)
        // Level selection: nothing for wide views, finer levels as the view narrows.
        let coarsest = try #require(detail.levels.first), finest = try #require(detail.levels.last)
        #expect(detail.level(forViewWidthKm: coarsest.maxViewWidthKm * 1.5) == nil)
        #expect(detail.level(forViewWidthKm: coarsest.maxViewWidthKm * 0.9)?.index == 0)
        #expect(detail.level(forViewWidthKm: 50)?.toleranceMeters ?? 1000 <= 30)
        #expect(detail.level(forViewWidthKm: 1)?.index == finest.index)
    }

    @Test func tileQueries() throws {
        let detail = try Basemap.loadDetail()
        for level in detail.levels {
            // A small box in the middle of the Helsinki tile: exactly that tile.
            let x = Int(((24.95 - level.originLon) / level.tileWidth).rounded(.down))
            let y = Int(((60.15 - level.originLat) / level.tileHeight).rounded(.down))
            let inner = detail.bounds(of: BasemapTileID(level: level.index, x: x, y: y))
            let cx = (inner.minLon + inner.maxLon) / 2, cy = (inner.minLat + inner.maxLat) / 2
            let one = detail.tiles(level: level.index, minLon: cx - 0.01, minLat: cy - 0.01, maxLon: cx + 0.01, maxLat: cy + 0.01)
            #expect(one == [BasemapTileID(level: level.index, x: x, y: y)])
            // A box over 22° E 60° N, a tile corner at every level in the middle of the Archipelago Sea: the four
            // tiles around it, all of which have islands.
            let cornerX = Int(((22 - level.originLon) / level.tileWidth).rounded())
            let cornerY = Int(((60 - level.originLat) / level.tileHeight).rounded())
            let corner = detail.tiles(level: level.index, minLon: 21.99, minLat: 59.99, maxLon: 22.01, maxLat: 60.01)
            #expect(Set(corner.map { [$0.x, $0.y] })
                == [[cornerX - 1, cornerY - 1], [cornerX, cornerY - 1], [cornerX - 1, cornerY], [cornerX, cornerY]])
            #expect(corner == corner.sorted())
            // Outside the coverage, or an inverted box: nothing.
            #expect(detail.tiles(level: level.index, minLon: -10, minLat: 40, maxLon: -5, maxLat: 45).isEmpty)
            #expect(detail.tiles(level: level.index, minLon: 20, minLat: 74, maxLon: 25, maxLat: 76).isEmpty)
            #expect(detail.tiles(level: level.index, minLon: 25, minLat: 60, maxLon: 24, maxLat: 61).isEmpty)
            // A box covering everything returns every non-empty tile once, and only those have data.
            let all = detail.tiles(level: level.index, minLon: -180, minLat: -90, maxLon: 180, maxLat: 90)
            #expect(Set(all).count == all.count)
            #expect(all.reduce(0) { $0 + detail.vertexCount(of: $1) } == level.vertexCount)
        }
        #expect(detail.tiles(level: 99, minLon: 20, minLat: 60, maxLon: 21, maxLat: 61).isEmpty)
    }

    /// Every vertex inside its tile, no degenerate strips, and lines crossing a tile edge continue in the neighbour
    /// from the bit-identical point (no gaps). An end on an edge shared by two strips of the tile is a junction that
    /// happens to lie on the edge (two river ways meeting there), not a gap.
    @Test func tilesAreClippedCleanly() throws {
        let detail = try Basemap.loadDetail()
        for level in detail.levels {
            var endpoints: [SIMD2<Float>: [BasemapTileID: Int]] = [:]
            var edgeEndpoints: [(SIMD2<Float>, BasemapTileID)] = []
            var vertexTotal = 0, stripTotal = 0
            let tiles = detail.tiles(level: level.index, minLon: -180, minLat: -90, maxLon: 180, maxLat: 90)
            for tile in tiles {
                let b = detail.bounds(of: tile)
                let box = (Float(b.minLon), Float(b.minLat), Float(b.maxLon), Float(b.maxLat))
                for layer in detail.layers(for: tile) {
                    vertexTotal += layer.vertices.count
                    stripTotal += layer.strips.count
                    #expect(layer.detailCoveredStrips.isEmpty)
                    let outside = layer.vertices.filter { !($0.x >= box.0 && $0.x <= box.2 && $0.y >= box.1 && $0.y <= box.3) }
                    #expect(outside.isEmpty, "\(tile) \(layer.kind): \(outside.count) vertices outside the tile")
                    #expect(layer.strips.first?.lowerBound == 0 && layer.strips.last?.upperBound == layer.vertices.count)
                    for strip in layer.strips {
                        #expect(strip.count >= 2, "\(tile): strip of \(strip.count) vertices")
                        let repeated = zip(layer.vertices[strip], layer.vertices[strip].dropFirst()).contains { $0 == $1 }
                        #expect(!repeated, "\(tile): repeated vertex in a strip")
                        for v in [layer.vertices[strip.lowerBound], layer.vertices[strip.upperBound - 1]] {
                            endpoints[v, default: [:]][tile, default: 0] += 1
                            let onInnerEdge = (v.x == box.0 && Double(v.x) > detail.coverage.minLon)
                                || (v.x == box.2 && Double(v.x) < detail.coverage.maxLon)
                                || (v.y == box.1 && Double(v.y) > detail.coverage.minLat)
                                || (v.y == box.3 && Double(v.y) < detail.coverage.maxLat)
                            if onInnerEdge { edgeEndpoints.append((v, tile)) }
                        }
                    }
                }
            }
            #expect(vertexTotal == level.vertexCount && stripTotal == level.stripCount)
            let unmatched = edgeEndpoints.filter { v, tile in
                let uses = endpoints[v, default: [:]]
                return uses.keys.allSatisfy { $0 == tile } && uses[tile, default: 0] < 2
            }
            #expect(unmatched.isEmpty, "level \(level.index): \(unmatched.count) of \(edgeEndpoints.count) edge end points have no continuation, e.g. \(unmatched.prefix(3).map { "\($0.1) \($0.0)" })")
        }
    }

    // MARK: Detail sanity

    /// Vertices of `kind` inside the box, and closed strips (islands) lying wholly inside it.
    static func count(_ layers: [BasemapLayer], kind: BasemapLayer.Kind,
                      in box: (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double)) -> (vertices: Int, islands: Int) {
        func inside(_ v: SIMD2<Float>) -> Bool {
            Double(v.x) >= box.minLon && Double(v.x) <= box.maxLon && Double(v.y) >= box.minLat && Double(v.y) <= box.maxLat
        }
        var vertices = 0, islands = 0
        for layer in layers where layer.kind == kind {
            vertices += layer.vertices.filter(inside).count
            for strip in layer.strips where strip.count >= 4 && layer.vertices[strip.lowerBound] == layer.vertices[strip.upperBound - 1] {
                if layer.vertices[strip].allSatisfy(inside) { islands += 1 }
            }
        }
        return (vertices, islands)
    }

    static func detailLayers(_ detail: BasemapDetail, level: Int,
                             _ box: (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double)) -> [BasemapLayer] {
        detail.tiles(level: level, minLon: box.minLon, minLat: box.minLat, maxLon: box.maxLon, maxLat: box.maxLat)
            .flatMap { detail.layers(for: $0) }
    }

    @Test func coastlineIsMuchMoreDetailedThanNaturalEarth() throws {
        let detail = try Basemap.loadDetail()
        let finest = try #require(detail.levels.last)
        let coarse = Self.count(try Basemap.load().layers, kind: .coastline, in: Self.helsinki50km)
        let fine = Self.count(Self.detailLayers(detail, level: finest.index, Self.helsinki50km), kind: .coastline,
                              in: Self.helsinki50km)
        #expect(coarse.vertices > 0)
        #expect(fine.vertices >= 20 * coarse.vertices, "Helsinki: \(fine.vertices) detail vs \(coarse.vertices) Natural Earth vertices")

        let archipelago = Self.count(Self.detailLayers(detail, level: finest.index, Self.archipelagoSea), kind: .coastline,
                                     in: Self.archipelagoSea)
        #expect(archipelago.islands > 1500, "Archipelago Sea: \(archipelago.islands) islands")
    }

    @Test func coarseLinesAreSplitAtTheDetailCoverage() throws {
        let coverage = try Basemap.loadDetail().coverage
        let basemap = try Basemap.load()
        for kind in BasemapLayer.Kind.allCases {
            let layer = try #require(basemap.layer(kind))
            #expect(!layer.detailCoveredStrips.isEmpty && layer.detailCoveredStrips.upperBound == layer.strips.count)
            #expect(layer.verticesOutsideDetail.upperBound == layer.strips[layer.detailCoveredStrips.lowerBound].lowerBound)
            let inside = layer.vertices[layer.strips[layer.detailCoveredStrips.lowerBound].lowerBound...]
            #expect(inside.allSatisfy { Double($0.x) >= coverage.minLon - 1e-4 && Double($0.x) <= coverage.maxLon + 1e-4
                && Double($0.y) >= coverage.minLat - 1e-4 && Double($0.y) <= coverage.maxLat + 1e-4 })
            // Outside strips may end on the coverage edge but never run through its interior.
            for strip in layer.strips[..<layer.detailCoveredStrips.lowerBound] {
                for (a, b) in zip(layer.vertices[strip], layer.vertices[strip].dropFirst()) {
                    let m = (SIMD2<Double>(a) + SIMD2<Double>(b)) / 2
                    let interior = m.x > coverage.minLon + 1e-4 && m.x < coverage.maxLon - 1e-4
                        && m.y > coverage.minLat + 1e-4 && m.y < coverage.maxLat - 1e-4
                    #expect(!interior, "\(kind) segment \(a)–\(b) outside-strip runs inside the coverage")
                }
            }
        }
    }

    typealias Box = (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double)

    /// Metres between two points, on a local equirectangular projection.
    static func meters(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let k = cos((a.y + b.y) / 2 * .pi / 180)
        return ((a.x - b.x) * k * 111_320 * (a.x - b.x) * k * 111_320 + (a.y - b.y) * 111_320 * (a.y - b.y) * 111_320).squareRoot()
    }

    /// Metres from p to the segment ab.
    static func meters(_ p: SIMD2<Double>, toSegment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let k = cos(p.y * .pi / 180)
        let d = SIMD2((b.x - a.x) * k, b.y - a.y), v = SIMD2((p.x - a.x) * k, p.y - a.y)
        let t = max(0, min(1, (d * d).sum() > 0 ? (v * d).sum() / (d * d).sum() : 0))
        return meters(p, a + (b - a) * t)
    }

    /// Area in m² of a closed strip (shoelace on a local equirectangular projection).
    static func area(_ ring: ArraySlice<SIMD2<Float>>) -> Double {
        guard let first = ring.first else { return 0 }
        let k = cos(Double(first.y) * .pi / 180) * 111_320
        var sum = 0.0
        for (a, b) in zip(ring, ring.dropFirst()) {
            let ax = Double(a.x - first.x) * k, ay = Double(a.y - first.y) * 111_320
            let bx = Double(b.x - first.x) * k, by = Double(b.y - first.y) * 111_320
            sum += ax * by - bx * ay
        }
        return abs(sum) / 2
    }

    /// Proper crossings (not at shared end points) between segments of `kinds` with an end inside the box.
    static func crossings(_ layers: [BasemapLayer], kinds: Set<BasemapLayer.Kind>, in box: Box) -> Int {
        func inside(_ v: SIMD2<Double>) -> Bool {
            v.x >= box.minLon && v.x <= box.maxLon && v.y >= box.minLat && v.y <= box.maxLat
        }
        var segments: [(SIMD2<Double>, SIMD2<Double>)] = []
        for layer in layers where kinds.contains(layer.kind) {
            for strip in layer.strips {
                for i in strip.dropLast() {
                    let a = SIMD2<Double>(layer.vertices[i]), b = SIMD2<Double>(layer.vertices[i + 1])
                    if inside(a) || inside(b) { segments.append((a, b)) }
                }
            }
        }
        let cell = 0.005
        var grid: [SIMD2<Int32>: [Int32]] = [:]
        for (n, (a, b)) in segments.enumerated() {
            for x in Int32((min(a.x, b.x) / cell).rounded(.down))...Int32((max(a.x, b.x) / cell).rounded(.down)) {
                for y in Int32((min(a.y, b.y) / cell).rounded(.down))...Int32((max(a.y, b.y) / cell).rounded(.down)) {
                    grid[SIMD2(x, y), default: []].append(Int32(n))
                }
            }
        }
        func orient(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        var pairs = Set<SIMD2<Int32>>()
        for bucket in grid.values where bucket.count > 1 {
            for i in bucket.indices {
                let (a, b) = segments[Int(bucket[i])]
                for j in bucket.indices where j > i {
                    let (c, d) = segments[Int(bucket[j])]
                    if orient(c, d, a) * orient(c, d, b) < 0 && orient(a, b, c) * orient(a, b, d) < 0 {
                        pairs.insert(SIMD2(bucket[i], bucket[j]))
                    }
                }
            }
        }
        return pairs.count
    }

    /// The Archipelago Sea reads as an archipelago at every level: more islands as the levels get finer, islands
    /// without spikes on the area-simplified levels, and shores that barely cross (the few crossings come from the
    /// source data and from 16-bit quantisation of near-touching shores, not from simplification).
    @Test func archipelagoIslandsPerLevel() throws {
        let detail = try Basemap.loadDetail()
        let box = Self.archipelagoSea
        var previous = 0
        for level in detail.levels {
            let layers = Self.detailLayers(detail, level: level.index, box)
            var islands = 0, smallest = Double.infinity
            var corners = 0, spikes = 0   // island vertices, and those with an interior angle under 20°
            for layer in layers where layer.kind == .coastline {
                for strip in layer.strips where layer.vertices[strip.lowerBound] == layer.vertices[strip.upperBound - 1] {
                    guard layer.vertices[strip].allSatisfy({ Double($0.x) >= box.minLon && Double($0.x) <= box.maxLon
                        && Double($0.y) >= box.minLat && Double($0.y) <= box.maxLat }) else { continue }
                    islands += 1
                    #expect(strip.count >= 4, "level \(level.index): a closed strip of \(strip.count) vertices")
                    let area = Self.area(layer.vertices[strip])
                    smallest = min(smallest, area)
                    let ring = Array(layer.vertices[strip].dropLast()).map { SIMD2<Double>($0) }
                    let k = cos(ring[0].y * .pi / 180)
                    for i in ring.indices {
                        let b = ring[i], a = ring[(i + ring.count - 1) % ring.count], c = ring[(i + 1) % ring.count]
                        let u = SIMD2((a.x - b.x) * k, a.y - b.y), v = SIMD2((c.x - b.x) * k, c.y - b.y)
                        let norms = ((u * u).sum() * (v * v).sum()).squareRoot()
                        guard norms > 0 else { continue }
                        corners += 1
                        if (u * v).sum() / norms > cos(20 * Double.pi / 180) { spikes += 1 }
                    }
                }
            }
            #expect(islands > previous, "level \(level.index): \(islands) islands, \(previous) at the coarser level")
            let crossings = Self.crossings(layers, kinds: [.coastline, .lake], in: box)
            #expect(crossings <= Self.archipelagoCrossingLimit[level.index], "level \(level.index): \(crossings) shore crossings")
            if level.shoreSimplification == .visvalingamWhyatt {
                // No stars: Douglas–Peucker left 1.5 % (level 0) and 1.1 % (level 1) of the island corners as spikes
                // under 20°, Visvalingam–Whyatt 0.2 % and 0.4 %.
                let share = Double(spikes) / Double(max(corners, 1))
                #expect(share < 0.0075, "level \(level.index): \(spikes) of \(corners) island corners are spikes under 20°")
            }
            if level.index == 0 {
                // Thinned by area but still hundreds of islands at 100–300 km, none shrunk far below the area limit.
                #expect(Self.archipelagoLevel0Islands.contains(islands), "level 0: \(islands) islands")
                #expect(smallest >= 0.5 * level.minIslandAreaKm2 * 1e6,
                        "level 0: smallest island \(Int(smallest)) m², limit \(level.minIslandAreaKm2) km²")
            }
            previous = islands
        }
    }

    /// Calibrated on the 2026-12-09 build (0, 6 and 4 crossings; 297 islands at level 0, where Douglas–Peucker kept
    /// 881, most of them stars) with room for a rebuild from newer data.
    static let archipelagoCrossingLimit = [3, 15, 15]
    static let archipelagoLevel0Islands = 200...450

    /// Where a country border reaches the sea (Tornio/Haparanda at the Torne mouth, Virolahti at the Vyborg bay,
    /// Flensburg Fjord), its free end lies on the level's own coastline at every level: not short of it and not
    /// out at sea. Ends that continue in a neighbouring tile or in another border strip are not free.
    @Test func bordersEndOnTheCoast() throws {
        let detail = try Basemap.loadDetail()
        let places: [(String, Box)] = [
            ("Tornio", (23.95, 65.70, 24.35, 65.95)),
            ("Virolahti", (27.70, 60.50, 27.90, 60.60)),
            ("Flensburg", (9.30, 54.78, 9.60, 54.88)),
        ]
        for level in detail.levels {
            for (name, box) in places {
                let margin = 0.05
                let layers = Self.detailLayers(detail, level: level.index, (box.minLon - margin, box.minLat - margin,
                                                                             box.maxLon + margin, box.maxLat + margin))
                var coast: [(SIMD2<Double>, SIMD2<Double>)] = []
                var ends: [SIMD2<Float>: Int] = [:]
                for layer in layers {
                    for strip in layer.strips {
                        if layer.kind == .coastline {
                            for i in strip.dropLast() {
                                coast.append((SIMD2<Double>(layer.vertices[i]), SIMD2<Double>(layer.vertices[i + 1])))
                            }
                        } else if layer.kind == .border || layer.kind == .regionBorder {
                            ends[layer.vertices[strip.lowerBound], default: 0] += 1
                            ends[layer.vertices[strip.upperBound - 1], default: 0] += 1
                        }
                    }
                }
                let free = ends.filter { end, count in
                    guard count == 1 else { return false }
                    let p = SIMD2<Double>(end)
                    guard p.x > box.minLon && p.x < box.maxLon && p.y > box.minLat && p.y < box.maxLat else { return false }
                    let tile = detail.bounds(of: BasemapTileID(level: level.index,
                                                               x: Int(((p.x - level.originLon) / level.tileWidth).rounded(.down)),
                                                               y: Int(((p.y - level.originLat) / level.tileHeight).rounded(.down))))
                    return p.x != tile.minLon && p.x != tile.maxLon && p.y != tile.minLat && p.y != tile.maxLat
                }.keys.map { SIMD2<Double>($0) }
                #expect(!free.isEmpty, "\(name), level \(level.index): no border end")
                for p in free {
                    let distance = coast.map { Self.meters(p, toSegment: $0.0, $0.1) }.min() ?? .infinity
                    #expect(distance < 10, "\(name), level \(level.index): border end \(p) is \(Int(distance)) m from the coast")
                }
            }
        }
    }

    // MARK: Timing

    @Test func opensAndServesTilesQuickly() throws {
        let url = try #require(Basemap.bundledDetailURL())
        let clock = ContinuousClock()
        _ = try Basemap.loadDetail(from: url)   // warm the page cache like a second launch would
        var detail: BasemapDetail?
        let open = try clock.measure { detail = try Basemap.loadDetail(from: url) }
        #expect(open < .milliseconds(5), "opening took \(open)")
        let d = try #require(detail)
        // A 50 km view over Helsinki at the level the view selects.
        let level = try #require(d.level(forViewWidthKm: 50))
        var vertices = 0
        let fetch = clock.measure {
            let box = Self.helsinki50km
            for tile in d.tiles(level: level.index, minLon: box.minLon, minLat: box.minLat, maxLon: box.maxLon, maxLat: box.maxLat) {
                vertices += d.layers(for: tile).reduce(0) { $0 + $1.vertices.count }
            }
        }
        #expect(vertices > 0)
        #expect(fetch < .milliseconds(10), "fetching \(vertices) vertices took \(fetch)")
    }

    // MARK: Preview (set RADARVIEW_BASEMAP_PREVIEW_DIR to render PNGs)

    struct PreviewView {
        var name: String
        var lon: Double, lat: Double, widthKm: Double
    }

    static let previewViews = [
        PreviewView(name: "helsinki-50km", lon: 24.95, lat: 60.16, widthKm: 50),
        PreviewView(name: "archipelago-sea-80km", lon: 21.75, lat: 60.15, widthKm: 80),
        PreviewView(name: "copenhagen-oresund-60km", lon: 12.62, lat: 55.68, widthKm: 60),
        PreviewView(name: "stockholm-archipelago-60km", lon: 18.65, lat: 59.35, widthKm: 60),
        PreviewView(name: "helsinki-harbour-10km", lon: 24.955, lat: 60.16, widthKm: 10),
        PreviewView(name: "saimaa-150km", lon: 28.6, lat: 61.65, widthKm: 150),
        PreviewView(name: "paijanne-90km", lon: 25.55, lat: 61.55, widthKm: 90),
        PreviewView(name: "inari-100km", lon: 27.8, lat: 69.0, widthKm: 100),
        PreviewView(name: "vanern-200km", lon: 13.4, lat: 58.9, widthKm: 200),
        PreviewView(name: "bergen-60km", lon: 5.3, lat: 60.4, widthKm: 60),
        PreviewView(name: "finland-south-280km", lon: 25.0, lat: 61.0, widthKm: 280),
        PreviewView(name: "ladoga-st-petersburg-280km", lon: 31.0, lat: 60.6, widthKm: 280),
        PreviewView(name: "coverage-edge-lat53-120km", lon: 14.2, lat: 53.3, widthKm: 120),
        // Level 0 (100–300 km): archipelagos must read as archipelagos, islands keep their shape.
        PreviewView(name: "sw-finland-archipelago-280km", lon: 21.6, lat: 60.2, widthKm: 280),
        PreviewView(name: "sw-finland-archipelago-150km", lon: 21.6, lat: 60.2, widthKm: 150),
        PreviewView(name: "sw-finland-archipelago-100km", lon: 21.75, lat: 60.15, widthKm: 100),
        PreviewView(name: "stockholm-archipelago-150km", lon: 18.7, lat: 59.4, widthKm: 150),
        PreviewView(name: "bergen-sognefjord-200km", lon: 5.7, lat: 60.8, widthKm: 200),
        // Borders meeting the coast, river mouths (levels 1 and 2).
        PreviewView(name: "virolahti-vyborg-bay-60km", lon: 28.0, lat: 60.55, widthKm: 60),
        PreviewView(name: "virolahti-border-20km", lon: 27.75, lat: 60.53, widthKm: 20),
        PreviewView(name: "tornio-haparanda-60km", lon: 24.1, lat: 65.8, widthKm: 60),
        PreviewView(name: "tornio-haparanda-20km", lon: 24.15, lat: 65.83, widthKm: 20),
        PreviewView(name: "flensburg-60km", lon: 9.6, lat: 54.85, widthKm: 60),
        PreviewView(name: "flensburg-20km", lon: 9.45, lat: 54.83, widthKm: 20),
        PreviewView(name: "kotka-kymijoki-40km", lon: 26.85, lat: 60.5, widthKm: 40),
        PreviewView(name: "kotka-kymijoki-15km", lon: 26.9, lat: 60.47, widthKm: 15),
        PreviewView(name: "oulu-oulujoki-40km", lon: 25.5, lat: 65.0, widthKm: 40),
        PreviewView(name: "oulu-oulujoki-15km", lon: 25.47, lat: 65.01, widthKm: 15),
        PreviewView(name: "gothenburg-gota-alv-60km", lon: 12.0, lat: 57.85, widthKm: 60),
        PreviewView(name: "st-petersburg-neva-40km", lon: 30.45, lat: 59.92, widthKm: 40),
        PreviewView(name: "riga-daugava-60km", lon: 24.2, lat: 56.95, widthKm: 60),
        // The global coarse level under NEXRAD radars (no detail there: both panels show the coarse file, the right
        // one through the chunk culling, with place names), and Europe at the coarse level's widths.
        PreviewView(name: "us-oklahoma-city-300km", lon: -97.5, lat: 35.47, widthKm: 300),
        PreviewView(name: "us-oklahoma-city-100km", lon: -97.5, lat: 35.4, widthKm: 100),
        PreviewView(name: "us-mobile-al-300km", lon: -88.04, lat: 30.69, widthKm: 300),
        PreviewView(name: "us-great-lakes-500km", lon: -82.8, lat: 42.6, widthKm: 500),
        PreviewView(name: "us-florida-400km", lon: -81.6, lat: 27.8, widthKm: 400),
        PreviewView(name: "us-seattle-300km", lon: -122.3, lat: 47.6, widthKm: 300),
        PreviewView(name: "us-anchorage-400km", lon: -149.9, lat: 61.2, widthKm: 400),
        PreviewView(name: "us-san-juan-pr-300km", lon: -66.1, lat: 18.3, widthKm: 300),
        PreviewView(name: "us-hawaii-big-island-300km", lon: -155.5, lat: 19.6, widthKm: 300),
        PreviewView(name: "us-guam-100km", lon: 144.8, lat: 13.45, widthKm: 100),
        PreviewView(name: "eu-helsinki-300km", lon: 24.95, lat: 60.17, widthKm: 300),
        PreviewView(name: "eu-copenhagen-300km", lon: 12.57, lat: 55.68, widthKm: 300),
    ]

    /// Optional: RADARVIEW_BASEMAP_PREVIEW_DETAIL / _COARSE render other files than the bundled ones (a build in a
    /// scratch directory, or the previous version for before/after pairs); RADARVIEW_BASEMAP_PREVIEW_ONLY renders only
    /// the views whose name contains one of its comma-separated parts.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_BASEMAP_PREVIEW_DIR"] != nil))
    func renderPreviews() throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: try #require(environment["RADARVIEW_BASEMAP_PREVIEW_DIR"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let detail = try environment["RADARVIEW_BASEMAP_PREVIEW_DETAIL"].map { try Basemap.loadDetail(from: URL(fileURLWithPath: $0)) }
            ?? Basemap.loadDetail()
        let coarse = try environment["RADARVIEW_BASEMAP_PREVIEW_COARSE"].map { try Basemap.load(from: URL(fileURLWithPath: $0)) }
            ?? Basemap.load()
        let only = environment["RADARVIEW_BASEMAP_PREVIEW_ONLY"]?.split(separator: ",").map(String.init) ?? []
        for view in Self.previewViews where only.isEmpty || only.contains(where: { view.name.contains($0) }) {
            let level = detail.level(forViewWidthKm: view.widthKm)
            let url = directory.appendingPathComponent("\(view.name).png")
            try Self.renderPreview(view, coarse: coarse, detail: detail, level: level, to: url)
        }
        // Load figures for the renderer: tiles and vertices a square view needs at the level it selects.
        let places = [("Helsinki", 24.95, 60.17), ("Turku archipelago", 21.9, 60.2), ("Stockholm", 18.3, 59.35),
                      ("Bergen", 5.3, 60.4), ("Kuopio lakes", 27.7, 62.9), ("Copenhagen", 12.6, 55.7)]
        let clock = ContinuousClock()
        let url = try #require(Basemap.bundledDetailURL())
        let open = try clock.measure { _ = try Basemap.loadDetail(from: url) }
        print("opening basemap-detail.bin (warm page cache): \(open)")
        let finest = try #require(detail.levels.last)
        let neHelsinki = Self.count(coarse.layers, kind: .coastline, in: Self.helsinki50km)
        let fineHelsinki = Self.count(Self.detailLayers(detail, level: finest.index, Self.helsinki50km), kind: .coastline,
                                      in: Self.helsinki50km)
        let archipelago = Self.count(Self.detailLayers(detail, level: finest.index, Self.archipelagoSea), kind: .coastline,
                                     in: Self.archipelagoSea)
        print("Helsinki 50×50 km coastline: \(fineHelsinki.vertices) vertices at level \(finest.index), "
              + "\(neHelsinki.vertices) in Natural Earth; Archipelago Sea: \(archipelago.islands) island strips")
        for width in [10.0, 24.0, 50.0, 99.0, 280.0] {
            for (name, lon, lat) in places {
                guard let level = detail.level(forViewWidthKm: width) else { continue }
                let halfLat = width / 2 / 111.2, halfLon = width / 2 / (111.2 * cos(lat * .pi / 180))
                var vertices = 0, strips = 0, tiles: [BasemapTileID] = []
                let elapsed = clock.measure {
                    tiles = detail.tiles(level: level.index, minLon: lon - halfLon, minLat: lat - halfLat,
                                         maxLon: lon + halfLon, maxLat: lat + halfLat)
                    for tile in tiles {
                        for layer in detail.layers(for: tile) { vertices += layer.vertices.count; strips += layer.strips.count }
                    }
                }
                print("view \(Int(width)) km \(name): level \(level.index) (\(Int(level.toleranceMeters)) m), "
                      + "\(tiles.count) tiles, \(vertices) vertices, \(strips) strips, fetched in \(elapsed)")
            }
        }
    }

    /// Two panels: left the coarse level alone (every strip, no culling), right what a renderer draws at this width:
    /// the selected detail level's tiles (tile edges dotted) and, of the coarse layers, only the chunks near the view
    /// (`vertexRanges(within:…)`, the view's half diagonal) — the strips outside the detail coverage for the kinds the
    /// level carries and everything of any other kind — and the place names a renderer would show at this scale (the
    /// RadarRender rank limits for the panel's metres per pixel, most important first, no overlaps). A coarse line
    /// missing on the right but present on the left would be a culling error.
    static func renderPreview(_ view: PreviewView, coarse: BasemapData, detail: BasemapDetail, level: BasemapDetail.Level?,
                              to url: URL) throws {
        let panel = 1000, width = panel * 2 + 10, height = panel
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let kmPerDegLat = 111.2, kmPerDegLon = 111.2 * cos(view.lat * .pi / 180)
        let scale = Double(panel) / view.widthKm
        let halfLon = view.widthKm / 2 / kmPerDegLon, halfLat = view.widthKm / 2 / kmPerDegLat
        func point(_ v: SIMD2<Float>, panelX: Int) -> CGPoint {
            CGPoint(x: Double(panelX) + Double(panel) / 2 + (Double(v.x) - view.lon) * kmPerDegLon * scale,
                    y: Double(panel) / 2 + (Double(v.y) - view.lat) * kmPerDegLat * scale)
        }
        func stroke(_ layer: BasemapLayer, strips: some Sequence<Range<Int>>, panelX: Int) {
            for strip in strips where strip.count >= 2 {
                context.move(to: point(layer.vertices[strip.lowerBound], panelX: panelX))
                for i in strip.dropFirst() { context.addLine(to: point(layer.vertices[i], panelX: panelX)) }
            }
            context.strokePath()
        }
        func style(_ kind: BasemapLayer.Kind) -> (CGColor, CGFloat) {
            switch kind {
            case .coastline: (CGColor(red: 0.85, green: 0.87, blue: 0.9, alpha: 1), 1.2)
            case .lake: (CGColor(red: 0.45, green: 0.68, blue: 0.95, alpha: 1), 1.0)
            case .border: (CGColor(red: 0.95, green: 0.85, blue: 0.6, alpha: 1), 1.3)
            case .river: (CGColor(red: 0.3, green: 0.8, blue: 0.7, alpha: 0.9), 0.9)
            case .regionBorder: (CGColor(red: 0.5, green: 0.5, blue: 0.55, alpha: 0.7), 0.6)
            }
        }
        // Left: coarse only.
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 0, width: panel, height: panel))
        for layer in coarse.layers {
            let (color, lineWidth) = style(layer.kind)
            context.setStrokeColor(color); context.setLineWidth(lineWidth)
            stroke(layer, strips: layer.strips, panelX: 0)
        }
        context.restoreGState()
        // Right: what the renderer draws at this width.
        let right = panel + 10
        context.saveGState()
        context.clip(to: CGRect(x: right, y: 0, width: panel, height: panel))
        let halfDiagonalMeters = view.widthKm * 1000 / 2 * 2.squareRoot()
        for layer in coarse.layers {
            let (color, lineWidth) = style(layer.kind)
            context.setStrokeColor(color); context.setLineWidth(lineWidth)
            // The kinds the level's tiles carry replace the coarse strips inside the coverage.
            let replaced = level?.kinds.contains(layer.kind) ?? false
            let ranges = layer.vertexRanges(within: halfDiagonalMeters, ofLatitude: view.lat, longitude: view.lon,
                                            includingDetailCovered: !replaced)
            let strips = layer.strips.filter { strip in ranges.contains { $0.contains(strip.lowerBound) } }
            stroke(layer, strips: strips, panelX: right)
        }
        if let level {
            let tiles = detail.tiles(level: level.index, minLon: view.lon - halfLon, minLat: view.lat - halfLat,
                                     maxLon: view.lon + halfLon, maxLat: view.lat + halfLat)
            context.setStrokeColor(CGColor(red: 0.9, green: 0.3, blue: 0.3, alpha: 0.5)); context.setLineWidth(0.5)
            context.setLineDash(phase: 0, lengths: [2, 4])
            for tile in tiles {
                let b = detail.bounds(of: tile)
                let p0 = point(SIMD2(Float(b.minLon), Float(b.minLat)), panelX: right)
                let p1 = point(SIMD2(Float(b.maxLon), Float(b.maxLat)), panelX: right)
                context.stroke(CGRect(x: p0.x, y: p0.y, width: p1.x - p0.x, height: p1.y - p0.y))
            }
            context.setLineDash(phase: 0, lengths: [])
            for tile in tiles {
                for layer in detail.layers(for: tile) {
                    let (color, lineWidth) = style(layer.kind)
                    context.setStrokeColor(color); context.setLineWidth(lineWidth)
                    stroke(layer, strips: layer.strips, panelX: right)
                }
            }
        }
        // Place names, as RadarRender's `maxPlaceRank(metresPerPixel:)` selects them.
        let metresPerPixel = view.widthKm * 1000 / Double(panel)
        let maxRank = switch metresPerPixel {
        case 2000...: 1
        case 900..<2000: 3
        case 400..<900: 5
        case 150..<400: 7
        case 60..<150: 9
        default: Int.max
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        var taken: [CGRect] = []
        for place in coarse.places {
            if place.rank > maxRank || taken.count >= 400 { break }
            let p = point(SIMD2(place.longitude, place.latitude), panelX: right)
            guard p.x > Double(right) + 4, p.x < Double(right + panel) - 4, p.y > 4, p.y < Double(panel) - 4 else { continue }
            let text = NSAttributedString(string: place.name, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 0.95),
            ])
            let line = CTLineCreateWithAttributedString(text)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let box = CGRect(x: p.x - 3, y: p.y - 6, width: width + 10, height: 14)
            guard box.maxX < Double(right + panel), !taken.contains(where: { $0.intersects(box) }) else { continue }
            taken.append(box)
            context.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.3, alpha: 1))
            context.fill(CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
            context.textPosition = CGPoint(x: p.x + 5, y: p.y - 4)
            CTLineDraw(line, context)
        }
        context.restoreGState()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
