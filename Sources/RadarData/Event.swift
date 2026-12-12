import Foundation
import RadarModel

// "Open an event": a place (or radar) and a UTC time range → the volumes of the right radar. The request is a
// plain value with serialisable parameters, so the command line (`--open-event source,site,start,end`), the
// browser's event entry and (later) the MCP server all go through the same `EventPlanner`.

/// What to open: a place or radar and a UTC time range.
public struct EventRequest: Sendable, Hashable, Codable {
    /// Source id ("fmi", "dmi", "smhi", "dwd", "meteogate", "nexrad", or a custom source's), or nil / "any" for the nearest
    /// radar of any source.
    public var source: String?
    /// A radar id ("fiuta"), a radar name ("Utajärvi"), a place name ("Oulu") or "lat lon" in degrees.
    public var place: String
    public var start: Date
    public var end: Date
    /// Source options: DWD "basic" | "specialist" | "complete", "volume" | "precip", "simple"; DMI "fullrange" |
    /// "doppler".
    public var options: [String]

    public init(source: String?, place: String, start: Date, end: Date, options: [String] = []) {
        self.source = source
        self.place = place
        self.start = start
        self.end = end
        self.options = options
    }

    /// Parses `source,site,start,end` (the `--open-event` form). The source may carry options after a colon
    /// (`dwd:basic+precip`) and may be empty or "any". Times: `2021-06-21T11:30Z`, `2021-06-21 11:30`,
    /// `202106211130`, `now`, `now-90m`; the end may be a time of day (`11:50`, the start's day or the next).
    public static func parse(_ text: String, now: Date = Date()) throws -> EventRequest {
        let fields = text.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count == 4 else {
            throw EventError.malformed("expected source,site,start,end (got \(fields.count) field\(fields.count == 1 ? "" : "s"))")
        }
        let sourceField = fields[0].lowercased()
        let parts = sourceField.split(separator: ":", maxSplits: 1).map(String.init)
        let source = parts.first.flatMap { $0.isEmpty || $0 == "any" ? nil : $0 }
        let options = parts.count > 1 ? parts[1].split(whereSeparator: { "+;/".contains($0) }).map(String.init) : []
        guard !fields[1].isEmpty else { throw EventError.malformed("no site or place given") }
        guard let start = EventTime.parse(fields[2], relativeTo: nil, now: now) else { throw EventError.badTime(fields[2]) }
        guard let end = EventTime.parse(fields[3], relativeTo: start, now: now, isEnd: true) else {
            throw EventError.badTime(fields[3])
        }
        return EventRequest(source: source, place: fields[1], start: start, end: end, options: options)
    }

    /// The `--open-event` form of this request.
    public var commandLineForm: String {
        let source = (source ?? "any") + (options.isEmpty ? "" : ":" + options.joined(separator: "+"))
        return [source, place, UTC.iso8601(start), UTC.iso8601(end)].joined(separator: ",")
    }
}

public enum EventError: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    case malformed(String)
    case badTime(String)
    case emptyRange
    case unknownSource(String)
    case unknownPlace(String, suggestions: [String])
    case noRadarNearby(String, kilometres: Int)
    /// Several comparable places have the name (each with its nearest radar): name the region or country.
    case ambiguousPlace(String, candidates: [String])
    case outsideRetention(String)
    case noVolumes(String)

    /// The message, so `"\(error)"` on the command line reads as a sentence.
    public var description: String { errorDescription ?? "event error" }

    public var errorDescription: String? {
        switch self {
        case .malformed(let what): "Event: \(what)"
        case .badTime(let text):
            "Event: cannot read the time \"\(text)\" (use 2021-06-21T11:30Z, 202106211130, 11:50 or now-1h; UTC)"
        case .emptyRange: "Event: the end is before the start"
        case .unknownSource(let id):
            "Event: unknown source \"\(id)\" (" + RadarSources.all.map(\.id).joined(separator: ", ") + " or any)"
        case let .unknownPlace(place, suggestions):
            "Event: no radar or place called \"\(place)\""
                + (suggestions.isEmpty ? "" : " (did you mean \(suggestions.joined(separator: ", "))?)")
        case let .noRadarNearby(place, km): "Event: no radar of this source within \(km) km of \(place)"
        case let .ambiguousPlace(place, candidates):
            "Event: \"\(place)\" could be \(candidates.joined(separator: "; ")) — add the region or country "
                + "(\"\(place), <region or country>\") or give \"lat lon\""
        case .outsideRetention(let reason): "Event: \(reason)"
        case .noVolumes(let what): "Event: no volumes \(what)"
        }
    }
}

/// UTC time parsing for events.
public enum EventTime {
    /// Parses one time. `base` (the start) lets an end be a bare time of day; `isEnd` makes a bare date the
    /// end of that day.
    public static func parse(_ raw: String, relativeTo base: Date?, now: Date, isEnd: Bool = false) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        if lower == "now" { return now }
        if lower.hasPrefix("now-"), let seconds = duration(String(lower.dropFirst(4))) { return now.addingTimeInterval(-seconds) }
        let digits = text.filter(\.isNumber)
        if text.count == 12, digits.count == 12 { return UTC.date(compact: text) }
        if text.count == 13, text.dropFirst(8).first == "T" || text.dropFirst(8).first == "t",
           digits.count == 12 { return UTC.date(compact: digits) }
        if let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{1,2}):(\d{2})(?::(\d{2}))?)?\s*(Z|z|UTC|[+-]\d{2}:?\d{2})?/) {
            guard let y = Int(match.1), let mo = Int(match.2), let d = Int(match.3) else { return nil }
            let h = match.4.flatMap { Int($0) }, mi = match.5.flatMap { Int($0) }, s = match.6.flatMap { Int($0) } ?? 0
            guard var date = components(y, mo, d, h ?? 0, mi ?? 0, s) else { return nil }
            if h == nil, isEnd { date = date.addingTimeInterval(86_400) }
            return date.addingTimeInterval(-offset(match.7.map(String.init)))
        }
        if let match = text.wholeMatch(of: /(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(Z|z|UTC)?/), let base {
            guard let h = Int(match.1), let mi = Int(match.2), h < 24, mi < 60 else { return nil }
            let s = match.3.flatMap { Int($0) } ?? 0
            let day = UTC.startOfDay(base)
            var date = day.addingTimeInterval(TimeInterval(h * 3600 + mi * 60 + s))
            if date < base { date = date.addingTimeInterval(86_400) }
            return date
        }
        return nil
    }

    /// "90m", "2h", "1d", "45s" → seconds.
    static func duration(_ text: String) -> TimeInterval? {
        guard let unit = text.last, let value = Double(text.dropLast()), value >= 0 else { return nil }
        switch unit {
        case "s": return value
        case "m": return value * 60
        case "h": return value * 3600
        case "d": return value * 86_400
        default: return nil
        }
    }

    private static func components(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date? {
        guard (1...12).contains(mo), (1...31).contains(d), (0..<24).contains(h), (0..<60).contains(mi), (0..<61).contains(s),
              let date = UTC.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)),
              UTC.calendar.component(.day, from: date) == d else { return nil }
        return date
    }

    /// "+02:00" → 7200 (Z or nil → 0).
    private static func offset(_ text: String?) -> TimeInterval {
        guard let text, let sign = text.first, sign == "+" || sign == "-" else { return 0 }
        let digits = text.filter(\.isNumber)
        guard digits.count == 4, let h = Int(digits.prefix(2)), let m = Int(digits.suffix(2)) else { return 0 }
        return (sign == "-" ? -1 : 1) * TimeInterval(h * 3600 + m * 60)
    }
}

/// A resolved event: which source and radar, the time range, and how the place was matched.
public struct EventPlan: Sendable {
    public var request: EventRequest
    public var source: any RadarSource
    public var site: RadarSite
    public var interval: DateInterval
    /// "fiuta (Utajärvi)" or "fiuta (Utajärvi), 53 km from Oulu".
    public var resolution: String
    /// The place or point asked for (nil when a radar was named): the centre for "radars within N km".
    public var point: (latitude: Double, longitude: Double)?
    /// The range against the source's retention (`.partly` explains what is left out).
    public var retention: RetentionCheck
    /// Only volumes with these labels are listed (nil: all), e.g. "fullRange" for DMI with the "fullrange" option.
    public var labels: Set<String>?
}

/// The volumes of an event, possibly thinned to stay within the viewer's memory.
public struct EventListing: Sendable {
    public var references: [VolumeReference]
    /// Volumes in the range before thinning.
    public var total: Int
    /// Every `stride`-th volume was kept (1: all).
    public var stride: Int
    /// What was left out and why, for the UI.
    public var notes: [String]
}

/// Resolves `EventRequest`s and lists their volumes.
public enum EventPlanner {
    /// The viewer keeps at most this many volumes resident.
    public static let maximumVolumes = 36
    /// A place farther than this from every radar of the source is "not covered".
    public static let maximumDistance = 250_000.0

    /// The places of the bundled basemap, its fine tier included (worldwide: Natural Earth; GeoNames towns in North
    /// America, near the other NEXRAD radars and in Europe; the National Land Survey's names in Finland), loaded
    /// once. Look names up with `matchPlace`, never by bare name and rank: many names are shared (York, Perth,
    /// Valencia, Toledo).
    public static let basemapPlaces: [BasemapPlace] = Basemap.bundledPlaces

    public static func plan(_ request: EventRequest, now: Date = Date(),
                            sources: [any RadarSource] = RadarSources.all,
                            places: [BasemapPlace]? = nil) async throws -> EventPlan {
        guard request.end >= request.start else { throw EventError.emptyRange }
        let candidates = try candidateSources(request, sources: sources)
        let (source, site, resolution, point) = try await resolve(request.place, among: candidates, places: places ?? basemapPlaces)
        let interval = DateInterval(start: request.start, end: request.end)
        let retention = SourceCatalog.retention(source.id)?.check(interval, now: now, sourceName: SourceCatalog.shortName(source.id))
            ?? .available
        if case .unavailable(let reason) = retention { throw EventError.outsideRetention(reason) }
        var labels: Set<String>?
        let options = Set(request.options.map { $0.lowercased() })
        if source.id == "dmi" {
            if options.contains("fullrange") { labels = ["fullRange"] }
            if options.contains("doppler") { labels = ["doppler"] }
        }
        return EventPlan(request: request, source: source, site: site, interval: interval, resolution: resolution,
                         point: point, retention: retention, labels: labels)
    }

    /// The volumes in the plan's range, ascending; thinned evenly (keeping the newest) to `maximum`.
    public static func references(for plan: EventPlan, maximum: Int = maximumVolumes) async throws -> EventListing {
        var references = try await plan.source.volumes(site: plan.site, in: plan.interval)
        if let labels = plan.labels { references = references.filter { labels.contains($0.label) } }
        var notes: [String] = []
        if let partly = plan.retention.message { notes.append(partly) }
        guard !references.isEmpty else {
            throw EventError.noVolumes("from \(plan.site.id) between \(UTC.iso8601(plan.interval.start)) and "
                                       + "\(UTC.iso8601(plan.interval.end))" + (plan.retention.message.map { " (\($0))" } ?? ""))
        }
        let total = references.count
        let limit = max(1, maximum)
        let stride = (total + limit - 1) / limit
        if stride > 1 {
            // Keep the newest and every stride-th before it.
            references = references.enumerated().filter { (total - 1 - $0.offset) % stride == 0 }.map(\.element)
            notes.append("\(total) volumes in the range; loading every \(stride == 2 ? "2nd" : stride == 3 ? "3rd" : "\(stride)th") "
                         + "(\(references.count))")
        }
        let incomplete = references.filter { !$0.isComplete }.count
        if incomplete > 0 { notes.append("\(incomplete) volume\(incomplete == 1 ? " is" : "s are") still being published") }
        return EventListing(references: references, total: total, stride: stride, notes: notes)
    }

    // MARK: Source and place

    static func candidateSources(_ request: EventRequest, sources: [any RadarSource]) throws -> [any RadarSource] {
        let options = Set(request.options.map { $0.lowercased() })
        func configured(_ source: any RadarSource) -> any RadarSource {
            guard source is DWDSource else { return source }
            return DWDSource(configuration: dwdConfiguration(options: options))
        }
        guard let id = request.source else {
            return SourceCatalog.implicitOrder.compactMap { id in sources.first { $0.id == id } }.map(configured)
        }
        guard let source = sources.first(where: { $0.id == id }) else { throw EventError.unknownSource(id) }
        return [configured(source)]
    }

    /// DWD configuration from event options: one product (default the volume scan), the moment set, the filter.
    public static func dwdConfiguration(options: Set<String>) -> DWDSource.Configuration {
        let product: DWDSource.Product = options.contains("precip") || options.contains("pcp") ? .precip : .volume
        let moments: [DWDSource.Moment] = options.contains("basic") ? DWDSource.Configuration.basic
            : options.contains("complete") ? DWDSource.Configuration.complete : DWDSource.Configuration.specialist
        return DWDSource.Configuration(products: [product], filter: options.contains("simple") ? .simple : .polarimetric,
                                       moments: moments)
    }

    /// Radar id, radar name, "lat lon", or place name → the source and radar (nearest one for a place).
    static func resolve(_ place: String, among sources: [any RadarSource],
                        places: [BasemapPlace]) async throws
        -> (any RadarSource, RadarSite, String, (latitude: Double, longitude: Double)?) {
        let query = SiteSearch.fold(place)
        var catalogue: [(source: any RadarSource, sites: [RadarSite])] = []
        for source in sources {
            guard let sites = try? await source.sites(), !sites.isEmpty else { continue }
            catalogue.append((source, sites))
        }
        func label(_ site: RadarSite) -> String { "\(site.id) (\(site.name))" }
        // 1. Radar id, 2. radar name (whole, then prefix).
        for (source, sites) in catalogue {
            if let site = sites.first(where: { $0.id == query }) { return (source, site, label(site), nil) }
        }
        for (source, sites) in catalogue {
            if let site = sites.first(where: { SiteSearch.fold($0.name) == query }) { return (source, site, label(site), nil) }
        }
        // A named custom source without a site table: its radar as written (its listings decide whether it exists).
        if sources.count == 1, let custom = sources.first as? CustomRadarSource, let site = custom.assumedSite(place) {
            return (custom, site, label(site), nil)
        }
        // 3. Coordinates, 4. a named place: the nearest radar.
        let radars = catalogue.flatMap { entry in entry.sites.map { (sourceID: entry.source.id, site: $0) } }
        func source(_ id: String?) -> (any RadarSource)? { catalogue.first { $0.source.id == id }?.source }
        if let point = coordinates(place) {
            let name = String(format: "%.3f, %.3f", point.latitude, point.longitude)
            guard let near = nearestRadar(latitude: point.latitude, longitude: point.longitude, radars: radars),
                  near.distance <= maximumDistance, let source = source(near.sourceID) else {
                throw EventError.noRadarNearby(name, kilometres: Int(maximumDistance / 1000))
            }
            return (source, near.site, "\(label(near.site)), \(Int((near.distance / 1000).rounded())) km from \(name)", point)
        }
        switch matchPlace(place, places: places, radars: radars, sourceChosen: catalogue.count == 1 && sources.count == 1) {
        case let .place(hit, others):
            guard let site = hit.site, let source = source(hit.sourceID) else { break }
            let name = others.isEmpty ? hit.place.name : hit.title
            var text = "\(label(site)), \(Int((hit.distance / 1000).rounded())) km from \(name)"
            if !others.isEmpty {
                text += " (also " + others.prefix(3).map { $0.title + ($0.covered ? "" : ": no radar") }.joined(separator: "; ") + ")"
            }
            return (source, site, text, (Double(hit.place.latitude), Double(hit.place.longitude)))
        case .ambiguous(let candidates):
            throw EventError.ambiguousPlace(place, candidates: candidates.prefix(5).map(\.summary))
        case .uncovered(let candidates):
            let what = candidates.count == 1 ? candidates[0].place.name
                : "any place called \"\(place)\" (" + candidates.prefix(4).map(\.summary).joined(separator: "; ") + ")"
            throw EventError.noRadarNearby(what, kilometres: Int(maximumDistance / 1000))
        case .none:
            break
        }
        for (source, sites) in catalogue {
            if let site = sites.first(where: { SiteSearch.fold($0.name).hasPrefix(query) && query.count >= 3 }) {
                return (source, site, label(site), nil)
            }
        }
        let suggestions = catalogue.flatMap(\.sites).filter { SiteSearch.matches(String(query.prefix(3)), $0) }
            .prefix(5).map { "\($0.name) (\($0.id))" }
        throw EventError.unknownPlace(place, suggestions: Array(suggestions))
    }
}

// MARK: - Places
// MARK: MCP (M7): place names judged by radar coverage; shared by the planner, `MultiRadarEvent` and the MCP tools.

/// A place a name may mean, with its nearest radar among the radars asked about.
public struct PlaceCandidate: Sendable {
    public var place: BasemapPlace
    /// The nearest radar and its source (nil without radars).
    public var sourceID: String?
    public var site: RadarSite?
    /// Metres to `site` (infinity without one).
    public var distance: Double

    public init(place: BasemapPlace, sourceID: String?, site: RadarSite?, distance: Double) {
        self.place = place
        self.sourceID = sourceID
        self.site = site
        self.distance = distance
    }

    /// Within `EventPlanner.maximumDistance` of the radar.
    public var covered: Bool { distance <= EventPlanner.maximumDistance }

    /// "York, Pennsylvania, United States" (name, region, country; what is known).
    public var title: String {
        var parts = [place.name]
        for part in [place.region, place.country.isEmpty ? place.countryCode : place.country]
        where !part.isEmpty && !parts.contains(part) { parts.append(part) }
        return parts.joined(separator: ", ")
    }

    /// "York, Pennsylvania, United States (39.96, -76.73): radar kccx 124 km" or "…: no radar within 250 km
    /// (nearest iedub 347 km)".
    public var summary: String {
        let at = String(format: " (%.2f, %.2f)", place.latitude, place.longitude)
        guard let site else { return title + at + ": no radar" }
        let km = Int((distance / 1000).rounded())
        return title + at + (covered ? ": radar \(site.id) \(km) km"
                                     : ": no radar within \(Int(EventPlanner.maximumDistance / 1000)) km (nearest \(site.id) \(km) km)")
    }
}

/// What a place name means, given the radars that could show it.
public enum PlaceMatch: Sendable {
    /// One place, within reach of a radar. `others`: its namesakes (out of reach, or much smaller), best first.
    case place(PlaceCandidate, others: [PlaceCandidate])
    /// Several comparable places, or a small one within reach and a much larger one out of reach: ask which.
    case ambiguous([PlaceCandidate])
    /// Places of that name, none within reach of a radar.
    case uncovered([PlaceCandidate])
    /// No place of that name.
    case none
}

extension EventPlanner {
    /// At most this many candidates are reported.
    public static let maximumCandidates = 8

    /// "lat lon" (also "lat;lon", "lat/lon"), or nil.
    public static func coordinates(_ text: String) -> (latitude: Double, longitude: Double)? {
        let numbers = text.split(whereSeparator: { " ;/,".contains($0) }).compactMap { Double($0) }
        guard numbers.count == 2, abs(numbers[0]) <= 90, abs(numbers[1]) <= 180 else { return nil }
        return (numbers[0], numbers[1])
    }

    /// The nearest radar to a point. `radars` in source preference order: a radar listed by two sources (a
    /// national one and MeteoGate) goes to the first.
    public static func nearestRadar(latitude: Double, longitude: Double, radars: [(sourceID: String, site: RadarSite)])
        -> (sourceID: String, site: RadarSite, distance: Double)? {
        var best: (sourceID: String, site: RadarSite, distance: Double)?
        for (sourceID, site) in radars {
            let d = SiteSearch.distance(latitude: latitude, longitude: longitude, toLatitude: site.latitude, longitude: site.longitude)
            if d < (best?.distance ?? .infinity) - 1000 { best = (sourceID, site, d) }
        }
        return best
    }

    /// The place `query` names (`Basemap.places(matching:)`: "York", "Moore, OK", "Joplin Missouri", "Perth, UK"),
    /// judged by the radars that could show it: those of the chosen source (`sourceChosen`), or of every source.
    ///
    /// The best place within `maximumDistance` of a radar wins, with its namesakes reported, unless the name could
    /// as well mean another place worth asking about:
    /// - another place within reach of a radar and of comparable size (rank within 1, or population within 4×):
    ///   "Toledo" with every source (Ohio and Castilla-La Mancha both have radars), "Springfield";
    /// - with no source chosen, a place out of reach that is much larger (population over 3×, or rank 2 better
    ///   when a population is unknown): "Perth" (only small namesakes in New York and Ontario have radars),
    ///   "Valencia" for a time no Spanish radar holds. A chosen source settles that ("Toledo" with MeteoGate is
    ///   Spain's).
    /// So "Valencia" with a Spanish radar is Spain's, though Venezuela's is larger; "York" with every source is
    /// Pennsylvania's (England's has no radar in reach, which the namesakes say); "York" with FMI is out of reach.
    /// Without any place in reach the candidates come back to explain why.
    ///
    /// Candidates come in reach first, then by `standing`: size discounted by the distance to the radars asked about,
    /// so the namesakes in the region of the chosen source come before larger ones an ocean away ("York" with FMI:
    /// England's, then Pennsylvania's; "Narva" with FMI: Estonia's city, then the village in Vesilahti).
    public static func matchPlace(_ query: String, places: [BasemapPlace], radars: [(sourceID: String, site: RadarSite)],
                                  sourceChosen: Bool = false) -> PlaceMatch {
        func candidate(_ place: BasemapPlace) -> PlaceCandidate {
            let near = nearestRadar(latitude: Double(place.latitude), longitude: Double(place.longitude), radars: radars)
            return PlaceCandidate(place: place, sourceID: near?.sourceID, site: near?.site, distance: near?.distance ?? .infinity)
        }
        let ranked = Basemap.places(matching: query, in: places, preferring: { candidate($0).covered })
        guard !ranked.isEmpty else { return .none }
        // One candidate per place (the same town may be listed twice within a few kilometres).
        var candidates: [PlaceCandidate] = []
        for place in ranked {
            let duplicate = candidates.contains { c in
                c.place.name == place.name && SiteSearch.distance(latitude: Double(c.place.latitude), longitude: Double(c.place.longitude),
                                                                  toLatitude: Double(place.latitude), longitude: Double(place.longitude)) < 10_000
            }
            if !duplicate { candidates.append(candidate(place)) }
        }
        // In reach first, then by standing; the lookup's order (rank, population) breaks ties.
        candidates = candidates.enumerated().sorted { a, b in
            (a.element.covered ? 0 : 1, -standing(a.element), a.offset) < (b.element.covered ? 0 : 1, -standing(b.element), b.offset)
        }.map(\.element)
        guard let top = candidates.first(where: \.covered) else { return .uncovered(Array(candidates.prefix(maximumCandidates))) }
        func same(_ a: PlaceCandidate, _ b: PlaceCandidate) -> Bool {
            a.place.latitude == b.place.latitude && a.place.longitude == b.place.longitude
        }
        let rest = candidates.filter { !same($0, top) }
        let rivals = rest.filter { other in
            other.covered ? comparable(other.place, top.place) : !sourceChosen && larger(other.place, than: top.place)
        }
        guard rivals.isEmpty else {
            let others = rest.filter { c in !rivals.contains { same($0, c) } }
            let listed = ([top] + rivals).sorted { significance($0.place) > significance($1.place) } + others
            return .ambiguous(Array(listed.prefix(maximumCandidates)))
        }
        return .place(top, others: Array(rest.prefix(maximumCandidates - 1)))
    }

    /// Rank within 1, or population within 4× (both known).
    static func comparable(_ a: BasemapPlace, _ b: BasemapPlace) -> Bool {
        if abs(a.rank - b.rank) <= 1 { return true }
        return a.population > 0 && b.population > 0 && 4 * min(a.population, b.population) >= max(a.population, b.population)
    }

    /// `a` has over 3× the population of `b` (both known), else a rank 2 or more better.
    static func larger(_ a: BasemapPlace, than b: BasemapPlace) -> Bool {
        if a.population > 0, b.population > 0 { return a.population > 3 * b.population }
        return a.rank + 2 <= b.rank
    }

    /// For ordering candidates: population, else rank.
    static func significance(_ p: BasemapPlace) -> Double {
        p.population > 0 ? Double(p.population) : pow(10, Double(10 - p.rank))
    }

    /// For ordering namesakes: the decimal logarithm of `significance`, less one per 1000 km from the nearest radar
    /// asked about (10× the population makes up for 1000 km). Places within reach differ by at most 0.25 for
    /// distance; out of reach, the source's region wins over size.
    static func standing(_ c: PlaceCandidate) -> Double {
        log10(max(1, significance(c.place))) - min(c.distance, 20_000_000) / 1_000_000
    }
}
