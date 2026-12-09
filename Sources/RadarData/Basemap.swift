// Basemap: Natural Earth (public domain) lines and places for the whole world, plus GeoNames (CC BY 4.0) towns for
// the NEXRAD region and Europe and the National Land Survey of Finland's map names (Nimistö © Maanmittauslaitos, CC BY
// 4.0) for Finland and Åland, preprocessed by `Tools/basemap-tool` into `Resources/basemap.bin` and lightly simplified
// (Douglas–Peucker 150 m for coast and lakes, 200 m for borders and rivers, 250 m for region borders). This is the
// coarse level, used everywhere and at every scale; `BasemapDetail.swift` adds high-detail OpenStreetMap coastline,
// lakes, borders and rivers for the Nordic/Baltic region in `Resources/basemap-detail.bin`. The places only zoomed-in
// views name (the Finnish 1:250 000 and 1:100 000 map names, Europe's GeoNames towns under 1,000 people) are in
// `Resources/basemap-places.bin`, the same format without lines (`loadFinePlaces()`), read after the first frame.
//
// File format, version 3 (versions 1 and 2 are still read; their layout follows below). All integers and floats
// little-endian; offsets are bytes from the start of the file; every block starts on an 8-byte boundary (zero padding
// between blocks).
//
//   offset size  field
//   0      4     magic "RVBM"
//   4      4     UInt32 version = 3
//   8      4     UInt32 layerCount
//   12     4     UInt32 placeCount
//   16     8     UInt64 placesOffset     → placeCount × 16-byte place records (as in version 2)
//   24     8     UInt64 namesOffset      → UTF-8 strings, not terminated: place, region and country names
//   32     8     UInt64 namesByteCount
//   40     16    Float32 × 4 clip box: minLon, minLat, maxLon, maxLat (degrees; the whole world)
//   56     4     UInt32 vertexEncoding = 1: UInt16 steps of the chunk's grid cell (the only encoding)
//   60     4     Float32 cellSize        chunk grid cell size in degrees (4; a power of two)
//   64     8     reserved (0)
//   72     8     UInt64 placeExtensionOffset → placeCount × 16 bytes, same order as the place records:
//                  +0 UInt32 population (0 = unknown), +4 UInt16 region index, +6 UInt16 country index
//                  (0xFFFF = none), +8 UInt32 alternate names offset, +12 UInt16 alternate names length (into
//                  the names block; names separated by "|", length 0 = none), +14 UInt16 kind (0 populated place,
//                  1 water: a lake, sea area or river; files before 2026-12-09 have 0 here)
//   80     4     UInt32 regionCount
//   84     4     UInt32 countryCount
//   88     8     UInt64 regionTableOffset  → regionCount × 16 bytes: +0 UInt32 name offset, +4 UInt16 name length,
//                  +6 UInt16 code length, +8 UInt32 code offset (postal abbreviation, "OK", "ON", or empty),
//                  +12 reserved; offsets into the names block
//   96     8     UInt64 countryTableOffset → countryCount × 16 bytes: +0 UInt32 name offset, +4 UInt16 name length,
//                  +6 2 bytes ISO 3166 alpha-2, +8 3 bytes alpha-3, +11 reserved
//   104    8     UInt64 file byte count (a shorter file is rejected as truncated)
//   112    16    reserved (0)
//   128    48×n  layer table, one 48-byte entry per layer:
//                  +0  UInt32 kind (0 coastline, 1 border, 2 lake, 3 river, 4 regionBorder; unknown kinds skipped)
//                  +4  UInt32 stripCount
//                  +8  UInt32 vertexCount
//                  +12 UInt32 detailStripStart: strips [detailStripStart, stripCount) lie inside the detail coverage
//                      and are replaced by `BasemapDetail` tiles when a detail level is drawn (= stripCount if none);
//                      always a chunk boundary
//                  +16 UInt64 vertexOffset → vertexCount × (UInt16 qx, UInt16 qy), below
//                  +24 UInt64 stripOffset  → (stripCount + 1) × UInt32 vertex start indices, ascending, first 0,
//                                            last vertexCount; strip i is vertices [start[i], start[i+1])
//                  +32 UInt32 chunkCount
//                  +36 reserved (0)
//                  +40 UInt64 chunkOffset  → chunkCount × 32-byte chunk records:
//                        +0 UInt32 firstStrip, +4 UInt32 stripCount (the chunks cover the strips in order, without
//                        gaps), +8 Float32 originLon, +12 Float32 originLat (south-west corner of the chunk's grid
//                        cell), +16 Float32 × 4 bounds of the chunk's vertices: minLon, minLat, maxLon, maxLat
//
//   Vertex encoding 1: longitude = originLon + qx × cellSize / 32768, latitude = originLat + qy × cellSize / 32768,
//   with the origin of the chunk the vertex belongs to; qx, qy in 0…32768. Cell corners are integers and cellSize /
//   32768 a power of two, so every decoded value is an exact float32 (no rounding, whatever the arithmetic). The
//   resolution is 4° / 32768 (13.6 m of latitude), far below the simplification tolerances. Lines are cut on the cell
//   edges (q = 0 or 32768 exactly, the neighbouring cell's piece starts at the bit-identical point). In each layer the
//   chunks outside the detail coverage come first, in row-major cell order (south to north, west to east), then those
//   inside it in the same order.
//
//   place record (16 bytes): Float32 longitude, Float32 latitude, UInt16 rank (0 = most important: Natural Earth
//   scalerank 0…10, GeoNames towns 8…13 by population, Finnish map names 4…17 by the map scale they are named at),
//   UInt16 name byte length, UInt32 name byte offset into the names block. Sorted by rank, then population
//   (descending).
//
// Versions 1 and 2: a 56-byte header (the first 56 bytes above, version 1 or 2) followed by 32-byte layer entries
// (+0…+12 as above, version 1: +12 reserved, read as stripCount; +16 UInt64 vertexOffset → vertexCount × (Float32
// longitude, Float32 latitude); +24 UInt64 stripOffset as above), then the place records and names; no chunks, no
// place extension. Version 2 cut lines at the detail coverage box (lon 2…34, lat 53…72) and stored the pieces inside
// it last in their layer. Such files are read with two chunks per layer (outside and inside the coverage), bounds
// computed when loading.
//
// Version 3 changes: the whole world instead of lon -35…50, lat 30…75; lines cut on a 4° grid into chunks with
// bounds, so a renderer can draw what a view needs instead of every vertex (`BasemapLayer.chunks`,
// `vertexRanges(…)`); 16-bit vertices (half the size); place population, region and country (for "Moore, Oklahoma"
// style lookups, `Basemap.places(matching:in:preferring:)`); the file size field.

import Accelerate
import Foundation

/// A run of a layer's strips lying in one 4° × 4° cell of the coarse file's chunk grid, with its bounds: the unit
/// a renderer culls by. In a layer the chunks cover the strips in order, without gaps; chunks never straddle
/// `detailCoveredStrips.lowerBound`.
public struct BasemapChunk: Sendable, Equatable {
    /// Indices into the layer's `strips`.
    public var strips: Range<Int>
    /// Indices into the layer's `vertices`: the strips' vertices, contiguous.
    public var vertices: Range<Int>
    /// Bounds of the chunk's vertices, degrees.
    public var minLon: Float
    public var minLat: Float
    public var maxLon: Float
    public var maxLat: Float
    /// Bounding cap of the bounds on the unit sphere: centre (x = cos lat cos lon, y = cos lat sin lon, z = sin lat,
    /// the convention of RadarRender's `Sphere.unitVector`) and angular radius in radians. Every vertex of the chunk
    /// lies within it.
    public var capCentre: SIMD3<Double>
    public var capRadius: Double

    public init(strips: Range<Int>, vertices: Range<Int>, minLon: Float, minLat: Float, maxLon: Float, maxLat: Float) {
        self.strips = strips
        self.vertices = vertices
        self.minLon = minLon
        self.minLat = minLat
        self.maxLon = maxLon
        self.maxLat = maxLat
        let centreLat = (Double(minLat) + Double(maxLat)) / 2, centreLon = (Double(minLon) + Double(maxLon)) / 2
        capCentre = Self.unitVector(latitude: centreLat, longitude: centreLon)
        // On a lon/lat box (spanning at most 360° of longitude) the point farthest from the centre is a corner: along a
        // parallel the distance grows with the longitude difference, along a meridian it has a single minimum.
        var radius = 0.0
        for (lat, lon) in [(minLat, minLon), (minLat, maxLon), (maxLat, minLon), (maxLat, maxLon)] {
            let corner = Self.unitVector(latitude: Double(lat), longitude: Double(lon))
            radius = max(radius, acos(max(-1, min(1, (corner * capCentre).sum()))))
        }
        capRadius = min(.pi, radius + 1e-6)
    }

    /// True if the chunk's bounds meet the box (degrees). A box reaching past ±180° longitude also matches the
    /// chunks on the other side of the antimeridian.
    public func intersects(minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) -> Bool {
        guard Double(self.minLat) <= maxLat, Double(self.maxLat) >= minLat else { return false }
        for shift in [0.0, -360, 360] where shift == 0 || (shift < 0 ? maxLon > 180 : minLon < -180) {
            if Double(self.minLon) <= maxLon + shift, Double(self.maxLon) >= minLon + shift { return true }
        }
        return false
    }

    /// True if some point of the chunk may lie within `radiusMeters` (great-circle) of the point: a view of the
    /// azimuthal-equidistant map centred there whose corners are `radiusMeters` away (half the diagonal). Exact for
    /// the cap, conservative for the chunk; works across the antimeridian and at the poles.
    public func isWithin(_ radiusMeters: Double, ofLatitude latitude: Double, longitude: Double) -> Bool {
        let angle = radiusMeters / Basemap.earthRadius + capRadius
        guard angle < .pi else { return true }
        let centre = Self.unitVector(latitude: latitude, longitude: longitude)
        return (centre * capCentre).sum() >= cos(angle)
    }

    static func unitVector(latitude: Double, longitude: Double) -> SIMD3<Double> {
        let lat = latitude * .pi / 180, lon = longitude * .pi / 180
        return SIMD3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
    }
}

public struct BasemapLayer: Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case coastline, border, lake, river, regionBorder

        /// The kind's code in `basemap.bin`.
        public var code: UInt32 {
            switch self {
            case .coastline: 0
            case .border: 1
            case .lake: 2
            case .river: 3
            case .regionBorder: 4
            }
        }

        public init?(code: UInt32) {
            guard let kind = Kind.allCases.first(where: { $0.code == code }) else { return nil }
            self = kind
        }
    }

    public var kind: Kind
    /// (longitude, latitude) in degrees.
    public var vertices: [SIMD2<Float>]
    /// Each range is one polyline in `vertices`.
    public var strips: [Range<Int>]
    /// The strips (always a suffix of `strips`) that lie inside `BasemapDetail.coverage`. When a detail level whose
    /// `kinds` contains this layer's kind is drawn, draw only the strips before this range (one contiguous vertex
    /// prefix, `verticesOutsideDetail`) plus the detail tiles. In the bundled coarse file every line kind is cut;
    /// empty for detail tiles and for layers of files that do not cut that kind.
    public var detailCoveredStrips: Range<Int>
    /// Spatial chunks covering `strips` in order: one per 4° grid cell in the bundled file (outside the detail
    /// coverage first), for drawing only what a view needs (`vertexRanges(…)`). Older files and layers built
    /// without chunks get one chunk for the strips outside the detail coverage and one for those inside it; a detail
    /// tile's layers get one chunk with the tile's bounds.
    public var chunks: [BasemapChunk]

    public init(kind: Kind, vertices: [SIMD2<Float>], strips: [Range<Int>], detailCoveredStrips: Range<Int>? = nil,
                chunks: [BasemapChunk]? = nil) {
        self.kind = kind
        self.vertices = vertices
        self.strips = strips
        let covered = detailCoveredStrips ?? strips.count..<strips.count
        self.detailCoveredStrips = covered
        self.chunks = chunks ?? Self.boundsChunks(vertices: vertices, strips: strips,
                                                  parts: [0..<covered.lowerBound, covered.lowerBound..<strips.count])
    }

    /// Vertices of the strips outside the detail coverage: a prefix of `vertices`.
    public var verticesOutsideDetail: Range<Int> {
        guard detailCoveredStrips.lowerBound < strips.count else { return 0..<vertices.count }
        return 0..<strips[detailCoveredStrips.lowerBound].lowerBound
    }

    /// The vertices of the chunks meeting the box (degrees), as ascending, disjoint ranges of `vertices` (chunks
    /// next to each other in the layer are merged into one range): what a renderer draws for a view whose extent is
    /// inside the box. Without `includingDetailCovered`, only chunks outside the detail coverage (for when a detail
    /// level replaces this kind there). Each range starts at a strip start and ends at a strip end.
    public func vertexRanges(intersectingMinLon minLon: Double, minLat: Double, maxLon: Double, maxLat: Double,
                             includingDetailCovered: Bool = true) -> [Range<Int>] {
        mergedRanges(includingDetailCovered: includingDetailCovered) {
            $0.intersects(minLon: minLon, minLat: minLat, maxLon: maxLon, maxLat: maxLat)
        }
    }

    /// The vertices of the chunks that may come within `radiusMeters` of the point, as `vertexRanges(intersecting…)`:
    /// for a view centred there, pass half its diagonal in metres. Robust across the antimeridian and near the poles.
    public func vertexRanges(within radiusMeters: Double, ofLatitude latitude: Double, longitude: Double,
                             includingDetailCovered: Bool = true) -> [Range<Int>] {
        guard radiusMeters.isFinite, latitude.isFinite, longitude.isFinite else { return [] }
        let angle = radiusMeters / Basemap.earthRadius
        let centre = BasemapChunk.unitVector(latitude: latitude, longitude: longitude)
        return mergedRanges(includingDetailCovered: includingDetailCovered) { chunk in
            let sum = angle + chunk.capRadius
            return sum >= .pi || (centre * chunk.capCentre).sum() >= cos(sum)
        }
    }

    private func mergedRanges(includingDetailCovered: Bool, _ include: (BasemapChunk) -> Bool) -> [Range<Int>] {
        let end = includingDetailCovered ? strips.count : detailCoveredStrips.lowerBound
        var ranges: [Range<Int>] = []
        for chunk in chunks where chunk.strips.upperBound <= end && !chunk.vertices.isEmpty && include(chunk) {
            if let last = ranges.last, last.upperBound == chunk.vertices.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<chunk.vertices.upperBound
            } else {
                ranges.append(chunk.vertices)
            }
        }
        return ranges
    }

    /// One chunk per non-empty part (strip ranges), bounds from the vertices.
    static func boundsChunks(vertices: [SIMD2<Float>], strips: [Range<Int>], parts: [Range<Int>]) -> [BasemapChunk] {
        parts.compactMap { part -> BasemapChunk? in
            guard !part.isEmpty, part.lowerBound >= 0, part.upperBound <= strips.count else { return nil }
            let range = strips[part.lowerBound].lowerBound..<strips[part.upperBound - 1].upperBound
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= vertices.count else { return nil }
            var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
            for v in vertices[range] {
                lo = pointwiseMin(lo, v)
                hi = pointwiseMax(hi, v)
            }
            return BasemapChunk(strips: part, vertices: range, minLon: lo.x, minLat: lo.y, maxLon: hi.x, maxLat: hi.y)
        }
    }
}

public struct BasemapPlace: Sendable {
    /// What a name labels.
    public enum Kind: Int, Sendable {
        /// A town, village or city.
        case populated = 0
        /// A lake, sea area or river (the Finnish map names): drawn differently, found by a lookup only when no
        /// populated place has the name.
        case water = 1
    }

    public var name: String
    public var longitude: Float
    public var latitude: Float
    /// 0 = most important.
    public var rank: Int
    /// Population (Natural Earth `pop_max`, GeoNames population); 0 when unknown.
    public var population: Int
    /// ISO 3166-1 alpha-2 ("US"), or "" when unknown.
    public var countryCode: String
    /// The country's English name ("United States"), or "".
    public var country: String
    /// First-level administrative region ("Oklahoma", "Ontario", "Uusimaa"), or "".
    public var region: String
    /// The region's postal abbreviation where there is one in the data (US states "OK", Canadian provinces "ON"),
    /// or "".
    public var regionCode: String
    /// Other names to find the place by, not shown on the map ("Gothenburg" for Göteborg, "Copenhagen" for
    /// København: Natural Earth's English and alternative names; "Esbo" for Espoo: the other spellings of Finnish
    /// places; "Munich" for München).
    public var alternateNames: [String]
    public var kind: Kind

    public init(name: String, longitude: Float, latitude: Float, rank: Int, population: Int = 0, countryCode: String = "",
                country: String = "", region: String = "", regionCode: String = "", alternateNames: [String] = [],
                kind: Kind = .populated) {
        self.name = name
        self.longitude = longitude
        self.latitude = latitude
        self.rank = rank
        self.population = population
        self.countryCode = countryCode
        self.country = country
        self.region = region
        self.regionCode = regionCode
        self.alternateNames = alternateNames
        self.kind = kind
    }
}

public struct BasemapData: Sendable {
    public var layers: [BasemapLayer]
    /// Most important first (rank, then population).
    public var places: [BasemapPlace]

    public init(layers: [BasemapLayer], places: [BasemapPlace]) {
        self.layers = layers
        self.places = places
    }

    /// The first layer of `kind`, if present.
    public func layer(_ kind: BasemapLayer.Kind) -> BasemapLayer? {
        layers.first { $0.kind == kind }
    }

    /// `Basemap.places(matching:in:preferring:)` over this basemap's places.
    public func places(matching query: String, preferring: ((BasemapPlace) -> Bool)? = nil) -> [BasemapPlace] {
        Basemap.places(matching: query, in: places, preferring: preferring)
    }
}

public enum Basemap {
    public static let magic: [UInt8] = Array("RVBM".utf8)
    public static let version: UInt32 = 3
    /// Mean Earth radius (metres) for the chunk distance tests; RadarRender's `Sphere.radius`.
    public static let earthRadius = 6_371_000.0

    /// Short credit line for the map, covering both basemap files. Show it whenever the basemap is visible (the
    /// OpenStreetMap data is licensed under the ODbL and the GeoNames data under CC BY 4.0, both of which require
    /// credit).
    /// GeoNames and the National Land Survey share their licence and one credit part: one line fewer where a
    /// narrow image wraps the credit at its " · ".
    public static let attribution = "© OpenStreetMap contributors, Overture Maps Foundation · Natural Earth · "
        + "GeoNames, Nimistö © Maanmittauslaitos (CC BY 4.0)"

    /// Full credit for an About panel: sources, licences and links.
    public static let attributionDetails = """
        Coastline, lakes, rivers, and country and region borders of the Nordic and Baltic region (lon 2–34° E, \
        lat 53–72° N): © OpenStreetMap contributors, available under the Open Database License (ODbL) 1.0, \
        https://www.openstreetmap.org/copyright. Coastline from the OpenStreetMap land polygons of \
        osmdata.openstreetmap.de; lakes and rivers from the Overture Maps Foundation base theme and borders from its \
        divisions theme (release 2026-11-18.0, OpenStreetMap data), https://overturemaps.org.
        Everything else, worldwide (coastline, lakes, rivers, country and state/province borders outside that \
        region, and the larger places): Natural Earth 1:10m, public domain, https://www.naturalearthdata.com.
        Towns in the United States and its territories, Canada, near the other NEXRAD radars and in Europe, and the \
        country and region names of places: GeoNames (cities1000, cities500, admin1CodesASCII, countryInfo), licensed \
        under the Creative Commons Attribution 4.0 License (CC BY 4.0), https://www.geonames.org, \
        https://creativecommons.org/licenses/by/4.0/.
        Place, lake and river names of Finland and Åland: Nimistö © Maanmittauslaitos (National Land Survey of \
        Finland), geographic names service (placenames_simple, snapshot 2026-12-09), licensed under CC BY 4.0, \
        https://www.maanmittauslaitos.fi/en/opendata-licence-cc40.
        """
    static let headerSize = 56
    static let layerEntrySize = 32
    static let placeRecordSize = 16
    static let headerSizeV3 = 128
    static let layerEntrySizeV3 = 48
    static let chunkRecordSize = 32
    static let placeExtensionSize = 16
    static let noIndex = Int(UInt16.max)

    /// The bundled basemap. Loaded once; later calls return the same arrays.
    public static func load() throws -> BasemapData {
        try bundled.get()
    }

    private static let bundled: Result<BasemapData, any Error> = Result {
        guard let url = bundledURL() else {
            throw RadarDataError.basemap(reason: "basemap.bin is missing from the RadarData resource bundle")
        }
        return try load(from: url)
    }

    /// Location of the bundled `basemap.bin`.
    static func bundledURL() -> URL? {
        Bundle.module.url(forResource: "basemap", withExtension: "bin", subdirectory: "Resources")
            ?? Bundle.module.url(forResource: "basemap", withExtension: "bin")
    }

    /// The fine tier: places only zoomed-in views name (the National Land Survey's names of the 1:250 000 and
    /// 1:100 000 maps, the European GeoNames towns under 1,000 people; ranks 13 and past), in `basemap-places.bin`
    /// (the same format, without lines), sorted like `load()`'s places. Kept out of `basemap.bin` so that launch
    /// reads only what the first frame needs; the app adds them after it. Loaded once; empty when the file is
    /// missing.
    public static func loadFinePlaces() throws -> [BasemapPlace] {
        try bundledFine.get()
    }

    private static let bundledFine: Result<[BasemapPlace], any Error> = Result {
        guard let url = Bundle.module.url(forResource: "basemap-places", withExtension: "bin", subdirectory: "Resources")
                ?? Bundle.module.url(forResource: "basemap-places", withExtension: "bin") else { return [] }
        return try load(from: url).places
    }

    /// Every bundled place, `load()`'s and the fine tier's, most important first (by rank, then population): what
    /// place lookups search. Computed once (a few milliseconds); `load()`'s alone when the fine tier cannot be read.
    public static let bundledPlaces: [BasemapPlace] = {
        guard let coarse = try? load().places else { return [] }
        return mergedByRank(coarse, (try? loadFinePlaces()) ?? [])
    }()

    /// Two lists each sorted by rank, then population (descending), merged into one, `a`'s first among equals.
    public static func mergedByRank(_ a: [BasemapPlace], _ b: [BasemapPlace]) -> [BasemapPlace] {
        guard !b.isEmpty else { return a }
        var out: [BasemapPlace] = []
        out.reserveCapacity(a.count + b.count)
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if (b[j].rank, -b[j].population) < (a[i].rank, -a[i].population) {
                out.append(b[j]); j += 1
            } else {
                out.append(a[i]); i += 1
            }
        }
        out.append(contentsOf: a[i...])
        out.append(contentsOf: b[j...])
        return out
    }

    /// Loads a basemap file written by `basemap-tool`.
    public static func load(from url: URL) throws -> BasemapData {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw RadarDataError.basemap(reason: "cannot read \(url.path): \(error.localizedDescription)")
        }
        return try decode(data)
    }

    /// Decodes the binary format described at the top of this file.
    public static func decode(_ data: Data) throws -> BasemapData {
        guard 1.littleEndian == 1 else { throw RadarDataError.basemap(reason: "big-endian hosts are not supported") }
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) throws -> BasemapData in
            let reader = Reader(raw: raw)
            guard raw.count >= headerSize, Array(raw.prefix(4)) == magic else {
                throw RadarDataError.basemap(reason: "not a basemap file")
            }
            let fileVersion = try reader.u32(4)
            switch fileVersion {
            case 1, 2: return try decodeVersion2(reader, version: fileVersion)
            case 3: return try decodeVersion3(reader)
            default: throw RadarDataError.basemap(reason: "unsupported version \(fileVersion)")
            }
        }
    }

    /// Versions 1 and 2: float32 vertices, no chunks, no place extension.
    private static func decodeVersion2(_ reader: Reader, version fileVersion: UInt32) throws -> BasemapData {
        let layerCount = Int(try reader.u32(8))
        let placeCount = Int(try reader.u32(12))
        let placesOffset = try reader.offset(16)
        let namesOffset = try reader.offset(24)
        let namesByteCount = try reader.offset(32)
        _ = try reader.span(headerSize, count: layerCount, stride: layerEntrySize)

        var layers: [BasemapLayer] = []
        layers.reserveCapacity(layerCount)
        for index in 0..<layerCount {
            let entry = headerSize + index * layerEntrySize
            let kindCode = try reader.u32(entry)
            let stripCount = Int(try reader.u32(entry + 4))
            let vertexCount = Int(try reader.u32(entry + 8))
            let detailStripStart = fileVersion >= 2 ? Int(try reader.u32(entry + 12)) : stripCount
            guard detailStripStart <= stripCount else {
                throw RadarDataError.basemap(reason: "layer \(index): detail strip start beyond the strips")
            }
            let vertexOffset = try reader.offset(entry + 16)
            let stripOffset = try reader.offset(entry + 24)
            guard let kind = BasemapLayer.Kind(code: kindCode) else { continue }

            let vertexBytes = try reader.span(vertexOffset, count: vertexCount, stride: 8)
            let vertices = [SIMD2<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initialized in
                if vertexCount > 0, let base = buffer.baseAddress, let source = vertexBytes.baseAddress {
                    UnsafeMutableRawPointer(base).copyMemory(from: source, byteCount: vertexCount * 8)
                }
                initialized = vertexCount
            }
            let strips = try readStrips(reader, at: stripOffset, count: stripCount, vertexCount: vertexCount, layer: index)
            layers.append(BasemapLayer(kind: kind, vertices: vertices, strips: strips,
                                       detailCoveredStrips: detailStripStart..<stripCount))
        }

        let names = try reader.span(namesOffset, count: namesByteCount, stride: 1)
        let places = try readPlaces(reader, at: placesOffset, count: placeCount, names: names) { _ in 0 }
        return BasemapData(layers: layers, places: places)
    }

    /// Version 3: 16-bit chunk-relative vertices, chunks, place extension, region and country tables.
    private static func decodeVersion3(_ reader: Reader) throws -> BasemapData {
        guard reader.raw.count >= headerSizeV3, try reader.offset(104) == reader.raw.count else {
            throw RadarDataError.basemap(reason: "basemap file is truncated or has trailing bytes")
        }
        let layerCount = Int(try reader.u32(8))
        let placeCount = Int(try reader.u32(12))
        let placesOffset = try reader.offset(16)
        let namesOffset = try reader.offset(24)
        let namesByteCount = try reader.offset(32)
        guard try reader.u32(56) == 1 else { throw RadarDataError.basemap(reason: "unknown vertex encoding") }
        let cellSize = try reader.f32(60)
        guard cellSize.isFinite, cellSize > 0 else { throw RadarDataError.basemap(reason: "bad chunk cell size") }
        let scale = cellSize / 32768
        _ = try reader.span(headerSizeV3, count: layerCount, stride: layerEntrySizeV3)

        var layers: [BasemapLayer] = []
        layers.reserveCapacity(layerCount)
        for index in 0..<layerCount {
            let entry = headerSizeV3 + index * layerEntrySizeV3
            let kindCode = try reader.u32(entry)
            let stripCount = Int(try reader.u32(entry + 4))
            let vertexCount = Int(try reader.u32(entry + 8))
            let detailStripStart = Int(try reader.u32(entry + 12))
            guard detailStripStart <= stripCount else {
                throw RadarDataError.basemap(reason: "layer \(index): detail strip start beyond the strips")
            }
            let vertexOffset = try reader.offset(entry + 16)
            let stripOffset = try reader.offset(entry + 24)
            let chunkCount = Int(try reader.u32(entry + 32))
            let chunkOffset = try reader.offset(entry + 40)
            guard let kind = BasemapLayer.Kind(code: kindCode) else { continue }

            let vertexBytes = try reader.span(vertexOffset, count: vertexCount, stride: 4)
            let strips = try readStrips(reader, at: stripOffset, count: stripCount, vertexCount: vertexCount, layer: index)
            _ = try reader.span(chunkOffset, count: chunkCount, stride: chunkRecordSize)
            var chunks: [BasemapChunk] = []
            var origins: [SIMD2<Float>] = []
            chunks.reserveCapacity(chunkCount)
            origins.reserveCapacity(chunkCount)
            var nextStrip = 0
            var splitsAtDetail = detailStripStart == 0 || detailStripStart == stripCount
            for c in 0..<chunkCount {
                let record = chunkOffset + c * chunkRecordSize
                let first = Int(try reader.u32(record)), count = Int(try reader.u32(record + 4))
                guard first == nextStrip, count >= 1, count <= stripCount - first else {
                    throw RadarDataError.basemap(reason: "layer \(index): chunk \(c) does not continue the strips")
                }
                nextStrip = first + count
                if nextStrip == detailStripStart { splitsAtDetail = true }
                let origin = SIMD2(try reader.f32(record + 8), try reader.f32(record + 12))
                let bounds = (try reader.f32(record + 16), try reader.f32(record + 20), try reader.f32(record + 24),
                              try reader.f32(record + 28))
                guard origin.x.isFinite, origin.y.isFinite, bounds.0.isFinite, bounds.1.isFinite, bounds.2.isFinite,
                      bounds.3.isFinite else {
                    throw RadarDataError.basemap(reason: "layer \(index): chunk \(c) has a bad origin or bounds")
                }
                let range = strips[first].lowerBound..<strips[first + count - 1].upperBound
                chunks.append(BasemapChunk(strips: first..<nextStrip, vertices: range, minLon: bounds.0, minLat: bounds.1,
                                           maxLon: bounds.2, maxLat: bounds.3))
                origins.append(origin)
            }
            guard nextStrip == stripCount, splitsAtDetail else {
                throw RadarDataError.basemap(reason: "layer \(index): the chunks do not cover the strips")
            }
            let vertices = decodeVertices(vertexBytes, count: vertexCount, chunks: chunks, origins: origins, scale: scale)
            layers.append(BasemapLayer(kind: kind, vertices: vertices, strips: strips,
                                       detailCoveredStrips: detailStripStart..<stripCount, chunks: chunks))
        }

        let names = try reader.span(namesOffset, count: namesByteCount, stride: 1)
        func string(offset: Int, length: Int) throws -> String {
            guard offset >= 0, length >= 0, offset <= names.count, length <= names.count - offset else {
                throw RadarDataError.basemap(reason: "string outside the names block")
            }
            return String(decoding: UnsafeRawBufferPointer(rebasing: names[offset..<(offset + length)]), as: UTF8.self)
        }
        let regionCount = Int(try reader.u32(80)), countryCount = Int(try reader.u32(84))
        let regionTable = try reader.offset(88), countryTable = try reader.offset(96)
        _ = try reader.span(regionTable, count: regionCount, stride: 16)
        _ = try reader.span(countryTable, count: countryCount, stride: 16)
        var regions: [(name: String, code: String)] = []
        regions.reserveCapacity(regionCount)
        for r in 0..<regionCount {
            let e = regionTable + r * 16
            regions.append((try string(offset: Int(try reader.u32(e)), length: Int(try reader.u16(e + 4))),
                            try string(offset: Int(try reader.u32(e + 8)), length: Int(try reader.u16(e + 6)))))
        }
        var countries: [(code: String, name: String)] = []
        countries.reserveCapacity(countryCount)
        for c in 0..<countryCount {
            let e = countryTable + c * 16
            let code = String(decoding: try reader.span(e + 6, count: 2, stride: 1), as: UTF8.self)
            countries.append((code, try string(offset: Int(try reader.u32(e)), length: Int(try reader.u16(e + 4)))))
        }
        let extensions = try reader.span(try reader.offset(72), count: placeCount, stride: placeExtensionSize)
        let records = try reader.span(placesOffset, count: placeCount, stride: placeRecordSize)
        nonisolated(unsafe) let (ext, rec, nameBlock) = (extensions, records, names)
        func u16(_ block: UnsafeRawBufferPointer, _ offset: Int) -> Int {
            Int(UInt16(littleEndian: block.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
        }
        func u32(_ block: UnsafeRawBufferPointer, _ offset: Int) -> Int {
            Int(UInt32(littleEndian: block.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        func inNames(_ offset: Int, _ length: Int) -> Bool { offset <= nameBlock.count && length <= nameBlock.count - offset }
        // Checked first, then decoded in parallel chunks: 150 000 places with their strings, at every launch.
        for index in 0..<placeCount {
            let r = index * placeRecordSize, e = index * placeExtensionSize
            guard inNames(u32(rec, r + 12), u16(rec, r + 10)) else {
                throw RadarDataError.basemap(reason: "place \(index): name outside the names block")
            }
            guard inNames(u32(ext, e + 8), u16(ext, e + 12)) else { throw RadarDataError.basemap(reason: "string outside the names block") }
            let region = u16(ext, e + 4), country = u16(ext, e + 6)
            guard region == noIndex || region < regions.count else { throw RadarDataError.basemap(reason: "place \(index): bad region") }
            guard country == noIndex || country < countries.count else {
                throw RadarDataError.basemap(reason: "place \(index): bad country")
            }
        }
        func text(_ offset: Int, _ length: Int) -> String {
            String(decoding: UnsafeRawBufferPointer(rebasing: nameBlock[offset..<(offset + length)]), as: UTF8.self)
        }
        let regionEntries = regions, countryEntries = countries
        let places = [BasemapPlace](unsafeUninitializedCapacity: placeCount) { buffer, initialized in
            nonisolated(unsafe) let out = buffer.baseAddress
            let chunk = 8192
            DispatchQueue.concurrentPerform(iterations: (placeCount + chunk - 1) / chunk) { c in
                guard let out else { return }
                for index in (c * chunk)..<min(placeCount, (c + 1) * chunk) {
                    let r = index * placeRecordSize, e = index * placeExtensionSize
                    var place = BasemapPlace(name: text(u32(rec, r + 12), u16(rec, r + 10)),
                                             longitude: Float(bitPattern: UInt32(u32(rec, r))),
                                             latitude: Float(bitPattern: UInt32(u32(rec, r + 4))), rank: u16(rec, r + 8),
                                             population: u32(ext, e))
                    // Region and country names: one string per table entry, shared by its places.
                    let region = u16(ext, e + 4), country = u16(ext, e + 6)
                    if u16(ext, e + 14) == BasemapPlace.Kind.water.rawValue { place.kind = .water }
                    if u16(ext, e + 12) > 0 {
                        place.alternateNames = text(u32(ext, e + 8), u16(ext, e + 12)).split(separator: "|").map(String.init)
                    }
                    if region != noIndex {
                        place.region = regionEntries[region].name
                        place.regionCode = regionEntries[region].code
                    }
                    if country != noIndex {
                        place.countryCode = countryEntries[country].code
                        place.country = countryEntries[country].name
                    }
                    (out + index).initialize(to: place)
                }
            }
            initialized = placeCount
        }
        return BasemapData(layers: layers, places: places)
    }

    /// The (stripCount + 1) start indices → ranges, validated.
    private static func readStrips(_ reader: Reader, at offset: Int, count stripCount: Int, vertexCount: Int,
                                   layer index: Int) throws -> [Range<Int>] {
        let startBytes = try reader.span(offset, count: stripCount + 1, stride: 4)
        let starts = [UInt32](unsafeUninitializedCapacity: stripCount + 1) { buffer, initialized in
            if let base = buffer.baseAddress, let source = startBytes.baseAddress {
                UnsafeMutableRawPointer(base).copyMemory(from: source, byteCount: (stripCount + 1) * 4)
            }
            initialized = stripCount + 1
        }
        guard starts.first == 0, starts.last.map(Int.init) == vertexCount else {
            throw RadarDataError.basemap(reason: "layer \(index): strip index does not cover the vertices")
        }
        var strips: [Range<Int>] = []
        strips.reserveCapacity(stripCount)
        for i in 0..<stripCount {
            let lower = Int(starts[i]), upper = Int(starts[i + 1])
            guard lower <= upper else {
                throw RadarDataError.basemap(reason: "layer \(index): strip \(i) is not ascending")
            }
            strips.append(lower..<upper)
        }
        return strips
    }

    /// Place records, with `population(index)`.
    private static func readPlaces(_ reader: Reader, at placesOffset: Int, count placeCount: Int, names: UnsafeRawBufferPointer,
                                   population: (Int) throws -> Int) throws -> [BasemapPlace] {
        // One bounds check for the whole block, then plain loads (this loop runs for every place at launch).
        let records = try reader.span(placesOffset, count: placeCount, stride: placeRecordSize)
        func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: records.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: records.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
        var places: [BasemapPlace] = []
        places.reserveCapacity(placeCount)
        for index in 0..<placeCount {
            let record = index * placeRecordSize
            let longitude = Float(bitPattern: u32(record))
            let latitude = Float(bitPattern: u32(record + 4))
            let rank = Int(u16(record + 8))
            let nameLength = Int(u16(record + 10))
            let nameOffset = Int(u32(record + 12))
            guard nameOffset <= names.count, nameLength <= names.count - nameOffset else {
                throw RadarDataError.basemap(reason: "place \(index): name outside the names block")
            }
            let name = String(decoding: UnsafeRawBufferPointer(rebasing: names[nameOffset..<(nameOffset + nameLength)]),
                              as: UTF8.self)
            places.append(BasemapPlace(name: name, longitude: longitude, latitude: latitude, rank: rank,
                                       population: try population(index)))
        }
        return places
    }

    /// Decodes the 16-bit vertices chunk by chunk: origin + q × scale (exact in float32), vectorised.
    private static func decodeVertices(_ bytes: UnsafeRawBufferPointer, count vertexCount: Int, chunks: [BasemapChunk],
                                       origins: [SIMD2<Float>], scale: Float) -> [SIMD2<Float>] {
        [SIMD2<Float>](unsafeUninitializedCapacity: vertexCount) { buffer, initialized in
            initialized = vertexCount
            guard vertexCount > 0, let output = buffer.baseAddress, let input = bytes.baseAddress else { return }
            let floats = UnsafeMutableRawPointer(output).assumingMemoryBound(to: Float.self)
            for (chunk, origin) in zip(chunks, origins) {
                let first = chunk.vertices.lowerBound, n = chunk.vertices.count
                guard n > 0 else { continue }
                if Int(bitPattern: input) % 2 == 0 {
                    let q = input.assumingMemoryBound(to: UInt16.self) + 2 * first
                    let out = floats + 2 * first
                    var s = scale, x = origin.x, y = origin.y
                    vDSP_vfltu16(q, 2, out, 2, vDSP_Length(n))
                    vDSP_vfltu16(q + 1, 2, out + 1, 2, vDSP_Length(n))
                    vDSP_vsmsa(out, 2, &s, &x, out, 2, vDSP_Length(n))
                    vDSP_vsmsa(out + 1, 2, &s, &y, out + 1, 2, vDSP_Length(n))
                } else {
                    for i in chunk.vertices {
                        let packed = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
                        output[i] = SIMD2(origin.x + Float(packed & 0xFFFF) * scale, origin.y + Float(packed >> 16) * scale)
                    }
                }
            }
        }
    }

    /// Bounds-checked little-endian reads from the mapped file.
    struct Reader {
        let raw: UnsafeRawBufferPointer

        func span(_ offset: Int, count: Int, stride: Int) throws -> UnsafeRawBufferPointer {
            let (bytes, overflow) = count.multipliedReportingOverflow(by: stride)
            guard !overflow, offset >= 0, count >= 0, offset <= raw.count, bytes <= raw.count - offset else {
                throw RadarDataError.basemap(reason: "block at \(offset) (\(count) × \(stride) bytes) is outside the file")
            }
            return UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + bytes)])
        }

        func u16(_ offset: Int) throws -> UInt16 {
            UInt16(littleEndian: try span(offset, count: 1, stride: 2).loadUnaligned(as: UInt16.self))
        }

        func u32(_ offset: Int) throws -> UInt32 {
            UInt32(littleEndian: try span(offset, count: 1, stride: 4).loadUnaligned(as: UInt32.self))
        }

        func f32(_ offset: Int) throws -> Float {
            Float(bitPattern: try u32(offset))
        }

        func offset(_ offset: Int) throws -> Int {
            let value = UInt64(littleEndian: try span(offset, count: 1, stride: 8).loadUnaligned(as: UInt64.self))
            guard value <= UInt64(Int.max) else { throw RadarDataError.basemap(reason: "offset out of range") }
            return Int(value)
        }
    }
}

// MARK: - Place lookup

extension Basemap {
    /// Places named `query`, best first: those `preferring` accepts first (say, places within reach of a radar of
    /// the chosen source: a world map has a Perth in Scotland and one in Australia, a Valencia in Spain and one in
    /// Venezuela), then by rank, then population. Besides the bare name or an alternate name ("Moore"; "Gothenburg"
    /// finds Göteborg, "Esbo" Espoo; case, accents and full stops ignored: "st louis" finds "St. Louis", "lempaala"
    /// Lempäälä) the query may qualify it with a region, region abbreviation, country or country code, after commas
    /// ("Moore, Oklahoma", "Moore, OK", "Moore, OK, USA", "Perth, UK") or after the name ("Moore OK", "El Reno
    /// Oklahoma", "Moore New Mexico"): then only places matching every qualifier count. A bare name that matches is
    /// never narrowed further. Water names (lakes, rivers) count only when no populated place matches. Empty when
    /// nothing matches. The bundled basemap's names are folded once (`keys(of:)`, a few hundred milliseconds on first
    /// use); then a call takes a few milliseconds.
    public static func places(matching query: String, in places: [BasemapPlace],
                              preferring: ((BasemapPlace) -> Bool)? = nil) -> [BasemapPlace] {
        let q = placeKey(query)
        guard !q.isEmpty else { return [] }
        // The name's key, then the alternate names' keys.
        let keys = keys(of: places)
        func best(_ indices: [Int]) -> [BasemapPlace] {
            let populated = indices.filter { places[$0].kind == .populated }
            let ranked = (populated.isEmpty ? indices : populated).map { places[$0] }
                .sorted { ($0.rank, -$0.population) < ($1.rank, -$1.population) }
            guard let preferring else { return ranked }
            return ranked.filter(preferring) + ranked.filter { !preferring($0) }
        }
        let exact = keys.indices.filter { keys[$0].contains(q) }
        if !exact.isEmpty { return best(exact) }

        if q.contains(",") {
            let parts = q.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard parts.count >= 2 else { return [] }
            let name = parts[0], qualifiers = Array(parts.dropFirst())
            return best(keys.indices.filter { i in
                keys[i].contains(name) && qualifiers.allSatisfy { matches(places[i], qualifier: $0) }
            })
        }
        // "Moore OK", "Bay Minette Alabama": the longest name prefix with a qualifier after it.
        let words = q.split(separator: " ").map(String.init)
        for split in stride(from: words.count - 1, to: 0, by: -1) {
            let name = words[..<split].joined(separator: " "), qualifier = words[split...].joined(separator: " ")
            let hits = keys.indices.filter { keys[$0].contains(name) && matches(places[$0], qualifier: qualifier) }
            if !hits.isEmpty { return best(hits) }
        }
        return []
    }

    /// The lookup keys of each place (`placeKey` of the name, then of the alternate names). For `bundledPlaces` and
    /// `load()`'s places (the same storage in every copy) they are computed once and kept; any other array is folded
    /// on each call.
    static func keys(of places: [BasemapPlace]) -> [[String]] {
        func same(_ other: [BasemapPlace]) -> Bool {
            other.count == places.count && !places.isEmpty
                && other.withUnsafeBufferPointer({ $0.baseAddress }) == places.withUnsafeBufferPointer({ $0.baseAddress })
        }
        if same(bundledPlaces) { return bundledKeys }
        if let coarse = try? load().places, same(coarse) { return coarseKeys }
        return computeKeys(places)
    }

    private static let bundledKeys: [[String]] = computeKeys(bundledPlaces)
    private static let coarseKeys: [[String]] = computeKeys((try? load().places) ?? [])

    /// `keys(of:)` computed, in parallel chunks (folding non-ASCII names is most of the cost).
    static func computeKeys(_ places: [BasemapPlace]) -> [[String]] {
        var keys = [[String]](repeating: [], count: places.count)
        let chunk = 2048
        keys.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: (places.count + chunk - 1) / chunk) { c in
                for i in (c * chunk)..<min(places.count, (c + 1) * chunk) {
                    out[i] = [placeKey(places[i].name)] + places[i].alternateNames.map(placeKey)
                }
            }
        }
        return keys
    }

    /// Folded for matching: case, diacritics and width ignored, full stops dropped, runs of spaces collapsed.
    static func placeKey(_ text: String) -> String {
        asciiPlaceKey(text) ?? foldedPlaceKey(text)
    }

    /// `placeKey` by way of `SiteSearch.fold`, for any text.
    static func foldedPlaceKey(_ text: String) -> String {
        SiteSearch.fold(text).replacingOccurrences(of: ".", with: "")
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    /// `foldedPlaceKey` for ASCII text (most names) without Foundation's folding, which dominates a lookup's cost;
    /// nil for other text. Same steps: trim whitespace and newlines, lower-case, drop full stops, collapse runs of
    /// spaces and tabs.
    static func asciiPlaceKey(_ text: String) -> String? {
        var text = text
        return text.withUTF8 { bytes -> String? in
            func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (0x09...0x0D).contains(b) }
            var lower = 0, upper = bytes.count
            while lower < upper, isSpace(bytes[lower]) { lower += 1 }
            while upper > lower, isSpace(bytes[upper - 1]) { upper -= 1 }
            var out: [UInt8] = []
            out.reserveCapacity(upper - lower)
            var space = false
            for i in lower..<upper {
                var b = bytes[i]
                if b >= 0x80 { return nil }
                if b == 0x2E { continue }
                if b == 0x20 || b == 0x09 { space = !out.isEmpty; continue }
                if space { out.append(0x20); space = false }
                if b >= 0x41 && b <= 0x5A { b += 0x20 }
                out.append(b)
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Common names of countries that are not their GeoNames English name.
    static let countryAliases: [String: String] = [
        "usa": "US", "united states of america": "US", "america": "US", "uk": "GB", "great britain": "GB",
        "britain": "GB", "england": "GB", "scotland": "GB", "wales": "GB",
    ]

    /// True if the (folded) qualifier names the place's region or country: whole, as an abbreviation, or word by word
    /// ("oklahoma usa").
    static func matches(_ place: BasemapPlace, qualifier: String) -> Bool {
        let fields = [place.region, place.regionCode, place.countryCode, place.country].filter { !$0.isEmpty }.map(placeKey)
        if fields.contains(qualifier) || countryAliases[qualifier] == place.countryCode && !place.countryCode.isEmpty {
            return true
        }
        let words = qualifier.split(separator: " ").map(String.init)
        guard words.count > 1 else { return false }
        // Every word belongs to some field, and the words of a multi-word field come together.
        var remaining = words[...]
        var fieldWords = fields.map { $0.split(separator: " ").map(String.init) }
        if !place.countryCode.isEmpty {
            fieldWords += countryAliases.filter { $0.value == place.countryCode }.map { $0.key.split(separator: " ").map(String.init) }
        }
        fieldWords.removeAll { $0.isEmpty }
        while !remaining.isEmpty {
            guard let field = fieldWords.filter({ remaining.starts(with: $0) }).max(by: { $0.count < $1.count }) else {
                return false
            }
            remaining = remaining.dropFirst(field.count)
        }
        return true
    }
}
