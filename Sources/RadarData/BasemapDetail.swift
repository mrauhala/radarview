// High-detail basemap for the Nordic/Baltic region: OpenStreetMap coastline (land polygons from osmdata.openstreetmap.de),
// lakes and major rivers (OpenStreetMap water polygons and waterway=river lines as distributed by Overture Maps) and
// country and region borders (the land parts of OpenStreetMap boundaries as distributed by Overture Maps), all ODbL,
// "© OpenStreetMap contributors"; preprocessed by `Tools/basemap-tool` into `Resources/basemap-detail.bin`. Several
// levels of detail, each cut into a regular grid of lon/lat tiles. The file is memory-mapped; opening it reads the
// header and the level tables only, and a tile's bytes are touched only when that tile is asked for.
//
// File format "RVBD", version 3 (version 2 is still read; the basemap format family, the coarse file is "RVBM"
// version 2). All integers and floats little-endian; offsets are bytes from the start of the file; every block starts
// on an 8-byte boundary.
//
//   offset size  field
//   0      4     magic "RVBD"
//   4      4     UInt32 version = 3
//   8      4     UInt32 levelCount
//   12     4     UInt32 attributionByteCount
//   16     8     UInt64 attributionOffset → UTF-8 text, not terminated
//   24     16    Float32 × 4 coverage: minLon, minLat, maxLon, maxLat (degrees)
//   40     8     UInt64 file byte count (a shorter file is rejected as truncated)
//   48     8     UInt64 levelExtensionOffset → levelCount × 32-byte entries, below (version 2: reserved, 0)
//   56     8     reserved (0)
//   64     64×n  level table, coarsest level first, one 64-byte entry per level:
//                  +0  Float32 toleranceMeters      Douglas–Peucker tolerance of the coastline (a Visvalingam–Whyatt
//                                                   level: its nominal tolerance, comparable detail)
//                  +4  Float32 maxViewWidthKm       use this level when the view is narrower than this
//                  +8  Float32 minIslandAreaKm2     sea islands smaller than this were dropped
//                  +12 Float32 minLakeAreaKm2       lakes smaller than this were dropped
//                  +16 Float32 originLon            south-west corner of tile (0, 0)
//                  +20 Float32 originLat
//                  +24 Float32 tileWidth            degrees of longitude
//                  +28 Float32 tileHeight           degrees of latitude
//                  +32 UInt32 columns               x = 0 ..< columns, west to east
//                  +36 UInt32 rows                  y = 0 ..< rows, south to north
//                  +40 UInt64 tileTableOffset → rows × columns × 16-byte entries, index y × columns + x
//                  +48 UInt32 vertexCount (all tiles; informational)
//                  +52 Float32 lakeToleranceMeters  Douglas–Peucker tolerance of lake shores (nominal, as above)
//                  +56 UInt32 stripCount (all tiles; informational)
//                  +60 UInt32 vertexEncoding: 1 = UInt16 tile-relative, below (the only encoding)
//   level extension entry (version 3, 32 bytes, same order as the level table):
//                  +0  UInt32 shoreSimplification   0 = Douglas–Peucker; 1 = Visvalingam–Whyatt for the shores whose
//                                                   area threshold below is non-zero
//                  +4  Float32 coastAreaM2          Visvalingam–Whyatt effective-area threshold of the coastline
//                  +8  Float32 lakeAreaM2           the same for lake shores
//                  +12 Float32 borderToleranceMeters Douglas–Peucker tolerance of borders and region borders
//                  +16 Float32 riverToleranceMeters Douglas–Peucker tolerance of rivers
//                  +20 Float32 minRiverLengthKm     rivers belong to river systems at least this long
//                  +24 UInt32 kindMask              bit (1 << kind code) for every kind in the level's tiles
//                  +28 UInt32 reserved (0)
//   tile table entry (16 bytes): UInt64 recordOffset (0 = empty tile), UInt32 vertexCount, UInt32 layerCount
//   tile record at recordOffset: layerCount × 32-byte layer entries, the layout of the coarse file's layer table:
//                  +0  UInt32 kind (0 coastline, 1 border, 2 lake, 3 river, 4 regionBorder; unknown kinds skipped;
//                      version 2 files have coastline and lake only)
//                  +4  UInt32 stripCount
//                  +8  UInt32 vertexCount
//                  +12 UInt32 reserved (0)
//                  +16 UInt64 vertexOffset → vertexCount × (UInt16 qx, UInt16 qy)
//                  +24 UInt64 stripOffset  → (stripCount + 1) × UInt32 starts, as in the coarse file
//                followed by the layers' vertex blocks back to back, then their strip blocks.
//
// Vertex encoding 1: longitude = tileMinLon + qx × tileWidth / 32768, latitude = tileMinLat + qy × tileHeight / 32768,
// qx, qy in 0…32768, where tileMinLon = originLon + x × tileWidth. Tile sizes and origins are multiples of powers of
// two (0.25°, 0.5°, 1°, 2°), so every product and sum is exact and every decoded value is an exact float32: decoding
// in float32, in double, with or without fused multiply-add, gives the same bits. Resolution is tile size / 32768
// (0.85 m on the finest level, 3.4 m on the coarsest), far below every level's tolerance, and the file is half the
// size of float32 vertices. A line leaving a tile is cut exactly on the tile edge (q = 0 or 32768) and the
// neighbouring tile's piece starts at the bit-identical point, so tiles join without gaps or overlaps.
//
// Version 3 changes: the level extension table; tiles also carry borders (1), rivers (3) and region borders (4); the
// two coarser levels simplify shores with Visvalingam–Whyatt. The tile layout is unchanged.

import Accelerate
import Foundation

/// A tile of one detail level: column `x` (west → east) and row `y` (south → north) of that level's grid.
public struct BasemapTileID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var level: Int
    public var x: Int
    public var y: Int

    public init(level: Int, x: Int, y: Int) {
        self.level = level
        self.x = x
        self.y = y
    }

    public static func < (a: BasemapTileID, b: BasemapTileID) -> Bool {
        (a.level, a.y, a.x) < (b.level, b.y, b.x)
    }

    public var description: String { "L\(level)/\(x)/\(y)" }
}

/// A detail tile's vertices as stored in the file, 4 bytes each: (qx, qy) steps of 1/32768 of the tile from its
/// south-west corner. longitude = origin.x + Float(qx) × scale.x, latitude = origin.y + Float(qy) × scale.y, exact in
/// float32. `BasemapDetail.layers(for:)` decodes the same data to float32 (lon, lat).
public struct BasemapQuantizedTile: Sendable {
    public struct Layer: Sendable {
        public var kind: BasemapLayer.Kind
        /// This layer's vertices in the tile's `vertices`.
        public var vertexRange: Range<Int>
        /// Each range is one polyline, as indices into the tile's `vertices` (not relative to `vertexRange`).
        public var strips: [Range<Int>]
    }

    public var id: BasemapTileID
    /// The tile's south-west corner (degrees).
    public var origin: SIMD2<Float>
    /// Degrees per quantisation step: tile width and height / 32768 (powers of two).
    public var scale: SIMD2<Float>
    /// All layers' vertices back to back.
    public var vertices: [SIMD2<UInt16>]
    public var layers: [Layer]

    /// The (longitude, latitude) a quantised vertex stands for.
    public func decode(_ q: SIMD2<UInt16>) -> SIMD2<Float> {
        origin + SIMD2<Float>(q) * scale
    }
}

/// The detail levels of `basemap-detail.bin`. Value type over the memory-mapped file: cheap to copy, immutable, and
/// every method is safe to call from any thread.
public struct BasemapDetail: Sendable {
    public struct Level: Sendable {
        /// How a level's coastline and lake shores were simplified.
        public enum ShoreSimplification: Sendable, Equatable {
            /// Douglas–Peucker with `toleranceMeters` / `lakeToleranceMeters`.
            case douglasPeucker
            /// Visvalingam–Whyatt with `coastAreaThresholdM2` / `lakeAreaThresholdM2` (a shore whose threshold is 0
            /// used Douglas–Peucker): small islands keep their shape instead of turning into stars.
            case visvalingamWhyatt
        }

        public var index: Int
        /// Douglas–Peucker tolerance of the coastline; for a Visvalingam–Whyatt level, its nominal tolerance
        /// (comparable detail).
        public var toleranceMeters: Double
        /// Douglas–Peucker tolerance of lake shores (coarser than the coast); nominal for Visvalingam–Whyatt.
        public var lakeToleranceMeters: Double
        public var shoreSimplification: ShoreSimplification = .douglasPeucker
        /// Visvalingam–Whyatt effective-area thresholds in m² (0: Douglas–Peucker).
        public var coastAreaThresholdM2: Double = 0
        public var lakeAreaThresholdM2: Double = 0
        /// Douglas–Peucker tolerances of borders (country and region) and rivers; 0 when the level has none.
        public var borderToleranceMeters: Double = 0
        public var riverToleranceMeters: Double = 0
        /// Rivers in the tiles belong to river systems at least this long.
        public var minRiverLengthKm: Double = 0
        /// The kinds the level's tiles carry. Version 2 files: coastline and lake. Inside the coverage, these replace
        /// the coarse layers' `detailCoveredStrips` of the same kinds.
        public var kinds: Set<BasemapLayer.Kind> = [.coastline, .lake]
        /// Use this level when the view is narrower than this (the longer side of the view, in km).
        public var maxViewWidthKm: Double
        /// Sea islands (and enclosed sea water) smaller than this were dropped.
        public var minIslandAreaKm2: Double
        /// Lakes smaller than this were dropped, with their islands.
        public var minLakeAreaKm2: Double
        public var originLon: Double
        public var originLat: Double
        /// Tile size in degrees.
        public var tileWidth: Double
        public var tileHeight: Double
        public var columns: Int
        public var rows: Int
        /// Totals over all tiles.
        public var vertexCount: Int
        public var stripCount: Int
        let tableOffset: Int
    }

    /// Coarsest first; `maxViewWidthKm` decreases with the index.
    public var levels: [Level]
    public var coverage: (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double)
    /// Credit for this file's data; `Basemap.attribution` covers both basemap files.
    public var attribution: String
    private let storage: Data

    /// The finest level the view needs: the level with the smallest `maxViewWidthKm` that is still larger than
    /// `viewWidthKm`, or nil when the view is wider than every level (draw the coarse basemap alone).
    public func level(forViewWidthKm viewWidthKm: Double) -> Level? {
        levels.filter { viewWidthKm < $0.maxViewWidthKm }.min { $0.maxViewWidthKm < $1.maxViewWidthKm }
    }

    /// True if the box meets the detail coverage.
    public func covers(minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) -> Bool {
        minLon <= coverage.maxLon && maxLon >= coverage.minLon && minLat <= coverage.maxLat && maxLat >= coverage.minLat
    }

    /// The non-empty tiles of `level` intersecting the box (degrees), sorted south to north, west to east. Cheap
    /// (no tile data is read); empty outside the coverage or for an unknown level.
    public func tiles(level: Int, minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) -> [BasemapTileID] {
        guard levels.indices.contains(level), minLon <= maxLon, minLat <= maxLat,
              minLon.isFinite, maxLon.isFinite, minLat.isFinite, maxLat.isFinite else { return [] }
        let l = levels[level]
        let x0 = Int(max(0, ((minLon - l.originLon) / l.tileWidth).rounded(.down)))
        let x1 = Int(min(Double(l.columns - 1), ((maxLon - l.originLon) / l.tileWidth).rounded(.down)))
        let y0 = Int(max(0, ((minLat - l.originLat) / l.tileHeight).rounded(.down)))
        let y1 = Int(min(Double(l.rows - 1), ((maxLat - l.originLat) / l.tileHeight).rounded(.down)))
        guard x0 <= x1, y0 <= y1 else { return [] }
        var result: [BasemapTileID] = []
        storage.withUnsafeBytes { raw in
            for y in y0...y1 {
                for x in x0...x1 {
                    let entry = l.tableOffset + 16 * (y * l.columns + x)
                    if raw.loadUnaligned(fromByteOffset: entry, as: UInt64.self) != 0 {
                        result.append(BasemapTileID(level: level, x: x, y: y))
                    }
                }
            }
        }
        return result
    }

    /// The tile's extent in degrees. Every vertex of the tile lies inside it (edges included).
    public func bounds(of tile: BasemapTileID) -> (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) {
        guard levels.indices.contains(tile.level) else { return (0, 0, 0, 0) }
        let l = levels[tile.level]
        let minLon = l.originLon + Double(tile.x) * l.tileWidth, minLat = l.originLat + Double(tile.y) * l.tileHeight
        return (minLon, minLat, minLon + l.tileWidth, minLat + l.tileHeight)
    }

    /// Number of vertices in the tile (all layers), without reading its data: for GPU cache budgeting.
    public func vertexCount(of tile: BasemapTileID) -> Int {
        guard let entry = tableEntry(tile) else { return 0 }
        return storage.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: entry + 8, as: UInt32.self))) }
    }

    /// The tile's polylines, one layer per kind (coastline, lake), vertices as float32 (lon, lat) in degrees, ready
    /// to convert and upload. Reads only this tile's bytes from the mapped file (a vectorised bulk decode of 4 bytes
    /// per vertex). Empty for an empty or unknown tile; a damaged layer is skipped.
    public func layers(for tile: BasemapTileID) -> [BasemapLayer] {
        guard let entry = tableEntry(tile) else { return [] }
        let l = levels[tile.level]
        let bounds = bounds(of: tile)
        return storage.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [BasemapLayer] in
            let reader = Basemap.Reader(raw: raw)
            guard let record = try? reader.offset(entry), record != 0,
                  let layerCount = try? Int(reader.u32(entry + 12)), layerCount <= 16 else { return [] }
            var layers: [BasemapLayer] = []
            layers.reserveCapacity(layerCount)
            for index in 0..<layerCount {
                let e = record + index * Basemap.layerEntrySize
                guard let kindCode = try? reader.u32(e), let kind = BasemapLayer.Kind(code: kindCode),
                      let stripCount = try? Int(reader.u32(e + 4)), let vertexCount = try? Int(reader.u32(e + 8)),
                      let vertexOffset = try? reader.offset(e + 16), let stripOffset = try? reader.offset(e + 24),
                      let vertexBytes = try? reader.span(vertexOffset, count: vertexCount, stride: 4),
                      let startBytes = try? reader.span(stripOffset, count: stripCount + 1, stride: 4) else { continue }

                var strips: [Range<Int>] = []
                strips.reserveCapacity(stripCount)
                var previous = Int(UInt32(littleEndian: startBytes.loadUnaligned(as: UInt32.self)))
                guard previous == 0, stripCount > 0 else { continue }
                var valid = true
                for i in 1...stripCount {
                    let next = Int(UInt32(littleEndian: startBytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                    guard next >= previous, next <= vertexCount else { valid = false; break }
                    strips.append(previous..<next)
                    previous = next
                }
                guard valid, previous == vertexCount else { continue }

                let vertices = [SIMD2<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initialized in
                    initialized = vertexCount
                    guard vertexCount > 0, let output = buffer.baseAddress, let input = vertexBytes.baseAddress else { return }
                    let floats = UnsafeMutableRawPointer(output).assumingMemoryBound(to: Float.self)
                    let n = vDSP_Length(vertexCount)
                    var base = (Float(bounds.minLon), Float(bounds.minLat))
                    var scale = (Float(l.tileWidth / 32768), Float(l.tileHeight / 32768))
                    if Int(bitPattern: input) % 2 == 0 {
                        // Bulk: UInt16 → Float, then q × scale + base, per component (stride 2). All exact.
                        let q = input.assumingMemoryBound(to: UInt16.self)
                        vDSP_vfltu16(q, 2, floats, 2, n)
                        vDSP_vfltu16(q + 1, 2, floats + 1, 2, n)
                        vDSP_vsmsa(floats, 2, &scale.0, &base.0, floats, 2, n)
                        vDSP_vsmsa(floats + 1, 2, &scale.1, &base.1, floats + 1, 2, n)
                    } else {
                        for i in 0..<vertexCount {
                            let packed = UInt32(littleEndian: vertexBytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                            output[i] = SIMD2(base.0 + Float(packed & 0xFFFF) * scale.0, base.1 + Float(packed >> 16) * scale.1)
                        }
                    }
                }
                // One chunk with the tile's bounds (a tile is already the unit a renderer culls by).
                let chunk = BasemapChunk(strips: 0..<strips.count, vertices: 0..<vertexCount,
                                         minLon: Float(bounds.minLon), minLat: Float(bounds.minLat),
                                         maxLon: Float(bounds.maxLon), maxLat: Float(bounds.maxLat))
                layers.append(BasemapLayer(kind: kind, vertices: vertices, strips: strips, chunks: [chunk]))
            }
            return layers
        }
    }

    /// The tile exactly as stored: 4 bytes per vertex, for uploading to the GPU as is and decoding in a shader.
    /// All layers' vertices back to back in one array (one upload per tile); each layer's strips index that array.
    /// Decoding `origin + SIMD2<Float>(q) * scale` gives bit-identical results to `layers(for:)` (every product and
    /// sum is exact in float32, with or without fused multiply-add). Nil for an empty or unknown tile; a damaged
    /// layer is skipped.
    public func quantizedTile(_ tile: BasemapTileID) -> BasemapQuantizedTile? {
        guard let entry = tableEntry(tile) else { return nil }
        let l = levels[tile.level]
        let bounds = bounds(of: tile)
        return storage.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> BasemapQuantizedTile? in
            let reader = Basemap.Reader(raw: raw)
            guard let record = try? reader.offset(entry), record != 0,
                  let layerCount = try? Int(reader.u32(entry + 12)), layerCount <= 16 else { return nil }
            var vertices: [SIMD2<UInt16>] = []
            vertices.reserveCapacity(vertexCount(of: tile))
            var layers: [BasemapQuantizedTile.Layer] = []
            for index in 0..<layerCount {
                let e = record + index * Basemap.layerEntrySize
                guard let kindCode = try? reader.u32(e), let kind = BasemapLayer.Kind(code: kindCode),
                      let stripCount = try? Int(reader.u32(e + 4)), let vertexCount = try? Int(reader.u32(e + 8)),
                      let vertexOffset = try? reader.offset(e + 16), let stripOffset = try? reader.offset(e + 24),
                      let vertexBytes = try? reader.span(vertexOffset, count: vertexCount, stride: 4),
                      let startBytes = try? reader.span(stripOffset, count: stripCount + 1, stride: 4),
                      stripCount > 0 else { continue }
                let first = vertices.count
                var strips: [Range<Int>] = []
                strips.reserveCapacity(stripCount)
                var previous = Int(UInt32(littleEndian: startBytes.loadUnaligned(as: UInt32.self)))
                guard previous == 0 else { continue }
                var valid = true
                for i in 1...stripCount {
                    let next = Int(UInt32(littleEndian: startBytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                    guard next >= previous, next <= vertexCount else { valid = false; break }
                    strips.append((first + previous)..<(first + next))
                    previous = next
                }
                guard valid, previous == vertexCount else { continue }
                // The file's (UInt16 qx, UInt16 qy) little-endian pairs have the layout of SIMD2<UInt16> on this
                // (little-endian, checked when opening) host: one bulk copy.
                vertices.append(contentsOf: repeatElement(SIMD2<UInt16>(0, 0), count: vertexCount))
                if vertexCount > 0, let source = vertexBytes.baseAddress {
                    vertices.withUnsafeMutableBytes { $0.baseAddress?.advanced(by: first * 4).copyMemory(from: source, byteCount: vertexCount * 4) }
                }
                layers.append(BasemapQuantizedTile.Layer(kind: kind, vertexRange: first..<vertices.count, strips: strips))
            }
            guard !layers.isEmpty else { return nil }
            return BasemapQuantizedTile(
                id: tile, origin: SIMD2(Float(bounds.minLon), Float(bounds.minLat)),
                scale: SIMD2(Float(l.tileWidth / 32768), Float(l.tileHeight / 32768)),
                vertices: vertices, layers: layers)
        }
    }

    /// Byte offset of the tile's table entry if the tile exists and is not empty.
    private func tableEntry(_ tile: BasemapTileID) -> Int? {
        guard levels.indices.contains(tile.level) else { return nil }
        let l = levels[tile.level]
        guard (0..<l.columns).contains(tile.x), (0..<l.rows).contains(tile.y) else { return nil }
        let entry = l.tableOffset + 16 * (tile.y * l.columns + tile.x)
        let record = storage.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: entry, as: UInt64.self) }
        return record == 0 ? nil : entry
    }

    init(storage: Data) throws {
        guard 1.littleEndian == 1 else { throw RadarDataError.basemap(reason: "big-endian hosts are not supported") }
        self.storage = storage
        var levels: [Level] = []
        var coverage = (minLon: 0.0, minLat: 0.0, maxLon: 0.0, maxLat: 0.0)
        var attribution = ""
        try storage.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let reader = Basemap.Reader(raw: raw)
            guard raw.count >= 64, Array(raw.prefix(4)) == Basemap.detailMagic else {
                throw RadarDataError.basemap(reason: "not a basemap detail file")
            }
            let fileVersion = try reader.u32(4)
            guard fileVersion == 2 || fileVersion == Basemap.detailVersion else {
                throw RadarDataError.basemap(reason: "unsupported detail version \(fileVersion)")
            }
            guard try reader.offset(40) == raw.count else {
                throw RadarDataError.basemap(reason: "detail file is truncated or has trailing bytes")
            }
            let levelCount = Int(try reader.u32(8))
            let attributionBytes = try reader.span(try reader.offset(16), count: Int(try reader.u32(12)), stride: 1)
            attribution = String(decoding: attributionBytes, as: UTF8.self)
            coverage = (Double(try reader.f32(24)), Double(try reader.f32(28)),
                        Double(try reader.f32(32)), Double(try reader.f32(36)))
            _ = try reader.span(64, count: levelCount, stride: 64)
            let extensionOffset = fileVersion >= 3 ? try reader.offset(48) : 0
            if fileVersion >= 3 { _ = try reader.span(extensionOffset, count: levelCount, stride: 32) }
            for index in 0..<levelCount {
                let e = 64 + index * 64
                let columns = Int(try reader.u32(e + 32)), rows = Int(try reader.u32(e + 36))
                let tableOffset = try reader.offset(e + 40)
                guard try reader.u32(e + 60) == 1 else {
                    throw RadarDataError.basemap(reason: "level \(index): unknown vertex encoding")
                }
                guard columns > 0, rows > 0, columns <= 1 << 16, rows <= 1 << 16 else {
                    throw RadarDataError.basemap(reason: "level \(index): bad grid \(columns)×\(rows)")
                }
                let origin = (lon: Double(try reader.f32(e + 16)), lat: Double(try reader.f32(e + 20)))
                let tile = (width: Double(try reader.f32(e + 24)), height: Double(try reader.f32(e + 28)))
                // Tile sizes divide view extents into tile numbers: a zero, tiny or non-finite size would trap there.
                guard origin.lon.isFinite, origin.lat.isFinite, tile.width.isFinite, tile.height.isFinite,
                      tile.width >= 1e-6, tile.height >= 1e-6 else {
                    throw RadarDataError.basemap(reason: "level \(index): bad tile geometry")
                }
                // The whole tile table must be inside the file; each record is checked when it is read.
                _ = try reader.span(tableOffset, count: columns * rows, stride: 16)
                var level = Level(
                    index: index, toleranceMeters: Double(try reader.f32(e)),
                    lakeToleranceMeters: Double(try reader.f32(e + 52)), maxViewWidthKm: Double(try reader.f32(e + 4)),
                    minIslandAreaKm2: Double(try reader.f32(e + 8)), minLakeAreaKm2: Double(try reader.f32(e + 12)),
                    originLon: Double(try reader.f32(e + 16)), originLat: Double(try reader.f32(e + 20)),
                    tileWidth: Double(try reader.f32(e + 24)), tileHeight: Double(try reader.f32(e + 28)),
                    columns: columns, rows: rows, vertexCount: Int(try reader.u32(e + 48)),
                    stripCount: Int(try reader.u32(e + 56)), tableOffset: tableOffset)
                guard level.tileWidth > 0, level.tileHeight > 0, level.tileWidth.isFinite, level.tileHeight.isFinite else {
                    throw RadarDataError.basemap(reason: "level \(index): bad tile size")
                }
                if fileVersion >= 3 {
                    let x = extensionOffset + index * 32
                    level.shoreSimplification = try reader.u32(x) == 1 ? .visvalingamWhyatt : .douglasPeucker
                    level.coastAreaThresholdM2 = Double(try reader.f32(x + 4))
                    level.lakeAreaThresholdM2 = Double(try reader.f32(x + 8))
                    level.borderToleranceMeters = Double(try reader.f32(x + 12))
                    level.riverToleranceMeters = Double(try reader.f32(x + 16))
                    level.minRiverLengthKm = Double(try reader.f32(x + 20))
                    let mask = try reader.u32(x + 24)
                    level.kinds = Set(BasemapLayer.Kind.allCases.filter { $0.code < 32 && mask & (1 << $0.code) != 0 })
                }
                levels.append(level)
            }
        }
        self.levels = levels
        self.coverage = coverage
        self.attribution = attribution
    }
}

extension Basemap {
    public static let detailMagic: [UInt8] = Array("RVBD".utf8)
    public static let detailVersion: UInt32 = 3

    /// The bundled detail levels. Maps the file and reads its header (well under a millisecond); tile data is read
    /// on demand by `BasemapDetail.layers(for:)`. Loaded once; later calls return the same value.
    public static func loadDetail() throws -> BasemapDetail {
        try bundledDetail.get()
    }

    private static let bundledDetail: Result<BasemapDetail, any Error> = Result {
        guard let url = bundledDetailURL() else {
            throw RadarDataError.basemap(reason: "basemap-detail.bin is missing from the RadarData resource bundle")
        }
        return try loadDetail(from: url)
    }

    /// Location of the bundled `basemap-detail.bin`.
    static func bundledDetailURL() -> URL? {
        Bundle.module.url(forResource: "basemap-detail", withExtension: "bin", subdirectory: "Resources")
            ?? Bundle.module.url(forResource: "basemap-detail", withExtension: "bin")
    }

    /// Maps a detail file written by `basemap-tool`.
    public static func loadDetail(from url: URL) throws -> BasemapDetail {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw RadarDataError.basemap(reason: "cannot read \(url.path): \(error.localizedDescription)")
        }
        return try BasemapDetail(storage: data)
    }

    /// Decodes a detail file already in memory.
    public static func decodeDetail(_ data: Data) throws -> BasemapDetail {
        try BasemapDetail(storage: data)
    }
}
