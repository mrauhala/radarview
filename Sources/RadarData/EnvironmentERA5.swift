import Foundation
import RadarCore
import Synchronization

/// ERA5 hourly reanalysis on 37 pressure levels at 0.25°, read directly from Google's public ARCO-ERA5 Zarr store
/// (docs/research/model-data.md §7.3): the primary source for past cases (1940 to about 5½ days ago).
///
/// How a request is served:
/// 1. The point (or box) is widened to whole 1° × 1° tiles (5 × 5 grid points each, edges included, so bilinear
///    interpolation inside a tile needs no neighbour) and the hours that bracket the time.
/// 2. Tiles already in the disk cache (`environment/era5/YYYY/MM/DD/HH/<lat>_<lon>.bin`, extracted float32 values
///    of 27 levels ≥ 100 hPa × T, z, q, u, v and 9 single-level fields, ~15 KB) are used as they are. Final ERA5 is
///    kept forever; ERA5T (preliminary) is refetched after 90 days.
/// 3. For the rest, the store's `.zmetadata` (shapes, chunks, compressor) drives the reader. Each chunk is one
///    variable-hour (1 × 37 × 721 × 1440 float32, ~80 MB compressed in 294 Blosc-LZ4 blocks of 512 KB). The reader
///    range-GETs the chunk's Blosc header and block-offset table (1.2 KB), then only the blocks that hold the wanted
///    (level, row, column) items, adjacent blocks merged into one request, at most `maximumParallelRequests` at a
///    time. Each block is decoded (LZ4 via Apple's Compression, byte unshuffle) and only the tile values are kept.
///
/// Costs measured 2026-12-09: one point-hour is ~150 requests and ~35 MB; a 300 km box costs about the same (a block
/// holds ~91 whole rows of the globe). A missing chunk (HTTP 404, not yet written) is "no data", not an empty
/// profile. Coverage comes from the store's `.zattrs` (`valid_time_stop_era5t`), refreshed every 6 hours.
public final class ERA5Source: EnvironmentSource {
    public static let sourceID = "era5-arco"
    public static let shared = ERA5Source()

    /// `https://storage.googleapis.com/gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3`.
    public static let defaultStoreURL: URL = {
        var c = URLComponents()
        c.scheme = "https"
        c.host = "storage.googleapis.com"
        c.path = "/gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3"
        return c.url ?? URL(fileURLWithPath: "/")
    }()

    public static var attributionText: String {
        "ERA5 (Hersbach et al. 2020), Copernicus Climate Change Service / ECMWF, CC BY 4.0, via Google ARCO-ERA5; "
            + licenceNotice
    }

    /// The wording the Copernicus licence asks of products made from ERA5 ("Contains modified Copernicus Climate
    /// Change Service information [Year]", licence to use Copernicus products §5.1.2, "or any similar notice"), with
    /// the year of publication (the licence leaves "[Year]" open; the usual reading): the year the image is made, not
    /// the data's (credits give the data's date beside it).
    public static var licenceNotice: String {
        "Contains modified Copernicus Climate Change Service information \(UTC.calendar.component(.year, from: Date()))"
    }

    /// Pressure-level and single-level variables read for each tile (ARCO names).
    static let pressureVariables = ["temperature", "geopotential", "specific_humidity", "u_component_of_wind", "v_component_of_wind"]
    static let surfaceVariables = ["surface_pressure", "geopotential_at_surface", "2m_temperature", "2m_dewpoint_temperature",
                                   "10m_u_component_of_wind", "10m_v_component_of_wind", "zero_degree_level",
                                   "convective_available_potential_energy", "convective_inhibition"]

    public struct Configuration: Sendable {
        public var storeURL: URL
        public var session: URLSession
        public var cache: EnvironmentCache
        public var maximumParallelRequests: Int
        /// Levels above this pressure (hPa) are not read.
        public var minimumPressure: Double
        /// Adjacent blocks merged into one request, at most.
        public var maximumBlocksPerRequest: Int
        /// Largest box served, degrees of latitude × longitude.
        public var maximumBoxDegrees: Double

        /// `session` nil: a dedicated session for the storage host (HTTP/2, up to 24 connections).
        public init(storeURL: URL = ERA5Source.defaultStoreURL, session: URLSession? = nil,
                    cache: EnvironmentCache = .shared, maximumParallelRequests: Int = 24, minimumPressure: Double = 100,
                    maximumBlocksPerRequest: Int = 4, maximumBoxDegrees: Double = 20) {
            self.storeURL = storeURL
            self.session = session ?? EnvironmentHTTP.storageSession
            self.cache = cache
            self.maximumParallelRequests = max(1, min(64, maximumParallelRequests))
            self.minimumPressure = minimumPressure
            self.maximumBlocksPerRequest = max(1, maximumBlocksPerRequest)
            self.maximumBoxDegrees = maximumBoxDegrees
        }
    }

    public let id = ERA5Source.sourceID
    public let name = "ERA5"
    public let attribution = ERA5Source.attributionText
    /// 0.25° ≈ 28 km; ERA5's own resolution is ~31 km (TL639).
    public let horizontalResolution = 31_000.0
    public let configuration: Configuration
    let reader: ERA5Reader

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        reader = ERA5Reader(configuration: configuration)
    }

    // MARK: Coverage

    /// The store's time span as last seen (memory, else the disk cache); nil before the first metadata read.
    public var availability: ERA5Availability? { reader.lastAvailability }

    public func coverage(at point: LatLon, time: Date, now: Date) -> EnvironmentCoverage {
        guard point.latitude.isFinite, point.longitude.isFinite, abs(point.latitude) <= 90 else {
            return .notCovered("ERA5: invalid position")
        }
        let known = availability
        let start = known?.start ?? ERA5Availability.firstHour
        let end = known?.preliminaryEnd ?? ERA5Availability.estimatedEnd(now: now)
        let estimated = known == nil ? " (estimated; the store has not been read yet)" : ""
        let span = DateInterval(start: start, end: max(start, end))
        if time > now { return .notCovered("ERA5 is a reanalysis: no data for future times", available: span) }
        if time < start { return .notCovered("ERA5 begins \(EnvironmentFormat.hour(start))", available: span) }
        // The two hours around `time` must both exist.
        let needed = Date(timeIntervalSince1970: (time.timeIntervalSince1970 / 3600).rounded(.up) * 3600)
        if needed > end {
            let days = Int((now.timeIntervalSince(end) / 86_400).rounded(.up))
            let lag = days >= 1 ? "the last \(days) day\(days == 1 ? "" : "s")" : "the last hours"
            return .notCovered("ERA5 not yet available for \(lag) (ERA5T ends \(EnvironmentFormat.hour(end))\(estimated))", available: span)
        }
        var reason = "ERA5 reanalysis, 0.25°, hourly"
        if let final = known?.finalEnd, time > final {
            reason += " (ERA5T: preliminary, replaced by final ERA5 after about 2–3 months)"
        }
        return .covered(rank: 80, reason + estimated, available: span)
    }

    /// Reads the store's metadata now (layout check: every array the reader needs, the axes, the time span) and
    /// returns the time span. Coverage answers use it afterwards.
    @discardableResult
    public func refreshAvailability() async throws -> ERA5Availability {
        try await reader.grid(now: Date(), force: true).availability
    }

    // MARK: Profile and box

    public func profile(at point: LatLon, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericProfile {
        try await profileAndReport(at: point, time: time, progress: progress).profile
    }

    /// The profile and what fetching it cost.
    func profileAndReport(at point: LatLon, time: Date, progress: EnvironmentProgressHandler?) async throws
        -> (profile: AtmosphericProfile, report: EnvironmentFetchReport) {
        try checkCovered(point, time)
        let tile = ERA5TileID(containing: point)
        let hours = ERA5Hours.bracketing(time)
        let (tiles, report) = try await reader.tiles([tile], hours: hours, progress: progress)
        var profiles: [AtmosphericProfile] = []
        for hour in hours {
            guard let t = tiles[ERA5TileHour(tile: tile, hour: hour)], let box = ERA5Assembly.box([t]),
                  var p = box.profile(at: point, requestedTime: time) else {
                throw EnvironmentError.noData("ERA5 has no values at \(point) for \(EnvironmentFormat.hour(ERA5Hours.date(hour)))")
            }
            p.notes.removeAll { $0.hasPrefix("Bilinear") }
            p.notes.insert(String(format: "ERA5 bilinear between the 0.25° grid points around %.3f°N %.3f°E", point.latitude, point.longitude), at: 0)
            profiles.append(p)
        }
        guard var profile = profiles.first else { throw EnvironmentError.noData("ERA5: no hours to read") }
        if profiles.count == 2 {
            guard let mixed = AtmosphericProfile.interpolate(profiles[0], profiles[1], at: time) else {
                throw EnvironmentError.noData("ERA5: the two hours around \(EnvironmentFormat.hour(time)) could not be matched")
            }
            profile = mixed
        }
        profile.requestedLocation = point
        profile.requestedTime = time
        profile.distance = 0
        profile.timeOffset = profile.validTime.timeIntervalSince(time)
        profile.notes.append(report.summary(name: "ARCO-ERA5"))
        return (profile, report)
    }

    public func box(_ box: LatLonBox, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericBox? {
        try checkCovered(box.centre, time)
        guard box.isValid, box.north - box.south <= configuration.maximumBoxDegrees, box.east - box.west <= configuration.maximumBoxDegrees else {
            throw EnvironmentError.invalidRequest("ERA5 box \(box) larger than \(Int(configuration.maximumBoxDegrees))° or invalid")
        }
        let ids = ERA5TileID.covering(box)
        let hours = ERA5Hours.bracketing(time)
        let (tiles, _) = try await reader.tiles(ids, hours: hours, progress: progress)
        var boxes: [AtmosphericBox] = []
        for hour in hours {
            let list = ids.compactMap { tiles[ERA5TileHour(tile: $0, hour: hour)] }
            guard list.count == ids.count, let b = ERA5Assembly.box(list) else {
                throw EnvironmentError.noData("ERA5 box \(box) incomplete for \(EnvironmentFormat.hour(ERA5Hours.date(hour)))")
            }
            boxes.append(b)
        }
        guard let first = boxes.first else { return nil }
        return boxes.count == 2 ? ERA5Assembly.blend(first, boxes[1], at: time) : first
    }

    /// ERA5's sea-surface temperature at the sea grid point nearest `point` within `searchKm` (land and lakes have
    /// none), at the hour nearest `time`: a daily analysis, the same all day. One single-level field over the tiles
    /// around the point (a few hundred kB), cached under `era5-sst/`. Nil: no sea point that near.
    public func seaSurfaceTemperature(near point: LatLon, time: Date, searchKm: Double = 60,
                                      progress: EnvironmentProgressHandler? = nil) async throws -> (reading: WaterTemperature.Reading, bytes: Int64)? {
        try checkCovered(point, time)
        let x = time.timeIntervalSince(ERA5Hours.epoch) / 3600
        guard x.isFinite, let hour = Int(exactly: x.rounded()) else { return nil }
        let dLat = searchKm / 111.0, dLon = searchKm / (111.0 * max(0.1, cos(point.latitude * .pi / 180)))
        let ids = ERA5TileID.covering(LatLonBox(south: max(-90, point.latitude - dLat), west: point.longitude - dLon,
                                                north: min(90, point.latitude + dLat), east: point.longitude + dLon))
        let variable = "sea_surface_temperature"
        let (tiles, report) = try await reader.tiles(ids, hours: [hour], progress: progress, pressureVariables: [],
                                                     surfaceVariables: [variable], prefix: "era5-sst")
        var best: WaterTemperature.Reading?
        for id in ids {
            guard let tile = tiles[ERA5TileHour(tile: id, hour: hour)], let field = tile.surfaceFields[variable] else { continue }
            for (i, lat) in tile.header.latitudes.enumerated() {
                for (j, lon) in tile.header.longitudes.enumerated() {
                    let k = i * tile.columns + j
                    guard k < field.count, field[k].isFinite, field[k] > 260, field[k] < 320 else { continue }
                    let polar = point.distanceAndAzimuth(to: LatLon(latitude: lat, longitude: lon))
                    guard polar.distance <= searchKm * 1000, polar.distance < best?.distance ?? .infinity else { continue }
                    let validTime = ERA5Hours.date(hour)
                    best = WaterTemperature.Reading(
                        observation: WaterTemperature.Observation(latitude: lat, longitude: lon, time: validTime,
                                                                  celsius: Double(field[k]) - 273.15, kind: .era5),
                        distance: polar.distance, bearing: polar.azimuth, offset: validTime.timeIntervalSince(time))
                }
            }
        }
        return best.map { ($0, report.bytes) }
    }

    /// Fetches every tile-hour of `box` over `interval` in one planned pass (hours rounded outwards), so later
    /// profiles and boxes in that area and span are served from the cache.
    public func prepare(_ box: LatLonBox, during interval: DateInterval, progress: EnvironmentProgressHandler?) async throws -> EnvironmentFetchReport {
        try checkCovered(box.centre, interval.end)
        try checkCovered(box.centre, interval.start)
        let hours = ERA5Hours.covering(interval)
        guard hours.count <= 72 else {
            throw EnvironmentError.invalidRequest("ERA5 prepare: \(hours.count) hours requested; at most 72 per pass (GCS is public infrastructure)")
        }
        return try await reader.tiles(ERA5TileID.covering(box), hours: hours, progress: progress).report
    }

    /// What `prepare` would need: tile-hours in total and how many are already cached (no network).
    public func plan(_ box: LatLonBox, during interval: DateInterval, now: Date = Date()) -> (tileHours: Int, cached: Int, chunks: Int) {
        let ids = ERA5TileID.covering(box), hours = ERA5Hours.covering(interval)
        var cached = 0
        var hoursMissing = Set<Int>()
        for hour in hours {
            for id in ids {
                if reader.cachedTile(ERA5TileHour(tile: id, hour: hour), now: now) != nil { cached += 1 } else { hoursMissing.insert(hour) }
            }
        }
        return (ids.count * hours.count, cached, hoursMissing.count * (Self.pressureVariables.count + Self.surfaceVariables.count))
    }

    private func checkCovered(_ point: LatLon, _ time: Date) throws {
        let coverage = coverage(at: point, time: time, now: Date())
        guard coverage.isCovered else { throw EnvironmentError.notCovered(coverage.reason) }
    }
}

/// The time span of the ARCO-ERA5 store, from its root `.zattrs`.
public struct ERA5Availability: Sendable, Hashable, Codable {
    /// First hour (1940-01-01 00Z).
    public var start: Date
    /// Last hour of final ERA5 (`valid_time_stop`, 23Z of that day).
    public var finalEnd: Date
    /// Last hour of ERA5T (`valid_time_stop_era5t`, 23Z of that day).
    public var preliminaryEnd: Date
    public var lastUpdated: Date?
    /// When the attributes were read.
    public var checked: Date

    static let firstHour = Date(timeIntervalSince1970: -946_771_200)   // 1940-01-01T00:00:00Z

    /// Without metadata: ERA5T ends about 5½ days before now (measured 2026-12-09: 5.4 days).
    static func estimatedEnd(now: Date) -> Date {
        Date(timeIntervalSince1970: ((now.timeIntervalSince1970 - 5.5 * 86_400) / 3600).rounded(.down) * 3600)
    }

    init(attributes: [String: String], checked: Date) throws {
        func day(_ key: String) throws -> Date {
            guard let text = attributes[key], let date = Self.parseDay(text) else {
                throw EnvironmentError.corruptData("ARCO-ERA5 .zattrs has no '\(key)' date")
            }
            return date
        }
        start = try day("valid_time_start")
        finalEnd = try day("valid_time_stop").addingTimeInterval(23 * 3600)
        preliminaryEnd = max(finalEnd, (try? day("valid_time_stop_era5t").addingTimeInterval(23 * 3600)) ?? finalEnd)
        lastUpdated = attributes["last_updated"].flatMap { text in
            let base = text.prefix(19).replacingOccurrences(of: " ", with: "T")
            return UTC.parseISO8601(base + "Z")
        }
        self.checked = checked
    }

    /// "YYYY-MM-DD" (optionally followed by a time, ignored) as 00Z of that day.
    static func parseDay(_ text: String) -> Date? {
        let parts = text.prefix(10).split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        return UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 0))
    }
}

// MARK: - Tiles

/// A 1° × 1° tile by its south-west corner (latitude −90…89, longitude −180…179).
struct ERA5TileID: Hashable, Sendable, Codable {
    var latitude: Int
    var longitude: Int

    init(latitude: Int, longitude: Int) {
        self.latitude = min(89, max(-90, latitude))
        self.longitude = ((longitude + 180) % 360 + 360) % 360 - 180
    }

    init(containing point: LatLon) {
        let lat = point.latitude.isFinite ? Int(min(89, max(-90, point.latitude.rounded(.down)))) : 0
        let lonValue = point.longitude.isFinite ? point.longitude : 0
        let lon = Int((lonValue.truncatingRemainder(dividingBy: 360)).rounded(.down))
        self.init(latitude: lat, longitude: lon)
    }

    /// Tiles covering a box (west to east; a box is taken as not crossing the antimeridian).
    static func covering(_ box: LatLonBox) -> [ERA5TileID] {
        guard box.isValid else { return [] }
        let south = Int(max(-90, min(89, box.south.rounded(.down))))
        let north = Int(max(-90, min(89, (box.north - 1e-9).rounded(.down))))
        let west = Int(max(-180, min(179, box.west.rounded(.down))))
        let east = Int(max(-180, min(179, (box.east - 1e-9).rounded(.down))))
        var out: [ERA5TileID] = []
        for lat in south...max(south, north) {
            for lon in west...max(west, east) { out.append(ERA5TileID(latitude: lat, longitude: lon)) }
        }
        return out
    }

    var name: String { "\(latitude)_\(longitude)" }
}

struct ERA5TileHour: Hashable, Sendable {
    var tile: ERA5TileID
    /// Hours since 1900-01-01T00Z.
    var hour: Int
}

/// Hours since 1900-01-01T00Z, the store's time axis.
enum ERA5Hours {
    static let epoch = Date(timeIntervalSince1970: -2_208_988_800)   // 1900-01-01T00:00:00Z

    static func date(_ hour: Int) -> Date { epoch.addingTimeInterval(Double(hour) * 3600) }

    /// The hour at or before `date`, and the one after when `date` is not on the hour.
    static func bracketing(_ date: Date) -> [Int] {
        let x = date.timeIntervalSince(epoch) / 3600
        guard x.isFinite, let lo = Int(exactly: x.rounded(.down)) else { return [] }
        return x == x.rounded(.down) ? [lo] : [lo, lo + 1]
    }

    /// Whole hours covering an interval (outward).
    static func covering(_ interval: DateInterval) -> [Int] {
        let a = interval.start.timeIntervalSince(epoch) / 3600, b = interval.end.timeIntervalSince(epoch) / 3600
        guard a.isFinite, b.isFinite, let lo = Int(exactly: a.rounded(.down)), let hi = Int(exactly: b.rounded(.up)), hi >= lo else { return [] }
        return Array(lo...hi)
    }

    static func path(_ hour: Int) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour], from: date(hour))
        return String(format: "%04d/%02d/%02d/%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0)
    }
}

/// Extracted values of one tile and hour: pressure-level fields `[level][row][column]` (levels bottom-up, rows
/// south to north) and single-level fields `[row][column]`, in the store's units (K, m²/s², kg/kg, m/s, Pa, m, J/kg).
struct ERA5Tile: Sendable, Hashable {
    struct Header: Codable, Hashable {
        var version: Int
        var latitudes: [Double]
        var longitudes: [Double]
        var pressures: [Double]
        var pressureVariables: [String]
        var surfaceVariables: [String]
        var validTime: Date
        var preliminary: Bool
        var fetched: Date
        var store: String
    }

    var header: Header
    var pressureFields: [String: [Float]]
    var surfaceFields: [String: [Float]]

    var rows: Int { header.latitudes.count }
    var columns: Int { header.longitudes.count }
    var levels: Int { header.pressures.count }

    static let magic: [UInt8] = Array("RVE5".utf8)

    func encoded() -> Data {
        var data = Data(Self.magic)
        let json = (try? EnvironmentCache.encoder.encode(header)) ?? Data()
        var length = UInt32(clamping: json.count).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(json)
        func append(_ values: [Float]) {
            for v in values {
                var bits = v.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        for name in header.pressureVariables { append(pressureFields[name] ?? []) }
        for name in header.surfaceVariables { append(surfaceFields[name] ?? []) }
        return data
    }

    init(header: Header, pressureFields: [String: [Float]], surfaceFields: [String: [Float]]) {
        self.header = header
        self.pressureFields = pressureFields
        self.surfaceFields = surfaceFields
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, Array(bytes[0..<4]) == Self.magic else { return nil }
        let length = Int(UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24)
        guard length > 0, 8 + length <= bytes.count,
              let header = try? EnvironmentCache.decoder.decode(Header.self, from: Data(bytes[8..<(8 + length)])),
              header.version == 1 else { return nil }
        let n3 = header.latitudes.count * header.longitudes.count * header.pressures.count
        let n2 = header.latitudes.count * header.longitudes.count
        guard bytes.count == 8 + length + 4 * (n3 * header.pressureVariables.count + n2 * header.surfaceVariables.count) else { return nil }
        var position = 8 + length
        func read(_ n: Int) -> [Float] {
            var out = [Float](repeating: .nan, count: n)
            for i in 0..<n {
                let p = position + 4 * i
                out[i] = Float(bitPattern: UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16 | UInt32(bytes[p + 3]) << 24)
            }
            position += 4 * n
            return out
        }
        self.header = header
        var pl: [String: [Float]] = [:], sl: [String: [Float]] = [:]
        for name in header.pressureVariables { pl[name] = read(n3) }
        for name in header.surfaceVariables { sl[name] = read(n2) }
        pressureFields = pl
        surfaceFields = sl
    }
}

/// Converts extracted tiles to `AtmosphericBox` (°C, m MSL, hPa) and blends boxes in time.
enum ERA5Assembly {
    /// One box from tiles of the same hour (a rectangle of tiles; shared edges are read from either tile).
    static func box(_ tiles: [ERA5Tile]) -> AtmosphericBox? {
        guard let first = tiles.first else { return nil }
        let pressures = first.header.pressures
        guard tiles.allSatisfy({ $0.header.pressures == pressures && $0.header.validTime == first.header.validTime }) else { return nil }
        func key(_ x: Double) -> Int { Int((x * 1000).rounded()) }
        let latitudes = Set(tiles.flatMap(\.header.latitudes).map(key)).sorted().map { Double($0) / 1000 }
        let longitudes = Set(tiles.flatMap(\.header.longitudes).map(key)).sorted().map { Double($0) / 1000 }
        let rowOf = Dictionary(uniqueKeysWithValues: latitudes.enumerated().map { (key($0.element), $0.offset) })
        let colOf = Dictionary(uniqueKeysWithValues: longitudes.enumerated().map { (key($0.element), $0.offset) })
        let R = latitudes.count, C = longitudes.count, L = pressures.count
        func field3(_ name: String, _ transform: (Float) -> Float) -> [Float] {
            var out = [Float](repeating: .nan, count: L * R * C)
            for tile in tiles {
                guard let values = tile.pressureFields[name] else { continue }
                for (i, lat) in tile.header.latitudes.enumerated() {
                    guard let r = rowOf[key(lat)] else { continue }
                    for (j, lon) in tile.header.longitudes.enumerated() {
                        guard let c = colOf[key(lon)] else { continue }
                        for k in 0..<L { out[(k * R + r) * C + c] = transform(values[(k * tile.rows + i) * tile.columns + j]) }
                    }
                }
            }
            return out
        }
        func field2(_ name: String, _ transform: (Float) -> Float) -> [Float]? {
            var out = [Float](repeating: .nan, count: R * C)
            var any = false
            for tile in tiles {
                guard let values = tile.surfaceFields[name] else { continue }
                any = true
                for (i, lat) in tile.header.latitudes.enumerated() {
                    guard let r = rowOf[key(lat)] else { continue }
                    for (j, lon) in tile.header.longitudes.enumerated() {
                        guard let c = colOf[key(lon)] else { continue }
                        out[r * C + c] = transform(values[i * tile.columns + j])
                    }
                }
            }
            return any ? out : nil
        }
        let g = Float(Thermo.g)
        let kelvin: (Float) -> Float = { $0 - 273.15 }
        let same: (Float) -> Float = { $0 }
        let orography = field2("geopotential_at_surface") { $0 / g }
        var extras: [String: [Float]] = [:]
        if let deg0l = field2("zero_degree_level", same), let orography {
            extras["deg0l_msl"] = zip(deg0l, orography).map { $0 + $1 }
        }
        if let cape = field2("convective_available_potential_energy", same) { extras["cape"] = cape }
        if let cin = field2("convective_inhibition", same) { extras["cin"] = cin }
        let preliminary = tiles.contains { $0.header.preliminary }
        var notes = [String(format: "ERA5 pressure levels %.0f–%.0f hPa (%d), 0.25° grid", pressures.first ?? 0, pressures.last ?? 0, L)]
        if preliminary { notes.append("ERA5T (preliminary): may still be revised when final ERA5 is published") }
        return AtmosphericBox(latitudes: latitudes, longitudes: longitudes, pressures: pressures,
                              temperature: field3("temperature", kelvin), height: field3("geopotential") { $0 / g },
                              specificHumidity: field3("specific_humidity", same),
                              u: field3("u_component_of_wind", same), v: field3("v_component_of_wind", same),
                              surfaceElevation: orography, surfacePressure: field2("surface_pressure") { $0 / 100 },
                              surfaceTemperature: field2("2m_temperature", kelvin), surfaceDewPoint: field2("2m_dewpoint_temperature", kelvin),
                              surfaceU: field2("10m_u_component_of_wind", same), surfaceV: field2("10m_v_component_of_wind", same),
                              extras: extras, validTime: first.header.validTime, sourceID: ERA5Source.sourceID, model: "ERA5",
                              kind: .reanalysis, horizontalResolution: 31_000, attribution: ERA5Source.attributionText, notes: notes)
    }

    /// Linear blend of two boxes on the same grid (a before b) at `time`.
    static func blend(_ a: AtmosphericBox, _ b: AtmosphericBox, at time: Date) -> AtmosphericBox? {
        let span = b.validTime.timeIntervalSince(a.validTime)
        guard a.latitudes == b.latitudes, a.longitudes == b.longitudes, a.pressures == b.pressures else { return nil }
        guard span > 0 else { return a }
        let f = Float(min(1, max(0, time.timeIntervalSince(a.validTime) / span)))
        func mix(_ x: [Float], _ y: [Float]) -> [Float] { zip(x, y).map { $0 + f * ($1 - $0) } }
        func mix(_ x: [Float]?, _ y: [Float]?) -> [Float]? {
            guard let x, let y else { return nil }
            return mix(x, y)
        }
        var out = a
        out.temperature = mix(a.temperature, b.temperature)
        out.height = mix(a.height, b.height)
        out.specificHumidity = mix(a.specificHumidity, b.specificHumidity)
        out.dewPoint = mix(a.dewPoint, b.dewPoint)
        out.u = mix(a.u, b.u)
        out.v = mix(a.v, b.v)
        out.surfaceElevation = mix(a.surfaceElevation, b.surfaceElevation)
        out.surfacePressure = mix(a.surfacePressure, b.surfacePressure)
        out.surfaceTemperature = mix(a.surfaceTemperature, b.surfaceTemperature)
        out.surfaceDewPoint = mix(a.surfaceDewPoint, b.surfaceDewPoint)
        out.surfaceU = mix(a.surfaceU, b.surfaceU)
        out.surfaceV = mix(a.surfaceV, b.surfaceV)
        var extras: [String: [Float]] = [:]
        for (name, x) in a.extras { if let y = b.extras[name] { extras[name] = mix(x, y) } }
        out.extras = extras
        out.validTime = time
        for note in b.notes where !out.notes.contains(note) { out.notes.append(note) }
        out.notes.append(String(format: "Interpolated linearly in time between %@ and %@ (weight %.2f)",
                                EnvironmentFormat.hour(a.validTime), EnvironmentFormat.hour(b.validTime), Double(f)))
        return out
    }
}

// MARK: - Reader

/// Reads tiles from the ARCO store: metadata, axes and time-axis checks, the block plan and the fetches.
final class ERA5Reader: Sendable {
    let configuration: ERA5Source.Configuration

    /// The store layout as read: arrays, axes and availability.
    struct Grid: Sendable {
        var arrays: [String: ZarrArray]
        var latitudes: [Double]
        var longitudes: [Double]
        /// Store order (ascending pressure in ARCO), hPa.
        var levels: [Double]
        var availability: ERA5Availability
        var loaded: Date
    }

    private let state = Mutex<(grid: Grid?, availability: ERA5Availability?, verifiedTimeChunks: Set<Int>)>((nil, nil, []))
    static let metadataMaxAge: TimeInterval = 6 * 3600
    static let preliminaryRefresh: TimeInterval = 90 * 86_400

    init(configuration: ERA5Source.Configuration) {
        self.configuration = configuration
    }

    var lastAvailability: ERA5Availability? {
        if let a = state.withLock({ $0.availability }) { return a }
        guard let a = configuration.cache.value(ERA5Availability.self, "era5/availability.json") else { return nil }
        state.withLock { $0.availability = a }
        return a
    }

    private func url(_ key: String) -> URL { configuration.storeURL.appendingPathComponent(key) }

    // MARK: Metadata

    func grid(now: Date = Date(), force: Bool = false) async throws -> Grid {
        if !force, let grid = state.withLock({ $0.grid }), now.timeIntervalSince(grid.loaded) < Self.metadataMaxAge { return grid }
        let cache = configuration.cache
        var metadata = force ? nil : cache.data("era5/zmetadata.json", maxAge: Self.metadataMaxAge, now: now)
        if metadata == nil {
            do {
                let response = try await EnvironmentHTTP.get(url(".zmetadata"), session: configuration.session)
                metadata = response.data
                cache.store(response.data, "era5/zmetadata.json", now: now)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Offline: a stale copy still describes the layout.
                guard let stale = cache.data("era5/zmetadata.json") else { throw error }
                metadata = stale
            }
        }
        guard let metadata else { throw EnvironmentError.noData("ARCO-ERA5 metadata unavailable") }
        let store = try ZarrStore.parse(consolidated: metadata)
        let availability = try ERA5Availability(attributes: store.attributes, checked: cache.storedDate("era5/zmetadata.json") ?? now)
        for name in ["time", "latitude", "longitude", "level"] + ERA5Source.pressureVariables + ERA5Source.surfaceVariables {
            guard let array = store.arrays[name] else {
                throw EnvironmentError.unsupportedFormat("ARCO-ERA5 store has no '\(name)' array (layout changed)")
            }
            try array.checkSupported()
        }
        let axes = try await self.axes(store)
        let grid = Grid(arrays: store.arrays, latitudes: axes.latitudes, longitudes: axes.longitudes, levels: axes.levels,
                        availability: availability, loaded: now)
        state.withLock {
            $0.grid = grid
            $0.availability = availability
        }
        cache.storeValue(availability, "era5/availability.json", now: now)
        return grid
    }

    struct Axes: Codable {
        var latitudes: [Double]
        var longitudes: [Double]
        var levels: [Double]
    }

    /// Latitude, longitude and level axes (cached on disk; checked to be the regular grid the tiles assume).
    private func axes(_ store: ZarrStore) async throws -> Axes {
        let cache = configuration.cache
        let axes: Axes
        if let cached = cache.value(Axes.self, "era5/axes.json"),
           cached.latitudes.count == store.arrays["latitude"]?.shape.first,
           cached.longitudes.count == store.arrays["longitude"]?.shape.first,
           cached.levels.count == store.arrays["level"]?.shape.first {
            axes = cached
        } else {
            async let lat = wholeArray("latitude", store)
            async let lon = wholeArray("longitude", store)
            async let lev = wholeArray("level", store)
            axes = Axes(latitudes: try await lat, longitudes: try await lon, levels: try await lev)
            cache.storeValue(axes, "era5/axes.json")
        }
        guard Self.regularStep(axes.latitudes) != nil, Self.regularStep(axes.longitudes) != nil,
              axes.levels.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 latitude/longitude axes are not a regular grid")
        }
        return axes
    }

    /// A one-dimensional array read whole (axes and the time chunk), decoded to Double.
    private func wholeArray(_ name: String, _ store: ZarrStore, chunk: Int = 0) async throws -> [Double] {
        guard let array = store.arrays[name], array.shape.count == 1 else {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 '\(name)' is not one-dimensional")
        }
        let response = try await EnvironmentHTTP.get(url("\(name)/\(array.key([chunk]))"), session: configuration.session)
        let raw = try array.decompress(response.data)
        let count = min(array.chunks[0], array.shape[0] - chunk * array.chunks[0])
        guard count > 0, raw.count >= count * array.itemSize else {
            throw EnvironmentError.corruptData("ARCO-ERA5 '\(name)' chunk \(chunk) has \(raw.count) bytes")
        }
        return raw.withUnsafeBytes { bytes in (0..<count).map { array.value(bytes, at: $0) } }
    }

    /// The grid step when `axis` is regular (to 1e-3°), else nil.
    static func regularStep(_ axis: [Double]) -> Double? {
        guard axis.count >= 2 else { return nil }
        let step = axis[1] - axis[0]
        guard step != 0, step.isFinite else { return nil }
        for (i, x) in axis.enumerated() where abs(x - (axis[0] + Double(i) * step)) > 1e-3 { return nil }
        return step
    }

    /// Checks that the store's time axis holds `hour` at index `hour` (hours since 1900-01-01), once per time chunk.
    private func verifyTime(_ hour: Int, grid: Grid, store: ZarrStore) async throws {
        guard let time = grid.arrays["time"], let chunkLength = time.chunks.first, chunkLength > 0,
              let length = time.shape.first, hour >= 0, hour < length else {
            throw EnvironmentError.notCovered("ERA5 time axis does not reach \(EnvironmentFormat.hour(ERA5Hours.date(hour)))")
        }
        let chunk = hour / chunkLength
        if state.withLock({ $0.verifiedTimeChunks.contains(chunk) }) { return }
        if let units = store.arrays["time"]?.units, !units.hasPrefix("hours since 1900-01-01") {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 time units '\(units)' (expected hours since 1900-01-01)")
        }
        let values = try await wholeArray("time", store, chunk: chunk)
        let i = hour - chunk * chunkLength
        guard i < values.count, values[i] == Double(hour) else {
            throw EnvironmentError.corruptData("ARCO-ERA5 time axis: index \(hour) holds \(i < values.count ? values[i] : .nan), not hour \(hour)")
        }
        state.withLock { _ = $0.verifiedTimeChunks.insert(chunk) }
    }

    // MARK: Cache

    static func cacheKey(_ th: ERA5TileHour, prefix: String = "era5") -> String { "\(prefix)/\(ERA5Hours.path(th.hour))/\(th.tile.name).bin" }

    func cachedTile(_ th: ERA5TileHour, now: Date, prefix: String = "era5", surfaceVariables: [String] = ERA5Source.surfaceVariables) -> ERA5Tile? {
        guard let data = configuration.cache.data(Self.cacheKey(th, prefix: prefix), now: now), let tile = ERA5Tile(data),
              tile.header.store == configuration.storeURL.absoluteString,
              Set(surfaceVariables).isSubset(of: tile.header.surfaceVariables),
              tile.header.pressures.allSatisfy({ $0 >= configuration.minimumPressure }) else { return nil }
        if tile.header.preliminary && now.timeIntervalSince(tile.header.fetched) > Self.preliminaryRefresh { return nil }
        return tile
    }

    // MARK: Fetch

    /// The tiles for every (tile, hour), from the cache or the store, with what the fetch cost. The profile fields by
    /// default; other variables (the sea-surface temperature) under their own cache `prefix`, without the profile's
    /// fill-value check (a single-level field such as SST has none over land by design).
    func tiles(_ ids: [ERA5TileID], hours: [Int], progress: EnvironmentProgressHandler?, now: Date = Date(),
               pressureVariables: [String] = ERA5Source.pressureVariables, surfaceVariables: [String] = ERA5Source.surfaceVariables,
               prefix: String = "era5") async throws
        -> (tiles: [ERA5TileHour: ERA5Tile], report: EnvironmentFetchReport) {
        let started = Date()
        var result: [ERA5TileHour: ERA5Tile] = [:]
        var missing: [Int: [ERA5TileID]] = [:]
        for hour in hours {
            for id in ids {
                let th = ERA5TileHour(tile: id, hour: hour)
                if let tile = cachedTile(th, now: now, prefix: prefix, surfaceVariables: surfaceVariables) {
                    result[th] = tile
                } else {
                    missing[hour, default: []].append(id)
                }
            }
        }
        var report = EnvironmentFetchReport(cached: result.count)
        guard !missing.isEmpty else { return (result, report) }
        try Task.checkCancellation()

        progress?(EnvironmentProgress(sourceID: ERA5Source.sourceID, phase: "metadata", completed: 0, total: 1, bytes: 0))
        let grid = try await grid(now: now)
        for name in pressureVariables + surfaceVariables {
            guard let array = grid.arrays[name] else { throw EnvironmentError.unsupportedFormat("ARCO-ERA5 store has no '\(name)' array") }
            try array.checkSupported()
        }
        let store = ZarrStore(arrays: grid.arrays, attributes: [:])
        for hour in missing.keys.sorted() {
            guard ERA5Hours.date(hour) <= grid.availability.preliminaryEnd else {
                throw EnvironmentError.notCovered("ERA5 not yet available for \(EnvironmentFormat.hour(ERA5Hours.date(hour))) (ERA5T ends \(EnvironmentFormat.hour(grid.availability.preliminaryEnd)))")
            }
            try await verifyTime(hour, grid: grid, store: store)
        }

        // Geometry: rows/columns of each tile in the store's grid, levels to read.
        guard let latStep = Self.regularStep(grid.latitudes), let lonStep = Self.regularStep(grid.longitudes),
              let lat0 = grid.latitudes.first, let lon0 = grid.longitudes.first else {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 grid is not regular")
        }
        let levelIndices = grid.levels.indices.filter { grid.levels[$0] >= configuration.minimumPressure }
            .sorted { grid.levels[$0] > grid.levels[$1] }   // bottom-up
        guard !levelIndices.isEmpty else { throw EnvironmentError.noData("ARCO-ERA5 has no levels ≥ \(configuration.minimumPressure) hPa") }
        let perDegree = 1 / abs(latStep)
        guard abs(perDegree - perDegree.rounded()) < 1e-6, abs(1 / abs(lonStep) - perDegree) < 1e-6 else {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 grid step \(latStep)° does not divide 1°")
        }
        guard let steps = Int(exactly: perDegree.rounded()), steps >= 1 else {
            throw EnvironmentError.unsupportedFormat("ARCO-ERA5 grid step \(latStep)°")
        }
        struct Geometry {
            var latitudes: [Double], longitudes: [Double], rows: [Int], columns: [Int]
        }
        func geometry(_ id: ERA5TileID) throws -> Geometry {
            var g = Geometry(latitudes: [], longitudes: [], rows: [], columns: [])
            for k in 0...steps {
                let lat = Double(id.latitude) + Double(k) / perDegree
                let r = ((lat - lat0) / latStep).rounded()
                guard let row = Int(exactly: r), row >= 0, row < grid.latitudes.count, abs(grid.latitudes[row] - lat) < 1e-3 else {
                    throw EnvironmentError.noData("ERA5 grid has no latitude \(lat)")
                }
                g.latitudes.append(lat)
                g.rows.append(row)
                let lon = Double(id.longitude) + Double(k) / perDegree
                var wrapped = (lon - lon0).truncatingRemainder(dividingBy: 360)
                if wrapped < 0 { wrapped += 360 }
                let c = (wrapped / lonStep).rounded()
                guard let column0 = Int(exactly: c) else { throw EnvironmentError.noData("ERA5 grid has no longitude \(lon)") }
                let column = column0 % grid.longitudes.count
                var axisLon = (grid.longitudes[column] - lon).truncatingRemainder(dividingBy: 360)
                if axisLon > 180 { axisLon -= 360 } else if axisLon < -180 { axisLon += 360 }
                guard abs(axisLon) < 1e-3 else { throw EnvironmentError.noData("ERA5 grid has no longitude \(lon)") }
                g.longitudes.append(lon)
                g.columns.append(column)
            }
            return g
        }
        var geometries: [ERA5TileID: Geometry] = [:]
        for id in Set(missing.values.flatMap { $0 }) { geometries[id] = try geometry(id) }

        // Chunk jobs: one per (variable, hour, chunk), with the element offsets wanted inside it.
        struct Job: Sendable {
            var variable: String
            var hour: Int
            var chunkKey: String
            var array: ZarrArray
            var offsets: [Int]
        }
        var jobs: [Job] = []
        var jobIndex: [String: Int] = [:]
        func add(_ variable: String, _ hour: Int, _ element: [Int]) throws {
            guard let array = grid.arrays[variable], let (chunk, offset) = array.locate(element) else {
                throw EnvironmentError.noData("ERA5 '\(variable)' has no element \(element)")
            }
            let key = "\(variable)/\(array.key(chunk))"
            if let j = jobIndex[key] {
                jobs[j].offsets.append(offset)
            } else {
                jobIndex[key] = jobs.count
                jobs.append(Job(variable: variable, hour: hour, chunkKey: key, array: array, offsets: [offset]))
            }
        }
        for (hour, tileIDs) in missing {
            for id in tileIDs {
                guard let g = geometries[id] else { continue }
                for variable in pressureVariables {
                    for level in levelIndices {
                        for row in g.rows { for column in g.columns { try add(variable, hour, [hour, level, row, column]) } }
                    }
                }
                for variable in surfaceVariables {
                    for row in g.rows { for column in g.columns { try add(variable, hour, [hour, row, column]) } }
                }
            }
        }
        for j in jobs.indices { jobs[j].offsets = Array(Set(jobs[j].offsets)).sorted() }
        let chunkJobs = jobs

        // Phase 1: Blosc header and block-offset table of every chunk.
        let counter = FetchCounter()
        let session = configuration.session
        let base = configuration.storeURL
        let total1 = jobs.count
        let headers: [(Blosc.Header, [Int])] = try await boundedConcurrentMap(chunkJobs, limit: configuration.maximumParallelRequests) { job in
            let url = base.appendingPathComponent(job.chunkKey)
            var response = try await EnvironmentHTTP.get(url, session: session, range: 0..<4096, allowNotFound: true, allowShort: true)
            counter.add(response.data.count)
            if response.status == 404 {
                throw EnvironmentError.noData("ARCO-ERA5 has no data for \(EnvironmentFormat.hour(ERA5Hours.date(job.hour))) yet (\(job.chunkKey) not written)")
            }
            let header = try Blosc.Header(response.data)
            guard header.uncompressedSize == job.array.chunkBytes else {
                throw EnvironmentError.corruptData("ARCO-ERA5 \(job.chunkKey): \(header.uncompressedSize) bytes, expected \(job.array.chunkBytes)")
            }
            if header.prefixSize > response.data.count {
                response = try await EnvironmentHTTP.get(url, session: session, range: 0..<header.prefixSize)
                counter.add(response.data.count)
            }
            let offsets = try Blosc.blockOffsets(response.data, header: header)
            let (done, bytes) = counter.snapshot
            progress?(EnvironmentProgress(sourceID: ERA5Source.sourceID, phase: "chunk headers", completed: done, total: total1, bytes: bytes))
            return (header, offsets)
        }

        // Phase 2: block runs.
        struct Run: Sendable {
            var job: Int
            var blocks: ClosedRange<Int>
            var bytes: Range<Int>
        }
        var runs: [Run] = []
        for (j, job) in jobs.enumerated() {
            let (header, offsets) = headers[j]
            let itemSize = job.array.itemSize
            let blocks = Array(Set(job.offsets.map { $0 * itemSize / header.blockSize })).sorted()
            var start: Int?
            var previous = -2
            func close() {
                guard let s = start else { return }
                let r = Blosc.range(ofBlock: s, offsets: offsets, header: header).lowerBound
                    ..< Blosc.range(ofBlock: previous, offsets: offsets, header: header).upperBound
                runs.append(Run(job: j, blocks: s...previous, bytes: r))
            }
            for k in blocks {
                if let s = start, k == previous + 1, k - s < configuration.maximumBlocksPerRequest {
                    previous = k
                    continue
                }
                close()
                start = k
                previous = k
            }
            close()
        }
        let total2 = runs.count
        let blockCounter = FetchCounter()
        let decoded: [[Int: Float]] = try await boundedConcurrentMap(runs, limit: configuration.maximumParallelRequests) { run in
            let job = chunkJobs[run.job]
            let (header, offsets) = headers[run.job]
            let url = base.appendingPathComponent(job.chunkKey)
            let response = try await EnvironmentHTTP.get(url, session: session, range: run.bytes)
            counter.add(response.data.count)
            blockCounter.add(response.data.count)
            var values: [Int: Float] = [:]
            let itemSize = job.array.itemSize
            for k in run.blocks {
                try Task.checkCancellation()
                let r = Blosc.range(ofBlock: k, offsets: offsets, header: header)
                let lo = r.lowerBound - run.bytes.lowerBound, hi = r.upperBound - run.bytes.lowerBound
                guard lo >= 0, hi <= response.data.count else { throw EnvironmentError.corruptData("ARCO-ERA5 block \(k) outside the fetched range") }
                let start = response.data.startIndex
                let block = try Blosc.decodeBlock(response.data.subdata(in: (start + lo)..<(start + hi)), index: k, header: header)
                let firstElement = k * header.blockSize / itemSize
                let lastElement = firstElement + block.count / itemSize
                block.withUnsafeBytes { bytes in
                    for offset in job.offsets where offset >= firstElement && offset < lastElement {
                        values[offset] = Float(job.array.value(bytes, at: offset - firstElement))
                    }
                }
            }
            let (done, bytes) = blockCounter.snapshot
            progress?(EnvironmentProgress(sourceID: ERA5Source.sourceID, phase: "blocks", completed: done, total: total2, bytes: bytes))
            return values
        }
        var valuesByJob = [[Int: Float]](repeating: [:], count: jobs.count)
        for (i, run) in runs.enumerated() { valuesByJob[run.job].merge(decoded[i]) { a, _ in a } }

        // Assemble and cache the tiles.
        let fetched = Date()
        for (hour, tileIDs) in missing {
            let preliminary = ERA5Hours.date(hour) > grid.availability.finalEnd
            for id in tileIDs {
                guard let g = geometries[id] else { continue }
                // Rows south to north: the store's latitudes run north to south.
                let order = g.rows.indices.sorted { g.latitudes[$0] < g.latitudes[$1] }
                func value(_ variable: String, _ element: [Int]) -> Float {
                    guard let array = grid.arrays[variable], let (chunk, offset) = array.locate(element),
                          let j = jobIndex["\(variable)/\(array.key(chunk))"] else { return .nan }
                    return valuesByJob[j][offset] ?? .nan
                }
                var pl: [String: [Float]] = [:], sl: [String: [Float]] = [:]
                for variable in pressureVariables {
                    var out: [Float] = []
                    out.reserveCapacity(levelIndices.count * g.rows.count * g.columns.count)
                    for level in levelIndices {
                        for i in order { for column in g.columns { out.append(value(variable, [hour, level, g.rows[i], column])) } }
                    }
                    pl[variable] = out
                }
                for variable in surfaceVariables {
                    var out: [Float] = []
                    for i in order { for column in g.columns { out.append(value(variable, [hour, g.rows[i], column])) } }
                    sl[variable] = out
                }
                // Fill values in the core fields mean the hour is not really there.
                let core = (pl["temperature"] ?? []) + (pl["geopotential"] ?? []) + (sl["surface_pressure"] ?? [])
                guard pressureVariables.isEmpty || (!core.isEmpty && core.allSatisfy(\.isFinite)) else {
                    throw EnvironmentError.noData("ARCO-ERA5 holds fill values (no data) for \(EnvironmentFormat.hour(ERA5Hours.date(hour))) at tile \(id.name)")
                }
                let header = ERA5Tile.Header(version: 1, latitudes: order.map { g.latitudes[$0] }, longitudes: g.longitudes,
                                             pressures: levelIndices.map { grid.levels[$0] },
                                             pressureVariables: pressureVariables, surfaceVariables: surfaceVariables,
                                             validTime: ERA5Hours.date(hour), preliminary: preliminary, fetched: fetched,
                                             store: configuration.storeURL.absoluteString)
                let tile = ERA5Tile(header: header, pressureFields: pl, surfaceFields: sl)
                let th = ERA5TileHour(tile: id, hour: hour)
                configuration.cache.store(tile.encoded(), Self.cacheKey(th, prefix: prefix), now: fetched)
                result[th] = tile
                report.fetched += 1
            }
        }
        let (requests, bytes) = counter.snapshot
        report.requests = requests
        report.bytes = bytes
        report.seconds = Date().timeIntervalSince(started)
        report.notes.append("\(jobs.count) chunks, \(runs.count) block requests (\(runs.reduce(0) { $0 + $1.blocks.count }) blocks)")
        return (result, report)
    }
}

/// Thread-safe request and byte counter for progress and reports.
final class FetchCounter: Sendable {
    private let state = Mutex<(requests: Int, bytes: Int64)>((0, 0))

    func add(_ bytes: Int) {
        state.withLock {
            $0.requests += 1
            $0.bytes += Int64(bytes)
        }
    }

    var snapshot: (Int, Int64) { state.withLock { ($0.requests, $0.bytes) } }
}

extension EnvironmentFetchReport {
    /// "ARCO-ERA5: 152 requests, 35.2 MB, 11.8 s (1 tile-hour fetched, 1 from the cache)".
    func summary(name: String) -> String {
        if fetched == 0 && requests == 0 { return "\(name): served from the cache (\(cached) tile-hour\(cached == 1 ? "" : "s"))" }
        return String(format: "%@: %d requests, %.1f MB, %.1f s (%d fetched, %d from the cache)", name, requests,
                      Double(bytes) / 1_000_000, seconds, fetched, cached)
    }
}
