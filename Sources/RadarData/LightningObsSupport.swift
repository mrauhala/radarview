import Foundation
import RadarCore

// Shared by the lightning and surface-observation sources: geographic boxes and areas, the coverage verdict,
// the FMI open-data HTTP helper (pacing, retries, readable errors) and the tiled, time-chunked disk cache.

// MARK: - Boxes and areas

/// A latitude/longitude box in degrees (WGS84). `south ≤ north` and `west ≤ east`; a box across the
/// antimeridian is not supported.
public struct LatLonBox: Sendable, Hashable, Codable, CustomStringConvertible {
    public var south: Double
    public var west: Double
    public var north: Double
    public var east: Double

    /// The corners in any order are sorted into `south ≤ north`, `west ≤ east`.
    public init(south: Double, west: Double, north: Double, east: Double) {
        self.south = min(south, north)
        self.north = max(south, north)
        self.west = min(west, east)
        self.east = max(west, east)
    }

    /// The smallest box that contains the circle of `radiusKm` around `centre` (spherical earth).
    public init(centre: LatLon, radiusKm: Double) {
        let angle = max(0, radiusKm) * 1000 / LatLon.earthRadius     // radians
        let dLat = angle * 180 / .pi
        let latRad = centre.latitude * .pi / 180
        let s = sin(angle) / max(cos(latRad), 1e-9)
        let dLon = s >= 1 ? 180 : asin(s) * 180 / .pi
        self.init(south: max(-90, centre.latitude - dLat), west: max(-180, centre.longitude - dLon),
                  north: min(90, centre.latitude + dLat), east: min(180, centre.longitude + dLon))
    }

    public var centre: LatLon { LatLon(latitude: (south + north) / 2, longitude: (west + east) / 2) }

    /// True when the corners are finite and within ±90° / ±180°.
    public var isValid: Bool {
        [south, west, north, east].allSatisfy(\.isFinite) && south >= -90 && north <= 90 && west >= -180 && east <= 180
    }

    /// Edges are inclusive.
    public func contains(latitude: Double, longitude: Double) -> Bool {
        latitude >= south && latitude <= north && longitude >= west && longitude <= east
    }

    public func contains(_ point: LatLon) -> Bool { contains(latitude: point.latitude, longitude: point.longitude) }

    public func contains(_ other: LatLonBox) -> Bool {
        other.south >= south && other.north <= north && other.west >= west && other.east <= east
    }

    public func intersects(_ other: LatLonBox) -> Bool {
        south <= other.north && other.south <= north && west <= other.east && other.west <= east
    }

    /// The overlap of two boxes, or nil when they do not touch.
    public func intersection(_ other: LatLonBox) -> LatLonBox? {
        guard intersects(other) else { return nil }
        return LatLonBox(south: max(south, other.south), west: max(west, other.west),
                         north: min(north, other.north), east: min(east, other.east))
    }

    public var description: String {
        String(format: "%.3f–%.3f N, %.3f–%.3f E", south, north, west, east)
    }
}

/// An area on the ground: a box, a circle (centre + radius in km, great-circle distance) or a polygon (vertices
/// in order, open or closed ring, tested in plain longitude/latitude, so keep polygons small and away from the
/// poles and the antimeridian; fine for storm-cell outlines).
public enum LatLonArea: Sendable, Hashable, Codable {
    case box(LatLonBox)
    case circle(centre: LatLon, radiusKm: Double)
    case polygon([LatLon])

    /// The smallest box containing the area.
    public var boundingBox: LatLonBox {
        switch self {
        case .box(let box):
            return box
        case let .circle(centre, radiusKm):
            return LatLonBox(centre: centre, radiusKm: radiusKm)
        case .polygon(let vertices):
            guard let first = vertices.first else { return LatLonBox(south: 0, west: 0, north: 0, east: 0) }
            var box = LatLonBox(south: first.latitude, west: first.longitude, north: first.latitude, east: first.longitude)
            for v in vertices.dropFirst() {
                box.south = min(box.south, v.latitude); box.north = max(box.north, v.latitude)
                box.west = min(box.west, v.longitude); box.east = max(box.east, v.longitude)
            }
            return box
        }
    }

    public func contains(latitude: Double, longitude: Double) -> Bool {
        switch self {
        case .box(let box):
            return box.contains(latitude: latitude, longitude: longitude)
        case let .circle(centre, radiusKm):
            return GeoDistance.kilometres(centre.latitude, centre.longitude, latitude, longitude) <= radiusKm
        case .polygon(let vertices):
            return GeoDistance.polygon(vertices, contains: latitude, longitude)
        }
    }

    public func contains(_ point: LatLon) -> Bool { contains(latitude: point.latitude, longitude: point.longitude) }

    /// True when the area's numbers are usable (finite, in range, a positive radius, ≥ 3 polygon vertices).
    public var isValid: Bool {
        switch self {
        case .box(let box): return box.isValid
        case let .circle(centre, radiusKm):
            return LatLonBox(south: centre.latitude, west: centre.longitude, north: centre.latitude,
                             east: centre.longitude).isValid && radiusKm.isFinite && radiusKm > 0
        case .polygon(let vertices):
            return vertices.count >= 3 && vertices.allSatisfy {
                LatLonBox(south: $0.latitude, west: $0.longitude, north: $0.latitude, east: $0.longitude).isValid
            }
        }
    }
}

enum GeoDistance {
    /// Haversine great-circle distance in km on the sphere of `LatLon.earthRadius`.
    @inline(__always)
    static func kilometres(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = p2 - p1, dl = (lon2 - lon1) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * LatLon.earthRadius / 1000 * asin(min(1, h.squareRoot()))
    }

    /// Even-odd ray casting in longitude/latitude.
    static func polygon(_ vertices: [LatLon], contains lat: Double, _ lon: Double) -> Bool {
        guard vertices.count >= 3 else { return false }
        var inside = false
        var j = vertices.count - 1
        for i in vertices.indices {
            let a = vertices[i], b = vertices[j]
            if (a.latitude > lat) != (b.latitude > lat) {
                let x = a.longitude + (lat - a.latitude) / (b.latitude - a.latitude) * (b.longitude - a.longitude)
                if lon < x { inside.toggle() }
            }
            j = i
        }
        return inside
    }
}

// MARK: - Coverage

/// Whether a provider observes an area: honest "no coverage" instead of an empty result that reads as "nothing
/// happened".
public enum ObservationCoverage: Sendable, Hashable, Codable {
    /// The area lies inside the provider's core network.
    case covered
    /// Part of the area lies outside the core network: results there are incomplete (reason says how).
    case partial(String)
    /// The provider has no data for the area at all; results are empty because of that, not because nothing
    /// happened.
    case none(String)

    /// False only for `.none`.
    public var hasData: Bool { if case .none = self { false } else { true } }

    /// The caveat to show with a result, nil when fully covered.
    public var note: String? {
        switch self {
        case .covered: nil
        case .partial(let text), .none(let text): text
        }
    }

    /// The verdict for `box` given the region a provider serves at all and its well-covered core.
    static func assess(_ box: LatLonBox, served: LatLonBox, core: LatLonBox, provider: String,
                       coreName: String) -> ObservationCoverage {
        guard box.intersects(served) else {
            return .none("\(provider) has no data for \(box): it covers only \(served) (best over \(coreName))")
        }
        if core.contains(box) { return .covered }
        if !served.contains(box) {
            return .partial("Part of the area is outside \(provider)'s domain (\(served)); nothing is reported there, "
                            + "and coverage is best over \(coreName)")
        }
        return .partial("Part of the area is outside \(provider)'s core network (\(coreName)); detection there is less complete")
    }
}

/// Errors from the lightning and surface-observation layers that are not HTTP or parse failures
/// (those are `RadarDataError`).
public enum ObservationDataError: Error, LocalizedError, Sendable, Equatable {
    /// The request cannot be served as given; the text says what to change.
    case invalidRequest(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let text): text
        }
    }
}

// MARK: - FMI open data HTTP

/// GET requests to opendata.fmi.fi (WFS and EDR): anonymous, generic User-Agent, paced under FMI's published
/// limits, with retries on overload and the service's own error text in thrown errors.
///
/// FMI's limits (open-data manual, "FMI WFS services", checked 2026-12-09): 20 000 download requests per day and
/// 600 requests per 5 minutes for download and view services combined. The pacer keeps this process at
/// ≤ 100 requests per minute.
enum FMIOpenData {
    static let wfsBase = "https://opendata.fmi.fi/wfs"
    static let edrBase = "https://opendata.fmi.fi/edr"
    static let pacer = RequestPacer(limit: 100, per: 60)

    struct Response: Sendable {
        var data: Data
        var status: Int
    }

    /// GET returning the body and status for 2xx. 429/502/503/504 are retried after each of `retryDelays`;
    /// other statuses throw `RadarDataError.httpStatus` whose detail is the service's error text.
    static func get(_ url: URL, session: URLSession, accept: String,
                    retryDelays: [Duration] = [.seconds(2), .seconds(6)]) async throws -> Response {
        var attempt = 0
        while true {
            try await pacer.acquire()
            var request = URLRequest(url: url)
            request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(accept, forHTTPHeaderField: "Accept")
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            }
            guard let http = response as? HTTPURLResponse else {
                throw RadarDataError.invalidResponse(url: url, reason: "not an HTTP response")
            }
            if (200..<300).contains(http.statusCode) { return Response(data: data, status: http.statusCode) }
            if [429, 502, 503, 504].contains(http.statusCode), attempt < retryDelays.count {
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
                continue
            }
            throw RadarDataError.httpStatus(code: http.statusCode, url: url, detail: errorText(data))
        }
    }

    /// The readable part of an FMI error body: WFS `ExceptionText` lines (without the echoed URI), EDR JSON
    /// `detail`, or a short excerpt.
    static func errorText(_ body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let detail = object["detail"] as? String { return detail }
            if let title = object["title"] as? String { return title }
        }
        let text = String(decoding: body.prefix(16_384), as: UTF8.self)
        if text.contains("ExceptionText") {
            var lines: [String] = []
            var rest = text[...]
            while let open = rest.range(of: "<ExceptionText>"), let close = rest.range(of: "</ExceptionText>", range: open.upperBound..<rest.endIndex) {
                let line = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty, !line.hasPrefix("URI:") { lines.append(line) }
                rest = rest[close.upperBound...]
            }
            if !lines.isEmpty { return lines.joined(separator: " ") }
        }
        return RadarHTTP.excerpt(body)
    }
}

/// A sliding-window request limiter: at most `limit` acquisitions per `per` seconds. Waiting is cancellable.
actor RequestPacer {
    private let limit: Int
    private let window: TimeInterval
    private var stamps: [Date] = []

    init(limit: Int, per window: TimeInterval) {
        self.limit = max(1, limit)
        self.window = window
    }

    func acquire() async throws {
        while true {
            try Task.checkCancellation()
            let now = Date()
            stamps.removeAll { now.timeIntervalSince($0) >= window }
            if stamps.count < limit {
                stamps.append(now)
                return
            }
            let wait = max(0.05, window - now.timeIntervalSince(stamps[0]))
            try await Task.sleep(for: .seconds(wait))
        }
    }
}

// MARK: - Tiles and time chunks

/// One cell of the fixed cache grid: 1° of latitude × 2° of longitude (about 111 × 107 km in southern Finland).
struct TileIndex: Hashable, Sendable, Codable, Comparable {
    static let latStep = 1.0
    static let lonStep = 2.0

    var row: Int   // floor(lat / latStep)
    var column: Int   // floor(lon / lonStep)

    init(row: Int, column: Int) { self.row = row; self.column = column }

    init(latitude: Double, longitude: Double) {
        row = Int((latitude / Self.latStep).rounded(.down))
        column = Int((longitude / Self.lonStep).rounded(.down))
    }

    var box: LatLonBox {
        LatLonBox(south: Double(row) * Self.latStep, west: Double(column) * Self.lonStep,
                  north: Double(row + 1) * Self.latStep, east: Double(column + 1) * Self.lonStep)
    }

    /// File-name stem, e.g. "61_22" for the tile 61–62 N, 22–24 E.
    var name: String { "\(Int(Double(row) * Self.latStep))_\(Int(Double(column) * Self.lonStep))" }

    static func < (a: TileIndex, b: TileIndex) -> Bool { (a.row, a.column) < (b.row, b.column) }

    /// Every tile that overlaps `box` (touching an edge only does not count, except for a degenerate box).
    static func covering(_ box: LatLonBox) -> [TileIndex] {
        func range(_ low: Double, _ high: Double, _ step: Double) -> ClosedRange<Int> {
            let first = Int((low / step).rounded(.down))
            let last = max(first, Int((high / step).rounded(.up)) - 1)
            return first...last
        }
        let rows = range(box.south, box.north, latStep), columns = range(box.west, box.east, lonStep)
        return rows.flatMap { r in columns.map { TileIndex(row: r, column: $0) } }
    }

    /// The box of the smallest rectangle of tiles containing all of `tiles` (non-empty).
    static func rectangle(_ tiles: [TileIndex]) -> (box: LatLonBox, tiles: Set<TileIndex>) {
        let rows = tiles.map(\.row), columns = tiles.map(\.column)
        let r0 = rows.min() ?? 0, r1 = rows.max() ?? 0, c0 = columns.min() ?? 0, c1 = columns.max() ?? 0
        let all = Set((r0...r1).flatMap { r in (c0...c1).map { TileIndex(row: r, column: $0) } })
        let box = LatLonBox(south: Double(r0) * latStep, west: Double(c0) * lonStep,
                            north: Double(r1 + 1) * latStep, east: Double(c1 + 1) * lonStep)
        return (box, all)
    }
}

enum TimeChunks {
    /// Chunks of `length` seconds aligned to multiples of `length` since 1970 (6 h: 00, 06, 12, 18 UTC) that
    /// overlap `interval` (half-open view: a chunk starting exactly at `interval.end` is not included unless the
    /// interval is empty).
    static func covering(_ interval: DateInterval, length: TimeInterval) -> [DateInterval] {
        let start = (interval.start.timeIntervalSince1970 / length).rounded(.down) * length
        var chunks: [DateInterval] = []
        var t = start
        repeat {
            chunks.append(DateInterval(start: Date(timeIntervalSince1970: t), duration: length))
            t += length
        } while t < interval.end.timeIntervalSince1970 && chunks.count < 100_000
        return chunks
    }

    /// "2026-08-16T12" for a chunk starting 12:00 UTC (directory names).
    static func name(_ start: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: start)
        let base = String(format: "%04d-%02d-%02dT%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0)
        return (c.minute ?? 0) == 0 ? base : base + String(format: "%02d", c.minute ?? 0)
    }
}

// MARK: - Tiled, time-chunked cache

/// Caches items (lightning strokes, station series) per (grid tile, time chunk, variant), in memory and on disk.
///
/// Disk layout: `<directory>/<variant>/<chunk start, e.g. 2026-08-16T12>/<tile, e.g. 61_22>.json`. Only chunks
/// that ended at least `finalAge` ago are written to disk (the data no longer changes); newer chunks are kept in
/// memory for `liveTTL` seconds so a live view re-asks at most that often. A request fetches the smallest
/// rectangle of tiles that covers all missing tiles of a chunk in one call, then files each tile separately,
/// so looping over the same view or zooming inside it never refetches. Fetches are not shared between
/// concurrent callers; each is cancelled with its caller.
actor TileChunkCache<Item: Codable & Sendable> {
    nonisolated let directory: URL?
    nonisolated let chunkLength: TimeInterval
    nonisolated let finalAge: TimeInterval
    nonisolated let liveTTL: TimeInterval
    nonisolated let maxMemoryEntries: Int
    private let tileOf: @Sendable (Item) -> TileIndex

    private struct Entry {
        var items: [Item]
        var stored: Date
        var isFinal: Bool
    }
    private var memory: [String: Entry] = [:]
    private var order: [String] = []   // insertion order for eviction

    init(directory: URL?, chunkLength: TimeInterval = 6 * 3600, finalAge: TimeInterval = 3600, liveTTL: TimeInterval = 60,
         maxMemoryEntries: Int = 4096, tileOf: @escaping @Sendable (Item) -> TileIndex) {
        self.directory = directory
        self.chunkLength = chunkLength
        self.finalAge = finalAge
        self.liveTTL = liveTTL
        self.maxMemoryEntries = max(16, maxMemoryEntries)
        self.tileOf = tileOf
    }

    /// The default cache root `~/Library/Caches/RadarView/<name>`.
    static func defaultDirectory(_ name: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("RadarView", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    /// All items of the tiles covering `box` in the chunks covering `interval`, fetching what is missing with
    /// `fetch(rectangleBox, chunk)`. `fetch` must return only items that belong to the chunk; items whose tile
    /// lies outside the fetched rectangle are dropped. Results are grouped per chunk in time order.
    func items(box: LatLonBox, interval: DateInterval, variant: String, now: Date, concurrency: Int = 3,
               fetch: @escaping @Sendable (LatLonBox, DateInterval) async throws -> [Item]) async throws -> [[Item]] {
        let tiles = TileIndex.covering(box)
        let chunks = TimeChunks.covering(interval, length: chunkLength)
        var results = [[Item]](repeating: [], count: chunks.count)
        var missing: [(index: Int, chunk: DateInterval, tiles: [TileIndex])] = []
        for (index, chunk) in chunks.enumerated() {
            var found: [Item] = []
            var absent: [TileIndex] = []
            for tile in tiles {
                if let cached = await cached(tile: tile, chunk: chunk, variant: variant, now: now) {
                    found += cached
                } else {
                    absent.append(tile)
                }
            }
            results[index] = found
            if !absent.isEmpty { missing.append((index, chunk, absent)) }
        }
        guard !missing.isEmpty else { return results }

        let jobs = missing.map { job in
            Job(index: job.index, chunk: job.chunk, wanted: job.tiles, rectangle: TileIndex.rectangle(job.tiles))
        }
        let limit = max(1, concurrency)
        let fetched = try await withThrowingTaskGroup(of: Fetched.self, returning: [Fetched].self) { group in
            var collected: [Fetched] = []
            var next = 0, running = 0
            while true {
                while next < jobs.count, running < limit {
                    let job = jobs[next]
                    group.addTask { Fetched(job: job, items: try await fetch(job.rectangle.box, job.chunk)) }
                    next += 1
                    running += 1
                }
                guard let result = try await group.next() else { break }
                running -= 1
                collected.append(result)
            }
            return collected
        }
        for result in fetched {
            let job = result.job
            var byTile: [TileIndex: [Item]] = [:]
            for tile in job.rectangle.tiles { byTile[tile] = [] }
            for item in result.items {
                let tile = tileOf(item)
                if job.rectangle.tiles.contains(tile) { byTile[tile, default: []].append(item) }
            }
            let isFinal = job.chunk.end <= now.addingTimeInterval(-finalAge)
            for (tile, tileItems) in byTile {
                store(tileItems, tile: tile, chunk: job.chunk, variant: variant, now: now, isFinal: isFinal)
            }
            for tile in job.wanted { results[job.index] += byTile[tile] ?? [] }
        }
        return results
    }

    private struct Job: Sendable {
        var index: Int
        var chunk: DateInterval
        var wanted: [TileIndex]
        var rectangle: (box: LatLonBox, tiles: Set<TileIndex>)
    }

    private struct Fetched: Sendable {
        var job: Job
        var items: [Item]
    }

    // MARK: Memory and disk

    private func key(_ tile: TileIndex, _ chunk: DateInterval, _ variant: String) -> String {
        "\(variant)|\(TimeChunks.name(chunk.start))|\(tile.name)"
    }

    nonisolated func fileURL(tile: TileIndex, chunk: DateInterval, variant: String) -> URL? {
        directory?.appendingPathComponent(VolumeStore.pathComponent(variant), isDirectory: true)
            .appendingPathComponent(TimeChunks.name(chunk.start), isDirectory: true)
            .appendingPathComponent(tile.name + ".json", isDirectory: false)
    }

    private func cached(tile: TileIndex, chunk: DateInterval, variant: String, now: Date) async -> [Item]? {
        let k = key(tile, chunk, variant)
        if let entry = memory[k] {
            if entry.isFinal || now.timeIntervalSince(entry.stored) < liveTTL { return entry.items }
            // Expired: out of the eviction order too, or the refetched entry would be listed twice and evicted at
            // the older position.
            memory[k] = nil
            order.removeAll { $0 == k }
        }
        guard chunk.end <= now.addingTimeInterval(-finalAge), let url = fileURL(tile: tile, chunk: chunk, variant: variant),
              let items = await Self.read(url) else { return nil }
        remember(k, Entry(items: items, stored: now, isFinal: true))
        return items
    }

    private func store(_ items: [Item], tile: TileIndex, chunk: DateInterval, variant: String, now: Date, isFinal: Bool) {
        remember(key(tile, chunk, variant), Entry(items: items, stored: now, isFinal: isFinal))
        if isFinal, let url = fileURL(tile: tile, chunk: chunk, variant: variant) {
            Self.write(items, to: url)
        }
    }

    private func remember(_ key: String, _ entry: Entry) {
        if memory.updateValue(entry, forKey: key) == nil { order.append(key) }
        if order.count > maxMemoryEntries {
            let drop = order.count - maxMemoryEntries
            for old in order.prefix(drop) { memory[old] = nil }
            order.removeFirst(drop)
        }
    }

    /// Entries in memory and in the eviction order (always equal; tests).
    var memoryCounts: (entries: Int, order: Int) { (memory.count, order.count) }

    private struct File: Codable {
        var version: Int
        var items: [Item]
    }

    @concurrent
    private static func read(_ url: URL) async -> [Item]? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 else { return nil }
        return file.items
    }

    /// Best effort: a cache that cannot be written only costs a refetch.
    private static func write(_ items: [Item], to url: URL) {
        guard let data = try? JSONEncoder().encode(File(version: 1, items: items)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
