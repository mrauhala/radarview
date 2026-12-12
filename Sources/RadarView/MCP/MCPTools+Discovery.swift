import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel

// MARK: MCP (M7)

/// A place resolved for `find_radars` / `open_event`.
struct MCPPlace {
    var point: LatLon
    var name: String
    /// How it was matched ("coordinates", "radar fikuo", "place").
    var match: String
    /// Other places with the same name, best first (none within reach of a radar, or much smaller).
    var namesakes: [PlaceCandidate] = []
    /// Why the place may be out of reach ("no radar within 250 km").
    var note: String?

    var namesakesJSON: JSONValue { .array(namesakes.prefix(5).map(MCPToolbox.placeJSON)) }
}

extension MCPToolbox {
    /// Source ids: the built-in ones and those of custom sources (configured by the user, so not an enum).
    static let sourceIDPattern = "^[a-z][a-z0-9_-]{1,31}$"

    /// Nominal lowest PPI elevation of each source's radars (scan strategies vary by radar and era).
    static func nominalLowestElevation(_ sourceID: String) -> Double {
        switch sourceID {
        case "fmi": 0.3
        default: 0.5
        }
    }

    func discoveryTools() -> [MCPTool] {
        [
            tool("list_sources", "List radar data sources",
                 """
                 Lists the radar data sources RadarView can read (FMI, DMI, SMHI, DWD, EUMETNET MeteoGate/OPERA, \
                 NOAA NEXRAD, and the user's own archives), with how far back each keeps data, publication delay, attribution and number of radars. \
                 Use it to know whether a past event can still be downloaded at all.
                 """,
                 input: Schema.object([:]), annotations: ToolAnnotations(readOnly: true, idempotent: true, openWorld: true)) { box, _, _ in
                try await box.listSources()
            },
            tool("find_radars", "Find radars covering a place",
                 """
                 Finds the weather radars that see a place: distance and direction from each radar, how high the lowest \
                 beam is above the place (4/3-earth model, nominal lowest elevation), the beam width there, and whether \
                 the source still holds data for the given time. Give a place name (a radar id or name, a larger place \
                 anywhere, or a town in North America), qualified when the name is shared ("Moore, Oklahoma", "Moore OK", \
                 "Perth, UK"), or lat/lon (best for small places). A shared name with several plausible places returns \
                 the candidates (region, country, nearest radar) instead of guessing: ask which one is meant. A source \
                 narrows the search to places near its radars. Closer radars see lower in the storm: prefer beams below \
                 ~1.5 km for tornado or downburst questions.
                 """,
                 input: Schema.object([
                    "place": Schema.string("Place name (\"Oulu\", \"Moore, OK\", \"York, England\"), radar id (\"fikuo\") or radar "
                                           + "name. Small towns outside North America may be unknown: then pass lat/lon.", maxLength: 100),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "radius_km": Schema.number("Search radius around the place", minimum: 10, maximum: 400, default: 250),
                    "time": Schema.time("Time of interest, to check data retention."),
                    "source": Schema.string("Only this source", pattern: Self.sourceIDPattern),
                 ]),
                 annotations: ToolAnnotations(readOnly: true, idempotent: true, openWorld: true)) { box, args, _ in
                try await box.findRadars(args)
            },
            tool("list_volumes", "List available volumes",
                 """
                 Lists the volume scans a source holds for one radar between two times (UTC), without downloading them: \
                 times, scan labels and completeness, and for volumes already cached or loaded whether they carry a \
                 high-Nyquist low sweep (≤ 1°, NI ≥ 20 m/s: the best low-level velocity; look there first). Use it to \
                 see the scan cadence before open_event.
                 """,
                 input: Schema.object([
                    "source": Schema.string("Source id (default: the first source, national services first, with this radar and time)",
                                            pattern: Self.sourceIDPattern),
                    "site": Schema.string("Radar id, e.g. fikuo", maxLength: 40),
                    "start": Schema.time("Start of the range."),
                    "end": Schema.time("End of the range (at most 24 h after start)."),
                 ], required: ["site", "start", "end"]),
                 annotations: ToolAnnotations(readOnly: true, idempotent: true, openWorld: true)) { box, args, _ in
                try await box.listVolumes(args)
            },
        ]
    }

    // MARK: list_sources

    func listSources() async throws -> ToolResult {
        var rows: [JSONValue] = []
        for source in RadarSources.all {
            // A custom source without a site table would have to list its archive to count its radars.
            let custom = source as? CustomRadarSource
            let sites = custom?.hasSiteTable == false ? nil : await Self.sites(of: source)
            let retention = SourceCatalog.retention(source.id)
            rows.append([
                "id": .string(source.id), "name": .string(source.name), "short_name": .string(SourceCatalog.shortName(source.id)),
                "retention": .string(retention?.summary), "earliest_available": Self.iso(retention.flatMap { r in r.earliest(now: Date()).timeIntervalSince1970 > 0 ? r.earliest(now: Date()) : nil }),
                "publication": .string(retention?.publicationDelay),
                "radars": .int(sites?.count), "attribution": .string(source.attribution),
                "nominal_lowest_elevation_deg": .number(Self.nominalLowestElevation(source.id)),
                "custom": .bool(custom != nil),
            ])
        }
        return .data("\(rows.count) sources. Rolling sources (SMHI 24 h, DWD 48 h, MeteoGate ~2 days, DMI 180 days) cannot serve older events; "
                     + "FMI (from 2007) and NEXRAD (from 1991) are archives.", ["sources": .array(rows)])
    }

    /// A source's radars, or nil when they cannot be listed within 15 s.
    static func sites(of source: any RadarSource) async -> [RadarSite]? {
        await withTaskGroup(of: [RadarSite]?.self) { group in
            group.addTask { try? await source.sites() }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: find_radars

    /// Coordinates, a radar id or name, or a place of the bundled gazetteer (Natural Earth worldwide, GeoNames towns
    /// in North America), judged by the radars of `catalogue` (`EventPlanner.matchPlace`): a name several places
    /// share is answered with the candidates rather than settled silently.
    func resolvePlace(_ args: MCPArguments, catalogue: [(source: any RadarSource, sites: [RadarSite])]) throws -> MCPPlace {
        if let point = args.point() {
            return MCPPlace(point: point, name: args.string("place") ?? String(format: "%.3f, %.3f", point.latitude, point.longitude),
                            match: "coordinates")
        }
        guard let place = args.string("place"), !place.isEmpty else {
            throw ToolFailure("Give a place name or lat and lon.")
        }
        if let point = EventPlanner.coordinates(place) {
            return MCPPlace(point: LatLon(latitude: point.latitude, longitude: point.longitude), name: place, match: "coordinates")
        }
        let query = SiteSearch.fold(place)
        for (source, sites) in catalogue {
            if let site = sites.first(where: { SiteSearch.fold($0.id) == query || SiteSearch.fold($0.name) == query }) {
                return MCPPlace(point: LatLon(site), name: "\(site.name) radar (\(site.id))", match: "radar \(site.id) (\(source.id))")
            }
        }
        let radars = catalogue.flatMap { entry in entry.sites.map { (sourceID: entry.source.id, site: $0) } }
        let scope = catalogue.count == 1 ? "\(catalogue[0].source.id) radar" : "radar"
        let km = Int(EventPlanner.maximumDistance / 1000)
        func listing(_ candidates: [PlaceCandidate]) -> String { candidates.map { "- " + $0.summary }.joined(separator: "\n") }
        func data(_ candidates: [PlaceCandidate]) -> JSONValue {
            ["place_asked": .string(place), "candidates": .array(candidates.map(Self.placeJSON))]
        }
        switch EventPlanner.matchPlace(place, places: EventPlanner.basemapPlaces, radars: radars,
                                       sourceChosen: args.string("source") != nil) {
        case let .place(hit, others):
            return MCPPlace(point: LatLon(latitude: Double(hit.place.latitude), longitude: Double(hit.place.longitude)),
                            name: hit.title, match: "place", namesakes: others)
        case .ambiguous(let candidates):
            throw ToolFailure("\"\(place)\" could be several places (nearest \(scope) of each):\n" + listing(candidates)
                              + "\nAsk the user which one if it is not clear from context, then call again with the place as "
                              + "\"Name, Region\" or \"Name, Country\" (e.g. \"\(candidates[0].title)\"), or with lat and lon.",
                              data: data(candidates))
        case .uncovered(let candidates) where candidates.count == 1:
            let hit = candidates[0]
            return MCPPlace(point: LatLon(latitude: Double(hit.place.latitude), longitude: Double(hit.place.longitude)),
                            name: hit.title, match: "place", note: "no \(scope) within \(km) km (\(hit.summary))")
        case .uncovered(let candidates):
            throw ToolFailure("No \(scope) within \(km) km of any place called \"\(place)\":\n" + listing(candidates)
                              + "\nIf one of these is meant, the radar data here cannot show it well (or at all). If another "
                              + "place is meant, name its region or country, or pass lat and lon.", data: data(candidates))
        case .none:
            throw ToolFailure("I do not know the place \"\(place)\" (the built-in gazetteer has radar names, larger places worldwide "
                              + "and towns in North America). Pass its latitude and longitude instead (lat, lon), or a "
                              + "qualified name (\"Moore, Oklahoma\", \"Perth, UK\").")
        }
    }

    /// A candidate place for the model: name, region, country, position, nearest radar.
    nonisolated static func placeJSON(_ c: PlaceCandidate) -> JSONValue {
        [
            "name": .string(c.place.name), "region": c.place.region.isEmpty ? .null : .string(c.place.region),
            "country": .string(c.place.country.isEmpty ? c.place.countryCode : c.place.country),
            "lat": .rounded(Double(c.place.latitude), 3), "lon": .rounded(Double(c.place.longitude), 3),
            "population": c.place.population > 0 ? .int(c.place.population) : .null,
            "nearest_radar": c.site.map { .string($0.id) } ?? .null, "source": c.sourceID.map { .string($0) } ?? .null,
            "distance_km": c.distance.isFinite ? .rounded(c.distance / 1000, 0) : .null, "within_reach": .bool(c.covered),
        ]
    }

    func findRadars(_ args: MCPArguments) async throws -> ToolResult {
        let time = try parseTime(args.string("time"), name: "time")
        let radius = (args.double("radius_km") ?? 250) * 1000
        let sources = RadarSources.all.filter { args.string("source") == nil || $0.id == args.string("source") }
        var catalogue: [(source: any RadarSource, sites: [RadarSite])] = []
        var unavailable: [String] = []
        for source in SourceCatalog.searchOrder(named: args.string("source")).compactMap({ id in sources.first { $0.id == id } }) {
            if let sites = await Self.sites(of: source) { catalogue.append((source, sites)) } else { unavailable.append(source.id) }
        }
        let place = try resolvePlace(args, catalogue: catalogue)
        var rows: [(distance: Double, json: [String: JSONValue], archive: Bool, source: any RadarSource, site: RadarSite)] = []
        var seen: [String: String] = [:]
        for (source, sites) in catalogue {
            for site in sites {
                let r = LatLon(site).distanceAndAzimuth(to: place.point)
                guard r.distance <= radius else { continue }
                let elevation = Self.nominalLowestElevation(source.id)
                let geometry = BeamGeometry.standard
                let slant = geometry.slantRange(groundDistance: r.distance, elevation: elevation) ?? r.distance
                let centre = site.height + geometry.heightAboveAntenna(range: slant, elevation: elevation)
                let bottom = site.height + geometry.heightAboveAntenna(range: slant, elevation: elevation - 0.5)
                var retention: JSONValue = .null
                var available = true
                if let catalogueEntry = SourceCatalog.retention(source.id) {
                    if let time {
                        let check = catalogueEntry.check(DateInterval(start: time.addingTimeInterval(-1800), duration: 3600), now: Date(),
                                                         sourceName: SourceCatalog.shortName(source.id))
                        switch check {
                        case .available: retention = ["status": "available", "archive_window": "available"]
                        case .partly(let m): retention = ["status": "partly", "archive_window": "partly", "note": .string(m)]
                        case .unavailable(let m):
                            retention = ["status": "unavailable", "archive_window": "unavailable", "note": .string(m)]
                            available = false
                        }
                    } else {
                        retention = ["summary": .string(catalogueEntry.summary)]
                    }
                }
                let key = site.id.lowercased()
                let duplicate = seen[key]
                if duplicate == nil { seen[key] = source.id }
                var row: [String: JSONValue] = [
                    "source": .string(source.id), "site": .string(site.id), "name": .string(site.name),
                    "lat": .rounded(site.latitude, 4), "lon": .rounded(site.longitude, 4),
                    "distance_km": .rounded(r.distance / 1000, 1),
                    "bearing_from_radar_deg": .rounded(LatLon(site).distanceAndAzimuth(to: place.point).azimuth, 0),
                    "lowest_elevation_deg": .number(elevation),
                    "lowest_beam_centre_km_msl": .rounded(centre / 1000, 2),
                    "lowest_beam_bottom_km_msl": .rounded(bottom / 1000, 2),
                    "beam_width_km": .rounded(slant * .pi / 180 / 1000, 2),
                    "retention": retention,
                ]
                if let duplicate { row["same_radar_as"] = .string("\(duplicate):\(site.id) (prefer the national source)") }
                rows.append((r.distance, row, available, source, site))
            }
        }
        rows.sort { $0.distance < $1.distance }
        // With a time: whether the nearest radars hold volumes then (their archive listings, ±30 min), 4 at a time in
        // parallel until one has (Moore: the TDWRs, FAA and research radars nearer than KTLX hold none), up to 12.
        var verified: [Int: VolumePresence] = [:]
        if let time {
            let candidates = rows.indices.filter { rows[$0].archive }.prefix(3 * Self.presenceCandidates)
            var next = candidates.startIndex
            repeat {
                let round = candidates[next..<min(next + Self.presenceCandidates, candidates.endIndex)]
                let answers = await presence.check(round.map { (rows[$0].source, rows[$0].site) }, in: VolumePresenceChecker.window(around: time))
                for (i, answer) in zip(round, answers) { verified[i] = answer }
                next = round.endIndex
            } while next < candidates.endIndex && !verified.values.contains { if case .volumes = $0 { true } else { false } }
            for i in rows.indices where rows[i].archive {
                guard case .object(var r) = rows[i].json["retention"] ?? .null else { continue }
                switch verified[i] {
                case .volumes(let n)?:
                    r["volumes_within_30_min"] = .int(n)
                case .noVolumes?:
                    r["status"] = "no volumes at this time"
                    r["note"] = "the archive lists no volume of this radar within 30 min of the time"
                case .notChecked(let why)?:
                    r["status"] = "not checked"
                    r["note"] = .string(why)
                case nil:
                    r["status"] = "not checked"
                    r["note"] = "listed only up to the nearest radar with volumes"
                }
                rows[i].json["retention"] = .object(r)
            }
        }
        let withVolumes = { (i: Int) -> Bool in
            if case .volumes? = verified[i] { return true }
            return time == nil && rows[i].archive
        }
        // The nearest with volumes; else (none verified: listings failed) the nearest not known to lack them, said so.
        let bestIndex = rows.indices.first(where: withVolumes)
        let fallbackIndex = bestIndex == nil && time != nil ? rows.indices.first { rows[$0].archive && verified[$0] != .noVolumes } : nil
        let skippedNearer = (bestIndex ?? fallbackIndex).map { b in rows.indices.filter { $0 < b && verified[$0] == .noVolumes } } ?? []
        var result: [String: JSONValue] = [
            "place": ["name": .string(place.name), "lat": .rounded(place.point.latitude, 4), "lon": .rounded(place.point.longitude, 4),
                      "matched_as": .string(place.match), "other_places_with_this_name": place.namesakesJSON,
                      "note": place.note.map { .string($0) } ?? .null],
            "time": Self.iso(time),
            "radars": .array(rows.prefix(25).map { .object($0.json) }),
            "recommended": (bestIndex ?? fallbackIndex).map { .object(rows[$0].json) } ?? .null,
            "note": "Beam heights use the 4/3-earth model and each source's nominal lowest elevation (actual scans vary); beam width assumes 1°.",
        ]
        if fallbackIndex != nil {
            result["recommended_note"] = "volumes not verified: no archive listing answered; open_event lists them before loading"
        }
        if !unavailable.isEmpty { result["sources_not_listed"] = .array(unavailable.map { .string($0) }) }
        func name(_ i: Int) -> String {
            "\(rows[i].json["site"]?.stringValue ?? "?") (\(rows[i].json["source"]?.stringValue ?? "?")) at \(Int(rows[i].distance / 1000)) km"
        }
        var summary: String
        if let b = bestIndex ?? fallbackIndex {
            summary = "\(rows.count) radar(s) within \(Int(radius / 1000)) km of \(place.name). "
                + (bestIndex != nil ? (time == nil ? "Nearest with data: " : "Nearest with volumes at that time: ")
                                    : "Nearest within its archive window (volumes not verified): ")
                + name(b) + ", lowest beam centre ~"
                + (rows[b].json["lowest_beam_centre_km_msl"]?.doubleValue.map { String(format: "%.1f", $0) } ?? "?") + " km."
            if !skippedNearer.isEmpty {
                summary += " No volumes at that time: " + skippedNearer.map(name).joined(separator: ", ") + "."
            }
        } else {
            summary = rows.isEmpty ? "No radar within \(Int(radius / 1000)) km of \(place.name)."
                : rows.contains(where: \.archive) ? "\(rows.count) radar(s) near \(place.name), but none of the nearest has volumes at that time."
                : "\(rows.count) radar(s) near \(place.name), but none of their sources holds data for that time."
        }
        let also = place.namesakes.prefix(3).map(\.title)
        return .data(summary + (also.isEmpty ? "" : " (Taken as \(place.name); also: \(also.joined(separator: "; ")).)"), .object(result))
    }

    /// Radars whose archives `find_radars` lists at once for volumes at the time asked (the nearest first, in
    /// parallel; three rounds at most).
    static let presenceCandidates = 4

    // MARK: list_volumes

    func listVolumes(_ args: MCPArguments) async throws -> ToolResult {
        guard let siteID = args.string("site") else { throw ToolFailure("site is required.") }
        guard let start = try parseTime(args.string("start"), name: "start"),
              let end = try parseTime(args.string("end"), name: "end", relativeTo: start, isEnd: true) else {
            throw ToolFailure("start and end are required.")
        }
        guard end > start, end.timeIntervalSince(start) <= 86_400 else {
            throw ToolFailure("end must be after start and at most 24 hours later.")
        }
        let target = try await eventTargets(MCPArguments(["sites": [.string(siteID)], "source": .string(args.string("source"))]),
                                            interval: DateInterval(start: start, end: end))[0]
        let source = target.source, site = target.site
        if let check = SourceCatalog.retention(source.id)?.check(DateInterval(start: start, end: end), now: Date(),
                                                                 sourceName: SourceCatalog.shortName(source.id)),
           case .unavailable(let reason) = check {
            throw ToolFailure(reason + ".")
        }
        let references = try await source.volumes(site: site, in: DateInterval(start: start, end: end))
        let shown = references.prefix(300)
        var labels: [String: Int] = [:]
        for r in references { labels[r.label.isEmpty ? "volume" : r.label, default: 0] += 1 }
        // High-Nyquist low sweeps: from the loaded volume, or the header of a cached file (not known otherwise).
        var highNI: [String: [JSONValue]] = [:]
        var cachedFiles: [(id: String, url: URL)] = []
        for r in shown {
            if let loaded = model.volumes.first(where: { $0.key == r.id }) {
                highNI[r.id] = Self.highNyquistLowSweeps(loaded.volume).map { Self.highNyquistJSON(loaded.volume.sweeps[$0], index: $0) }
            } else if !r.isMultiPart, !r.url.isFileURL || FileManager.default.fileExists(atPath: r.url.path),
                      await VolumeStore.shared.isCached(r), cachedFiles.count < 150 {
                cachedFiles.append((r.id, r.url.isFileURL ? r.url : VolumeStore.shared.cacheURL(for: r)))
            }
        }
        if !cachedFiles.isEmpty {
            let files = cachedFiles
            let peeked = await Task.detached(priority: .userInitiated) { () -> [String: [JSONValue]] in
                var out: [String: [JSONValue]] = [:]
                for f in files {
                    guard let meta = try? ODIMReader.readMetadata(url: f.url) else { continue }
                    out[f.id] = Self.highNyquistLowSweeps(meta.volume, quantities: meta.quantitiesBySweep)
                        .map { Self.highNyquistJSON(meta.volume.sweeps[$0], index: $0) }
                }
                return out
            }.value
            highNI.merge(peeked) { a, _ in a }
        }
        let rows: [JSONValue] = shown.map { r in
            var o: [String: JSONValue] = ["time": Self.iso(r.nominalTime), "complete": .bool(r.isComplete)]
            if !r.label.isEmpty { o["label"] = .string(r.label) }
            if let bytes = r.byteCount { o["megabytes"] = .rounded(Double(bytes) / 1_048_576, 1) }
            if r.isMultiPart { o["parts"] = .int(r.parts.count) }
            if let sweeps = highNI[r.id] {
                o["high_nyquist_low_sweep"] = .bool(!sweeps.isEmpty)
                if !sweeps.isEmpty { o["high_nyquist_low_sweeps"] = .array(sweeps) }
            } else {
                o["high_nyquist_low_sweep"] = "unknown (not cached)"
            }
            return .object(o)
        }
        let withHighNI = shown.filter { highNI[$0.id]?.isEmpty == false }
        let gaps = zip(references, references.dropFirst()).map { $1.nominalTime.timeIntervalSince($0.nominalTime) }
        let median = gaps.sorted()[safe: gaps.count / 2]
        let result: JSONValue = [
            "source": .string(source.id), "site": .string(site.id), "name": .string(site.name),
            "count": .int(references.count), "typical_interval_min": .rounded(median.map { $0 / 60 }, 1),
            "scan_labels": .object(labels.mapValues { .int($0) }),
            "volumes": .array(rows), "truncated": .bool(references.count > shown.count),
            "high_nyquist_low_sweep_volumes": .array(withHighNI.map { Self.iso($0.nominalTime) }),
            "high_nyquist_checked": .int(highNI.count),
            "attribution": .string(SourceAttribution.text(sourceID: source.id, siteID: site.id) ?? source.attribution),
        ]
        var summary = references.isEmpty ? "No volumes of \(site.id) in that range."
            : "\(references.count) volumes of \(site.id) (\(site.name)) from \(ISOTime.string(references[0].nominalTime)) to "
                + "\(ISOTime.string(references[references.count - 1].nominalTime))."
        if !highNI.isEmpty {
            summary += " High-Nyquist low sweep in \(withHighNI.count) of \(highNI.count) checked (cached or loaded)"
                + (withHighNI.isEmpty ? "." : ": " + withHighNI.prefix(10).map { ISOTime.string($0.nominalTime) }.joined(separator: ", ")
                    + (withHighNI.count > 10 ? " …" : "") + ".")
        }
        return .data(summary, result)
    }
}
