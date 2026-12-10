import CoreGraphics
import Foundation
import RadarModel
import simd
import Testing
@testable import RadarRender

/// The global basemap is drawn by chunk and its place names found by 4° cell: what a view draws must not change.
@Suite(.serialized) struct BasemapCullingTests {
    /// A 4°-grid chunk (cap from its vertices, as RadarData's).
    private static func chunked(_ kind: BasemapLineKind, cells: [(lat: Float, lon: Float)], coveredFrom: Int? = nil)
        -> BasemapPolylines {
        var vertices: [SIMD2<Float>] = []
        var strips: [Range<Int>] = []
        for cell in cells {
            // Two short strips per cell: a diagonal and a horizontal line.
            let start = vertices.count
            vertices += [SIMD2(cell.lon + 0.5, cell.lat + 0.5), SIMD2(cell.lon + 1.5, cell.lat + 1.5), SIMD2(cell.lon + 3, cell.lat + 3)]
            strips.append(start..<vertices.count)
            vertices += [SIMD2(cell.lon + 0.2, cell.lat + 2), SIMD2(cell.lon + 3.8, cell.lat + 2)]
            strips.append((start + 3)..<vertices.count)
        }
        let parts = (0..<cells.count).map { (2 * $0)..<(2 * $0 + 2) }
        let chunks = BasemapPolylines.boundsChunks(vertices: vertices, strips: strips, parts: parts)
        let covered = coveredFrom.map { (2 * $0)..<strips.count }
        return BasemapPolylines(kind: kind, vertices: vertices, strips: strips, detailCoveredStrips: covered, chunks: chunks)
    }

    @Test func chunksAreRecordedInBufferOrderAndCulledByCap() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        // Europe, Oklahoma, and two cells of the coast inside the detail coverage.
        let coast = Self.chunked(.coastline, cells: [(60, 20), (60, 24), (32, -100), (60, 28), (64, 28)], coveredFrom: 3)
        try renderer.setBasemap(polylines: [coast], labels: [])
        let basemap = try #require(renderer.basemap)
        let batch = try #require(basemap.batches.first { $0.kind == .coastline })
        #expect(batch.chunks.count == 5)
        #expect(batch.segmentCount == 5 * 5 - 1)
        #expect(batch.outsideSegmentCount == 3 * 5 - 1)
        // Contiguous, ascending, outside first; every chunk ends a strip.
        let vertices = try #require(basemap.vertexBuffer).contents().assumingMemoryBound(to: GeoVertex.self)
        var next = batch.firstVertex
        for (i, chunk) in batch.chunks.enumerated() {
            #expect(chunk.first == next)
            #expect(chunk.count == 5)
            #expect(chunk.covered == (i >= 3))
            #expect(vertices[chunk.first + chunk.count - 1].hi.w == 0)
            next += chunk.count
        }
        // A 300 km view over Helsinki-ish (60.2 N 24.9 E): only the 60/24 cell, plus its neighbours within reach.
        let helsinki = Sphere.unitVector(GeoPoint(latitude: 61.5, longitude: 26))
        let near = BasemapResources.visibleRanges(batch, centre: helsinki, angle: 150_000 / Sphere.radius, includingCovered: true)
        let nearChunks = batch.chunks.filter { c in near.contains { $0.contains(c.first) } }
        #expect(!nearChunks.isEmpty)
        #expect(!nearChunks.contains { $0.first == batch.chunks[2].first }, "Oklahoma is not in a Finnish view")
        // Merged: adjacent chunks give one range.
        let all = BasemapResources.visibleRanges(batch, centre: helsinki, angle: .pi, includingCovered: true)
        #expect(all == [batch.firstVertex..<(batch.firstVertex + 25)])
        // Replaced by a detail level: the covered chunks go.
        let outside = BasemapResources.visibleRanges(batch, centre: helsinki, angle: .pi, includingCovered: false)
        #expect(outside == [batch.firstVertex..<(batch.firstVertex + 15)])
        // Oklahoma alone.
        let okc = Sphere.unitVector(GeoPoint(latitude: 33.5, longitude: -98.5))
        #expect(BasemapResources.visibleRanges(batch, centre: okc, angle: 300_000 / Sphere.radius, includingCovered: true)
                == [batch.chunks[2].first..<(batch.chunks[2].first + 5)])
    }

    /// Every vertex lies in its chunk's cap, so the cap test never drops a visible line.
    @Test func computedCapsHoldTheirVertices() {
        let line = Self.chunked(.border, cells: [(60, 20), (-40, 170), (80, -10), (0, -180)])
        for layerChunk in line.cullingChunks {
            for s in line.strips[layerChunk.strips] {
                for v in line.vertices[s] {
                    let u = Sphere.unitVector(GeoPoint(latitude: Double(v.y), longitude: Double(v.x)))
                    #expect(acos(min(1, simd_dot(u, layerChunk.capCentre))) <= layerChunk.capRadius + 1e-9)
                }
            }
        }
        // Without chunks: one per part around the detail coverage.
        let plain = BasemapPolylines(kind: .lake, vertices: line.vertices, strips: line.strips, detailCoveredStrips: 2..<4)
        #expect(plain.chunks.isEmpty)
        #expect(plain.cullingChunks.map(\.strips) == [0..<2, 2..<4, 4..<8])
    }

    /// The chunked buffer draws exactly what drawing every vertex did.
    @Test func culledDrawingMatchesDrawingEverything() throws {
        let context = try #require(PPIRenderTests.context)
        let cells: [(lat: Float, lon: Float)] = [(56, 20), (60, 20), (60, 24), (60, 28), (64, 24), (-30, 140), (32, -100)]
        let chunked = Self.chunked(.coastline, cells: cells)
        let whole = BasemapPolylines(kind: .coastline, vertices: chunked.vertices, strips: chunked.strips,
                                     chunks: [BasemapPolylineChunk(strips: 0..<chunked.strips.count, capCentre: SIMD3(0, 0, 1),
                                                                   capRadius: .pi)])
        let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 100, rangeStep: 1000,
                                                       moments: [.dbzh: Synthetic.moment(.dbzh, plane: Synthetic.plane(rays: 360, bins: 100) { _, _ in 0 },
                                                                                          gain: 0.01, offset: -20)])])
        let gpu = try GPUVolume.upload(volume, context: context)
        var images: [ImagePixels] = []
        for polylines in [chunked, whole] {
            let renderer = try Renderer(context: context, uiScale: 1)
            try renderer.setBasemap(polylines: [polylines], labels: [])
            let camera = Camera(centre: GeoPoint(latitude: 61.5, longitude: 25), metresPerPixel: 1_200)
            var viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 640, height: 480), camera: camera,
                                    layers: [PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: ColorScales.reflectivity)],
                                    title: "", titleDetail: "")
            viewport.overlays.rangeRings = false
            viewport.overlays.colorBar = false
            images.append(try ImagePixels(renderer.renderImage(Scene(viewports: [viewport]), width: 640, height: 480)))
        }
        #expect(images[0].bytes == images[1].bytes)
        #expect(images[0].distinctColours > 2, "the lines were drawn")
    }

    /// The 4° cell index finds what a scan of every place finds, in rank order, and names are laid out only when drawn.
    @Test func placeCellsMatchAScanOfEveryPlace() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        var random = SystemRandomNumberGenerator()
        var labels: [BasemapLabel] = []
        for i in 0..<4000 {
            let lat = Float.random(in: -89...89, using: &random), lon = Float.random(in: -180..<180, using: &random)
            labels.append(BasemapLabel(name: "P\(i)", longitude: lon, latitude: lat, rank: Int.random(in: 0...13, using: &random)))
        }
        // Dense around Oklahoma City and across the antimeridian.
        for i in 0..<500 {
            labels.append(BasemapLabel(name: "OK\(i)", longitude: -97.5 + Float.random(in: -3...3, using: &random),
                                       latitude: 35.5 + Float.random(in: -2...2, using: &random), rank: Int.random(in: 6...13, using: &random)))
            labels.append(BasemapLabel(name: "AM\(i)", longitude: Float.random(in: -1...1, using: &random) < 0 ? 179.5 : -179.5,
                                       latitude: Float.random(in: -10...10, using: &random), rank: Int.random(in: 0...13, using: &random)))
        }
        try renderer.setBasemap(polylines: [], labels: labels)
        let basemap = try #require(renderer.basemap)
        #expect(basemap.laidOutRunCount == 0)
        let views: [(GeoPoint, Double, Int)] = [
            (GeoPoint(latitude: 35.47, longitude: -97.52), 150_000, 7), (GeoPoint(latitude: 35.47, longitude: -97.52), 50_000, .max),
            (GeoPoint(latitude: 60.17, longitude: 24.94), 300_000, 9), (GeoPoint(latitude: 0, longitude: 180), 400_000, .max),
            (GeoPoint(latitude: 78, longitude: 15), 800_000, .max), (GeoPoint(latitude: 40, longitude: -100), 4_000_000, 3),
            (GeoPoint(latitude: -88, longitude: 0), 300_000, .max),
        ]
        for (centre, radius, maxRank) in views {
            let u = Sphere.unitVector(centre)
            let angle = radius / Sphere.radius
            let found = basemap.candidatePlaces(centre: u, angle: angle, maxRank: maxRank)
            let scan = basemap.places.indices.filter {
                basemap.places[$0].rank <= maxRank && simd_dot(basemap.places[$0].unitVector, u) >= cos(angle)
            }
            #expect(found == scan, "\(centre) \(radius) m: \(found.count) found, \(scan.count) by scanning")
        }
        let run = basemap.run(3)
        #expect(run.width > 0)
        #expect(basemap.laidOutRunCount == 1)
        // Rank order, the given order within a rank.
        #expect(zip(basemap.places, basemap.places.dropFirst()).allSatisfy { $0.rank <= $1.rank })
    }

    /// The fine tier of place names arrives after the first frame: the names are replaced, the lines kept (the same
    /// GPU buffer), and names in characters the atlas lacked can be drawn.
    @Test func placeNamesAreReplacedKeepingTheLines() throws {
        let context = try #require(PPIRenderTests.context)
        let renderer = try Renderer(context: context, uiScale: 1)
        let coast = Self.chunked(.coastline, cells: [(60, 20), (60, 24)], coveredFrom: nil)
        let first = [BasemapLabel(name: "Tampere", longitude: 23.76, latitude: 61.5, rank: 4)]
        try renderer.setBasemap(polylines: [coast], labels: first)
        let before = try #require(renderer.basemap)
        let fine = first + [BasemapLabel(name: "Killo", longitude: 23.69, latitude: 61.47, rank: 16),
                            BasemapLabel(name: "Näsijärvi", longitude: 23.76, latitude: 61.7, rank: 9, isWater: true),
                            BasemapLabel(name: "Ŋuorggam", longitude: 27.2, latitude: 69.9, rank: 16)]
        let prepared = PreparedBasemapLabels(fine)
        #expect(prepared.count == 4)
        try renderer.setBasemapLabels(prepared)
        let after = try #require(renderer.basemap)
        #expect(after.vertexBuffer === before.vertexBuffer && after.batches.count == before.batches.count)
        #expect(after.places.map(\.name) == ["Tampere", "Näsijärvi", "Killo", "Ŋuorggam"], "by rank, given order within a rank")
        #expect(after.places[1].isWater)
        #expect(after.run(3).width > 0 && after.laidOutRunCount == 1)
        #expect(BasemapResources.characters(in: fine).isSuperset(of: ["Ŋ", "ä", "K"]))
    }

    @Test func creditWrapsBetweenItsParts() {
        let credit = "© OpenStreetMap contributors, Overture Maps Foundation · Natural Earth · GeoNames (CC BY 4.0)"
        let measure = { (s: String) in Float(s.count) * 6 }
        #expect(Renderer.wrapCredit(credit, width: 1000, measure: measure) == [credit])
        let lines = Renderer.wrapCredit(credit, width: 360, measure: measure)
        #expect(lines == ["© OpenStreetMap contributors, Overture Maps Foundation ·", "Natural Earth · GeoNames (CC BY 4.0)"])
        // A part wider than the line is broken between its words; only a single word wider than the line runs past it.
        let narrow = Renderer.wrapCredit(credit, width: 60, measure: measure)
        #expect(narrow.allSatisfy { measure($0) <= 60 || !$0.replacingOccurrences(of: " ·", with: "").contains(" ") }, "\(narrow)")
        #expect(narrow.joined(separator: " ").split(separator: " ") == credit.split(separator: " "))
    }
}
