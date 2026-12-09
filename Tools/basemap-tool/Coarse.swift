import Foundation

// Writing the coarse file, format version 3 (layout documented in Sources/RadarData/Basemap.swift).
//
// Every line layer is cut on a 4° × 4° grid (`ChunkGrid`); the pieces in one grid cell form a chunk, a contiguous run
// of the layer's strips with its bounding box, so a renderer can draw only the chunks its view touches instead of the
// whole world. The pieces outside `Detail.coverage` come first (chunks in row-major cell order), then those inside it,
// so `detailStripStart` still splits the layer into "outside" and "inside" and is a chunk boundary. Vertices are 16-bit
// steps of their cell (cell / 32768, 13.6 m of latitude), half the size of float32 and well below the 150–250 m
// Douglas–Peucker tolerance; cut points on cell edges are exactly q = 0 or 32768, so neighbouring chunks join without
// gaps, and every decoded coordinate is an exact float32 (integer cell corner + q × 2⁻¹³).

enum ChunkGrid {
    static let cellSize = 4.0
    static let steps = 32768.0
    static let grid = TileGrid(originLon: -180, originLat: -90, tileWidth: cellSize, tileHeight: cellSize,
                               columns: 90, rows: 45)

    /// Cell index (y × columns + x) of a point, clamped to the grid (points on the east or north edge of the world
    /// belong to the last column or row).
    static func cell(containing p: Point) -> Int {
        let x = Int(max(0, min(Double(grid.columns - 1), ((p.x - grid.originLon) / grid.tileWidth).rounded(.down))))
        let y = Int(max(0, min(Double(grid.rows - 1), ((p.y - grid.originLat) / grid.tileHeight).rounded(.down))))
        return y * grid.columns + x
    }

    static func origin(ofCell cell: Int) -> Point {
        let b = grid.tileBounds(x: cell % grid.columns, y: cell / grid.columns)
        return Point(b.minLon, b.minLat)
    }

    /// Cuts lines at the cell edges; the pieces of each cell in line order, indexed by cell.
    static func cut(_ lines: [Polyline]) -> [[Polyline]] {
        var cells = [[Polyline]](repeating: [], count: grid.columns * grid.rows)
        for line in lines {
            var current: Polyline = []
            var currentCell = -1
            grid.walk(line) { a, b, tile in
                let cell = tile ?? cell(containing: (a + b) * 0.5)
                if current.isEmpty || cell != currentCell || current.last != a {
                    if current.count >= 2 { cells[currentCell].append(current) }
                    current = [a]
                    currentCell = cell
                }
                current.append(b)
            }
            if current.count >= 2 { cells[currentCell].append(current) }
        }
        return cells
    }

    /// A point's 16-bit steps from the cell origin.
    static func quantize(_ p: Point, origin: Point) -> SIMD2<UInt16> {
        func q(_ v: Double) -> UInt16 { UInt16(max(0, min(steps, (v / cellSize * steps).rounded()))) }
        return SIMD2(q(p.x - origin.x), q(p.y - origin.y))
    }

    /// What a reader decodes from q (exact in float32).
    static func decode(_ q: SIMD2<UInt16>, origin: Point) -> SIMD2<Float> {
        let scale = Float(cellSize / steps)
        return SIMD2(Float(origin.x) + Float(q.x) * scale, Float(origin.y) + Float(q.y) * scale)
    }
}

struct CoarseChunk {
    var cell: Int
    var origin: Point
    /// Quantised strips, each ≥ 2 vertices without repeated neighbours.
    var strips: [[SIMD2<UInt16>]]
    var bounds: (minLon: Float, minLat: Float, maxLon: Float, maxLat: Float)
}

struct CoarseLayer {
    var kind: LayerKind
    /// Chunks outside the detail coverage first, then those inside; `outsideStrips` strips are outside.
    var chunks: [CoarseChunk]
    var outsideStrips: Int
    var outsideChunks: Int

    var stripCount: Int { chunks.reduce(0) { $0 + $1.strips.count } }
    var vertexCount: Int { chunks.reduce(0) { $0 + $1.strips.reduce(0) { $0 + $1.count } } }

    /// Chunks the layer's outside and inside lines (both already simplified).
    init(kind: LayerKind, outside: [Polyline], inside: [Polyline]) {
        self.kind = kind
        let outsideChunks = Self.chunks(outside)
        let insideChunks = Self.chunks(inside)
        chunks = outsideChunks + insideChunks
        outsideStrips = outsideChunks.reduce(0) { $0 + $1.strips.count }
        self.outsideChunks = outsideChunks.count
    }

    private static func chunks(_ lines: [Polyline]) -> [CoarseChunk] {
        var result: [CoarseChunk] = []
        for (cell, pieces) in ChunkGrid.cut(lines).enumerated() where !pieces.isEmpty {
            let origin = ChunkGrid.origin(ofCell: cell)
            var strips: [[SIMD2<UInt16>]] = []
            for piece in pieces {
                var q: [SIMD2<UInt16>] = []
                q.reserveCapacity(piece.count)
                for p in piece {
                    let v = ChunkGrid.quantize(p, origin: origin)
                    if q.last != v { q.append(v) }
                }
                let closed = piece.count > 3 && piece.first == piece.last
                guard q.count >= 2, !(closed && q.count < 4) else { continue }
                strips.append(q)
            }
            guard !strips.isEmpty else { continue }
            var bounds = (minLon: Float.infinity, minLat: Float.infinity, maxLon: -Float.infinity, maxLat: -Float.infinity)
            for strip in strips {
                for q in strip {
                    let v = ChunkGrid.decode(q, origin: origin)
                    bounds = (min(bounds.minLon, v.x), min(bounds.minLat, v.y), max(bounds.maxLon, v.x), max(bounds.maxLat, v.y))
                }
            }
            result.append(CoarseChunk(cell: cell, origin: origin, strips: strips, bounds: bounds))
        }
        return result
    }
}

enum CoarseWriter {
    static let version: UInt32 = 3
    static let headerSize = 128
    static let layerEntrySize = 48
    static let noIndex = UInt16.max

    /// Writes format version 3; returns the file's bytes.
    static func write(layers: [CoarseLayer], places: [PlaceBuild], countries: [String: CountryInfo], box: Box) -> Data {
        // Countries and regions the places use, sorted; names after the place names in the names block.
        let countryCodes = Array(Set(places.map(\.country).filter { !$0.isEmpty })).sorted()
        precondition(countryCodes.count < Int(noIndex))
        let countryIndex = Dictionary(uniqueKeysWithValues: countryCodes.enumerated().map { ($1, $0) })
        struct RegionKey: Hashable, Comparable {
            var country: String, name: String, code: String
            static func < (a: RegionKey, b: RegionKey) -> Bool { (a.country, a.name, a.code) < (b.country, b.name, b.code) }
        }
        let regions = Array(Set(places.filter { !$0.region.isEmpty }.map { RegionKey(country: $0.country, name: $0.region, code: $0.regionCode) })).sorted()
        precondition(regions.count < Int(noIndex))
        let regionIndex = Dictionary(uniqueKeysWithValues: regions.enumerated().map { ($1, $0) })

        var names = Data()
        func string(_ s: String) -> (offset: UInt32, length: UInt16) {
            var bytes = Data(s.utf8)
            if bytes.count > 1000 { bytes = bytes.prefix(1000) }
            let ref = (UInt32(names.count), UInt16(bytes.count))
            names.append(bytes)
            return ref
        }
        let placeNames = places.map { string($0.name) }
        let alternateNames = places.map { $0.alternateNames.isEmpty ? (UInt32(0), UInt16(0)) : string($0.alternateNames.joined(separator: "|")) }
        let regionStrings = regions.map { (string($0.name), string($0.code)) }
        let countryNames = countryCodes.map { string(countries[$0]?.name ?? "") }
        precondition(names.count < Int(UInt32.max))

        var writer = BinaryWriter()
        writer.data.append(contentsOf: Array("RVBM".utf8))
        writer.u32(version)
        writer.u32(UInt32(layers.count))
        writer.u32(UInt32(places.count))
        let placesOffsetField = writer.data.count; writer.u64(0)
        let namesOffsetField = writer.data.count; writer.u64(0)
        writer.u64(UInt64(names.count))
        writer.f32(Float(box.minLon)); writer.f32(Float(box.minLat))
        writer.f32(Float(box.maxLon)); writer.f32(Float(box.maxLat))
        writer.u32(1)                                   // vertex encoding: UInt16 steps of the chunk's cell
        writer.f32(Float(ChunkGrid.cellSize))
        writer.zeros(8)                                 // reserved
        let placeExtensionField = writer.data.count; writer.u64(0)
        writer.u32(UInt32(regions.count))
        writer.u32(UInt32(countryCodes.count))
        let regionTableField = writer.data.count; writer.u64(0)
        let countryTableField = writer.data.count; writer.u64(0)
        let fileSizeField = writer.data.count; writer.u64(0)
        writer.zeros(headerSize - writer.data.count)
        precondition(writer.data.count == headerSize)

        var fields: [(vertex: Int, strip: Int, chunk: Int)] = []
        for layer in layers {
            writer.u32(layer.kind.rawValue)
            writer.u32(UInt32(layer.stripCount))
            writer.u32(UInt32(layer.vertexCount))
            writer.u32(UInt32(layer.outsideStrips))     // detailStripStart
            let vertexField = writer.data.count; writer.u64(0)
            let stripField = writer.data.count; writer.u64(0)
            writer.u32(UInt32(layer.chunks.count))
            writer.u32(0)
            let chunkField = writer.data.count; writer.u64(0)
            fields.append((vertexField, stripField, chunkField))
        }
        precondition(writer.data.count == headerSize + layers.count * layerEntrySize)

        for (layer, field) in zip(layers, fields) {
            writer.align()
            writer.patch64(at: field.vertex, UInt64(writer.data.count))
            for chunk in layer.chunks {
                for strip in chunk.strips {
                    for q in strip { writer.u16(q.x); writer.u16(q.y) }
                }
            }
            writer.align()
            writer.patch64(at: field.strip, UInt64(writer.data.count))
            var start: UInt32 = 0
            writer.u32(0)
            for chunk in layer.chunks {
                for strip in chunk.strips {
                    start += UInt32(strip.count)
                    writer.u32(start)
                }
            }
            writer.align()
            writer.patch64(at: field.chunk, UInt64(writer.data.count))
            var firstStrip: UInt32 = 0
            for chunk in layer.chunks {
                writer.u32(firstStrip)
                writer.u32(UInt32(chunk.strips.count))
                writer.f32(Float(chunk.origin.x)); writer.f32(Float(chunk.origin.y))
                writer.f32(chunk.bounds.minLon); writer.f32(chunk.bounds.minLat)
                writer.f32(chunk.bounds.maxLon); writer.f32(chunk.bounds.maxLat)
                firstStrip += UInt32(chunk.strips.count)
            }
        }

        writer.align()
        writer.patch64(at: placesOffsetField, UInt64(writer.data.count))
        for (place, ref) in zip(places, placeNames) {
            writer.f32(Float(place.point.x)); writer.f32(Float(place.point.y))
            writer.u16(UInt16(max(0, min(Int(UInt16.max), place.rank)))); writer.u16(ref.length); writer.u32(ref.offset)
        }
        writer.align()
        writer.patch64(at: placeExtensionField, UInt64(writer.data.count))
        for (place, alternates) in zip(places, alternateNames) {
            writer.u32(UInt32(max(0, min(Int(UInt32.max), place.population))))
            let region = place.region.isEmpty ? nil : regionIndex[RegionKey(country: place.country, name: place.region, code: place.regionCode)]
            writer.u16(region.map(UInt16.init) ?? noIndex)
            writer.u16(countryIndex[place.country].map(UInt16.init) ?? noIndex)
            writer.u32(alternates.0); writer.u16(alternates.1); writer.u16(UInt16(max(0, min(Int(UInt16.max), place.kind))))
        }
        writer.align()
        writer.patch64(at: regionTableField, UInt64(writer.data.count))
        for (name, code) in regionStrings {
            writer.u32(name.offset); writer.u16(name.length); writer.u16(code.length); writer.u32(code.offset); writer.u32(0)
        }
        writer.align()
        writer.patch64(at: countryTableField, UInt64(writer.data.count))
        for (code, name) in zip(countryCodes, countryNames) {
            writer.u32(name.offset); writer.u16(name.length)
            writer.data.append(contentsOf: Array(code.utf8.prefix(2)))
            let alpha3 = Array((countries[code]?.alpha3 ?? "").utf8.prefix(3))
            writer.data.append(contentsOf: alpha3 + [UInt8](repeating: 0, count: 3 - alpha3.count))
            writer.zeros(5)
        }
        writer.align()
        writer.patch64(at: namesOffsetField, UInt64(writer.data.count))
        writer.data.append(names)
        writer.align()
        writer.patch64(at: fileSizeField, UInt64(writer.data.count))
        return writer.data
    }
}
