import CoreGraphics
import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarRender

/// A grid of square tiles over 20…30 E, 55…65 N: level `l` has tiles of `size[l]` degrees, each one coastline square
/// (and a lake square on even columns) inset from the tile edges, with `vertices` vertices per square.
private struct GridSource: BasemapDetailSource {
    var levelWidths: [Double] = [300, 100, 25]
    var size: [Double] = [2, 1, 0.5]
    var vertices = 100
    var coverage: GeoBox { GeoBox(minLon: 20, minLat: 55, maxLon: 30, maxLat: 65) }
    final class Counter: Sendable { let value = Mutex(0) }
    let reads = Counter()

    func tiles(level: Int, box: GeoBox) -> [BasemapTileKey] {
        guard size.indices.contains(level), box.intersects(coverage) else { return [] }
        let s = size[level], c = coverage
        let x0 = max(0, Int(((box.minLon - c.minLon) / s).rounded(.down)))
        let x1 = min(Int(((c.maxLon - c.minLon) / s).rounded(.up)) - 1, Int(((box.maxLon - c.minLon) / s).rounded(.down)))
        let y0 = max(0, Int(((box.minLat - c.minLat) / s).rounded(.down)))
        let y1 = min(Int(((c.maxLat - c.minLat) / s).rounded(.up)) - 1, Int(((box.maxLat - c.minLat) / s).rounded(.down)))
        guard x0 <= x1, y0 <= y1 else { return [] }
        return (y0...y1).flatMap { y in (x0...x1).map { BasemapTileKey(level: level, x: $0, y: y) } }
    }

    func polylines(of tile: BasemapTileKey) -> [BasemapPolylines] {
        reads.value.withLock { $0 += 1 }
        let s = size[tile.level]
        let lon0 = coverage.minLon + Double(tile.x) * s, lat0 = coverage.minLat + Double(tile.y) * s
        func square(_ inset: Double) -> [SIMD2<Float>] {
            (0..<vertices).map { i in
                let t = Double(i) / Double(vertices - 1) * 4
                let side = min(3, Int(t)), f = t - Double(side)
                let (u, v): (Double, Double) = [(f, 0), (1, f), (1 - f, 1), (0, 1 - f)][side]
                return SIMD2(Float(lon0 + s * (inset + u * (1 - 2 * inset))), Float(lat0 + s * (inset + v * (1 - 2 * inset))))
            }
        }
        var result = [BasemapPolylines(kind: .coastline, vertices: square(0.1), strips: [0..<vertices])]
        if tile.x % 2 == 0 { result.append(BasemapPolylines(kind: .lake, vertices: square(0.3), strips: [0..<vertices])) }
        return result
    }
}

@Suite(.serialized) struct BasemapDetailRenderTests {
    /// Levels by the view's longer side, with 0.9 / 1.1 hysteresis around each threshold.
    @Test func levelHysteresis() {
        let widths: [Double] = [300, 100, 25]
        func level(_ km: Double, _ current: Int?) -> Int? { BasemapDetailChoice.level(widthKm: km, widths: widths, current: current) }
        // From the coarse map: in only below 0.9 × 300 km.
        #expect(level(350, nil) == nil)
        #expect(level(280, nil) == nil)
        #expect(level(260, nil) == 0)
        #expect(level(10, nil) == 2)
        // L0 stays up to 1.1 × 300 km, and until 0.9 × 100 km.
        #expect(level(320, 0) == 0)
        #expect(level(340, 0) == nil)
        #expect(level(95, 0) == 0)
        #expect(level(85, 0) == 1)
        // L1 stays from 0.9 × 25 to 1.1 × 100 km.
        #expect(level(105, 1) == 1)
        #expect(level(115, 1) == 0)
        #expect(level(24, 1) == 1)
        #expect(level(20, 1) == 2)
        #expect(level(27, 2) == 2)
        #expect(level(28, 2) == 1)
        // Big jumps go straight to the plain level.
        #expect(level(10, 0) == 2)
        #expect(level(500, 2) == nil)
        // Sweeping out and back in never flickers: each width maps to one level per direction.
        var current: Int? = nil, changes = 0
        for km in Array(stride(from: 400.0, through: 5, by: -0.5)) + Array(stride(from: 5.0, through: 400, by: 0.5)) {
            let next = level(km, current)
            if next != current { changes += 1 }
            current = next
        }
        #expect(changes == 6)
    }

    /// The coarse coast and lakes keep the strips outside the detail coverage first, so drawing a prefix of the batch
    /// leaves out exactly the covered strips.
    @Test func coarseBatchesPutOutsideStripsFirst() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let line = (0..<8).map { SIMD2<Float>(Float($0), 60) }
        // Layer A: strips of 3, 2 and 3 vertices, the middle one covered. Layer B: two strips, the second covered.
        let a = BasemapPolylines(kind: .coastline, vertices: line, strips: [0..<3, 3..<5, 5..<8], detailCoveredStrips: 1..<2)
        let b = BasemapPolylines(kind: .coastline, vertices: Array(line[0..<4]), strips: [0..<2, 2..<4], detailCoveredStrips: 1..<2)
        let river = BasemapPolylines(kind: .river, vertices: Array(line[0..<3]), strips: [0..<3])
        try renderer.setBasemap(polylines: [a, b, river], labels: [])
        let basemap = try #require(renderer.basemap)
        let coast = try #require(basemap.batches.first { $0.kind == .coastline })
        // Outside: A's 3 + 3 vertices and B's 2, then covered: A's 2 and B's 2.
        #expect(coast.segmentCount == 12 - 1)
        #expect(coast.outsideSegmentCount == 8 - 1)
        let riverBatch = try #require(basemap.batches.first { $0.kind == .river })
        #expect(riverBatch.outsideSegmentCount == riverBatch.segmentCount)
        // The last outside vertex ends its strip: the prefix never draws a segment into the covered strips.
        let vertices = try #require(basemap.vertexBuffer).contents().assumingMemoryBound(to: GeoVertex.self)
        #expect(vertices[coast.firstVertex + 7].hi.w == 0)
    }

    /// LRU within the vertex budget; tiles drawn in the current or previous frame are never evicted.
    @Test func cacheEvictsLeastRecentlyUsedOutsideTheView() throws {
        let context = try #require(PPIRenderTests.context)
        let source = GridSource()
        // A tile holds 100 coast vertices (+ 100 lake on even columns): a budget of 450 holds about three.
        let cache = BasemapDetailCache(source: source, device: context.device, vertexBudget: 450, onLoad: {})
        let keys = (0..<6).map { BasemapTileKey(level: 0, x: $0, y: 0) }
        cache.beginFrame()
        cache.loadNow([keys[0], keys[1]])   // 200 + 100 vertices
        #expect(cache.resident([keys[0], keys[1]]).complete)
        // Two frames later keys[0] is drawn again; keys[1] is not.
        cache.beginFrame()
        cache.beginFrame()
        _ = cache.resident([keys[0]])
        cache.beginFrame()
        cache.loadNow([keys[2]])   // 200 more: over the budget, keys[1] goes
        #expect(cache.residentVertexCount <= 450)
        #expect(!cache.isResident(keys[1]))
        #expect(cache.isResident(keys[0]) && cache.isResident(keys[2]))
        #expect(cache.evictionCount == 1)
        // Everything in view stays, even over the budget.
        cache.beginFrame()
        let view = [keys[0], keys[2], keys[3], keys[4], keys[5]]
        _ = cache.resident(view)
        cache.loadNow(view)
        #expect(view.allSatisfy(cache.isResident))
        #expect(cache.residentVertexCount > 450)
        #expect(cache.evictionCount == 1)
        // Out of view two frames later: back within the budget.
        cache.beginFrame()
        cache.beginFrame()
        cache.loadNow([keys[1]])
        #expect(cache.residentVertexCount <= 450)
        #expect(cache.isResident(keys[1]))
    }

    /// Requests load in the background, the view's own tiles first, and report each load.
    @Test(.timeLimit(.minutes(2))) func backgroundLoadsArriveAndCallBack() async throws {
        let context = try #require(PPIRenderTests.context)
        let source = GridSource()
        let loaded = Mutex(0)
        let cache = BasemapDetailCache(source: source, device: context.device, onLoad: { loaded.withLock { $0 += 1 } })
        let view = source.tiles(level: 1, box: GeoBox(minLon: 24, minLat: 60, maxLon: 26, maxLat: 61))
        let ring = source.tiles(level: 1, box: GeoBox(minLon: 23, minLat: 59.5, maxLon: 27, maxLat: 61.5))
        cache.beginFrame()
        cache.request(ring, inView: false)
        cache.request(view, inView: true)
        // The frame path never waits: right after the request nothing (or little) is resident.
        await until { cache.resident(ring).complete }
        #expect(cache.resident(ring).complete)
        #expect(loaded.withLock { $0 } == ring.count)
        // A repeated request of resident tiles queues nothing, so nothing more can load (no wait needed to see it).
        cache.request(ring, inView: true)
        #expect(cache.pendingCount == 0 && !cache.isWorking)
        #expect(cache.loadCount == ring.count)
        #expect(source.reads.value.withLock { $0 } == ring.count)
    }

    /// A plan view: no level from afar; coarse until the first level's tiles are in; on a level change the previous
    /// level stays until every tile of the new one in view is resident; panning at a level pops tiles in.
    @Test(.timeLimit(.minutes(2))) func levelHandOverWaitsForTiles() async throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let line = (0..<4).map { SIMD2<Float>(25 + Float($0) * 0.1, 60) }
        try renderer.setBasemap(polylines: [BasemapPolylines(kind: .coastline, vertices: line, strips: [0..<4], detailCoveredStrips: 0..<1)],
                                labels: [])
        renderer.setBasemapDetail(GridSource())
        let cache = try #require(renderer.basemapDetail)
        func viewport(widthKm: Double, lon: Double = 25) -> Viewport {
            Viewport(rect: CGRect(x: 0, y: 0, width: 800, height: 600),
                     camera: Camera(centre: GeoPoint(latitude: 60, longitude: lon), metresPerPixel: widthKm * 1000 / 800))
        }
        /// Until the queued tiles are in: `detailTiles` queues them (and marks the worker busy) before it returns.
        func waitForLoads() async throws {
            await until { !cache.isWorking }
            #expect(!cache.isWorking && cache.pendingCount == 0)
        }
        cache.beginFrame()
        #expect(renderer.detailTiles(viewport(widthKm: 1000), index: 0) == nil)
        // 200 km: L0, nothing resident yet → coarse; once loaded → L0.
        cache.beginFrame()
        #expect(renderer.detailTiles(viewport(widthKm: 200), index: 0) == nil)
        try await waitForLoads()
        cache.beginFrame()
        let l0 = try #require(renderer.detailTiles(viewport(widthKm: 200), index: 0))
        #expect(l0.level == 0 && !l0.tiles.isEmpty)
        // 50 km: L1 wanted; L0 is shown until its tiles are in.
        cache.beginFrame()
        let changing = try #require(renderer.detailTiles(viewport(widthKm: 50), index: 0))
        if changing.level == 0 { #expect(!changing.tiles.isEmpty) }
        try await waitForLoads()
        cache.beginFrame()
        #expect(renderer.detailTiles(viewport(widthKm: 50), index: 0)?.level == 1)
        // Panning far at L1: the level stays (tiles pop in), never back to the coarse map.
        cache.beginFrame()
        #expect(renderer.detailTiles(viewport(widthKm: 50, lon: 28.5), index: 0)?.level == 1)
        // Outside the coverage: coarse.
        cache.beginFrame()
        #expect(renderer.detailTiles(viewport(widthKm: 50, lon: 40), index: 0) == nil)
    }
}
