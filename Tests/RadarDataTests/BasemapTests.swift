import Foundation
import Testing
@testable import RadarData

@Suite struct BasemapTests {
    typealias Box = (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double)

    @Test func bundledBasemapLoads() throws {
        let basemap = try Basemap.load()
        #expect(Set(basemap.layers.map(\.kind)) == Set(BasemapLayer.Kind.allCases))
        for layer in basemap.layers {
            #expect(layer.vertices.count > 0, "\(layer.kind) has no vertices")
            #expect(layer.strips.count > 0, "\(layer.kind) has no strips")
            #expect(layer.strips.first?.lowerBound == 0)
            #expect(layer.strips.last?.upperBound == layer.vertices.count)
            #expect(zip(layer.strips, layer.strips.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            #expect(layer.strips.allSatisfy { $0.count >= 2 })
            let outside = layer.vertices.filter { !($0.x >= -180 && $0.x <= 180 && $0.y >= -90 && $0.y <= 90) }
            #expect(outside.isEmpty, "\(layer.kind): \(outside.count) vertices outside the world")
            let repeated = layer.strips.filter { s in zip(layer.vertices[s], layer.vertices[s].dropFirst()).contains { $0 == $1 } }
            #expect(repeated.isEmpty, "\(layer.kind): \(repeated.count) strips repeat a vertex")
        }
        #expect(try #require(basemap.layer(.coastline)).vertices.count > 300_000)
    }

    /// The chunks cover every layer's strips in order, split at the detail coverage, and bound their vertices; in
    /// the bundled file they are 4° grid cells.
    @Test func chunksCoverTheStrips() throws {
        let basemap = try Basemap.load()
        for layer in basemap.layers {
            #expect(layer.chunks.count > 100, "\(layer.kind): \(layer.chunks.count) chunks")
            #expect(layer.chunks.first?.strips.lowerBound == 0 && layer.chunks.last?.strips.upperBound == layer.strips.count)
            #expect(zip(layer.chunks, layer.chunks.dropFirst()).allSatisfy {
                $0.strips.upperBound == $1.strips.lowerBound && $0.vertices.upperBound == $1.vertices.lowerBound
            })
            #expect(layer.chunks.contains { $0.strips.lowerBound == layer.detailCoveredStrips.lowerBound })
            for chunk in layer.chunks {
                #expect(chunk.vertices == layer.strips[chunk.strips.lowerBound].lowerBound..<layer.strips[chunk.strips.upperBound - 1].upperBound)
                #expect(chunk.maxLon - chunk.minLon <= 4 && chunk.maxLat - chunk.minLat <= 4, "\(layer.kind) chunk \(chunk)")
                let stray = layer.vertices[chunk.vertices].filter {
                    $0.x < chunk.minLon || $0.x > chunk.maxLon || $0.y < chunk.minLat || $0.y > chunk.maxLat
                }
                #expect(stray.isEmpty, "\(layer.kind): \(stray.count) vertices outside their chunk's bounds")
                #expect(chunk.capRadius > 0 && chunk.capRadius < 0.05)
            }
        }
    }

    /// Vertices of `kind` inside the box.
    static func vertices(_ basemap: BasemapData, _ kind: BasemapLayer.Kind, in box: Box) -> Int {
        guard let layer = basemap.layer(kind) else { return 0 }
        return layer.vertices.reduce(0) { count, v in
            count + (Double(v.x) >= box.minLon && Double(v.x) <= box.maxLon && Double(v.y) >= box.minLat
                     && Double(v.y) <= box.maxLat ? 1 : 0)
        }
    }

    /// The coarse map is global: coast, borders, states and provinces, lakes and rivers under the NEXRAD radars
    /// (contiguous US, Alaska, Hawaii, Puerto Rico, Guam, Korea) and elsewhere; Europe keeps at least the vertex counts
    /// of the lon -35…50 / lat 30…75 file it replaced (2026-12-09: Denmark coast 2135, Finland region borders, …).
    @Test func coversTheWorld() throws {
        let basemap = try Basemap.load()
        let regions: [(String, Box, [(BasemapLayer.Kind, Int)])] = [
            ("Oklahoma", (-103, 33.6, -94.4, 37), [(.regionBorder, 300), (.river, 500), (.lake, 50)]),
            ("Florida", (-87.7, 24.4, -79.8, 31), [(.coastline, 1500), (.regionBorder, 20), (.lake, 100)]),
            ("Great Lakes", (-92.5, 41, -76, 49), [(.lake, 3000), (.border, 100), (.regionBorder, 100)]),
            ("Washington", (-125, 45.5, -116.9, 49.1), [(.coastline, 1000), (.border, 10), (.river, 300)]),
            ("Alaska, Cook Inlet", (-155, 58.5, -146, 62.5), [(.coastline, 1000)]),
            ("Hawaii", (-160.5, 18.8, -154.7, 22.4), [(.coastline, 300)]),
            ("Puerto Rico", (-67.5, 17.8, -65.2, 18.6), [(.coastline, 150)]),
            ("Guam", (144.5, 13.2, 145, 13.7), [(.coastline, 20)]),
            ("Korea", (125, 33, 130, 39), [(.coastline, 1000), (.border, 50), (.regionBorder, 100)]),
            ("Canada, Ontario/Quebec", (-80, 44, -70, 48), [(.border, 100), (.regionBorder, 50)]),
            ("Brazil", (-50, -25, -40, -15), [(.coastline, 500)]),
            ("Australia", (140, -40, 155, -25), [(.coastline, 500)]),
            ("Denmark", (8, 54.5, 13, 57.8), [(.coastline, 2135)]),
            ("Finland", (19.5, 59.6, 31.6, 70.1), [(.border, 300), (.regionBorder, 500), (.lake, 1000)]),
            ("Iberia", (-10, 36, 3.5, 44), [(.coastline, 1500), (.river, 300)]),
        ]
        for (name, box, minimums) in regions {
            for (kind, minimum) in minimums {
                let count = Self.vertices(basemap, kind, in: box)
                #expect(count >= minimum, "\(name): \(count) \(kind) vertices, expected at least \(minimum)")
            }
        }
    }

    // MARK: Places

    @Test func placesIncludeCapitals() throws {
        let places = try Basemap.load().places
        #expect(places.count > 20_000)
        #expect(places.allSatisfy { $0.longitude >= -180 && $0.longitude <= 180 && $0.latitude >= -90 && $0.latitude <= 90 })
        #expect(places.allSatisfy { !$0.name.isEmpty && $0.rank >= 0 && $0.population >= 0 })
        let helsinki = try #require(places.first { $0.name == "Helsinki" })
        #expect(abs(helsinki.latitude - 60.17) < 0.1 && abs(helsinki.longitude - 24.94) < 0.1)
        #expect(helsinki.rank <= 2 && helsinki.countryCode == "FI" && helsinki.country == "Finland")
        #expect(places.contains { $0.name == "Copenhagen" || $0.name == "København" })
        // Sorted most important first, more populous first within a rank.
        #expect(zip(places, places.dropFirst()).allSatisfy { $0.rank < $1.rank || $0.rank == $1.rank && $0.population >= $1.population })
        // Towns of a few thousand people across the US and Canada (GeoNames), every Natural Earth place worldwide.
        let us = places.filter { $0.countryCode == "US" }, ca = places.filter { $0.countryCode == "CA" }
        #expect(us.count > 15_000 && ca.count > 1_500, "\(us.count) US, \(ca.count) Canadian places")
        #expect(us.allSatisfy { $0.regionCode.count == 2 || $0.region.isEmpty }, "US regions carry the state code")
        #expect(places.contains { $0.name == "Sydney" } && places.contains { $0.name == "Nairobi" })
        for territory in ["PR", "GU", "VI", "AS", "MP"] {
            #expect(places.contains { $0.countryCode == territory }, "no places in \(territory)")
        }
    }

    /// Lookups the event planner and the MCP tools make: towns near NEXRAD radars by name, by name and state, and
    /// the European names that worked before.
    @Test func looksUpTowns() throws {
        let basemap = try Basemap.load()
        func one(_ query: String, near lat: Double, _ lon: Double, within km: Double = 10) throws -> BasemapPlace {
            let hit = try #require(basemap.places(matching: query).first, "\(query): no match")
            let d = hypot((Double(hit.latitude) - lat) * 111.2, (Double(hit.longitude) - lon) * 111.2 * cos(lat * .pi / 180))
            #expect(d < km, "\(query) → \(hit.name), \(hit.region) at \(hit.latitude), \(hit.longitude): \(Int(d)) km off")
            return hit
        }
        let moore = try one("Moore", near: 35.34, -97.49)
        #expect(moore.region == "Oklahoma" && moore.regionCode == "OK" && moore.countryCode == "US")
        for query in ["Moore, Oklahoma", "Moore, OK", "moore ok", "Moore Oklahoma", "Moore, OK, USA", "Moore, Oklahoma, United States"] {
            _ = try one(query, near: 35.34, -97.49)
        }
        _ = try one("Joplin", near: 37.08, -94.51)
        _ = try one("Joplin, MO", near: 37.08, -94.51)
        _ = try one("Joplin, Missouri", near: 37.08, -94.51)
        _ = try one("El Reno", near: 35.53, -97.96)
        _ = try one("El Reno, Oklahoma", near: 35.53, -97.96)
        _ = try one("Norman", near: 35.22, -97.44)
        _ = try one("Bay Minette, Alabama", near: 30.88, -87.77)
        _ = try one("Hilo", near: 19.72, -155.09)
        _ = try one("Ponce, Puerto Rico", near: 18.01, -66.61)
        _ = try one("Bethel, AK", near: 60.79, -161.76)
        _ = try one("Kamloops, BC", near: 50.67, -120.33)
        _ = try one("Saint-Jérôme, Quebec", near: 45.78, -74.0)
        _ = try one("st louis", near: 38.63, -90.2, within: 20)
        // A qualifier picks among namesakes; a wrong one matches nothing.
        #expect(basemap.places(matching: "Springfield").count >= 10)
        _ = try one("Springfield, Missouri", near: 37.22, -93.3)
        _ = try one("Springfield, IL", near: 39.8, -89.64)
        _ = try one("Springfield OH", near: 39.92, -83.81)
        _ = try one("Springfield, Massachusetts, USA", near: 42.1, -72.59)
        #expect(basemap.places(matching: "Joplin, Oklahoma").isEmpty)
        #expect(basemap.places(matching: "Xyzzyville").isEmpty && basemap.places(matching: "").isEmpty)
        // European names keep working.
        _ = try one("Helsinki", near: 60.17, 24.94)
        _ = try one("Helsinki, Finland", near: 60.17, 24.94)
        _ = try one("Oulu", near: 65.01, 25.47)
        _ = try one("Kuopio", near: 62.89, 27.68)
        // Natural Earth's English names find the places it names natively (not Gothenburg, Nebraska).
        _ = try one("Gothenburg", near: 57.71, 11.97)
        _ = try one("Copenhagen", near: 55.68, 12.57)
        _ = try one("Göteborg", near: 57.71, 11.97)
        _ = try one("Hamburg", near: 53.55, 10.0)
        #expect(!basemap.places(matching: "København").isEmpty || !basemap.places(matching: "Copenhagen").isEmpty)
        // Namesakes across the world: a qualifier or a preference (near the radars in use) picks the European one.
        _ = try one("Perth, UK", near: 56.4, -3.43)
        _ = try one("Valencia, Spain", near: 39.47, -0.38)
        let nearEurope: (BasemapPlace) -> Bool = { $0.longitude > -25 && $0.longitude < 45 && $0.latitude > 34 }
        for (name, lat, lon) in [("Perth", 56.4, -3.43), ("Valencia", 39.47, -0.38), ("York", 53.96, -1.08), ("Córdoba", 37.88, -4.77)] {
            let hit = try #require(basemap.places(matching: name, preferring: nearEurope).first)
            #expect(abs(Double(hit.latitude) - lat) < 0.2 && abs(Double(hit.longitude) - lon) < 0.2, "\(name) → \(hit)")
        }
        // The bare-name lookup the event planner does today finds the US towns too.
        let folded = basemap.places.filter { SiteSearch.fold($0.name) == "el reno" }.min { $0.rank < $1.rank }
        #expect(folded?.regionCode == "OK")
    }

    /// The fine tier (names only zoomed-in views show: its own file, loaded after the first frame) and the National
    /// Land Survey's names in Finland; lookups search both files.
    @Test func fineTierAndFinnishMapNames() throws {
        let coarse = try Basemap.load().places, fine = try Basemap.loadFinePlaces()
        #expect(fine.count > 30_000 && fine.allSatisfy { $0.rank >= 13 }, "\(fine.count) places in the fine tier")
        let all = Basemap.bundledPlaces
        #expect(all.count == coarse.count + fine.count)
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.rank < $1.rank || $0.rank == $1.rank && $0.population >= $1.population })
        func one(_ query: String) throws -> BasemapPlace {
            try #require(Basemap.places(matching: query, in: all).first, "\(query): no match")
        }
        // Villages around Tampere (in basemap.bin: the 1:1 000 000 map names them), Swedish names and ASCII spellings.
        let tottijarvi = try one("Tottijärvi")
        #expect(tottijarvi.countryCode == "FI" && tottijarvi.region == "Pirkanmaa", "\(tottijarvi)")
        #expect(coarse.contains { $0.name == "Tottijärvi" })
        let narva = try one("Narva, Pirkanmaa")
        #expect(narva.countryCode == "FI" && abs(narva.latitude - 61.30) < 0.05, "the village in Vesilahti: \(narva)")
        #expect(Basemap.places(matching: "Narva", in: all).contains { $0.countryCode == "EE" })
        for (query, name) in [("Esbo", "Espoo"), ("Tammerfors", "Tampere"), ("lempaala", "Lempäälä"), ("Birkala", "Pirkkala"),
                              ("Leppävirta", "Leppävirta"), ("Ylojarvi", "Ylöjärvi")] {
            let hit = try one(query)
            #expect(hit.name == name && hit.countryCode == "FI", "\(query) → \(hit)")
        }
        // A hamlet of the 1:100 000 map, from the fine tier.
        let killo = try one("Killo")
        #expect(killo.countryCode == "FI" && !coarse.contains { $0.name == "Killo" })
        // Water names count only when no populated place has the name.
        #expect(try one("Pyhäjärvi").kind == .populated)
        #expect(try one("Näsijärvi").kind == .water)
        // Finland's places are the Survey's: GeoNames' Finnish villages are not added beside them.
        #expect(all.filter { $0.countryCode == "FI" && $0.name == "Nokia" }.count == 1)
    }

    /// The ASCII shortcut folds exactly as `SiteSearch.fold` does, for every name in the bundled file and odd input.
    @Test func placeKeysMatchTheFoldedKeys() throws {
        let basemap = try Basemap.load()
        var texts = basemap.places.flatMap { [$0.name, $0.region, $0.regionCode, $0.country] + $0.alternateNames }
        texts += ["", " ", ".", " . ", "St. Louis", "  Moore ,\tOK  ", "a .\tb", "\n El Reno\r\n", "x\ny", "A.B.C.",
                  "Ålesund", "Saint-Jérôme", "\u{00A0}Oulu\u{00A0}", "ＭＯＯＲＥ"]
        var ascii = 0
        for text in texts {
            if let key = Basemap.asciiPlaceKey(text) {
                ascii += 1
                #expect(key == Basemap.foldedPlaceKey(text), "\(text.debugDescription): \(key.debugDescription)")
            }
            #expect(Basemap.placeKey(text) == Basemap.foldedPlaceKey(text))
        }
        #expect(ascii > texts.count / 2)
    }

    // MARK: Culling

    /// What a view needs: the chunks near it hold every vertex within the view's radius, and only a small part of
    /// the world. Includes views across the antimeridian and at a pole.
    @Test func vertexRangesCull() throws {
        let basemap = try Basemap.load()
        let views: [(String, Double, Double, Double)] = [   // name, lat, lon, radius (m)
            ("Oklahoma City 300 km", 35.47, -97.5, 212_000), ("Anchorage 400 km", 61.2, -149.9, 283_000),
            ("Helsinki 300 km", 60.17, 24.95, 212_000), ("Aleutians across 180°", 52, 179.5, 400_000),
            ("Fiji", -17.5, 179.9, 300_000), ("North Pole", 89.5, 0, 1_200_000),
        ]
        for (name, lat, lon, radius) in views {
            let centre = BasemapChunk.unitVector(latitude: lat, longitude: lon)
            var drawn = 0, total = 0
            for layer in basemap.layers {
                total += layer.vertices.count
                let ranges = layer.vertexRanges(within: radius, ofLatitude: lat, longitude: lon)
                #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound < $1.lowerBound })
                drawn += ranges.reduce(0) { $0 + $1.count }
                var covered = [Bool](repeating: false, count: layer.vertices.count)
                for range in ranges { for i in range { covered[i] = true } }
                var missed = 0
                for (i, v) in layer.vertices.enumerated() where !covered[i] {
                    let p = BasemapChunk.unitVector(latitude: Double(v.y), longitude: Double(v.x))
                    if acos(max(-1, min(1, (p * centre).sum()))) * Basemap.earthRadius <= radius { missed += 1 }
                }
                #expect(missed == 0, "\(name) \(layer.kind): \(missed) vertices in view not drawn")
                // Without the detail-covered chunks nothing inside the coverage is drawn.
                let outside = layer.vertexRanges(within: radius, ofLatitude: lat, longitude: lon, includingDetailCovered: false)
                #expect(outside.allSatisfy { $0.upperBound <= layer.verticesOutsideDetail.upperBound })
            }
            #expect(drawn > 0 && Double(drawn) < 0.05 * Double(total), "\(name): \(drawn) of \(total) vertices")
        }
        // The box form, as RadarRender's view box: a box over Oklahoma City, and one reaching past 180°.
        let coast = try #require(basemap.layer(.regionBorder))
        let box = coast.vertexRanges(intersectingMinLon: -100, minLat: 34, maxLon: -95, maxLat: 37)
        #expect(!box.isEmpty && box.reduce(0) { $0 + $1.count } < coast.vertices.count / 20)
        let coastline = try #require(basemap.layer(.coastline))
        let wrapped = coastline.vertexRanges(intersectingMinLon: 178, minLat: 50, maxLon: 182, maxLat: 54)
        #expect(wrapped.contains { r in coastline.vertices[r].contains { $0.x < -178 } }, "the box past 180° finds the Aleutians west of it")
    }

    // MARK: Timing

    @Test func loadIsFast() throws {
        let url = try #require(Basemap.bundledURL())
        let clock = ContinuousClock()
        _ = try Basemap.load(from: url)   // warm the page cache like a second launch would
        var best = Duration.seconds(10)
        for _ in 0..<3 { best = min(best, try clock.measure { _ = try Basemap.load(from: url) }) }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        print("basemap.bin: \(bytes) bytes, loaded in \(best)")
        // RADARVIEW_BASEMAP_COMPARE=<file>: the same figure for another file (a previous version), for before/after.
        if let other = ProcessInfo.processInfo.environment["RADARVIEW_BASEMAP_COMPARE"] {
            let otherURL = URL(fileURLWithPath: other)
            _ = try Basemap.load(from: otherURL)
            var otherBest = Duration.seconds(10)
            for _ in 0..<3 { otherBest = min(otherBest, try clock.measure { _ = try Basemap.load(from: otherURL) }) }
            print("\(other): loaded in \(otherBest)")
        }
        // Optimised builds load in ~10 ms; debug test builds take several times that.
        #expect(best < .milliseconds(250), "loading took \(best)")
        #expect(bytes < 10_000_000)
        // The fine tier, read after the first frame.
        let fine = try #require(Bundle.module.url(forResource: "basemap-places", withExtension: "bin", subdirectory: "Resources")
            ?? Bundle.module.url(forResource: "basemap-places", withExtension: "bin"))
        let fineBytes = (try? FileManager.default.attributesOfItem(atPath: fine.path)[.size] as? Int) ?? 0
        #expect(fineBytes > 0 && fineBytes < 4_000_000)
    }

    // MARK: Format

    @Test func rejectsDamagedFiles() throws {
        let url = try #require(Basemap.bundledURL())
        let good = try Data(contentsOf: url)
        #expect(throws: RadarDataError.self) { try Basemap.decode(Data()) }
        #expect(throws: RadarDataError.self) { try Basemap.decode(Data("RVBX".utf8) + good.dropFirst(4)) }
        #expect(throws: RadarDataError.self) { try Basemap.decode(good.prefix(good.count / 2)) }
        var badVersion = good
        badVersion[4] = 9
        #expect(throws: RadarDataError.self) { try Basemap.decode(badVersion) }
    }

    /// One river layer with two strips, one place: the documented layout, written by hand.
    static func handWrittenFile(version: UInt32, kind: UInt32 = 3, detailStripStart: UInt32 = 0) -> Data {
        var data = Data()
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func f32(_ v: Float) { u32(v.bitPattern) }
        data.append(contentsOf: Array("RVBM".utf8))
        u32(version); u32(1); u32(1)
        let vertexOffset: UInt64 = 56 + 32
        let stripOffset = vertexOffset + 5 * 8
        let placesOffset = stripOffset + 16
        let namesOffset = placesOffset + 16
        u64(placesOffset); u64(namesOffset); u64(4)
        f32(-35); f32(30); f32(50); f32(75)
        u32(kind); u32(2); u32(5); u32(detailStripStart); u64(vertexOffset); u64(stripOffset)
        for (x, y) in [(1, 2), (3, 4), (5, 6), (7, 8), (9, 10)] as [(Float, Float)] { f32(x); f32(y) }
        u32(0); u32(2); u32(5); u32(0)   // three starts + padding to 8 bytes
        f32(24.94); f32(60.17); u16(0); u16(4); u32(0)
        data.append(contentsOf: Array("Oulu".utf8))
        return data
    }

    @Test func roundTripsAHandWrittenVersion1File() throws {
        let basemap = try Basemap.decode(Self.handWrittenFile(version: 1))
        #expect(basemap.layers.count == 1)
        let layer = try #require(basemap.layers.first)
        #expect(layer.kind == .river)
        #expect(layer.vertices == [SIMD2(1, 2), SIMD2(3, 4), SIMD2(5, 6), SIMD2(7, 8), SIMD2(9, 10)])
        #expect(layer.strips == [0..<2, 2..<5])
        // Version 1 has no detail split: nothing is covered, every vertex is drawn with detail levels too.
        #expect(layer.detailCoveredStrips == 2..<2)
        #expect(layer.verticesOutsideDetail == 0..<5)
        // One chunk, bounds from the vertices.
        #expect(layer.chunks.count == 1)
        #expect(layer.chunks.first.map { ($0.strips, $0.vertices, $0.minLon, $0.minLat, $0.maxLon, $0.maxLat) == (0..<2, 0..<5, 1, 2, 9, 10) } == true)
        #expect(basemap.places.count == 1)
        #expect(basemap.places.first?.name == "Oulu")
        #expect(basemap.places.first?.rank == 0)
        #expect(basemap.places.first.map { $0.population == 0 && $0.countryCode.isEmpty && $0.region.isEmpty } == true)
    }

    @Test func roundTripsAHandWrittenVersion2File() throws {
        let basemap = try Basemap.decode(Self.handWrittenFile(version: 2, kind: 0, detailStripStart: 1))
        let layer = try #require(basemap.layers.first)
        #expect(layer.kind == .coastline)
        #expect(layer.strips == [0..<2, 2..<5])
        #expect(layer.detailCoveredStrips == 1..<2)
        #expect(layer.verticesOutsideDetail == 0..<2)
        // Two chunks: outside and inside the detail coverage.
        #expect(layer.chunks.map(\.strips) == [0..<1, 1..<2] && layer.chunks.map(\.vertices) == [0..<2, 2..<5])
        #expect(layer.vertexRanges(intersectingMinLon: 0, minLat: 0, maxLon: 100, maxLat: 100) == [0..<5])
        #expect(layer.vertexRanges(intersectingMinLon: 0, minLat: 0, maxLon: 100, maxLat: 100, includingDetailCovered: false) == [0..<2])
        #expect(layer.vertexRanges(intersectingMinLon: 6, minLat: 6, maxLon: 7, maxLat: 7) == [2..<5])
        #expect(throws: RadarDataError.self) {
            try Basemap.decode(Self.handWrittenFile(version: 2, kind: 0, detailStripStart: 3))
        }
    }

    /// A version 3 file written by hand from the documented layout: one coastline layer of two chunks (cells at 20° E
    /// 60° N and 24° E 60° N, the second inside the detail coverage), two places with region and country.
    static func handWrittenVersion3File(chunkStripCounts: (UInt32, UInt32) = (2, 1), regionIndex: UInt16 = 0) -> Data {
        var data = Data()
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func f32(_ v: Float) { u32(v.bitPattern) }
        func pad() { while data.count % 8 != 0 { data.append(0) } }
        func patch(_ at: Int, _ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.replaceSubrange(at..<(at + 8), with: $0) } }
        // Names block: "Moore" (0, 5), "Oulu" (5, 4), "Oklahoma" (9, 8), "OK" (17, 2), "United States" (19, 13),
        // "Uleåborg|Uleaborg" (32, 18).
        let names = Array("MooreOuluOklahomaOKUnited StatesUleåborg|Uleaborg".utf8)
        data.append(contentsOf: Array("RVBM".utf8))
        u32(3); u32(1); u32(2)
        u64(0); u64(0); u64(UInt64(names.count))           // places, names (patched)
        f32(-180); f32(-90); f32(180); f32(90)
        u32(1); f32(4); u64(0)                             // encoding, cell size, reserved
        u64(0); u32(1); u32(1); u64(0); u64(0); u64(0)     // place extension, counts, region and country tables, size
        u64(0); u64(0)
        precondition(data.count == 128)
        // Layer: 3 strips, 7 vertices, detailStripStart 2, two chunks.
        u32(0); u32(3); u32(7); u32(2); u64(0); u64(0); u32(2); u32(0); u64(0)
        patch(128 + 16, UInt64(data.count))
        // Chunk 0 (origin 20, 60): strips of 2 and 3 vertices; chunk 1 (origin 24, 60): one strip of 2 vertices.
        for (x, y) in [(0, 0), (32768, 16384), (8192, 8192), (16384, 8192), (16384, 32768), (0, 0), (4096, 2048)] as [(UInt16, UInt16)] {
            u16(x); u16(y)
        }
        pad()
        patch(128 + 24, UInt64(data.count))
        u32(0); u32(2); u32(5); u32(7); pad()
        patch(128 + 40, UInt64(data.count))
        u32(0); u32(chunkStripCounts.0); f32(20); f32(60); f32(20); f32(60); f32(24); f32(64)
        u32(2); u32(chunkStripCounts.1); f32(24); f32(60); f32(24); f32(60); f32(24.5); f32(60.25)
        pad()
        patch(16, UInt64(data.count))                      // places
        f32(-97.49); f32(35.34); u16(9); u16(5); u32(0)
        f32(25.47); f32(65.01); u16(3); u16(4); u32(5)
        pad()
        patch(72, UInt64(data.count))                      // place extension
        u32(62_000); u16(regionIndex); u16(0); u32(0); u16(0); u16(0)
        u32(0); u16(0xFFFF); u16(0xFFFF); u32(32); u16(18); u16(0)
        pad()
        patch(88, UInt64(data.count))                      // regions
        u32(9); u16(8); u16(2); u32(17); u32(0)
        patch(96, UInt64(data.count))                      // countries
        u32(19); u16(13); data.append(contentsOf: Array("USUSA".utf8)); data.append(contentsOf: [0, 0, 0, 0, 0])
        patch(24, UInt64(data.count))                      // names
        data.append(contentsOf: names); pad()
        patch(104, UInt64(data.count))
        return data
    }

    @Test func roundTripsAHandWrittenVersion3File() throws {
        let basemap = try Basemap.decode(Self.handWrittenVersion3File())
        let layer = try #require(basemap.layers.first)
        #expect(basemap.layers.count == 1 && layer.kind == .coastline)
        #expect(layer.strips == [0..<2, 2..<5, 5..<7])
        #expect(layer.detailCoveredStrips == 2..<3 && layer.verticesOutsideDetail == 0..<5)
        // q × 4° / 32768 from the chunk's cell corner, exact.
        #expect(layer.vertices == [SIMD2(20, 60), SIMD2(24, 62), SIMD2(21, 61), SIMD2(22, 61), SIMD2(22, 64),
                                   SIMD2(24, 60), SIMD2(24.5, 60.25)])
        #expect(layer.chunks.map(\.strips) == [0..<2, 2..<3] && layer.chunks.map(\.vertices) == [0..<5, 5..<7])
        #expect(layer.chunks[1].minLon == 24 && layer.chunks[1].maxLat == 60.25)
        #expect(layer.vertexRanges(intersectingMinLon: 24.2, minLat: 60.1, maxLon: 25, maxLat: 61) == [5..<7])
        #expect(layer.vertexRanges(intersectingMinLon: 24.6, minLat: 60.1, maxLon: 25, maxLat: 61).isEmpty)
        #expect(layer.vertexRanges(intersectingMinLon: 23, minLat: 60.1, maxLon: 25, maxLat: 61) == [0..<7])
        #expect(layer.vertexRanges(intersectingMinLon: 23, minLat: 60.1, maxLon: 25, maxLat: 61, includingDetailCovered: false) == [0..<5])
        #expect(layer.vertexRanges(within: 20_000, ofLatitude: 60.1, longitude: 24.3) == [0..<7])
        #expect(layer.vertexRanges(within: 20_000, ofLatitude: 50, longitude: 24.3).isEmpty)
        let moore = try #require(basemap.places.first)
        #expect(moore.name == "Moore" && moore.rank == 9 && moore.population == 62_000)
        #expect(moore.region == "Oklahoma" && moore.regionCode == "OK" && moore.countryCode == "US" && moore.country == "United States")
        let oulu = try #require(basemap.places.last)
        #expect(oulu.name == "Oulu" && oulu.population == 0 && oulu.region.isEmpty && oulu.countryCode.isEmpty)
        #expect(oulu.alternateNames == ["Uleåborg", "Uleaborg"] && moore.alternateNames.isEmpty)
        #expect(Basemap.places(matching: "Moore, OK", in: basemap.places).count == 1)
        #expect(Basemap.places(matching: "Oulu, OK", in: basemap.places).isEmpty)
        #expect(Basemap.places(matching: "uleaborg", in: basemap.places).first?.name == "Oulu")
    }

    @Test func rejectsDamagedVersion3Files() throws {
        let good = Self.handWrittenVersion3File()
        #expect(throws: RadarDataError.self) { try Basemap.decode(good.prefix(good.count - 8)) }   // truncated
        #expect(throws: RadarDataError.self) { try Basemap.decode(good + Data(count: 8)) }        // trailing bytes
        // Chunks that skip a strip, or straddle the detail coverage split.
        #expect(throws: RadarDataError.self) { try Basemap.decode(Self.handWrittenVersion3File(chunkStripCounts: (2, 2))) }
        #expect(throws: RadarDataError.self) { try Basemap.decode(Self.handWrittenVersion3File(chunkStripCounts: (1, 2))) }
        #expect(throws: RadarDataError.self) { try Basemap.decode(Self.handWrittenVersion3File(regionIndex: 5)) }
        var badEncoding = good
        badEncoding[56] = 2
        #expect(throws: RadarDataError.self) { try Basemap.decode(badEncoding) }
    }
}
