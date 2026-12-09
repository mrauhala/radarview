import Foundation

// Place names of the coarse file:
//
// • Natural Earth populated places (public domain), everywhere but where the Finnish names below replace them.
// • GeoNames towns (CC BY 4.0) where the radars are:
//   – North America (`readNorthAmerica`): every GeoNames `cities1000` place (population over 1000, or the seat of an
//     administrative division) in the United States, its territories and Canada, and those within
//     `radarRadiusMeters` of a NEXRAD radar elsewhere (northern Mexico, the Bahamas, Cuba, Korea, Okinawa, the Azores).
//     Natural Earth alone has about 770 places in the United States, too few for "Moore", "El Reno" or "Joplin" to
//     resolve.
//   – Europe (`readGeoNames` of `europeCitiesFile`; the SMHI, DMI, DWD and MeteoGate/OPERA radars): every `cities500`
//     place (population over 500, or the seat of an administrative division down to the fourth level) of a country
//     GeoNames puts in Europe, west of `europeMaxLongitude` (European Russia's west, not the Urals), but Finland and
//     Åland.
// • Finland and Åland: the National Land Survey's map names (FinnishNames.swift; Nimistö © Maanmittauslaitos, CC BY
//   4.0), ranked by the map scale MML names them at. They replace the Natural Earth places there (keeping the better
//   of the two ranks, Natural Earth's population and its names for lookups) and the GeoNames towns (whose population
//   they take). Without them (`--skip-finnish-names`) Finland gets the GeoNames towns like the rest of Europe.
//
// GeoNames places that Natural Earth already has (same folded name within `duplicateMeters`) are left out; Natural
// Earth's rank and position win. For the European towns every GeoNames name of the place counts (Natural Earth's
// "Frankfurt" is GeoNames' "Frankfurt am Main", whose alternate names hold "Frankfurt"; Natural Earth's "Munich"
// then also finds "München"), and so do Natural Earth's alternate names; of two European towns with the same folded
// name within `sameNameMeters` the more important one stays. Every place carries its country (ISO 3166 alpha-2,
// names from GeoNames countryInfo.txt) and admin-1 region (Natural Earth `adm1name`, GeoNames admin1CodesASCII.txt;
// MML's region codes are GeoNames' Finnish admin-1 codes) so that a lookup can tell "Moore, Oklahoma" from "Moore,
// Idaho", and "Narva, Pirkanmaa" from the Estonian city.
//
// Names are local, with their diacritics (Lempäälä, München). Lookups fold case and diacritics, so "Lempaala" finds
// Lempäälä; the alternate names add what folding cannot: the other spellings of Finnish places (Esbo, Tammerfors,
// Vanda), and GeoNames' ASCII name where the name has letters folding keeps (Køge → Koge, Łódź → Lodz).

struct PlaceBuild {
    var name: String
    var point: Point
    /// 0 = most important. Natural Earth `scalerank` (0…10); GeoNames towns by population (8…13); Finnish names by
    /// MML scale (`FinnishNames.rank`, 4…17).
    var rank: Int
    var population: Int
    /// ISO 3166-1 alpha-2, or "".
    var country: String = ""
    /// Admin-1 region name ("Oklahoma"), or "".
    var region: String = ""
    /// Its postal abbreviation where one is in use ("OK", "ON": United States and Canada), or "".
    var regionCode: String = ""
    /// Other names a lookup should find it by (Natural Earth `namepar`, `namealt`, `ls_name`: "Gothenburg" for
    /// Göteborg, "Copenhagen" for København), without "|".
    var alternateNames: [String] = []
    /// Order among places of the same rank and population (lower first; then by name): Finnish names by place type
    /// (towns, villages, industrial localities, parts of villages) and MML id; 0 for the others.
    var order: Int = 0
    /// `BasemapPlace.Kind` code: 0 populated place, 1 water (lake, sea area, river).
    var kind: Int = 0
    /// A name only zoomed-in views show (MML's 1:250 000 and 1:100 000 names, the European GeoNames towns under 1,000
    /// people): written to the fine tier, `basemap-places.bin`, which the app loads after its first frame, when its
    /// rank is past `Places.fineTierRank` (a town that took a Natural Earth place's rank stays in `basemap.bin`).
    var fine = false
}

struct CountryInfo {
    var alpha2: String
    var alpha3: String
    var name: String
    /// GeoNames continent code ("EU", "NA", …).
    var continent: String = ""
}

/// A GeoNames town being added (Europe), with what de-duplication needs.
struct GeoNamesPlace {
    var id: Int
    var place: PlaceBuild
    var featureCode: String
    /// GeoNames' ASCII name.
    var asciiName: String
    /// Every folded name GeoNames has for it (name, ASCII name, alternate names): a Natural Earth place with one of
    /// these names nearby is the same place.
    var keys: Set<String>
}

enum Places {
    static let geoNamesBase = "https://download.geonames.org/export/dump/"
    static let userAgent = "RadarView/0.1"
    /// North American towns (and those near the other NEXRAD radars).
    static let citiesFile = "cities1000"
    /// European towns.
    static let europeCitiesFile = "cities500"
    /// Countries whose GeoNames towns are all taken from `citiesFile`: the United States, its territories, Canada.
    static let countries: Set<String> = ["US", "CA", "PR", "GU", "VI", "AS", "MP", "UM"]
    /// Elsewhere, `citiesFile` towns this close to a NEXRAD radar (the event planner's "covered" distance).
    static let radarRadiusMeters = 250_000.0
    /// `europeCitiesFile` towns of countries GeoNames puts on this continent, west of this longitude.
    static let europeContinent = "EU"
    static let europeMaxLongitude = 45.0
    /// Where the Finnish names replace the others.
    static let finnishCountries: Set<String> = ["FI", "AX"]
    /// A GeoNames place with the folded name of a Natural Earth place this close is the same place.
    static let duplicateMeters = 30_000.0
    /// Two European towns with the same folded name this close are one (a seat and its town, listed twice).
    static let sameNameMeters = 5_000.0
    /// A Finnish name and a GeoNames town of the same name this close are one place (the town's population is taken).
    static let finnishTownMeters = 10_000.0
    /// At most this many alternate names per added place.
    static let maximumAlternateNames = 6
    /// The fine tier (`PlaceBuild.fine`): European GeoNames towns under this population (those of `europeCitiesFile`
    /// that `citiesFile` leaves out) …
    static let fineTierPopulation = 1_000
    /// … and only places ranked this or past it: guaranteed a label only below 120 m per point, filling dense views
    /// from 300 m (RadarRender's `PlaceLabelPolicy`), so not needed for the first frame.
    static let fineTierRank = 13
    /// GeoNames feature codes left out: sections of a populated place (neighbourhoods), historical, abandoned,
    /// destroyed places, historical capitals.
    static let excludedFeatureCodes: Set<String> = ["PPLX", "PPLH", "PPLQ", "PPLW", "PPLCH"]
    /// GeoNames admin-1 codes of Canada → postal abbreviations (US admin-1 codes already are).
    static let canadianProvinces = [
        "01": "AB", "02": "BC", "03": "MB", "04": "NB", "05": "NL", "07": "NS", "08": "ON", "09": "PE", "10": "QC",
        "11": "SK", "12": "YT", "13": "NT", "14": "NU",
    ]

    /// Rank of a GeoNames town, on Natural Earth's scale (where US towns of 40 000–100 000 have scalerank 7–8): the
    /// renderer shows ranks ≤ 9 at 60–150 m per pixel and every rank closer in.
    static func rank(population: Int) -> Int {
        switch population {
        case 50_000...: 8
        case 20_000..<50_000: 9
        case 10_000..<20_000: 10
        case 5_000..<10_000: 11
        case 2_000..<5_000: 12
        default: 13
        }
    }

    /// Rank of a European town: by population, administrative seats at least as important as a mid-sized town (an
    /// admin-1 seat or capital as one of 50 000, an admin-2 seat as one of 10 000). North American towns keep
    /// `rank(population:)` alone: every US county seat is an admin-2 seat.
    static func rank(population: Int, featureCode: String) -> Int {
        let byPopulation = rank(population: population)
        switch featureCode {
        case "PPLC", "PPLA": return min(byPopulation, 8)
        case "PPLA2": return min(byPopulation, 10)
        default: return byPopulation
        }
    }

    // MARK: Inputs

    /// Downloads a GeoNames dump file (`remote`, relative to `geoNamesBase`) into the directory as `local` (reused
    /// when present).
    static func download(_ remote: String, as local: String? = nil, into directory: URL) async throws -> URL {
        let target = directory.appendingPathComponent(local ?? remote)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        guard let url = URL(string: geoNamesBase + remote) else { fail("bad URL for \(remote)") }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        print("downloading \(url.absoluteString)")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            fail("download of \(url.absoluteString) failed: \(response)")
        }
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    /// Downloads `remote` (a zip) as `<local>.zip` and extracts `member` into `<directory>/<local>/` (both reused when
    /// present); returns the extracted file.
    static func downloadText(_ remote: String, as local: String, member: String, into directory: URL) async throws -> URL {
        let zip = try await download(remote, as: "\(local).zip", into: directory)
        let folder = directory.appendingPathComponent(local, isDirectory: true)
        let text = folder.appendingPathComponent(member)
        if !FileManager.default.fileExists(atPath: text.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try run("/usr/bin/unzip", ["-o", "-q", zip.path, member, "-d", folder.path])
        }
        return text
    }

    /// Calls `body` with the tab-separated fields of every line of a UTF-8 text file (LF or CRLF: countryInfo.txt has
    /// CRLF), comments (#) and empty lines skipped.
    static func forEachRow(_ url: URL, _ body: ([Substring]) throws -> Void) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            try body(line.split(separator: "\t", omittingEmptySubsequences: false))
        }
    }

    /// Tab-separated lines of a UTF-8 text file (`forEachRow`).
    static func rows(_ url: URL) throws -> [[Substring]] {
        var result: [[Substring]] = []
        try forEachRow(url) { result.append($0) }
        return result
    }

    /// countryInfo.txt: ISO alpha-2 → alpha-3, English name and continent.
    static func readCountries(_ url: URL) throws -> [String: CountryInfo] {
        var result: [String: CountryInfo] = [:]
        for row in try rows(url) where row.count >= 5 {
            let alpha2 = String(row[0]), alpha3 = String(row[1]), name = String(row[4].prefix(100))
            guard isCode(alpha2, length: 2), isCode(alpha3, length: 3), !name.isEmpty else { continue }
            let continent = row.count > 8 && isCode(String(row[8]), length: 2) ? String(row[8]) : ""
            result[alpha2] = CountryInfo(alpha2: alpha2, alpha3: alpha3, name: name, continent: continent)
        }
        return result
    }

    /// admin1CodesASCII.txt: "US.OK" → "Oklahoma".
    static func readAdmin1(_ url: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for row in try rows(url) where row.count >= 2 && row[0].count <= 24 && !row[1].isEmpty {
            result[String(row[0])] = String(row[1].prefix(100))
        }
        return result
    }

    static func isCode(_ s: String, length: Int) -> Bool {
        s.utf8.count == length && s.utf8.allSatisfy { (65...90).contains($0) }
    }

    /// NEXRAD radar positions from the RadarData resource (lon, lat).
    static func radarSites(_ url: URL) throws -> [Point] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sites = root["sites"] as? [[String: Any]] else { fail("\(url.path): no sites") }
        return sites.compactMap { site in
            guard let lat = (site["latitude"] as? NSNumber)?.doubleValue, let lon = (site["longitude"] as? NSNumber)?.doubleValue,
                  abs(lat) <= 90, abs(lon) <= 180 else { return nil }
            return Point(lon, lat)
        }
    }

    /// Great-circle distance in metres.
    static func distance(_ a: Point, _ b: Point) -> Double {
        let r = Double.pi / 180
        let dLat = (b.y - a.y) * r, dLon = (b.x - a.x) * r
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a.y * r) * cos(b.y * r) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * Geometry.earthRadius * asin(min(1, h.squareRoot()))
    }

    /// Natural Earth's other names for a place, folded-distinct from the name and each other, in field order.
    static func alternateNames(of feature: GeoJSONFeature, name: String) -> [String] {
        var seen: Set<String> = [fold(name)]
        var result: [String] = []
        for field in ["namepar", "namealt", "ls_name"] {
            guard let value = feature.string(field) else { continue }
            let alternate = String(value.replacingOccurrences(of: "|", with: " ").prefix(100)).trimmingCharacters(in: .whitespaces)
            if !alternate.isEmpty, seen.insert(fold(alternate)).inserted { result.append(alternate) }
        }
        return result
    }

    /// One row of a GeoNames place file (cities*) as a populated place: nil for other features, excluded feature codes
    /// and malformed rows.
    /// Fields: geonameid, name, asciiname, alternatenames, latitude, longitude, feature class, feature code, country
    /// code, cc2, admin1 code, admin2, admin3, admin4, population, elevation, dem, timezone, modification date.
    static func populatedPlace(_ row: [Substring]) -> (id: Int, name: String, point: Point, featureCode: String, country: String,
                                                         admin1: String, population: Int)? {
        guard row.count >= 15, row[6] == "P", !excludedFeatureCodes.contains(String(row[7])),
              let id = Int(row[0]), id > 0,
              let lat = Double(row[4]), let lon = Double(row[5]), lat.isFinite, lon.isFinite,
              abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        let name = String(row[1].prefix(200)).replacingOccurrences(of: "|", with: " ").trimmingCharacters(in: .whitespaces)
        let country = String(row[8])
        guard !name.isEmpty, isCode(country, length: 2) else { return nil }
        let population = max(0, min(Int(Int32.max), Int(row[14]) ?? 0))
        return (id, name, Point(lon, lat), String(row[7].prefix(10)), country, String(row[10].prefix(20)), population)
    }

    /// The North American GeoNames towns to add (before removing Natural Earth duplicates), in file order, and their
    /// GeoNames ids.
    static func readNorthAmerica(cities: URL, admin1: [String: String], radars: [Point]) throws -> (places: [PlaceBuild], ids: Set<Int>) {
        var result: [PlaceBuild] = []
        var ids: Set<Int> = []
        var skipped = 0
        try forEachRow(cities) { row in
            guard let p = populatedPlace(row) else { skipped += 1; return }
            let latitudeLimit = radarRadiusMeters / (Geometry.earthRadius * .pi / 180)
            guard countries.contains(p.country) || radars.contains(where: {
                abs($0.y - p.point.y) <= latitudeLimit && distance($0, p.point) <= radarRadiusMeters
            }) else { return }
            let region = admin1["\(p.country).\(p.admin1)"] ?? ""
            let regionCode = p.country == "US" && isCode(p.admin1, length: 2) ? p.admin1
                : p.country == "CA" ? canadianProvinces[p.admin1] ?? "" : ""
            result.append(PlaceBuild(name: p.name, point: p.point, rank: rank(population: p.population), population: p.population,
                                     country: p.country, region: region, regionCode: region.isEmpty ? "" : regionCode))
            ids.insert(p.id)
        }
        if skipped > 0 { print("GeoNames \(cities.lastPathComponent): skipped \(skipped) malformed, non-populated or excluded rows") }
        return (result, ids)
    }

    /// The European GeoNames towns of a file that `include` accepts and whose ids are not in `skipping`, in file order.
    static func readGeoNames(_ url: URL, admin1: [String: String], skipping: Set<Int>,
                             include: (_ country: String, _ point: Point) -> Bool) throws -> [GeoNamesPlace] {
        var result: [GeoNamesPlace] = []
        try forEachRow(url) { row in
            guard let p = populatedPlace(row), !skipping.contains(p.id), include(p.country, p.point) else { return }
            let asciiName = String(row[2].prefix(200)).replacingOccurrences(of: "|", with: " ").trimmingCharacters(in: .whitespaces)
            var keys: Set<String> = [fold(p.name)]
            if !asciiName.isEmpty { keys.insert(fold(asciiName)) }
            for alternate in row[3].split(separator: ",") where !alternate.isEmpty && alternate.count <= 100 {
                keys.insert(fold(String(alternate)))
            }
            let place = PlaceBuild(name: p.name, point: p.point, rank: rank(population: p.population, featureCode: p.featureCode),
                                   population: p.population, country: p.country, region: admin1["\(p.country).\(p.admin1)"] ?? "",
                                   fine: p.population < fineTierPopulation)
            result.append(GeoNamesPlace(id: p.id, place: place, featureCode: p.featureCode, asciiName: asciiName, keys: keys))
        }
        return result
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// `names`, folded-distinct from `name` and each other, then GeoNames' ASCII name when folding `name` leaves
    /// letters outside ASCII (ø, æ, ł, ß); at most `maximumAlternateNames`.
    static func lookupNames(_ name: String, _ names: [String], asciiName: String = "") -> [String] {
        let folded = fold(name)
        var seen: Set<String> = [folded]
        var result: [String] = []
        var candidates = names
        if !folded.utf8.allSatisfy({ $0 < 0x80 }), !asciiName.isEmpty { candidates.append(asciiName) }
        for candidate in candidates where result.count < maximumAlternateNames {
            if seen.insert(fold(candidate)).inserted { result.append(candidate) }
        }
        return result
    }

    /// The Finnish names as places: rank by MML scale (`FinnishNames.rank`), country FI (AX for Åland), region from
    /// the GeoNames admin-1 table (MML's region codes are GeoNames' Finnish admin-1 codes).
    static func finnishPlaces(_ names: [FinnishName], admin1: [String: String]) -> [PlaceBuild] {
        names.map { n in
            let country = n.region == FinnishNames.alandRegion ? "AX" : "FI"
            let typeOrder = n.isWater ? 4 : [401: 0, 301: 1, 701: 2][n.group] ?? 3
            return PlaceBuild(name: n.name, point: n.point, rank: FinnishNames.rank(scale: n.scale, water: n.isWater), population: 0,
                              country: country, region: country == "FI" ? admin1["FI.\(n.region)"] ?? "" : "",
                              alternateNames: lookupNames(n.name, n.otherNames), order: typeOrder * 100_000_000 + n.placeId % 100_000_000,
                              kind: n.isWater ? 1 : 0, fine: n.scale <= FinnishNames.fineTierScale)
        }
    }

    struct MergeCounts {
        var northAmericaDuplicates = 0
        var europeDuplicates = 0
        /// Natural Earth places in Finland and Åland replaced by a Finnish name, and kept (no Finnish name matched).
        var naturalEarthReplaced = 0
        var naturalEarthKept = 0
        /// GeoNames towns in Finland and Åland whose population a Finnish name took.
        var finnishTownsMatched = 0
    }

    /// Natural Earth places plus the GeoNames towns Natural Earth does not have, plus the Finnish names. Natural Earth
    /// places without a region code get the one GeoNames uses for their region name (United States, Canada).
    /// `europe` towns are also matched by every GeoNames name and against each other (`sameNameMeters`); a Natural
    /// Earth place that one of them duplicates takes its names for lookups. With `finnish` names, Natural Earth places
    /// in Finland and Åland that a Finnish settlement name matches (by any of their names, within `duplicateMeters`)
    /// give way to it, passing on their better rank, population and names; `finnishTowns` (GeoNames' towns there) only
    /// pass on their population.
    static func merge(naturalEarth: [PlaceBuild], northAmerica: [PlaceBuild], europe: [GeoNamesPlace], finnish: [PlaceBuild],
                      finnishTowns: [GeoNamesPlace], admin1: [String: String]) -> (places: [PlaceBuild], counts: MergeCounts) {
        var counts = MergeCounts()
        // (country, region name) → postal abbreviation, from the GeoNames admin-1 table.
        var codes: [String: String] = [:]
        for (key, name) in admin1 {
            let parts = key.split(separator: ".", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let country = String(parts[0]), code = String(parts[1])
            if country == "US", isCode(code, length: 2) { codes["US|\(fold(name))"] = code }
            if country == "CA", let postal = canadianProvinces[code] { codes["CA|\(fold(name))"] = postal }
        }
        var places = naturalEarth.map { place -> PlaceBuild in
            var place = place
            if place.regionCode.isEmpty, !place.region.isEmpty { place.regionCode = codes["\(place.country)|\(fold(place.region))"] ?? "" }
            return place
        }
        /// Adds `names` to the lookup names of `place`, folded-distinct.
        func adopt(_ names: [String], into place: inout PlaceBuild) {
            var seen = Set(([place.name] + place.alternateNames).map(fold))
            for name in names where seen.insert(fold(name)).inserted { place.alternateNames.append(name) }
        }

        // Finnish names first: they replace the Natural Earth places of Finland and Åland they match.
        var finnish = finnish
        var finnishByName: [String: [Int]] = [:]
        for (index, place) in finnish.enumerated() where place.kind == 0 {
            for name in Set(([place.name] + place.alternateNames).map(fold)) { finnishByName[name, default: []].append(index) }
        }
        /// The Finnish settlement a place of these names at `point` is: the most important (lowest rank) within
        /// `radius`, then the nearest.
        func finnishMatch(_ keys: Set<String>, at point: Point, within radius: Double) -> Int? {
            var best: (rank: Int, distance: Double, index: Int)?
            for key in keys {
                for index in finnishByName[key] ?? [] {
                    let d = distance(finnish[index].point, point)
                    guard d <= radius else { continue }
                    if best == nil || (finnish[index].rank, d) < (best!.rank, best!.distance) { best = (finnish[index].rank, d, index) }
                }
            }
            return best?.index
        }
        var replaced: Set<Int> = []
        if !finnish.isEmpty {
            for (index, place) in places.enumerated() where finnishCountries.contains(place.country) {
                guard let match = finnishMatch(Set(([place.name] + place.alternateNames).map(fold)), at: place.point,
                                               within: duplicateMeters) else { continue }
                finnish[match].rank = min(finnish[match].rank, place.rank)
                finnish[match].population = max(finnish[match].population, place.population)
                adopt([place.name] + place.alternateNames, into: &finnish[match])
                replaced.insert(index)
            }
            counts.naturalEarthReplaced = replaced.count
            counts.naturalEarthKept = places.count { finnishCountries.contains($0.country) } - replaced.count
            for town in finnishTowns {
                guard let match = finnishMatch(town.keys, at: town.place.point, within: finnishTownMeters) else { continue }
                finnish[match].population = max(finnish[match].population, town.place.population)
                counts.finnishTownsMatched += 1
            }
            places = places.enumerated().filter { !replaced.contains($0.offset) }.map(\.element)
        }

        // Folded Natural Earth names (and alternate names) → indices into `places`.
        var byName: [String: [Int]] = [:]
        for (index, place) in places.enumerated() {
            for name in Set(([place.name] + place.alternateNames).map(fold)) { byName[name, default: []].append(index) }
        }
        let naturalEarthCount = places.count
        for place in northAmerica {
            if byName[fold(place.name)]?.contains(where: { distance(places[$0].point, place.point) <= duplicateMeters }) == true {
                counts.northAmericaDuplicates += 1
                continue
            }
            places.append(place)
        }

        // European towns, most important first, so that of two namesakes close together the larger stays.
        let sorted = europe.sorted { ($0.place.rank, -$0.place.population, $0.id) < ($1.place.rank, -$1.place.population, $1.id) }
        var addedByName: [String: [Int]] = [:]
        for candidate in sorted {
            let lookup = lookupNames(candidate.place.name, [], asciiName: candidate.asciiName)
            let naturalEarthMatch = candidate.keys.lazy.compactMap { key in
                byName[key]?.first { $0 < naturalEarthCount && distance(places[$0].point, candidate.place.point) <= duplicateMeters }
            }.first
            if let index = naturalEarthMatch {
                // Natural Earth's name stays on the map ("Munich"); GeoNames' local one ("München") finds it too.
                adopt([candidate.place.name] + lookup, into: &places[index])
                counts.europeDuplicates += 1
                continue
            }
            let key = fold(candidate.place.name)
            if let index = addedByName[key]?.first(where: { distance(places[$0].point, candidate.place.point) <= sameNameMeters }) {
                adopt(lookup, into: &places[index])
                counts.europeDuplicates += 1
                continue
            }
            var place = candidate.place
            place.alternateNames = lookup
            addedByName[key, default: []].append(places.count)
            places.append(place)
        }
        return (places + finnish, counts)
    }
}
