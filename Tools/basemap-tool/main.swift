// basemap-tool: builds the bundled basemap resources.
//
//   Sources/RadarData/Resources/basemap.bin         Natural Earth 1:10m (public domain), the whole world, in 4° chunks,
//                                                   plus GeoNames towns (CC BY 4.0) in the US, its territories, Canada,
//                                                   within 250 km of a NEXRAD radar and in Europe, and the National Land
//                                                   Survey of Finland's map names (Nimistö © Maanmittauslaitos, CC BY
//                                                   4.0) of Finland and Åland down to the 1:500 000 map (format version 3)
//   Sources/RadarData/Resources/basemap-places.bin  the fine tier: the same format without lines, holding the Finnish
//                                                   names of the 1:250 000 and 1:100 000 maps and the European GeoNames
//                                                   towns under 1,000 people (loaded after the app's first frame)
//   Sources/RadarData/Resources/basemap-detail.bin  OpenStreetMap coastline, lakes, country and region borders and
//                                                   major rivers (ODbL), lon 2…34, lat 53…72, three levels of detail
//                                                   in lon/lat tiles
//
// Exact command (run from the package root; needs GDAL's ogr2ogr ≥ 3.9 with the Parquet driver, brew install gdal,
// and an API key of the National Land Survey's open interfaces in MML_API_KEY, from the environment only; it is sent
// to the API and never printed or written, and the downloaded names keep no trace of it):
//
//   MML_API_KEY=… swift run -c release basemap-tool --download-dir <new empty dir, or a previous download dir to reuse>
//
// Options: [--output Sources/RadarData/Resources/basemap.bin] [--places-output
// Sources/RadarData/Resources/basemap-places.bin] [--skip-finnish-names (GeoNames towns in Finland too: no key
// needed)] [--detail-output
// Sources/RadarData/Resources/basemap-detail.bin] [--extract-dir DIR (where the Overture boundary and river extracts
// are kept; default: the download dir)] [--only coarse|detail] [--ogr2ogr /opt/homebrew/bin/ogr2ogr]
// [--nexrad-sites Sources/RadarData/Resources/nexrad-sites.json (which GeoNames towns outside the US and Canada to
// keep)] [--tolerance-scale 1.0 (coarse level only)]; for development only: [--skip-lakes] (coastline-only detail
// file) [--only-extracted-lakes] (use the Overture extracts already there, fetch nothing) [--detail-levels 0,1]
// (build only these levels, for quick previews).
//
// Downloads (all reused when already in the download directory, so a re-run with the same directories is offline
// and gives byte-identical output; the 2026-12-09 detail build was checked that way: two runs with the 2026-12-08
// downloads and `--extract-dir` pointing at a second directory holding the boundary and river extracts gave the same
// bytes; so was the 2026-12-09 coarse build, two `--only coarse` runs with the same download directory):
//   • Natural Earth 1:10m zips from naciscdn.org (≈20 MB; coastline, minor islands, country and admin-1 lines,
//     lakes, rivers and lake centrelines, the Europe and North America lake and river supplements, populated places)
//   • GeoNames dumps from https://download.geonames.org/export/dump/ (CC BY 4.0): cities1000.zip (≈11 MB, towns of
//     1,000 or more people: North America), cities500.zip (≈14 MB, towns of 500 or more people: Europe),
//     admin1CodesASCII.txt and countryInfo.txt (region and country names, continents). The 2026-12-09 coarse build
//     used the 2026-12-09 dumps.
//   • the National Land Survey of Finland's map names (Nimistö © Maanmittauslaitos, CC BY 4.0) from the OGC API
//     Features service avoin-paikkatieto.maanmittauslaitos.fi/geographic-names/features/v1, collection
//     placenames_simple: settlements (place type groups 401, 301, 302, 701) of the 1:8M…1:100 000 maps and water
//     (201, 202) of the 1:4.5M…1:250 000 maps, one request series per band, saved as mml-placenames-<scale>-
//     <settlements|water>.tsv (≈2.3 MB; FinnishNames.swift). The 2026-12-09 build used the names fetched that day.
//   • https://osmdata.openstreetmap.de/download/land-polygons-complete-4326.zip (≈930 MB, regenerated daily)
//   • lakes and rivers from the Overture Maps release pinned in Detail.swift (base theme, water type), read
//     anonymously from s3://overturemaps-us-west-2 with a bounding-box filter (only the Nordic row groups are
//     fetched, seven files in parallel, but this is the slow step: ≈40 min for the lakes at the S3 throughput seen
//     on 2026-12-08, leaving ≈1.7 GB of shapefiles behind; the rivers read the same row groups again, ≈21 min on
//     2026-12-09, leaving ≈280 MB of GeoJSON)
//   • country and region boundaries from the same release (divisions theme, division_boundary type), bbox-filtered
//     the same way (≈2 min, 14 MB of GeoJSON)
// Downloaded files are treated as untrusted input. Processing after the downloads takes about two minutes and
// ≈6 GB of memory.
//
// Coarse steps: unzip each Natural Earth dataset, convert to GeoJSON with ogr2ogr (`<name>.world.geojson`),
// simplify (Douglas–Peucker in metres), split every line layer at the detail coverage (strips inside it go last in
// their layer, see `detailStripStart` in Sources/RadarData/Basemap.swift: the detail levels carry coastline, lakes,
// borders, region borders and rivers there), cut the lines into 4° × 4° chunks with 16-bit chunk-relative vertices
// (Coarse.swift), add the GeoNames towns and the Finnish names not already among the Natural Earth places
// (Places.swift) and write format version 3, the fine-tier places to their own file. The coarse build alone
// (`--only coarse`) takes a few seconds once downloaded.
// Detail steps: see Detail.swift.

import Foundation

// Layer kind codes; must match `BasemapLayer.Kind.code` in Sources/RadarData/Basemap.swift.
enum LayerKind: UInt32, CaseIterable {
    case coastline = 0, border = 1, lake = 2, river = 3, regionBorder = 4
}

struct Dataset {
    var name: String          // e.g. "ne_10m_coastline"
    var category: String      // "physical" or "cultural"
    var kind: LayerKind?      // nil for populated places
}

let datasets: [Dataset] = [
    Dataset(name: "ne_10m_coastline", category: "physical", kind: .coastline),
    Dataset(name: "ne_10m_minor_islands_coastline", category: "physical", kind: .coastline),
    Dataset(name: "ne_10m_admin_0_boundary_lines_land", category: "cultural", kind: .border),
    Dataset(name: "ne_10m_lakes", category: "physical", kind: .lake),
    Dataset(name: "ne_10m_lakes_europe", category: "physical", kind: .lake),
    Dataset(name: "ne_10m_lakes_north_america", category: "physical", kind: .lake),
    Dataset(name: "ne_10m_rivers_lake_centerlines", category: "physical", kind: .river),
    Dataset(name: "ne_10m_rivers_europe", category: "physical", kind: .river),
    Dataset(name: "ne_10m_rivers_north_america", category: "physical", kind: .river),
    Dataset(name: "ne_10m_admin_1_states_provinces_lines", category: "cultural", kind: .regionBorder),
    Dataset(name: "ne_10m_populated_places_simple", category: "cultural", kind: nil),
]

/// Douglas–Peucker tolerance per layer, metres (coarse level).
let baseTolerances: [LayerKind: Double] = [
    .coastline: 150, .border: 200, .lake: 150, .river: 200, .regionBorder: 250,
]

/// Kinds whose strips inside `Detail.coverage` are superseded by the detail levels (all of them).
let detailKinds: Set<LayerKind> = Set(Detail.tileKinds)

let clipBox = Box(minLon: -180, minLat: -90, maxLon: 180, maxLat: 90)

// MARK: - Arguments

struct Options {
    var downloadDirectory: URL?
    var extractDirectory: URL?
    var output = URL(fileURLWithPath: "Sources/RadarData/Resources/basemap.bin")
    var detailOutput = URL(fileURLWithPath: "Sources/RadarData/Resources/basemap-detail.bin")
    var placesOutput = URL(fileURLWithPath: "Sources/RadarData/Resources/basemap-places.bin")
    var ogr2ogr = "/opt/homebrew/bin/ogr2ogr"
    var nexradSites = URL(fileURLWithPath: "Sources/RadarData/Resources/nexrad-sites.json")
    var toleranceScale = 1.0
    var coarse = true
    var detail = true
    var skipLakes = false
    var onlyExtractedLakes = false
    var detailLevels: Set<Int>?
    var skipFinnishNames = false
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = arguments.next() {
        switch argument {
        case "--download-dir":
            if let value = arguments.next() { options.downloadDirectory = URL(fileURLWithPath: value, isDirectory: true) }
        case "--extract-dir":
            if let value = arguments.next() { options.extractDirectory = URL(fileURLWithPath: value, isDirectory: true) }
        case "--output":
            if let value = arguments.next() { options.output = URL(fileURLWithPath: value) }
        case "--places-output":
            if let value = arguments.next() { options.placesOutput = URL(fileURLWithPath: value) }
        case "--detail-output":
            if let value = arguments.next() { options.detailOutput = URL(fileURLWithPath: value) }
        case "--ogr2ogr":
            if let value = arguments.next() { options.ogr2ogr = value }
        case "--nexrad-sites":
            if let value = arguments.next() { options.nexradSites = URL(fileURLWithPath: value) }
        case "--tolerance-scale":
            if let value = arguments.next(), let scale = Double(value), scale > 0 { options.toleranceScale = scale }
        case "--only":
            switch arguments.next() {
            case "coarse": options.detail = false
            case "detail": options.coarse = false
            default: fail("--only takes coarse or detail")
            }
        case "--skip-finnish-names":
            options.skipFinnishNames = true   // GeoNames towns for Finland too: no MML_API_KEY needed
        case "--skip-lakes":
            options.skipLakes = true   // coastline-only detail build, for development
        case "--detail-levels":
            // Development only: build just these levels (comma-separated indices) for quick previews.
            if let value = arguments.next() { options.detailLevels = Set(value.split(separator: ",").compactMap { Int($0) }) }
        case "--only-extracted-lakes":
            options.onlyExtractedLakes = true   // use the lake files already extracted, for development
        case "-h", "--help":
            print("usage: basemap-tool --download-dir DIR [--extract-dir DIR] [--output FILE] [--places-output FILE] [--detail-output FILE] "
                  + "[--only coarse|detail] [--ogr2ogr PATH] [--nexrad-sites FILE] [--tolerance-scale X] [--skip-finnish-names]")
            exit(0)
        default:
            fail("unknown argument \(argument)")
        }
    }
    return options
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("basemap-tool: \(message)\n".utf8))
    exit(1)
}

// MARK: - Download, unzip, convert

func download(_ dataset: Dataset, into directory: URL) async throws -> URL {
    let zip = directory.appendingPathComponent("\(dataset.name).zip")
    if FileManager.default.fileExists(atPath: zip.path) { return zip }
    guard let url = URL(string: "https://naciscdn.org/naturalearth/10m/\(dataset.category)/\(dataset.name).zip") else {
        fail("bad URL for \(dataset.name)")
    }
    var request = URLRequest(url: url)
    request.setValue(Places.userAgent, forHTTPHeaderField: "User-Agent")
    print("downloading \(url.absoluteString)")
    let (temporary, response) = try await URLSession.shared.download(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        fail("download of \(url.absoluteString) failed: \(response)")
    }
    try FileManager.default.moveItem(at: temporary, to: zip)
    return zip
}

@discardableResult
func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if !environment.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    }
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        fail("\(executable) \(arguments.joined(separator: " ")) exited with \(process.terminationStatus)")
    }
    return process.terminationStatus
}

/// Unzips into `<dir>/<name>/` and converts the shapefile to `<dir>/<name>.world.geojson` (the whole world; the name
/// keeps it apart from the `<name>.geojson` files of format 2 builds, which were cut to lon -35…50, lat 30…75).
func convert(_ dataset: Dataset, zip: URL, directory: URL, ogr2ogr: String) throws -> URL {
    let geojson = directory.appendingPathComponent("\(dataset.name).world.geojson")
    if FileManager.default.fileExists(atPath: geojson.path) { return geojson }
    let folder = directory.appendingPathComponent(dataset.name, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try run("/usr/bin/unzip", ["-o", "-q", zip.path, "-d", folder.path])
    let shp = folder.appendingPathComponent("\(dataset.name).shp")
    guard FileManager.default.fileExists(atPath: shp.path) else { fail("\(shp.path) not found in \(zip.path)") }
    try run(ogr2ogr, [
        "-f", "GeoJSON", "-t_srs", "EPSG:4326",
        "-spat", "\(clipBox.minLon)", "\(clipBox.minLat)", "\(clipBox.maxLon)", "\(clipBox.maxLat)",
        "-lco", "COORDINATE_PRECISION=7",
        geojson.path, shp.path,
    ])
    return geojson
}

// MARK: - Coarse level (Natural Earth)

struct LayerBuild {
    var kind: LayerKind
    var strips: [Polyline] = []
    /// Strips inside the detail coverage; written after `strips`.
    var coveredStrips: [Polyline] = []
    var rawVertices = 0
}

/// Segment-length statistics for coastline inside a region, to judge the source resolution.
func coastStats(_ lines: [Polyline], in region: Box) -> (vertices: Int, strips: Int, median: Double, p90: Double) {
    var lengths: [Double] = []
    var vertices = 0
    var strips = 0
    for line in lines {
        guard let bounds = Box.bounds(of: line), bounds.intersects(region) else { continue }
        var counted = false
        for i in line.indices where region.contains(line[i]) {
            vertices += 1
            counted = true
            if i > 0 { lengths.append(Geometry.segmentLength(line[i - 1], line[i])) }
        }
        if counted { strips += 1 }
    }
    lengths.sort()
    func percentile(_ q: Double) -> Double {
        lengths.isEmpty ? 0 : lengths[min(lengths.count - 1, Int(Double(lengths.count) * q))]
    }
    return (vertices, strips, percentile(0.5), percentile(0.9))
}

/// Natural Earth populated places (every one, the whole world).
func naturalEarthPlaces(_ features: [GeoJSONFeature]) -> [PlaceBuild] {
    var places: [PlaceBuild] = []
    for feature in features {
        guard let name = feature.string("name") ?? feature.string("nameascii"), !name.isEmpty,
              let point = feature.points.first, clipBox.contains(point) else { continue }
        let rank = max(0, min(Int(UInt16.max), feature.int("scalerank") ?? 10))
        let country = feature.string("iso_a2") ?? ""
        let shown = String(name.replacingOccurrences(of: "|", with: " ").prefix(200))
        places.append(PlaceBuild(name: shown, point: point, rank: rank,
                                 population: max(0, feature.int("pop_max") ?? 0),
                                 country: Places.isCode(country, length: 2) ? country : "",
                                 region: String((feature.string("adm1name") ?? "").prefix(100)),
                                 alternateNames: Places.alternateNames(of: feature, name: shown)))
    }
    return places
}

func buildCoarse(options: Options, downloadDirectory: URL) async throws {
    let tolerances = baseTolerances.mapValues { $0 * options.toleranceScale }

    var layers: [LayerKind: LayerBuild] = [:]
    var naturalEarth: [PlaceBuild] = []
    let regions: [(String, Box)] = [
        ("SW Finland archipelago (19.5–23.5E, 59.6–60.8N)", Box(minLon: 19.5, minLat: 59.6, maxLon: 23.5, maxLat: 60.8)),
        ("Gulf of Finland coast (23.5–28E, 59.8–60.8N)", Box(minLon: 23.5, minLat: 59.8, maxLon: 28, maxLat: 60.8)),
        ("Denmark (8–13E, 54.5–57.8N)", Box(minLon: 8, minLat: 54.5, maxLon: 13, maxLat: 57.8)),
        ("Florida (87.7–79.8W, 24.4–31N)", Box(minLon: -87.7, minLat: 24.4, maxLon: -79.8, maxLat: 31)),
        ("Puerto Rico (67.5–65.2W, 17.8–18.6N)", Box(minLon: -67.5, minLat: 17.8, maxLon: -65.2, maxLat: 18.6)),
    ]
    var rawCoast: [Polyline] = []

    for dataset in datasets {
        let zip = try await download(dataset, into: downloadDirectory)
        let geojson = try convert(dataset, zip: zip, directory: downloadDirectory, ogr2ogr: options.ogr2ogr)
        let features = try GeoJSON.read(geojson)

        guard let kind = dataset.kind else {
            naturalEarth += naturalEarthPlaces(features)
            print("\(dataset.name): \(features.count) features")
            continue
        }

        let tolerance = tolerances[kind, default: 200]
        var build = layers[kind] ?? LayerBuild(kind: kind)
        var before = 0
        var after = 0
        for feature in features {
            for line in feature.lines {
                let clean = Geometry.deduplicated(line)
                for piece in Geometry.clip(clean, to: clipBox) {
                    before += piece.count
                    if kind == .coastline { rawCoast.append(piece) }
                    let closed = piece.count > 3 && piece.first == piece.last
                    if closed, Geometry.isSpeck(piece, metres: tolerance) { continue }
                    let simple = Geometry.simplify(piece, tolerance: tolerance)
                    guard simple.count >= 2, !(closed && simple.count < 4) else { continue }
                    after += simple.count
                    guard detailKinds.contains(kind) else {
                        build.strips.append(simple)
                        continue
                    }
                    let parts = Geometry.split(simple, at: Detail.coverage)
                    build.strips.append(contentsOf: parts.outside)
                    build.coveredStrips.append(contentsOf: parts.inside)
                }
            }
        }
        build.rawVertices += before
        layers[kind] = build
        print("\(dataset.name): \(features.count) features, \(before) → \(after) vertices (tolerance \(Int(tolerance)) m)")
    }

    // Places: Natural Earth everywhere; GeoNames towns for the NEXRAD region and Europe; MML's map names in Finland
    // and Åland (Places.swift, FinnishNames.swift).
    func geoNamesText(_ file: String) async throws -> URL {
        try await Places.downloadText("\(file).zip", as: file, member: "\(file).txt", into: downloadDirectory)
    }
    let admin1 = try Places.readAdmin1(try await Places.download("admin1CodesASCII.txt", into: downloadDirectory))
    let countries = try Places.readCountries(try await Places.download("countryInfo.txt", into: downloadDirectory))
    let radars = try Places.radarSites(options.nexradSites)
    let northAmerica = try Places.readNorthAmerica(cities: try await geoNamesText(Places.citiesFile), admin1: admin1, radars: radars)
    let finnishNames = options.skipFinnishNames ? []
        : try await FinnishNames.load(into: downloadDirectory, apiKey: ProcessInfo.processInfo.environment["MML_API_KEY"])
    let finnish = Places.finnishPlaces(finnishNames, admin1: admin1)
    let europeAll = try Places.readGeoNames(try await geoNamesText(Places.europeCitiesFile), admin1: admin1,
                                            skipping: northAmerica.ids) { country, point in
        countries[country]?.continent == Places.europeContinent && point.x <= Places.europeMaxLongitude
    }
    // With the Finnish names, GeoNames' Finnish and Åland towns only lend them their population.
    let replacedByFinnish = { (town: GeoNamesPlace) in !finnish.isEmpty && Places.finnishCountries.contains(town.place.country) }
    let europe = europeAll.filter { !replacedByFinnish($0) }
    var (places, counts) = Places.merge(naturalEarth: naturalEarth, northAmerica: northAmerica.places, europe: europe,
                                        finnish: finnish, finnishTowns: europeAll.filter(replacedByFinnish), admin1: admin1)
    print("places: \(naturalEarth.count) Natural Earth, \(northAmerica.places.count) GeoNames towns near \(radars.count) NEXRAD "
          + "radars or in \(Places.countries.sorted().joined(separator: "/")), \(counts.northAmericaDuplicates) of them already in "
          + "Natural Earth; \(europe.count) European GeoNames towns, \(counts.europeDuplicates) of them already in Natural Earth or "
          + "listed twice")
    if finnish.isEmpty {
        print("Finnish names: skipped (GeoNames towns in Finland and Åland)")
    } else {
        var perBand: [Int: (settlements: Int, water: Int)] = [:]
        for n in finnishNames { perBand[n.scale, default: (0, 0)].settlements += n.isWater ? 0 : 1; perBand[n.scale]!.water += n.isWater ? 1 : 0 }
        print("Finnish names (MML): \(finnish.count) places (\(finnish.count { $0.kind == 0 }) settlements, \(finnish.count { $0.kind == 1 }) "
              + "water); they replace \(counts.naturalEarthReplaced) Natural Earth places (\(counts.naturalEarthKept) kept: no "
              + "match) and take the population of \(counts.finnishTownsMatched) of \(europeAll.count(where: replacedByFinnish)) GeoNames towns")
        for band in perBand.keys.sorted(by: >) {
            print("  1:\(band): \(perBand[band]!.settlements) settlements, \(perBand[band]!.water) water, rank "
                  + "\(FinnishNames.rank(scale: band, water: false))/\(FinnishNames.rank(scale: band, water: true))")
        }
    }
    let groups: [(String, Set<String>)] = [
        ("Finland and Åland", ["FI", "AX"]), ("other Nordic (SE NO DK IS FO SJ)", ["SE", "NO", "DK", "IS", "FO", "SJ"]),
        ("Baltic (EE LV LT)", ["EE", "LV", "LT"]), ("Germany", ["DE"]),
    ]
    var described: Set<String> = Places.countries
    for (label, members) in groups {
        described.formUnion(members)
        print("  places in \(label): \(places.count { members.contains($0.country) })")
    }
    print("  places in the rest of Europe: \(places.count { countries[$0.country]?.continent == Places.europeContinent && !described.contains($0.country) })")
    // Most important first: rank, then population, then `order`; name and position make the order total.
    places.sort {
        ($0.rank, -$0.population, $0.order, $0.name, $0.point.x, $0.point.y) < ($1.rank, -$1.population, $1.order, $1.name, $1.point.x, $1.point.y)
    }

    let orderedLayers = LayerKind.allCases.compactMap { layers[$0] }
        .filter { !$0.strips.isEmpty || !$0.coveredStrips.isEmpty }
    let chunked = orderedLayers.map { CoarseLayer(kind: $0.kind, outside: $0.strips, inside: $0.coveredStrips) }
    // The fine tier: the same format without lines, loaded after the first frame (RadarData `Basemap.bundledPlaces`).
    let isFine = { (p: PlaceBuild) in p.fine && p.rank >= Places.fineTierRank }
    let data = CoarseWriter.write(layers: chunked, places: places.filter { !isFine($0) }, countries: countries, box: clipBox)
    let fineData = CoarseWriter.write(layers: [], places: places.filter(isFine), countries: countries, box: clipBox)

    try FileManager.default.createDirectory(at: options.output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: options.output, options: .atomic)
    try FileManager.default.createDirectory(at: options.placesOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fineData.write(to: options.placesOutput, options: .atomic)

    print("\nwrote \(options.output.path): \(data.count) bytes (\(String(format: "%.2f", Double(data.count) / 1_048_576)) MiB), "
          + "\(places.count { !isFine($0) }) places")
    print("wrote \(options.placesOutput.path): \(fineData.count) bytes (\(String(format: "%.2f", Double(fineData.count) / 1_048_576)) "
          + "MiB), \(places.count(where: isFine)) places (fine tier: Finland \(places.count { isFine($0) && Places.finnishCountries.contains($0.country) }), "
          + "elsewhere \(places.count { isFine($0) && !Places.finnishCountries.contains($0.country) }))")
    var totalVertices = 0
    for (layer, build) in zip(chunked, orderedLayers) {
        totalVertices += layer.vertexCount
        let maxChunk = layer.chunks.map { $0.strips.reduce(0) { $0 + $1.count } }.max() ?? 0
        print("  \(layer.kind): \(layer.stripCount) strips (\(layer.stripCount - layer.outsideStrips) inside the detail "
              + "coverage), \(layer.vertexCount) vertices (from \(build.rawVertices)), \(layer.chunks.count) chunks "
              + "(\(layer.chunks.count - layer.outsideChunks) inside), at most \(maxChunk) vertices per chunk")
    }
    let named = places.filter { !$0.region.isEmpty }.count
    print("  \(totalVertices) vertices; places: \(places.count) (\(places.filter { $0.country == "US" }.count) US, "
          + "\(places.filter { $0.country == "CA" }.count) CA), \(named) with a region")
    let simplifiedCoast = (layers[.coastline]?.strips ?? []) + (layers[.coastline]?.coveredStrips ?? [])
    for (label, region) in regions {
        let raw = coastStats(rawCoast, in: region)
        let simple = coastStats(simplifiedCoast, in: region)
        print(String(format: "  coast %@: raw %d vertices / %d strips, median segment %.0f m, p90 %.0f m; simplified %d vertices, median %.0f m",
                     label, raw.vertices, raw.strips, raw.median, raw.p90, simple.vertices, simple.median))
    }
}

// MARK: - Detail levels (OpenStreetMap)

func buildDetail(options: Options, downloadDirectory: URL) async throws {
    let clock = ContinuousClock()
    let start = clock.now
    let extractDirectory = options.extractDirectory ?? downloadDirectory
    try FileManager.default.createDirectory(at: extractDirectory, withIntermediateDirectories: true)
    let land = try await Detail.landPolygons(in: downloadDirectory)
    let extract = !options.onlyExtractedLakes
    let lakes = options.skipLakes ? [] : try Detail.overtureLakes(in: downloadDirectory, ogr2ogr: options.ogr2ogr,
                                                                  extractMissing: extract)
    let boundaries = try Detail.overtureBoundaries(in: extractDirectory, ogr2ogr: options.ogr2ogr, extractMissing: extract)
    let riverFiles = try Detail.overtureRivers(in: extractDirectory, ogr2ogr: options.ogr2ogr, extractMissing: extract)

    var sources: [Detail.SourceLine] = []
    try Detail.readRings(land, kind: .coastline, into: &sources)
    for shp in lakes { try Detail.readRings(shp, kind: .lake, into: &sources) }
    print("dropped \(Detail.dropLakesAlongCoast(&sources)) lake rings that run along the coastline")
    if let boundaries {
        var maritime: [Detail.SourceLine] = []
        try Detail.readBoundaries(boundaries, into: &sources, maritime: &maritime)
        let inland = Detail.addInlandParts(of: maritime, coast: sources.filter { $0.kind == .coastline }, into: &sources)
        print(String(format: "boundaries: %d parts of maritime lines are on land (%.0f km: rivers, lagoons)", inland.kept, inland.km))
    }
    var rivers: [(line: Polyline, name: String)] = []
    for file in riverFiles { try Detail.readRivers(file, into: &rivers) }
    let largeLakes = sources.filter { $0.kind == .lake && !$0.isLakeIsland && $0.area >= Detail.largeLakeArea }.map(\.points)
    sources += Detail.measureRiverSystems(rivers, largeLakes: largeLakes)
    for kind in Detail.tileKinds {
        let lines = sources.filter { $0.kind == kind }
        print(String(format: "detail sources: %d %@ lines (%d vertices)", lines.count, "\(kind)",
                     lines.reduce(0) { $0 + $1.points.count }))
    }
    print(String(format: "sources read in %.1f s", (clock.now - start) / .seconds(1)))

    var builds: [Detail.LevelBuild] = []
    for (index, spec) in Detail.levels.enumerated() where options.detailLevels?.contains(index) ?? true {
        builds.append(Detail.build(level: spec, from: sources))
    }
    let bytes = try Detail.write(builds, to: options.detailOutput)
    print("\nwrote \(options.detailOutput.path): \(bytes) bytes (\(String(format: "%.1f", Double(bytes) / 1_048_576)) MiB)")

    let checks: [(String, Box)] = [
        ("Helsinki 50×50 km", Box(minLon: 24.5, minLat: 59.95, maxLon: 25.4, maxLat: 60.4)),
        ("Archipelago Sea", Box(minLon: 21, minLat: 59.8, maxLon: 22.5, maxLat: 60.5)),
        ("Copenhagen 60 km", Box(minLon: 12.05, minLat: 55.4, maxLon: 13.0, maxLat: 55.95)),
        ("Stockholm archipelago", Box(minLon: 18.2, minLat: 59.0, maxLon: 19.3, maxLat: 59.6)),
    ]
    for build in builds {
        let tileVertices = build.tiles.map { $0.reduce(0) { $0 + $1.vertices.count } }
        let nonEmpty = tileVertices.filter { $0 > 0 }
        print(String(format: "  level %.0f m (≤ %.0f km views, %g°×%g° tiles): %d vertices, %d strips, %d/%d tiles, "
                     + "max %d vertices per tile, %.1f MiB of vertices",
                     build.spec.toleranceMeters, build.spec.maxViewWidthKm, build.spec.tileWidth, build.spec.tileHeight,
                     build.vertexCount, build.stripCount, nonEmpty.count, tileVertices.count, nonEmpty.max() ?? 0,
                     Double(build.vertexCount * 4) / 1_048_576))
        let everywhere = Box(minLon: -180, minLat: -90, maxLon: 180, maxLat: 90)
        for kind in Detail.tileKinds {
            let total = Detail.count(build, kind: kind, in: everywhere)
            print(String(format: "    %@: %d vertices / %d strips (%.2f MiB)", "\(kind)", total.vertices, total.strips,
                         Double(4 * (total.vertices + total.strips)) / 1_048_576))
        }
        let shores = Detail.countCrossings(build, kinds: [.coastline, .lake])
        print("    crossings between written shore segments: \(shores.crossings) of \(shores.segments) segments")
        let borders = Detail.countCrossings(build, kinds: [.border, .regionBorder])
        print("    crossings between written border segments: \(borders.crossings) of \(borders.segments) segments")
        for (label, box) in checks {
            let coast = Detail.count(build, kind: .coastline, in: box), lake = Detail.count(build, kind: .lake, in: box)
            print("    \(label): coast \(coast.vertices) vertices / \(coast.strips) strips, "
                  + "lakes \(lake.vertices) / \(lake.strips)")
        }
    }
    print(String(format: "detail done in %.1f s", (clock.now - start) / .seconds(1)))
}

// MARK: - Main

let options = parseOptions()
guard let downloadDirectory = options.downloadDirectory else { fail("--download-dir is required") }
guard FileManager.default.isExecutableFile(atPath: options.ogr2ogr) else {
    fail("ogr2ogr not found at \(options.ogr2ogr) (brew install gdal, or pass --ogr2ogr)")
}
try FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
if options.coarse { try await buildCoarse(options: options, downloadDirectory: downloadDirectory) }
if options.detail { try await buildDetail(options: options, downloadDirectory: downloadDirectory) }
