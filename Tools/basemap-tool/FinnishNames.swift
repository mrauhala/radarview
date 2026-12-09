import Foundation

// Finnish place names from the National Land Survey of Finland (Maanmittauslaitos, MML): the geographic-names
// service's `placenames_simple` collection (OGC API Features; Nimistö © Maanmittauslaitos, CC BY 4.0), in place of
// GeoNames and Natural Earth inside Finland and Åland.
//
// Every name carries a `scaleRelevance`: the map scale MML's cartographers name it at (one of 0, 25 000, 50 000,
// 100 000, 250 000, 500 000, 1 000 000, 2 000 000, 4 500 000, 8 000 000; the service refuses other values). That,
// not a population, sets a name's rank (`rank(scale:water:)`), so a view names what the national maps of its scale
// name: Tampere and Oulu on a map of Finland, Nokia and Lempäälä on a regional one, Tottijärvi and Narva (Vesilahti)
// at storm scale. Settlements (place type groups 401 town, 301 village, 302 part of a village, 701 industrial
// locality) are taken down to `settlementBands`, water (201 lakes and sea areas, 202 rivers) down to `waterBands`;
// terrain and protected areas (fells, bogs, parks) are left out.
//
// The collection has one feature per spelling: a bilingual place comes two or three times at one point. One name per
// place (`placeId`) is kept: the dominant language's (`languageDominance` lowest: Swedish on Åland and parts of the
// coast, Sámi in northern Lapland), then the most official; the other spellings become lookup names (Esbo for
// Espoo, Tammerfors for Tampere). A place listed under two ids with the same name at the same point (a town and its
// centre's village) is kept once, at its coarser band.
//
// The service needs a (free, personal) API key: basemap-tool reads it from the `MML_API_KEY` environment variable,
// never writes it anywhere and never prints a request URL. Each band is fetched once and cached in the download
// directory as a tab-separated extract (`mml-placenames-<scale>-<kind>.tsv`: only the fields used here, no links), so
// a re-run with the same download directory needs neither key nor network. The app never calls the service.

/// One MML place name (after choosing one spelling per place).
struct FinnishName {
    var placeId: Int
    var name: String
    /// The place's other spellings (other languages), folded-distinct from `name`.
    var otherNames: [String]
    var scale: Int
    var group: Int
    /// MML region (maakunta) code, "06" = Pirkanmaa; "21" = Åland.
    var region: String
    var point: Point

    var isWater: Bool { FinnishNames.waterGroups.contains(group) }
}

enum FinnishNames {
    static let itemsURL = "https://avoin-paikkatieto.maanmittauslaitos.fi/geographic-names/features/v1/collections/placenames_simple/items"
    static let settlementGroups = [401, 301, 302, 701]
    static let waterGroups = [201, 202]
    /// Bands taken, coarsest first.
    static let settlementBands = [8_000_000, 4_500_000, 2_000_000, 1_000_000, 500_000, 250_000, 100_000]
    static let waterBands = [8_000_000, 4_500_000, 2_000_000, 1_000_000, 500_000, 250_000]
    static let pageSize = 10_000
    /// MML's region code of Åland: its places get country AX, as GeoNames and ISO 3166 have it.
    static let alandRegion = "21"

    /// The rank of an MML name, on the scale of the other places (Natural Earth 0…10, GeoNames towns 8…13), so that
    /// RadarRender's `PlaceLabelPolicy` names each band about where the national maps of its scale would (as the web
    /// radar's label layer does: 1:8M from country scale, 1:4.5M below ~800 m per point, 1:2M ~300, 1:1M ~120, then
    /// the policy's storm-scale tiers for the finer bands: 1:500k fills below 120 m per point and is named outright
    /// below 40, 1:250k below 40 and 15, 1:100k below 15). The fine bands sit above every GeoNames rank (14…17) so
    /// those tiers change nothing elsewhere. Water names rank one below the settlements of their band.
    /// Names of this map scale and finer go to the fine tier (`PlaceBuild.fine`): named from a 20 km view.
    static let fineTierScale = 250_000

    static func rank(scale: Int, water: Bool) -> Int {
        let settlement = switch scale {
        case 8_000_000...: 4
        case 4_500_000..<8_000_000: 6
        case 2_000_000..<4_500_000: 8
        case 1_000_000..<2_000_000: 10
        case 500_000..<1_000_000: 14
        case 250_000..<500_000: 15
        default: 16
        }
        return settlement + (water ? 1 : 0)
    }

    // MARK: Download

    /// The names of the bands, from the cache or (with `apiKey`) from the service. Fails when a band is neither cached
    /// nor fetchable.
    static func load(into directory: URL, apiKey: String?) async throws -> [FinnishName] {
        var spellings: [Spelling] = []
        for (kind, groups, bands) in [("settlements", settlementGroups, settlementBands), ("water", waterGroups, waterBands)] {
            for band in bands {
                let file = directory.appendingPathComponent("mml-placenames-\(band)-\(kind).tsv")
                if !FileManager.default.fileExists(atPath: file.path) {
                    guard let apiKey, !apiKey.isEmpty else {
                        fail("\(file.lastPathComponent) is not in the download directory and MML_API_KEY is not set: set it "
                             + "(a free key: https://www.maanmittauslaitos.fi/en/rajapinnat/api-avaimen-ohje) or pass "
                             + "--skip-finnish-names (GeoNames towns for Finland instead)")
                    }
                    try await fetch(band: band, groups: groups, apiKey: apiKey, to: file)
                }
                let read = try readCache(file)
                print("MML \(kind) 1:\(band): \(read.count) spellings")
                spellings += read
            }
        }
        return choose(spellings)
    }

    /// One spelling as cached: placeId, spelling, language, languageDominance, languageOfficiality, scaleRelevance,
    /// placeTypeGroup, region, longitude, latitude.
    struct Spelling {
        var placeId: Int
        var spelling: String
        var language: String
        var dominance: Int
        var officiality: Int
        var scale: Int
        var group: Int
        var region: String
        var point: Point
    }

    /// Fetches every page of a band (paged by `links[rel=next]`) and writes the extract; nothing is written unless
    /// every page arrived.
    static func fetch(band: Int, groups: [Int], apiKey: String, to file: URL) async throws {
        var components = URLComponents(string: itemsURL)!
        components.queryItems = [
            URLQueryItem(name: "f", value: "json"), URLQueryItem(name: "limit", value: "\(pageSize)"),
            URLQueryItem(name: "scaleRelevance", value: "\(band)"),
            URLQueryItem(name: "placeTypeGroup", value: groups.map(String.init).joined(separator: ",")),
        ]
        var next = components.url
        var lines: [String] = []
        var page = 0
        while let pageURL = next {
            page += 1
            guard page <= 200 else { fail("MML 1:\(band): more than 200 pages") }
            print("fetching MML place names 1:\(band) (groups \(groups.map(String.init).joined(separator: ","))), page \(page)")
            var request = URLRequest(url: withKey(pageURL, apiKey))
            request.setValue(Places.userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 120
            let (data, response) = try await URLSession.shared.data(for: request)
            // Never print the request or response (the URL holds the key).
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                fail("MML place names 1:\(band), page \(page): HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let features = root["features"] as? [[String: Any]] else {
                fail("MML place names 1:\(band), page \(page): not a feature collection")
            }
            for feature in features {
                if let line = cacheLine(feature) { lines.append(line) }
            }
            next = (root["links"] as? [[String: Any]])?
                .first { ($0["rel"] as? String) == "next" }
                .flatMap { $0["href"] as? String }
                .flatMap { URL(string: $0) }
                .flatMap { $0.host == components.host ? $0 : nil }
            if features.isEmpty { next = nil }
        }
        let temporary = file.appendingPathExtension("partial")
        try (lines.joined(separator: "\n") + "\n").write(to: temporary, atomically: true, encoding: .utf8)
        _ = try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    /// The URL with `api-key` set (replacing any there).
    static func withKey(_ url: URL, _ key: String) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = (components.queryItems ?? []).filter { $0.name != "api-key" }
        items.append(URLQueryItem(name: "api-key", value: key))
        components.queryItems = items
        return components.url ?? url
    }

    /// A feature as a cache line, or nil when malformed (the input is untrusted: only plain values are taken).
    static func cacheLine(_ feature: [String: Any]) -> String? {
        guard let p = feature["properties"] as? [String: Any],
              let geometry = feature["geometry"] as? [String: Any], geometry["type"] as? String == "Point",
              let coordinates = geometry["coordinates"] as? [NSNumber], coordinates.count >= 2,
              let placeId = (p["placeId"] as? NSNumber)?.intValue,
              let spelling = p["spelling"] as? String,
              let scale = (p["scaleRelevance"] as? NSNumber)?.intValue,
              let group = (p["placeTypeGroup"] as? NSNumber)?.intValue else { return nil }
        let lon = coordinates[0].doubleValue, lat = coordinates[1].doubleValue
        guard lon.isFinite, lat.isFinite, abs(lon) <= 180, abs(lat) <= 90 else { return nil }
        func clean(_ s: String, _ limit: Int) -> String {
            String(s.prefix(limit)).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "|", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        let name = clean(spelling, 200)
        guard !name.isEmpty else { return nil }
        let language = clean(p["language"] as? String ?? "", 8)
        let dominance = (p["languageDominance"] as? NSNumber)?.intValue ?? 9
        let officiality = (p["languageOfficiality"] as? NSNumber)?.intValue ?? 9
        let region = clean(p["region"] as? String ?? "", 4)
        return [String(placeId), name, language, String(dominance), String(officiality), String(scale), String(group), region,
                String(format: "%.7f", lon), String(format: "%.7f", lat)].joined(separator: "\t")
    }

    static func readCache(_ url: URL) throws -> [Spelling] {
        var result: [Spelling] = []
        try Places.forEachRow(url) { row in
            guard row.count >= 10, let placeId = Int(row[0]), let dominance = Int(row[3]), let officiality = Int(row[4]),
                  let scale = Int(row[5]), let group = Int(row[6]), let lon = Double(row[8]), let lat = Double(row[9]),
                  lon.isFinite, lat.isFinite, !row[1].isEmpty else { return }
            result.append(Spelling(placeId: placeId, spelling: String(row[1]), language: String(row[2]), dominance: dominance,
                                   officiality: officiality, scale: scale, group: group, region: String(row[7]),
                                   point: Point(lon, lat)))
        }
        return result
    }

    /// One name per place: the dominant language's, then the most official, then the first; the place's coarsest
    /// band; the other spellings as other names. Then places with the same folded name within 500 m (a town and its
    /// centre listed twice) are one, at the coarser band. In a stable order (coarsest band, then id).
    static func choose(_ spellings: [Spelling]) -> [FinnishName] {
        var byPlace: [Int: [Spelling]] = [:]
        for s in spellings { byPlace[s.placeId, default: []].append(s) }
        var names: [FinnishName] = []
        for (placeId, all) in byPlace {
            let best = all.min { ($0.dominance, $0.officiality, $0.spelling) < ($1.dominance, $1.officiality, $1.spelling) }!
            var seen: Set<String> = [Places.fold(best.spelling)]
            var others: [String] = []
            for s in all.sorted(by: { ($0.dominance, $0.officiality, $0.spelling) < ($1.dominance, $1.officiality, $1.spelling) })
            where seen.insert(Places.fold(s.spelling)).inserted {
                others.append(s.spelling)
            }
            let scale = all.map(\.scale).max()!
            let group = all.first { $0.scale == scale }!.group
            names.append(FinnishName(placeId: placeId, name: best.spelling, otherNames: others, scale: scale, group: group,
                                     region: best.region, point: best.point))
        }
        names.sort { ($0.isWater ? 1 : 0, -$0.scale, $0.placeId) < ($1.isWater ? 1 : 0, -$1.scale, $1.placeId) }
        var kept: [FinnishName] = []
        var byName: [String: [Int]] = [:]
        for name in names {
            let key = Places.fold(name.name) + (name.isWater ? "|w" : "")
            if let index = byName[key]?.first(where: { Places.distance(kept[$0].point, name.point) <= 500 }) {
                var seen = Set(([kept[index].name] + kept[index].otherNames).map(Places.fold))
                for other in name.otherNames where seen.insert(Places.fold(other)).inserted { kept[index].otherNames.append(other) }
                continue
            }
            byName[key, default: []].append(kept.count)
            kept.append(name)
        }
        return kept
    }
}
