import Foundation

// High-detail Nordic/Baltic coastline, lakes, borders and major rivers: Sources/RadarData/Resources/basemap-detail.bin.
//
// Coastline: OpenStreetMap land polygons (osmdata.openstreetmap.de, "complete", WGS84), whose rings are exactly the
// natural=coastline ways. Lakes and rivers: OpenStreetMap water polygons and waterway=river lines as republished by
// Overture Maps (base theme, type water). Country and region borders: the land parts of OpenStreetMap boundaries as
// republished by Overture Maps (divisions theme, type division_boundary; every source record is checked to be
// OpenStreetMap, ODbL-1.0). The Overture files are read straight from the public GeoParquet bucket with a
// bounding-box filter so only the Nordic row groups are fetched. All ODbL, "© OpenStreetMap contributors".
//
// Lake rings that mostly run along the coastline (water mapped on top of the sea) are dropped; the stretches of
// maritime boundary lines that lie on land by this coastline (the Torne mouth) are added to the land borders. Then,
// per level: drop islands and lakes below an area threshold, rivers of short river systems and border lines on
// dropped islands, simplify every line with `TopologySimplifier` (shores together, borders together, each group with
// its crossing repair; rivers without), move the free ends of borders and rivers onto the simplified shore they meet
// (cutting off an overshoot, extending an undershoot), cut the result into lon/lat tiles with `TileGrid.walk`
// (`addLine`) and write tiles of 16-bit tile-relative vertices. Everything is single-pass over arrays in source order
// (dictionaries only for lookups, never iterated into the output), so output is deterministic.

struct DetailLevelSpec {
    /// Douglas–Peucker tolerance for the coastline, metres; with `coastArea` set, the nominal tolerance of the level
    /// (written to the file for diagnostics).
    var toleranceMeters: Double
    /// Lake shores are simplified more: a weather map needs lakes for orientation, the coast for precision.
    var lakeToleranceMeters: Double
    /// Visvalingam–Whyatt effective-area thresholds (m²) for the coast and lake shores. Nil: Douglas–Peucker with the
    /// tolerances above. Visvalingam–Whyatt keeps small islands round where Douglas–Peucker turns them into stars.
    var coastArea: Double? = nil
    var lakeArea: Double? = nil
    /// Douglas–Peucker tolerance of country and region borders, metres.
    var borderToleranceMeters: Double
    /// Douglas–Peucker tolerance of rivers, metres.
    var riverToleranceMeters: Double
    /// Rivers are kept when their river system is at least this long (see `measureRiverSystems`: pieces of one name
    /// joined across lakes and dams, with their branches; lake outflows always count).
    var minRiverLengthKm: Double
    var maxViewWidthKm: Double
    /// Sea islands and enclosed water in land smaller than this (m²) are dropped.
    var minIslandArea: Double
    /// Lakes smaller than this (m²) are dropped, with their islands.
    var minLakeArea: Double
    /// Islands in lakes smaller than this (m²) are dropped.
    var minLakeIslandArea: Double
    var tileWidth: Double
    var tileHeight: Double

    func method(for kind: LayerKind) -> TopologySimplifier.Method {
        switch kind {
        case .coastline:
            coastArea.map { .visvalingamWhyatt(areaSquareMeters: $0) } ?? .douglasPeucker(toleranceMeters: toleranceMeters)
        case .lake:
            lakeArea.map { .visvalingamWhyatt(areaSquareMeters: $0) } ?? .douglasPeucker(toleranceMeters: lakeToleranceMeters)
        case .border, .regionBorder:
            .douglasPeucker(toleranceMeters: borderToleranceMeters)
        case .river:
            .douglasPeucker(toleranceMeters: riverToleranceMeters)
        }
    }

    /// How far a border or river end may be moved onto the simplified shore, metres.
    var snapRadiusMeters: Double {
        max(150, 3 * max(borderToleranceMeters, coastArea?.squareRoot() ?? toleranceMeters))
    }
}

enum Detail {
    /// Detail coverage. Every level's tile grid starts at its south-west corner and fills it exactly.
    static let coverage = Box(minLon: 2, minLat: 53, maxLon: 34, maxLat: 72)
    /// Sources are clipped to this before simplification so that cut ends lie well outside the coverage.
    static let sourceBox = Box(minLon: 1.5, minLat: 52.5, maxLon: 34.5, maxLat: 72.5)

    /// Coarsest first. Each level's tolerance is about a pixel at its widest view on a ~2000 px wide window (300 km →
    /// 150 m/px, 100 km → 50 m/px, 25 km → 12 m/px), the coast finer than that. The lake limits are a size trade-off
    /// that keeps the file under 50 MB: lake shores are most of the vertices of the two finer levels, so the smallest
    /// ponds go (a 0.05 km² pond is ~20 px across in a 25 km view) and lake shores get a coarser tolerance than the coast.
    ///
    /// The two coarser levels simplify shores with Visvalingam–Whyatt: at 100–300 km Douglas–Peucker turned skerries
    /// into spiky stars, and its spikes made the Archipelago Sea a white band. The thresholds were picked from preview
    /// renders: level 0's 15 000 m² (about (120 m)², under a pixel² at 300 km) keeps islands round and fjords open
    /// at a similar vertex count to Douglas–Peucker's 100 m, and islands under 0.4 km² (~4 px across at 300 km) go so
    /// that the archipelago reads as islands, not noise; level 1's 2 000 m² costs the same as the 25 m it replaces.
    /// Level 2 keeps Douglas–Peucker (8 m is below a pixel at every view it serves).
    ///
    /// Rivers are main rivers only (systems of 150 km and more, plus the outflows of the large lakes): with 50 km
    /// systems the river layer took 3.6 MB and drew every brook-sized river of the Baltic states and Russia. Borders and rivers get about a pixel's tolerance (rivers 20 m on level 2, where a river
    /// line costs more than a border and is not a boundary anyone measures against).
    static let levels: [DetailLevelSpec] = [
        DetailLevelSpec(toleranceMeters: 100, lakeToleranceMeters: 150, coastArea: 15_000, lakeArea: 25_000,
                        borderToleranceMeters: 150, riverToleranceMeters: 150, minRiverLengthKm: 150,
                        maxViewWidthKm: 300, minIslandArea: 400_000,
                        minLakeArea: 3_000_000, minLakeIslandArea: 500_000, tileWidth: 2, tileHeight: 1),
        DetailLevelSpec(toleranceMeters: 25, lakeToleranceMeters: 50, coastArea: 2_000, lakeArea: 6_000,
                        borderToleranceMeters: 40, riverToleranceMeters: 40, minRiverLengthKm: 150,
                        maxViewWidthKm: 100, minIslandArea: 2_500,
                        minLakeArea: 200_000, minLakeIslandArea: 50_000, tileWidth: 1, tileHeight: 0.5),
        DetailLevelSpec(toleranceMeters: 8, lakeToleranceMeters: 25,
                        borderToleranceMeters: 15, riverToleranceMeters: 20, minRiverLengthKm: 150,
                        maxViewWidthKm: 25, minIslandArea: 400,
                        minLakeArea: 50_000, minLakeIslandArea: 10_000, tileWidth: 0.5, tileHeight: 0.25),
    ]

    static let attribution = "Coastline, lakes, rivers and borders © OpenStreetMap contributors (ODbL), via "
        + "osmdata.openstreetmap.de and Overture Maps Foundation"

    static let landPolygonsURL = "https://osmdata.openstreetmap.de/download/land-polygons-complete-4326.zip"
    static let overtureRelease = "2026-11-18.0"
    /// The files of the release's base/water type whose extent meets `sourceBox` (from their GeoParquet metadata).
    static let overtureWaterFiles = [
        "part-00021-48bc295d-2222-55a8-b0a2-1dadc06959d9-c000.zstd.parquet",
        "part-00022-90d9e58e-55b6-53a4-8ec1-2198da6d3cf0-c000.zstd.parquet",
        "part-00023-201e8c34-cb9d-5a4c-981f-3ee49ac01081-c000.zstd.parquet",
        "part-00028-ec483221-e024-5256-a1a3-c9c943e5d742-c000.zstd.parquet",
        "part-00029-d62d9b6c-205c-5b0a-adb2-0c08837faa47-c000.zstd.parquet",
        "part-00030-e5c560e9-407e-5289-9764-eb872b8b9a01-c000.zstd.parquet",
        "part-00031-ecf78b6f-81ce-53a8-a4b9-cc922d142008-c000.zstd.parquet",
    ]
    /// Lakes, reservoirs and ponds; not rivers, canals, harbour basins, salt water or sea areas.
    static let overtureWaterFilter = "subtype IN ('lake','reservoir','water','pond') AND class NOT IN ('wastewater',"
        + "'basin','fairway','swimming_pool','reflecting_pool','moat','fishpond','lock','dock') AND "
        + "(is_salt IS NULL OR is_salt = 0) AND OGR_GEOMETRY IN ('POLYGON','MULTIPOLYGON')"

    // MARK: Sources

    /// Downloads and unzips the land polygons (reused if present); returns the .shp path.
    static func landPolygons(in directory: URL) async throws -> URL {
        let folder = directory.appendingPathComponent("land-polygons-complete-4326", isDirectory: true)
        let shp = folder.appendingPathComponent("land_polygons.shp")
        if FileManager.default.fileExists(atPath: shp.path) { return shp }
        let zip = directory.appendingPathComponent("land-polygons-complete-4326.zip")
        if !FileManager.default.fileExists(atPath: zip.path) {
            guard let url = URL(string: landPolygonsURL) else { fail("bad URL") }
            var request = URLRequest(url: url)
            request.setValue("RadarView-basemap-tool/0.1", forHTTPHeaderField: "User-Agent")
            print("downloading \(url.absoluteString) (about 930 MB)")
            let (temporary, response) = try await URLSession.shared.download(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                fail("download of \(url.absoluteString) failed: \(response)")
            }
            try FileManager.default.moveItem(at: temporary, to: zip)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try run("/usr/bin/unzip", ["-o", "-q", "-j", zip.path, "-d", folder.path])
        guard FileManager.default.fileExists(atPath: shp.path) else { fail("\(shp.path) not found in \(zip.path)") }
        return shp
    }

    /// Extracts the Nordic lakes from each Overture water file into `<dir>/overture-water-<release>/<part>/water.shp`
    /// (reused if present). Reads the public bucket anonymously; only row groups meeting `sourceBox` are fetched.
    static func overtureLakes(in directory: URL, ogr2ogr: String, extractMissing: Bool = true) throws -> [URL] {
        let root = directory.appendingPathComponent("overture-water-\(overtureRelease)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        @Sendable func folder(_ file: String) -> URL { root.appendingPathComponent(String(file.prefix(10)), isDirectory: true) }
        func shapefile(_ file: String) -> URL { folder(file).appendingPathComponent("water.shp") }
        let missing = overtureWaterFiles.filter { !FileManager.default.fileExists(atPath: shapefile($0).path) }
        if !missing.isEmpty && extractMissing {
            // One ogr2ogr per file, all at once: each is bound by S3 latency, not by this machine.
            print("extracting lakes from \(missing.count) Overture files in parallel (the slow step: tens of minutes)")
            let failures = Failures()
            DispatchQueue.concurrentPerform(iterations: missing.count) { index in
                let file = missing[index]
                let partial = root.appendingPathComponent("\(file.prefix(10)).partial", isDirectory: true)
                let source = "/vsis3/overturemaps-us-west-2/release/\(overtureRelease)/theme=base/type=water/\(file)"
                do {
                    try? FileManager.default.removeItem(at: partial)
                    try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
                    try run(ogr2ogr, [
                        "-f", "ESRI Shapefile", partial.appendingPathComponent("water.shp").path, source,
                        "-spat", "\(sourceBox.minLon)", "\(sourceBox.minLat)", "\(sourceBox.maxLon)", "\(sourceBox.maxLat)",
                        "-where", overtureWaterFilter, "-select", "subtype,class", "-nlt", "MULTIPOLYGON", "-nln", "water",
                    ], environment: [
                        "AWS_NO_SIGN_REQUEST": "YES", "GDAL_HTTP_USERAGENT": "RadarView-basemap-tool/0.1",
                        "CPL_VSIL_CURL_ALLOWED_EXTENSIONS": ".parquet", "CPL_VSIL_CURL_CHUNK_SIZE": "4194304",
                        "CPL_VSIL_CURL_CACHE_SIZE": "536870912", "GDAL_HTTP_MAX_RETRY": "5", "GDAL_HTTP_RETRY_DELAY": "3",
                    ])
                    try FileManager.default.moveItem(at: partial, to: folder(file))
                    print("extracted \(source)")
                } catch {
                    failures.add("\(source): \(error)")
                }
            }
            if let first = failures.messages.first { fail("lake extraction failed: \(first)") }
        }
        var result: [URL] = []
        for file in overtureWaterFiles {
            guard FileManager.default.fileExists(atPath: shapefile(file).path) else {
                print("skipping \(file.prefix(10)): not extracted yet")
                continue
            }
            result.append(shapefile(file))
        }
        return result
    }

    /// The release's divisions/division_boundary file (the type has one file).
    static let overtureBoundaryFile = "part-00000-a2260e87-bd53-5c65-bc03-25c966f55491-c000.zstd.parquet"
    /// Country and region boundaries; the land parts are kept when reading (`readBoundaries`).
    static let overtureBoundaryFilter = "subtype IN ('country','region')"
    static let overtureBoundaryFields = "subtype,admin_level,class,is_land,is_territorial,is_disputed,country,region,sources"
    /// OSM waterway=river lines (not streams, canals, ditches or river areas). An OGR SQL statement, not `-where`:
    /// with ogr2ogr 3.13 and the Parquet driver a `-where` testing OGR_GEOMETRY silently matches nothing.
    static func overtureRiverSQL(_ file: String) -> String {
        "SELECT \"names.primary\", wikidata FROM \"\((file as NSString).deletingPathExtension)\" WHERE subtype = 'river' "
            + "AND class = 'river' AND OGR_GEOMETRY IN ('LINESTRING','MULTILINESTRING')"
    }

    static let overtureEnvironment = [
        "AWS_NO_SIGN_REQUEST": "YES", "GDAL_HTTP_USERAGENT": "RadarView-basemap-tool/0.1",
        "CPL_VSIL_CURL_ALLOWED_EXTENSIONS": ".parquet", "CPL_VSIL_CURL_CHUNK_SIZE": "4194304",
        "CPL_VSIL_CURL_CACHE_SIZE": "536870912", "GDAL_HTTP_MAX_RETRY": "5", "GDAL_HTTP_RETRY_DELAY": "3",
    ]

    /// Extracts `sourceBox` from one Overture GeoParquet file into `<folder>/<name>` as GeoJSON (full OSM coordinate
    /// precision), through `<folder>.partial` so an interrupted run leaves nothing that looks finished.
    static func extractGeoJSON(_ source: String, into folder: URL, name: String, filter: [String], ogr2ogr: String) throws {
        let partial = folder.deletingLastPathComponent().appendingPathComponent("\(folder.lastPathComponent).partial")
        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try run(ogr2ogr, [
            "-f", "GeoJSON", "-lco", "COORDINATE_PRECISION=7", partial.appendingPathComponent(name).path, source,
            "-spat", "\(sourceBox.minLon)", "\(sourceBox.minLat)", "\(sourceBox.maxLon)", "\(sourceBox.maxLat)",
        ] + filter + ["-nln", (name as NSString).deletingPathExtension], environment: overtureEnvironment)
        try FileManager.default.moveItem(at: partial, to: folder)
    }

    /// Country and region boundaries meeting `sourceBox`, extracted into
    /// `<dir>/overture-boundaries-<release>/boundaries.geojson` unless already there (≈15 MB, a few minutes).
    static func overtureBoundaries(in directory: URL, ogr2ogr: String, extractMissing: Bool = true) throws -> URL? {
        let folder = directory.appendingPathComponent("overture-boundaries-\(overtureRelease)", isDirectory: true)
        let file = folder.appendingPathComponent("boundaries.geojson")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard extractMissing else { return nil }
        let source = "/vsis3/overturemaps-us-west-2/release/\(overtureRelease)/theme=divisions/type=division_boundary/"
            + overtureBoundaryFile
        print("extracting country and region boundaries from \(source)")
        try extractGeoJSON(source, into: folder, name: "boundaries.geojson",
                           filter: ["-where", overtureBoundaryFilter, "-select", overtureBoundaryFields], ogr2ogr: ogr2ogr)
        return file
    }

    /// River lines of each Overture water file meeting `sourceBox`, extracted into
    /// `<dir>/overture-rivers-<release>/<part>/rivers.geojson` unless already there (all files in parallel; as slow
    /// as the lake extraction, the same row groups are read).
    static func overtureRivers(in directory: URL, ogr2ogr: String, extractMissing: Bool = true) throws -> [URL] {
        let root = directory.appendingPathComponent("overture-rivers-\(overtureRelease)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        @Sendable func folder(_ file: String) -> URL { root.appendingPathComponent(String(file.prefix(10)), isDirectory: true) }
        func geojson(_ file: String) -> URL { folder(file).appendingPathComponent("rivers.geojson") }
        let missing = overtureWaterFiles.filter { !FileManager.default.fileExists(atPath: geojson($0).path) }
        if !missing.isEmpty && extractMissing {
            print("extracting rivers from \(missing.count) Overture files in parallel (tens of minutes)")
            let failures = Failures()
            DispatchQueue.concurrentPerform(iterations: missing.count) { index in
                let file = missing[index]
                let source = "/vsis3/overturemaps-us-west-2/release/\(overtureRelease)/theme=base/type=water/\(file)"
                do {
                    try extractGeoJSON(source, into: folder(file), name: "rivers.geojson",
                                       filter: ["-sql", overtureRiverSQL(file)], ogr2ogr: ogr2ogr)
                    print("extracted \(source)")
                } catch {
                    failures.add("\(source): \(error)")
                }
            }
            if let first = failures.messages.first { fail("river extraction failed: \(first)") }
        }
        return overtureWaterFiles.compactMap { file in
            guard FileManager.default.fileExists(atPath: geojson(file).path) else {
                print("skipping rivers of \(file.prefix(10)): not extracted yet")
                return nil
            }
            return geojson(file)
        }
    }

    /// Error messages collected from concurrent workers.
    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ message: String) { lock.lock(); list.append(message); lock.unlock() }
        var messages: [String] { lock.lock(); defer { lock.unlock() }; return list }
    }

    /// A ring or a piece of one, with what the per-level filters need.
    struct SourceLine {
        var points: Polyline
        var kind: LayerKind
        var closed: Bool
        /// |area| of the whole ring in m² (also for pieces cut from it).
        var area: Double
        /// For an island in a lake, the lake's area; otherwise `area`.
        var parentArea: Double
        var isLakeIsland: Bool
        /// Rivers: length in metres of the river system the line belongs to (see `measureRiverSystems`).
        var systemLength = 0.0

        static func line(_ points: Polyline, kind: LayerKind) -> SourceLine {
            SourceLine(points: points, kind: kind, closed: points.count >= 4 && points.first == points.last,
                       area: 0, parentArea: 0, isLakeIsland: false)
        }
    }

    /// Country (→ border) and region (→ regionBorder) boundaries, clipped to `sourceBox`: the land parts into `lines`,
    /// the maritime parts into `maritime` (Overture also calls the stretches in wide river mouths and lagoons maritime;
    /// `addInlandParts` recovers those). Fails unless every source record of every feature is OpenStreetMap data
    /// under the ODbL.
    static func readBoundaries(_ url: URL, into lines: inout [SourceLine], maritime: inout [SourceLine]) throws {
        var counts: [LayerKind: Int] = [:]
        for feature in try GeoJSON.read(url) {
            var sources = feature.property("sources")
            if let text = sources as? String { sources = try? JSONSerialization.jsonObject(with: Data(text.utf8)) }
            let records = (sources as? [Any]) ?? []
            guard !records.isEmpty else { fail("\(url.path): a boundary without sources") }
            for case let record as [String: Any] in records {
                let licence = record["license"] as? String, dataset = record["dataset"] as? String
                guard licence == "ODbL-1.0", dataset == "OpenStreetMap" else {
                    fail("\(url.path): boundary source \(dataset ?? "?") under \(licence ?? "no licence"), not OSM/ODbL")
                }
            }
            let land = feature.string("class") == "land"
            guard land || feature.string("class") == "maritime" else { continue }
            let kind: LayerKind
            switch feature.string("subtype") {
            case "country": kind = .border
            case "region": kind = .regionBorder
            default: continue
            }
            for line in feature.lines {
                for piece in Geometry.clip(Geometry.deduplicated(line), to: sourceBox) where piece.count >= 2 {
                    if land {
                        lines.append(.line(piece, kind: kind))
                        counts[kind, default: 0] += 1
                    } else {
                        maritime.append(.line(piece, kind: kind))
                    }
                }
            }
        }
        print("boundaries: \(counts[.border] ?? 0) country and \(counts[.regionBorder] ?? 0) region land lines, "
              + "\(maritime.count) maritime lines")
    }

    /// Adds the parts of maritime boundary lines that lie on land as far as the OpenStreetMap coastline is concerned
    /// (wide river mouths and lagoons that the boundary data counts as sea, such as the Torne at Tornio and the
    /// Vyborg bay). Each line is cut where it crosses the coastline, and a part is on land if a ray from its middle
    /// due north to the top of `sourceBox` (open sea at 72.5°N across the whole coverage) crosses the coastline an odd
    /// number of times. Clipping to `sourceBox` only removed coastline outside it, so the count is exact; a nearest-
    /// shore side test is not, because a few stray coastline islets lie inside land (in rivers).
    static func addInlandParts(of maritime: [SourceLine], coast: [SourceLine], into lines: inout [SourceLine]) -> (kept: Int, km: Double) {
        let index = SegmentIndex(cellMeters: 1_000)
        var wanted = Set<UInt64>()
        for line in maritime {
            for (a, b) in zip(line.points, line.points.dropFirst()) { wanted.formUnion(index.cells(from: a, to: b)) }
        }
        var segments: [(Point, Point)] = []
        var buckets: [UInt64: [Int32]] = [:]
        for line in coast {
            for (a, b) in zip(line.points, line.points.dropFirst()) {
                var added = false
                for cell in index.cells(from: a, to: b) where wanted.contains(cell) {
                    buckets[cell, default: []].append(Int32(segments.count))
                    added = true
                }
                if added { segments.append((a, b)) }
            }
        }

        // Cut every line at its proper crossings with the coastline.
        var parts: [(line: Int, points: Polyline)] = []
        for (n, line) in maritime.enumerated() {
            var pieces: [Polyline] = [[line.points[0]]]
            for (a, b) in zip(line.points, line.points.dropFirst()) {
                let near = Set(index.cells(from: a, to: b).flatMap { buckets[$0] ?? [] }).sorted()
                var ts: [Double] = []
                for s in near {
                    let (c, d) = segments[Int(s)]
                    if TopologySimplifier.properlyCross(a, b, c, d), let t = Geometry.intersection(a, b, c, d) { ts.append(t) }
                }
                for t in ts.sorted() {
                    let x = a + (b - a) * t
                    pieces[pieces.count - 1].append(x)
                    pieces.append([x])
                }
                pieces[pieces.count - 1].append(b)
            }
            for piece in pieces.map(Geometry.deduplicated) where piece.count >= 2 { parts.append((n, piece)) }
        }

        // Ray parity at the middle of each part's middle segment (never on the coastline: parts end at crossings).
        let probes: [Point] = parts.map { part in
            let i = (part.points.count - 1) / 2
            return (part.points[i] + part.points[i + 1]) * 0.5
        }
        let order = probes.indices.sorted { (probes[$0].x, $0) < (probes[$1].x, $1) }
        let xs = order.map { probes[$0].x }
        var land = [Bool](repeating: false, count: probes.count)
        for line in coast {
            for (a, b) in zip(line.points, line.points.dropFirst()) where a.x != b.x {
                // Probes with min ≤ x < max, the half-open rule that counts a ray through a vertex once.
                let lo = min(a.x, b.x), hi = max(a.x, b.x)
                var i = 0, upper = xs.count
                while i < upper {
                    let mid = (i + upper) / 2
                    if xs[mid] < lo { i = mid + 1 } else { upper = mid }
                }
                while i < xs.count && xs[i] < hi {
                    let p = probes[order[i]]
                    if a.y + (p.x - a.x) * (b.y - a.y) / (b.x - a.x) > p.y { land[order[i]].toggle() }
                    i += 1
                }
            }
        }

        var kept = 0, km = 0.0
        for (part, isLand) in zip(parts, land) where isLand {
            // Skip the slivers left where a line ends on the coastline (the cut lands a rounding error from its end).
            let length = zip(part.points, part.points.dropFirst()).reduce(0) { $0 + Geometry.segmentLength($1.0, $1.1) }
            guard length >= 5 else { continue }
            lines.append(.line(part.points, kind: maritime[part.line].kind))
            kept += 1
            km += length / 1000
        }
        return (kept, km)
    }

    /// River lines with their names, clipped to `sourceBox`.
    static func readRivers(_ url: URL, into rivers: inout [(line: Polyline, name: String)]) throws {
        for feature in try GeoJSON.read(url) {
            let name = feature.string("names.primary") ?? ""
            for line in feature.lines {
                for piece in Geometry.clip(Geometry.deduplicated(line), to: sourceBox) where piece.count >= 2 {
                    rivers.append((piece, name))
                }
            }
        }
    }

    /// Largest gap between two pieces of a named river that `measureRiverSystems` joins into one system (a lake or a
    /// dam between: the Oulujoki is seven pieces, the Kymijoki more). Generic names repeat (Norway has dozens of
    /// Storelva), so the gap stays short: at 60 km, chains of unrelated Storelvas made a 220 km "river".
    static let riverGapMeters = 20_000.0
    /// A main river (one leaving a large lake, or a piece of one) also continues into a piece of its name this far
    /// away: the Kymijoki leaves Päijänne and runs 30 km through Ruotsalainen and Konnivesi; the Göta älv is unnamed for
    /// 52 km around Trollhättan.
    static let mainRiverGapMeters = 60_000.0
    /// Rivers leaving a lake at least this large (m²) carry its water: they count as main rivers however short
    /// (the Neva, Göta älv, Narva, Vuoksi, Oulujoki and the Kymijoki from Ladoga, Vänern, Peipus, Saimaa,
    /// Oulujärvi and Päijänne).
    static let largeLakeArea = 500e6
    /// How close to a large lake's shore a river's source must be to leave it, metres.
    static let lakeOutflowMeters = 1_000.0

    /// River lines as source lines, each with the length of its river system: the connected ways of one name
    /// (ways meet at shared OSM nodes, so end points match exactly), joined across gaps of up to `riverGapMeters`
    /// where one piece's mouth is near the next piece's source. Unnamed ways are systems of their own. A system with a
    /// source within `lakeOutflowMeters` of the shore of a lake of at least `largeLakeArea` is a main river: it counts
    /// as infinitely long (drawn at every level), and so does a piece of its name whose source is within
    /// `mainRiverGapMeters` of its mouth.
    /// A named system whose way starts on another system's line (OSM ways run downstream, so this is a branch flowing
    /// out of it: the mouth branches of the Kymijoki, or a river that changes its name below a confluence, like the
    /// Daugava) counts as long as that one, so main rivers reach the sea through their deltas. An unnamed way inherits
    /// only where a longer system ends without continuing: unnamed ways starting part-way along a river are mostly
    /// short side channels (tens of thousands of them, a third of the river vertices).
    static func measureRiverSystems(_ rivers: [(line: Polyline, name: String)], largeLakes: [Polyline]) -> [SourceLine] {
        var parent = Array(rivers.indices)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func key(_ p: Point) -> SIMD2<Int64> { SIMD2(Int64((p.x * 1e7).rounded()), Int64((p.y * 1e7).rounded())) }
        // End points sorted by (name, point): ways of one name meeting at a node are neighbours.
        var ends: [(name: String, p: SIMD2<Int64>, index: Int)] = []
        for (i, r) in rivers.enumerated() where !r.name.isEmpty {
            if let a = r.line.first, let b = r.line.last {
                ends.append((r.name, key(a), i))
                ends.append((r.name, key(b), i))
            }
        }
        ends.sort { ($0.name, $0.p.x, $0.p.y, $0.index) < ($1.name, $1.p.x, $1.p.y, $1.index) }
        for k in ends.indices.dropFirst() where ends[k].name == ends[k - 1].name && ends[k].p == ends[k - 1].p {
            let a = find(ends[k].index), b = find(ends[k - 1].index)
            if a != b { parent[max(a, b)] = min(a, b) }
        }
        // Across gaps: per name, a piece whose mouth (an end no way of the piece starts at) lies within the gap of
        // another piece's source (a start no way of it ends at) continues into it.
        var bridged = 0
        var mainLinks: [(Int, Int)] = []   // longer gaps, for main rivers only
        var groupStart = 0
        while groupStart < ends.count {
            var groupEnd = groupStart
            while groupEnd < ends.count && ends[groupEnd].name == ends[groupStart].name { groupEnd += 1 }
            let members = Set(ends[groupStart..<groupEnd].map(\.index)).sorted()
            groupStart = groupEnd
            guard members.count > 1 else { continue }
            var pieces: [Int: (starts: [Point], ends: [Point])] = [:]
            for i in members {
                let root = find(i)
                pieces[root, default: ([], [])].starts.append(rivers[i].line[0])
                pieces[root, default: ([], [])].ends.append(rivers[i].line[rivers[i].line.count - 1])
            }
            let roots = pieces.keys.sorted()
            guard roots.count > 1 else { continue }
            var mouths: [[Point]] = [], sources: [[Point]] = []
            for root in roots {
                let piece = pieces[root]!
                let startKeys = Set(piece.starts.map(key)), endKeys = Set(piece.ends.map(key))
                mouths.append(piece.ends.filter { !startKeys.contains(key($0)) })
                sources.append(piece.starts.filter { !endKeys.contains(key($0)) })
            }
            var links: [(Int, Int)] = []
            for a in roots.indices {
                for b in roots.indices where b != a {
                    var gap = Double.infinity
                    for m in mouths[a] { for s in sources[b] { gap = min(gap, Geometry.segmentLength(m, s)) } }
                    if gap <= riverGapMeters { links.append((roots[a], roots[b])) }
                    else if gap <= mainRiverGapMeters { mainLinks.append((roots[a], roots[b])) }
                }
            }
            for (a, b) in links {
                let ra = find(a), rb = find(b)
                if ra != rb { parent[max(ra, rb)] = min(ra, rb); bridged += 1 }
            }
        }
        var length = [Double](repeating: 0, count: rivers.count)
        for (i, r) in rivers.enumerated() {
            length[find(i)] += zip(r.line, r.line.dropFirst()).reduce(0) { $0 + Geometry.segmentLength($1.0, $1.1) }
        }

        // Lake outflows: systems with a source (a start no way of the system ends at) near a large lake's shore.
        let index = SegmentIndex(cellMeters: lakeOutflowMeters)
        var lakeSegments: [(Point, Point)] = []
        var buckets: [UInt64: [Int32]] = [:]
        for ring in largeLakes {
            for (a, b) in zip(ring, ring.dropFirst()) {
                for cell in index.cells(from: a, to: b) { buckets[cell, default: []].append(Int32(lakeSegments.count)) }
                lakeSegments.append((a, b))
            }
        }
        // A source of a named system is a start that no way of the system ends at (the Narva's first way starts at
        // the end of an unnamed line drawn through Peipus); an unnamed way's start must be no way's end at all (or
        // every unnamed line drawn across a lake from an inflow's mouth would leave it).
        var wayEnds = Set<SIMD2<Int64>>(), systemEnds = Set<SIMD3<Int64>>()
        for (i, r) in rivers.enumerated() {
            if let b = r.line.last { let k = key(b); wayEnds.insert(k); systemEnds.insert(SIMD3(Int64(find(i)), k.x, k.y)) }
        }
        var outflows = Set<Int>()
        for (i, r) in rivers.enumerated() where !outflows.contains(find(i)) {
            guard let a = r.line.first else { continue }
            let k = key(a)
            if r.name.isEmpty ? wayEnds.contains(k) : systemEnds.contains(SIMD3(Int64(find(i)), k.x, k.y)) { continue }
            var cells = index.cells(around: a, radius: lakeOutflowMeters).flatMap { buckets[$0] ?? [] }
            cells.sort()
            let near = cells.contains { s in
                Geometry.segmentLength(a, Geometry.nearestPoint(on: lakeSegments[Int(s)].0, lakeSegments[Int(s)].1, to: a))
                    <= lakeOutflowMeters
            }
            if near { outflows.insert(find(i)) }
        }
        for root in outflows { length[root] = .infinity }

        let own = length
        var starts = Set<SIMD2<Int64>>()
        for r in rivers { if let a = r.line.first { starts.insert(key(a)) } }
        // Where a system ends without continuing (no way of it starts at that end): its mouths.
        var systemStarts = Set<SIMD3<Int64>>()
        for (i, r) in rivers.enumerated() {
            if let a = r.line.first { let k = key(a); systemStarts.insert(SIMD3(Int64(find(i)), k.x, k.y)) }
        }
        for _ in 0..<8 {
            // The longest system through each point where some way starts (not counting ways starting there), and
            // the longest system ending there.
            var through: [SIMD2<Int64>: Double] = [:], mouth: [SIMD2<Int64>: Double] = [:]
            for (i, r) in rivers.enumerated() {
                let l = length[find(i)]
                for p in r.line.dropFirst() {
                    let k = key(p)
                    if starts.contains(k), l > through[k] ?? 0 { through[k] = l }
                }
                let e = key(r.line[r.line.count - 1])
                if starts.contains(e), !systemStarts.contains(SIMD3(Int64(find(i)), e.x, e.y)), l > mouth[e] ?? 0 { mouth[e] = l }
            }
            var changed = false
            for (a, b) in mainLinks where length[find(a)] == .infinity && length[find(b)] < .infinity {
                length[find(b)] = .infinity
                changed = true
            }
            for (i, r) in rivers.enumerated() {
                // Named ways inherit at any point of a longer river; unnamed ones only where it ends (its unnamed
                // continuation, like the Göta älv's first kilometres out of Vänern), not as side channels.
                guard let a = r.line.first, let l = (r.name.isEmpty ? mouth : through)[key(a)], l > length[find(i)] else { continue }
                length[find(i)] = l
                changed = true
            }
            if !changed { break }
        }
        let raised = rivers.indices.filter { length[find($0)] > own[find($0)] }
        print(String(format: "rivers: %d ways in %d systems (%d gaps bridged, %d leave large lakes); %d ways (%.0f km) branch "
                     + "off longer rivers and count as part of them", rivers.count, Set(rivers.indices.map(find)).count, bridged,
                     outflows.count, raised.count,
                     raised.reduce(0) { $0 + zip(rivers[$1].line, rivers[$1].line.dropFirst()).reduce(0) { $0 + Geometry.segmentLength($1.0, $1.1) } } / 1000))
        return rivers.indices.map { i in
            var line = SourceLine.line(rivers[i].line, kind: .river)
            line.systemLength = length[find(i)]
            return line
        }
    }

    /// Rings of the polygons meeting `sourceBox`; rings crossing its edge are cut into open pieces.
    static func readRings(_ shp: URL, kind: LayerKind, into lines: inout [SourceLine]) throws {
        let reader = try ShapefilePolygonReader(url: shp)
        reader.forEachPolygon(intersecting: sourceBox) { record in
            var lakeArea = 0.0
            for ring in record.rings {
                guard ring.count >= 4, ring.first == ring.last, let bounds = Box.bounds(of: ring),
                      bounds.intersects(sourceBox) else { continue }
                let signed = Geometry.signedArea(ring)
                let area = abs(signed)
                // Shapefile outer rings run clockwise (negative here), holes counter-clockwise.
                let isHole = signed > 0
                if !isHole { lakeArea = area }
                let isLakeIsland = kind == .lake && isHole
                let parent = isLakeIsland ? lakeArea : area
                let inside = sourceBox.contains(Point(bounds.minLon, bounds.minLat))
                    && sourceBox.contains(Point(bounds.maxLon, bounds.maxLat))
                if inside {
                    lines.append(SourceLine(points: ring, kind: kind, closed: true, area: area, parentArea: parent,
                                            isLakeIsland: isLakeIsland))
                } else {
                    for piece in Geometry.clip(ring, to: sourceBox) {
                        lines.append(SourceLine(points: piece, kind: kind, closed: false, area: area,
                                                parentArea: parent, isLakeIsland: isLakeIsland))
                    }
                }
            }
        }
    }

    /// Drops lake rings that mostly run along the coastline: water mapped on top of the sea (lagoons, bays tagged
    /// natural=water) would otherwise be drawn as a second, lake-styled coastline. Both sources carry OSM node
    /// coordinates, so shared boundaries match exactly on the 1e-7° node grid. Returns the number dropped.
    static func dropLakesAlongCoast(_ lines: inout [SourceLine]) -> Int {
        func key(_ p: Point) -> Int64 {
            Int64((p.x * 1e7).rounded()) << 32 | Int64((p.y * 1e7).rounded())
        }
        var coast = Set<Int64>()
        for line in lines where line.kind == .coastline { for p in line.points { coast.insert(key(p)) } }
        var dropped = 0
        lines.removeAll { line in
            guard line.kind == .lake, !line.isLakeIsland, line.points.count >= 4 else { return false }
            let shared = line.points.reduce(0) { $0 + (coast.contains(key($1)) ? 1 : 0) }
            guard Double(shared) > 0.5 * Double(line.points.count) else { return false }
            dropped += 1
            if line.area > 1e6, let b = Box.bounds(of: line.points) {
                print(String(format: "  dropped lake along the coast: %.1f km² at %.3f°E %.3f°N (%d of %d vertices shared)",
                             line.area / 1e6, (b.minLon + b.maxLon) / 2, (b.minLat + b.maxLat) / 2, shared, line.points.count))
            }
            return true
        }
        return dropped
    }

    static func selected(_ line: SourceLine, _ level: DetailLevelSpec) -> Bool {
        switch line.kind {
        case .lake:
            if line.isLakeIsland { return line.area >= level.minLakeIslandArea && line.parentArea >= level.minLakeArea }
            return line.area >= level.minLakeArea
        case .coastline:
            return line.area >= level.minIslandArea
        case .border, .regionBorder:
            return true
        case .river:
            return line.systemLength >= level.minRiverLengthKm * 1000
        }
    }

    // MARK: Tiling

    /// Kinds in tiles, in the order their layers are written.
    static let tileKinds: [LayerKind] = [.coastline, .lake, .border, .regionBorder, .river]

    /// One kind's strips in one tile. Vertices are packed `qx | qy << 16`, tile-relative (vertex encoding 1).
    struct TileLayer {
        var vertices: [UInt32] = []
        var starts: [UInt32] = [0]
        var stripCount: Int { starts.count - 1 }
    }

    /// Steps per tile side. A power of two makes `tileMin + q × size / steps` exact in float32 for every tile
    /// size used here (see the format notes in Sources/RadarData/BasemapDetail.swift).
    static let quantizationSteps = 32768.0

    static func quantize(_ p: Point, in box: Box) -> UInt32 {
        let qx = ((p.x - box.minLon) / (box.maxLon - box.minLon) * quantizationSteps).rounded()
        let qy = ((p.y - box.minLat) / (box.maxLat - box.minLat) * quantizationSteps).rounded()
        return UInt32(max(0, min(quantizationSteps, qx))) | UInt32(max(0, min(quantizationSteps, qy))) << 16
    }

    static func dequantize(_ q: UInt32, in box: Box) -> Point {
        Point(box.minLon + Double(q & 0xFFFF) * ((box.maxLon - box.minLon) / quantizationSteps),
              box.minLat + Double(q >> 16) * ((box.maxLat - box.minLat) / quantizationSteps))
    }

    struct LevelBuild {
        var spec: DetailLevelSpec
        var grid: TileGrid
        /// Per tile, one layer per `tileKinds` entry.
        var tiles: [[TileLayer]]
        var vertexCount: Int { tiles.reduce(0) { $0 + $1.reduce(0) { $0 + $1.vertices.count } } }
        var stripCount: Int { tiles.reduce(0) { $0 + $1.reduce(0) { $0 + $1.stripCount } } }
        /// Bit `1 << kind code` for every kind with at least one strip.
        var kindMask: UInt32 {
            var mask: UInt32 = 0
            for (i, kind) in tileKinds.enumerated() where tiles.contains(where: { $0[i].stripCount > 0 }) {
                mask |= 1 << kind.rawValue
            }
            return mask
        }
        /// Statistics from the build, printed by main.swift.
        var notes: [String] = []
    }

    static func grid(for spec: DetailLevelSpec) -> TileGrid {
        let columns = Int(((coverage.maxLon - coverage.minLon) / spec.tileWidth).rounded())
        let rows = Int(((coverage.maxLat - coverage.minLat) / spec.tileHeight).rounded())
        precondition(Double(columns) * spec.tileWidth == coverage.maxLon - coverage.minLon
                     && Double(rows) * spec.tileHeight == coverage.maxLat - coverage.minLat,
                     "tiles must fill the coverage exactly")
        return TileGrid(originLon: coverage.minLon, originLat: coverage.minLat, tileWidth: spec.tileWidth,
                        tileHeight: spec.tileHeight, columns: columns, rows: rows)
    }

    /// The float32 vertex the reader decodes for `p` in a tile. Exact, so it equals what any implementation of
    /// the documented decoding gives.
    static func decoded(_ p: Point, in box: Box) -> SIMD2<Float> {
        let d = dequantize(quantize(p, in: box), in: box)
        let v = SIMD2<Float>(Float(d.x), Float(d.y))
        precondition(Double(v.x) == d.x && Double(v.y) == d.y, "decoded vertex \(d) is not exact in float32")
        return v
    }

    /// The point `p` snapped to what tile `box` stores for it, as an exact Double.
    static func snapped(_ p: Point, in box: Box) -> Point {
        let v = decoded(p, in: box)
        return Point(Double(v.x), Double(v.y))
    }

    /// Cuts a simplified line into its tiles.
    ///
    /// Each tile gets its pieces as strips of 16-bit vertices; consecutive vertices that decode to the same float32
    /// value are merged. Two cases would otherwise leave sub-metre gaps at tile edges: a piece running along a
    /// tile edge, and a sliver that crosses into a tile by less than one quantization step (it would vanish there).
    /// Both stay in the tile the line is already in, the sliver snapped onto that tile's edge, and the line then
    /// continues in the next tile from that same snapped point. Closed rings are rotated to start at the vertex
    /// farthest from any grid line, so a ring lying in one tile stays one closed strip and a ring crossing tiles is
    /// joined where it started.
    static func addLine(_ line: Polyline, closed: Bool, kindIndex: Int, grid: TileGrid, tiles: inout [[TileLayer]]) {
        let line = closed ? rotatedAwayFromGridLines(line, grid: grid) : line
        var pieces: [(tile: Int, points: Polyline)] = []
        var open = false
        var substitute: (original: Point, replacement: Point)?
        grid.walk(line) { a, b, tile in
            var a = a
            if let s = substitute, s.original == a { a = s.replacement }
            substitute = nil
            guard let tile else { open = false; return }
            if open, let last = pieces.last, last.points.last == a {
                if last.tile == tile {
                    pieces[pieces.count - 1].points.append(b)
                    return
                }
                let current = grid.tileBounds(x: last.tile % grid.columns, y: last.tile / grid.columns)
                if current.contains(a) && current.contains(b) {
                    // Along the shared edge: keep it in the current tile.
                    pieces[pieces.count - 1].points.append(b)
                    return
                }
                let own = grid.tileBounds(x: tile % grid.columns, y: tile / grid.columns)
                if decoded(a, in: own) == decoded(b, in: own) {
                    // A sliver that would collapse in its own tile: snap it onto the current tile's edge.
                    let b2 = snapped(b, in: current)
                    pieces[pieces.count - 1].points.append(b2)
                    substitute = (b, b2)
                    return
                }
            }
            pieces.append((tile, [a, b]))
            open = true
        }
        if closed, pieces.count >= 2, let first = pieces.first, let last = pieces.last, first.tile == last.tile,
           last.points.last == first.points.first {
            pieces[0].points = last.points + first.points.dropFirst()
            pieces.removeLast()
        }
        for piece in pieces {
            let box = grid.tileBounds(x: piece.tile % grid.columns, y: piece.tile / grid.columns)
            var strip: [UInt32] = []
            var lastDecoded: SIMD2<Float>?
            strip.reserveCapacity(piece.points.count)
            for p in piece.points {
                let v = decoded(p, in: box)
                if v != lastDecoded { strip.append(quantize(p, in: box)) }
                lastDecoded = v
            }
            guard strip.count >= 2 else { continue }
            tiles[piece.tile][kindIndex].vertices.append(contentsOf: strip)
            tiles[piece.tile][kindIndex].starts.append(UInt32(tiles[piece.tile][kindIndex].vertices.count))
        }
    }

    /// A closed ring (first == last) restarted at the vertex farthest from the grid lines, relative to tile size.
    static func rotatedAwayFromGridLines(_ ring: Polyline, grid: TileGrid) -> Polyline {
        guard ring.count >= 4, ring.first == ring.last else { return ring }
        func clearance(_ p: Point) -> Double {
            let fx = (p.x - grid.originLon) / grid.tileWidth, fy = (p.y - grid.originLat) / grid.tileHeight
            let dx = fx - fx.rounded(.down), dy = fy - fy.rounded(.down)
            return min(min(dx, 1 - dx), min(dy, 1 - dy))
        }
        var best = 0, bestClearance = -1.0
        for i in 0..<(ring.count - 1) {
            let c = clearance(ring[i])
            if c > bestClearance { bestClearance = c; best = i }
        }
        guard best > 0 else { return ring }
        return Array(ring[best..<(ring.count - 1)]) + Array(ring[0...best])
    }

    static func build(level spec: DetailLevelSpec, from sources: [SourceLine]) -> LevelBuild {
        let clock = ContinuousClock()
        let start = clock.now
        var chosen = sources.filter { selected($0, spec) }
        let hiddenIslandBorders = dropBordersOnHiddenIslands(&chosen, sources: sources, spec: spec)
        let inputVertices = chosen.reduce(0) { $0 + $1.points.count }
        let methods = chosen.map { spec.method(for: $0.kind) }

        // Visvalingam–Whyatt fixes a ring's first vertex: start each ring at a vertex it keeps anyway.
        chosen.withUnsafeMutableBufferPointer { buffer in
            let lines = SendableBuffer(buffer)
            let chunk = 256
            DispatchQueue.concurrentPerform(iterations: (lines.base.count + chunk - 1) / chunk) { c in
                for i in (c * chunk)..<min(lines.base.count, (c + 1) * chunk) where lines.base[i].closed {
                    guard case .visvalingamWhyatt(let area) = methods[i] else { continue }
                    lines.base[i].points = TopologySimplifier.rotatedForVisvalingamWhyatt(lines.base[i].points, area: area)
                }
            }
        }

        // Shores are simplified and repaired together, borders likewise; rivers alone, without repair (they run
        // through lakes and may end a little past the shore; `snapEnds` handles that).
        var notes = ["border lines on islands too small for this level, dropped: \(hiddenIslandBorders)"]
        var simplified = [Polyline](repeating: [], count: chosen.count)
        let groups: [(String, Set<LayerKind>, Int)] = [
            ("shores", [.coastline, .lake], 25), ("borders", [.border, .regionBorder], 25), ("rivers", [.river], 0),
        ]
        for (name, kinds, iterations) in groups {
            let members = chosen.indices.filter { kinds.contains(chosen[$0].kind) }
            let result = TopologySimplifier.simplify(members.map { chosen[$0].points }, methods: members.map { methods[$0] },
                                                     maxIterations: iterations)
            var before = 0, after = 0
            for (k, i) in members.enumerated() {
                simplified[i] = result.kept[k].map { chosen[i].points[Int($0)] }
                before += chosen[i].points.count
                after += simplified[i].count
            }
            notes.append("\(name): \(members.count) lines, \(before) → \(after) vertices"
                         + (iterations > 0 ? "; repair \(result.iterations) rounds, \(result.repairedSegments) segments, "
                            + "\(result.sourceCrossings) crossings in the source" : ""))
        }
        let simplifyTime = clock.now

        let kinds = chosen.map(\.kind)
        let borders = snapEnds(&simplified, movable: kinds.indices.filter { kinds[$0] == .border || kinds[$0] == .regionBorder },
                               onto: kinds.indices.filter { kinds[$0] == .coastline }, radius: spec.snapRadiusMeters)
        let rivers = snapEnds(&simplified, movable: kinds.indices.filter { kinds[$0] == .river },
                              onto: kinds.indices.filter { kinds[$0] == .coastline || kinds[$0] == .lake },
                              radius: spec.snapRadiusMeters)
        notes.append("border ends onto the coast: \(borders.trimmed) trimmed, \(borders.extended) extended, "
                     + "\(borders.untouched) already on it, \(borders.free) free (of \(borders.candidates) unshared ends), e.g. "
                     + borders.freeEnds.prefix(12).map { String(format: "%.4f,%.4f", $0.x, $0.y) }.joined(separator: " "))
        notes.append("river ends onto shores: \(rivers.trimmed) trimmed, \(rivers.extended) extended, "
                     + "\(rivers.untouched) already on one, \(rivers.free) free (of \(rivers.candidates) unshared ends)")

        let grid = grid(for: spec)
        var tiles = [[TileLayer]](repeating: tileKinds.map { _ in TileLayer() }, count: grid.columns * grid.rows)
        for (index, line) in chosen.enumerated() {
            guard let kindIndex = tileKinds.firstIndex(of: line.kind) else { continue }
            let points = simplified[index]
            addLine(points, closed: points.count >= 4 && points.first == points.last, kindIndex: kindIndex, grid: grid,
                    tiles: &tiles)
        }
        let build = LevelBuild(spec: spec, grid: grid, tiles: tiles, notes: notes)
        print(String(format: "level %.0f m (lakes %.0f m): %d lines, %d → %d vertices, %d strips; %.1f s (simplify %.1f s, "
                     + "snap and tiles %.1f s)",
                     spec.toleranceMeters, spec.lakeToleranceMeters, chosen.count, inputVertices, build.vertexCount, build.stripCount,
                     (clock.now - start) / .seconds(1), (simplifyTime - start) / .seconds(1),
                     (clock.now - simplifyTime) / .seconds(1)))
        for note in notes { print("  \(note)") }
        return build
    }

    /// Drops border and region border lines that cross an island the level leaves out (they would float in the sea):
    /// lines shorter than 10 km whose middle lies inside a closed coastline ring below `minIslandArea`.
    static func dropBordersOnHiddenIslands(_ chosen: inout [SourceLine], sources: [SourceLine], spec: DetailLevelSpec) -> Int {
        let hidden = sources.filter { $0.kind == .coastline && $0.closed && $0.area < spec.minIslandArea }
        let bounds = hidden.map { Box.bounds(of: $0.points)! }
        var dropped = 0
        chosen.removeAll { line in
            guard line.kind == .border || line.kind == .regionBorder, line.points.count >= 2 else { return false }
            let length = zip(line.points, line.points.dropFirst()).reduce(0) { $0 + Geometry.segmentLength($1.0, $1.1) }
            guard length < 10_000 else { return false }
            let middle = line.points.count > 2 ? line.points[line.points.count / 2]
                : (line.points[0] + line.points[1]) * 0.5
            for (island, box) in zip(hidden, bounds) where box.contains(middle) {
                if Geometry.contains(island.points, middle) { dropped += 1; return true }
            }
            return false
        }
        return dropped
    }

    // MARK: Line ends onto shores

    struct SnapCounts {
        var candidates = 0, trimmed = 0, extended = 0, untouched = 0, free = 0
        var freeEnds: [Point] = []
    }

    /// Moves the free ends of the `movable` lines onto the `onto` lines (both already simplified), so that borders end
    /// on the drawn coast and rivers on the drawn shore. A free end is one no other movable line shares and not on the
    /// edge of `sourceBox`. If the line crosses a target line within `radius` metres of its end, the part past the
    /// crossing nearest to the end is cut off (an overshoot); otherwise, if a target line passes within `radius`, the
    /// nearest point on it is appended (an undershoot). Ends farther from any target stay.
    static func snapEnds(_ lines: inout [Polyline], movable: [Int], onto targets: [Int], radius: Double) -> SnapCounts {
        var counts = SnapCounts()
        func key(_ p: Point) -> SIMD2<UInt64> { SIMD2(p.x.bitPattern, p.y.bitPattern) }
        var endUses: [SIMD2<UInt64>: Int] = [:]
        for i in movable where lines[i].count >= 2 {
            endUses[key(lines[i][0]), default: 0] += 1
            endUses[key(lines[i][lines[i].count - 1]), default: 0] += 1
        }
        func onSourceEdge(_ p: Point) -> Bool {
            p.x == sourceBox.minLon || p.x == sourceBox.maxLon || p.y == sourceBox.minLat || p.y == sourceBox.maxLat
        }
        var ends: [(line: Int, atStart: Bool)] = []
        for i in movable where lines[i].count >= 2 && lines[i].first != lines[i].last {
            for atStart in [true, false] {
                let p = atStart ? lines[i][0] : lines[i][lines[i].count - 1]
                if endUses[key(p)] == 1 && !onSourceEdge(p) { ends.append((i, atStart)) }
            }
        }
        counts.candidates = ends.count
        guard !ends.isEmpty else { return counts }

        // Target segments in the cells around those ends only.
        let index = SegmentIndex(cellMeters: max(radius, 100))
        var wanted = Set<UInt64>()
        for end in ends {
            let p = end.atStart ? lines[end.line][0] : lines[end.line][lines[end.line].count - 1]
            for cell in index.cells(around: p, radius: radius) { wanted.insert(cell) }
        }
        var segments: [(Point, Point)] = []
        var buckets: [UInt64: [Int32]] = [:]
        for t in targets {
            let line = lines[t]
            for k in line.indices.dropFirst() {
                for cell in index.cells(from: line[k - 1], to: line[k]) where wanted.contains(cell) {
                    buckets[cell, default: []].append(Int32(segments.count))
                }
                segments.append((line[k - 1], line[k]))
            }
        }
        func candidates(near cells: [UInt64]) -> [Int32] {
            var result: [Int32] = []
            for cell in cells { result.append(contentsOf: buckets[cell] ?? []) }
            result.sort()
            var unique: [Int32] = []
            for s in result where unique.last != s { unique.append(s) }
            return unique
        }

        for end in ends {
            var line = lines[end.line]
            if end.atStart { line.reverse() }   // work on the end of the line
            let e = line[line.count - 1]
            // Overshoot: the crossing nearest to the end within `radius` along the line.
            var walked = 0.0
            var cut: (k: Int, point: Point)?
            var k = line.count - 1
            while k > 0, walked <= radius, cut == nil {
                let a = line[k - 1], b = line[k]
                var bestT = -1.0
                for s in candidates(near: index.cells(from: a, to: b)) {
                    let (c, d) = segments[Int(s)]
                    guard TopologySimplifier.properlyCross(a, b, c, d), let t = Geometry.intersection(a, b, c, d) else { continue }
                    if t > bestT { bestT = t; cut = (k, a + (b - a) * t) }
                }
                walked += Geometry.segmentLength(a, b)
                k -= 1
            }
            if let cut {
                line = Array(line[..<cut.k]) + [cut.point]
                counts.trimmed += 1
            } else {
                // Undershoot: the nearest target point within `radius`.
                var best: (distance: Double, point: Point)?
                for s in candidates(near: index.cells(around: e, radius: radius)) {
                    let (c, d) = segments[Int(s)]
                    let q = Geometry.nearestPoint(on: c, d, to: e)
                    let distance = Geometry.segmentLength(e, q)
                    if distance <= radius && distance < (best?.distance ?? .infinity) { best = (distance, q) }
                }
                if let best {
                    if best.distance > 0.01 { line.append(best.point); counts.extended += 1 } else { counts.untouched += 1 }
                } else {
                    counts.free += 1
                    counts.freeEnds.append(e)
                }
            }
            if end.atStart { line.reverse() }
            lines[end.line] = line
        }
        return counts
    }

    // MARK: Writing

    /// Writes the format documented in Sources/RadarData/BasemapDetail.swift.
    static func write(_ levels: [LevelBuild], to url: URL) throws -> Int {
        var writer = BinaryWriter()
        writer.data.append(contentsOf: Array("RVBD".utf8))
        writer.u32(3)
        writer.u32(UInt32(levels.count))
        let attributionBytes = Data(attribution.utf8)
        writer.u32(UInt32(attributionBytes.count))
        let attributionField = writer.data.count; writer.u64(0)
        writer.f32(Float(coverage.minLon)); writer.f32(Float(coverage.minLat))
        writer.f32(Float(coverage.maxLon)); writer.f32(Float(coverage.maxLat))
        let sizeField = writer.data.count; writer.u64(0)
        let extensionField = writer.data.count; writer.u64(0)
        writer.zeros(8)
        precondition(writer.data.count == 64)

        var tableFields: [Int] = []
        for level in levels {
            writer.f32(Float(level.spec.toleranceMeters))
            writer.f32(Float(level.spec.maxViewWidthKm))
            writer.f32(Float(level.spec.minIslandArea / 1e6))
            writer.f32(Float(level.spec.minLakeArea / 1e6))
            writer.f32(Float(level.grid.originLon)); writer.f32(Float(level.grid.originLat))
            writer.f32(Float(level.grid.tileWidth)); writer.f32(Float(level.grid.tileHeight))
            writer.u32(UInt32(level.grid.columns)); writer.u32(UInt32(level.grid.rows))
            tableFields.append(writer.data.count); writer.u64(0)
            writer.u32(UInt32(level.vertexCount))
            writer.f32(Float(level.spec.lakeToleranceMeters))
            writer.u32(UInt32(level.stripCount))
            writer.u32(1)   // vertex encoding: UInt16 tile-relative
        }
        // Version 3: the level extension table.
        writer.align()
        writer.patch64(at: extensionField, UInt64(writer.data.count))
        for level in levels {
            let spec = level.spec
            writer.u32(spec.coastArea != nil || spec.lakeArea != nil ? 1 : 0)   // shores: 0 Douglas–Peucker, 1 Visvalingam–Whyatt
            writer.f32(Float(spec.coastArea ?? 0))
            writer.f32(Float(spec.lakeArea ?? 0))
            writer.f32(Float(spec.borderToleranceMeters))
            writer.f32(Float(spec.riverToleranceMeters))
            writer.f32(Float(spec.minRiverLengthKm))
            writer.u32(level.kindMask)
            writer.u32(0)
        }
        writer.align()
        writer.patch64(at: attributionField, UInt64(writer.data.count))
        writer.data.append(attributionBytes)
        writer.align()

        for (levelIndex, level) in levels.enumerated() {
            writer.align()
            let table = writer.data.count
            writer.patch64(at: tableFields[levelIndex], UInt64(table))
            writer.zeros(16 * level.tiles.count)
            for (tileIndex, tile) in level.tiles.enumerated() {
                let layers = tile.enumerated().filter { $0.element.stripCount > 0 }
                guard !layers.isEmpty else { continue }
                writer.align()
                let record = writer.data.count
                let vertexCount = layers.reduce(0) { $0 + $1.element.vertices.count }
                writer.patch64(at: table + 16 * tileIndex, UInt64(record))
                writer.patch32(at: table + 16 * tileIndex + 8, UInt32(vertexCount))
                writer.patch32(at: table + 16 * tileIndex + 12, UInt32(layers.count))
                var fields: [(vertex: Int, strip: Int)] = []
                for (kindIndex, layer) in layers {
                    writer.u32(tileKinds[kindIndex].rawValue)
                    writer.u32(UInt32(layer.stripCount))
                    writer.u32(UInt32(layer.vertices.count))
                    writer.u32(0)
                    fields.append((writer.data.count, writer.data.count + 8))
                    writer.u64(0); writer.u64(0)
                }
                // All vertex blocks of a tile back to back (one upload), then the strip blocks.
                for (i, (_, layer)) in layers.enumerated() {
                    writer.patch64(at: fields[i].vertex, UInt64(writer.data.count))
                    writer.u32s(layer.vertices)
                }
                for (i, (_, layer)) in layers.enumerated() {
                    writer.align()
                    writer.patch64(at: fields[i].strip, UInt64(writer.data.count))
                    writer.u32s(layer.starts)
                }
            }
        }
        writer.align()
        writer.patch64(at: sizeField, UInt64(writer.data.count))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writer.data.write(to: url, options: .atomic)
        return writer.data.count
    }

    // MARK: Statistics

    /// Independent check of the written geometry: proper crossings between any two segments of `kinds` in one tile,
    /// on the decoded float32 vertices. Returns (crossings, segments checked). The few left are crossings
    /// in the OSM data itself and lines that touch in the source (a lake glued to the coast, two lakes sharing
    /// nodes) nudged across each other by quantization (≤ half a step, 0.4–1.7 m): invisible at any zoom.
    static func countCrossings(_ build: LevelBuild, kinds: Set<LayerKind>) -> (crossings: Int, segments: Int) {
        var crossings = 0, segments = 0
        for y in 0..<build.grid.rows {
            for x in 0..<build.grid.columns {
                let box = build.grid.tileBounds(x: x, y: y)
                var segs: [(Point, Point)] = []
                for (kindIndex, layer) in build.tiles[y * build.grid.columns + x].enumerated()
                    where kinds.contains(tileKinds[kindIndex]) {
                    for s in 0..<layer.stripCount {
                        let lo = Int(layer.starts[s]), hi = Int(layer.starts[s + 1])
                        for i in (lo + 1)..<hi {
                            segs.append((dequantize(layer.vertices[i - 1], in: box), dequantize(layer.vertices[i], in: box)))
                        }
                    }
                }
                segments += segs.count
                guard segs.count > 1 else { continue }
                // 256 × 256 cells per tile, a segment registered in every cell of its bounding box.
                let n = 256.0
                var cells: [(UInt32, Int32)] = []
                for (i, (a, b)) in segs.enumerated() {
                    func cx(_ v: Double) -> Int { max(0, min(255, Int((v - box.minLon) / (box.maxLon - box.minLon) * n))) }
                    func cy(_ v: Double) -> Int { max(0, min(255, Int((v - box.minLat) / (box.maxLat - box.minLat) * n))) }
                    for gy in cy(min(a.y, b.y))...cy(max(a.y, b.y)) {
                        for gx in cx(min(a.x, b.x))...cx(max(a.x, b.x)) { cells.append((UInt32(gy * 256 + gx), Int32(i))) }
                    }
                }
                cells.sort { ($0.0, $0.1) < ($1.0, $1.1) }
                var found = Set<UInt64>()
                var i = 0
                while i < cells.count {
                    var j = i + 1
                    while j < cells.count, cells[j].0 == cells[i].0 { j += 1 }
                    for p in i..<j {
                        for q in (p + 1)..<j {
                            let s = segs[Int(cells[p].1)], t = segs[Int(cells[q].1)]
                            if TopologySimplifier.properlyCross(s.0, s.1, t.0, t.1) {
                                found.insert(UInt64(cells[p].1) << 32 | UInt64(cells[q].1))
                            }
                        }
                    }
                    i = j
                }
                crossings += found.count
            }
        }
        return (crossings, segments)
    }

    /// Vertices and strips of `kind` with at least one vertex inside `box`, over the tiles meeting it.
    static func count(_ build: LevelBuild, kind: LayerKind, in box: Box) -> (vertices: Int, strips: Int) {
        guard let kindIndex = tileKinds.firstIndex(of: kind) else { return (0, 0) }
        var vertices = 0, strips = 0
        for y in 0..<build.grid.rows {
            for x in 0..<build.grid.columns where build.grid.tileBounds(x: x, y: y).intersects(box) {
                let layer = build.tiles[y * build.grid.columns + x][kindIndex]
                let tileBox = build.grid.tileBounds(x: x, y: y)
                for s in 0..<layer.stripCount {
                    var any = false
                    for i in Int(layer.starts[s])..<Int(layer.starts[s + 1]) {
                        if box.contains(dequantize(layer.vertices[i], in: tileBox)) { vertices += 1; any = true }
                    }
                    if any { strips += 1 }
                }
            }
        }
        return (vertices, strips)
    }
}
