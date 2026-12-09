import Compression
import Foundation
import RadarCore

/// Radiosonde ascents from NOAA NCEI's Integrated Global Radiosonde Archive v2 (IGRA 2): every station worldwide
/// that is not served better elsewhere (Jyväskylä 1957–2016, Norman OUN, …).
///
/// IGRA publishes one zip per station: `data-por/<ID>-data.txt.zip` (period of record; 31–82 MB for long records) and
/// `data-y2d/<ID>-data-beg<year>.txt.zip` (the current year, updated daily). A request downloads the station's
/// file once, inflates it as a stream (Apple Compression, raw deflate), keeps only the months that are asked for as
/// text under `environment/igra/<ID>/<YYYY-MM>.txt`, and deletes the zip: later requests for the month need no
/// network. Files are chronological, so inflation stops after the last wanted month.
///
/// Fixed-width format (igra2-data-format.txt): header `#ID YYYY MM DD HH HHMM NUMLEV …`; data columns 10–15
/// pressure (Pa), 17–21 geopotential height (m), 23–27 temperature (0.1 °C), 29–33 RH (0.1 %), 35–39 dew-point
/// depression (0.1 °C), 41–45 wind direction, 47–51 speed (0.1 m/s); −9999 missing, −8888 removed by QC. Heights of
/// significant levels are integrated hypsometrically (`SoundingAssembly`).
public struct IGRASoundingSource: SoundingSource {
    public static let sourceID = "igra"
    public static let shared = IGRASoundingSource()

    public let id = IGRASoundingSource.sourceID
    public let name = "IGRA v2"
    public let attribution = "NOAA NCEI Integrated Global Radiosonde Archive v2 (Durre et al. 2006)"

    public var session: URLSession
    public var cache: EnvironmentCache
    var base: String
    var retryDelays: [Duration]
    static let pacer = RequestPacer(limit: 20, per: 60)

    public init(session: URLSession = RadarHTTP.session, cache: EnvironmentCache = .shared,
                base: String = "https://www.ncei.noaa.gov/data/integrated-global-radiosonde-archive") {
        self.session = session
        self.cache = cache
        self.base = base
        retryDelays = [.seconds(2), .seconds(6)]
    }

    /// One line of `igra2-station-list.txt`.
    public struct StationEntry: Sendable, Hashable, Codable {
        public var station: AtmosphericProfile.Station
        public var firstYear: Int
        public var lastYear: Int
    }

    public func stations(near point: LatLon, radiusKm: Double, at time: Date) async throws -> [AtmosphericProfile.Station] {
        let year = UTC.calendar.component(.year, from: time)
        return try await stationList().filter { entry in
            (entry.firstYear...max(entry.firstYear, entry.lastYear)).contains(year)
                && LatLon(latitude: entry.station.latitude, longitude: entry.station.longitude).distanceAndAzimuth(to: point).distance <= radiusKm * 1000
        }.map(\.station)
    }

    /// The station list (cached 30 days).
    public func stationList(now: Date = Date()) async throws -> [StationEntry] {
        let key = "igra/igra2-station-list.txt"
        if let data = cache.data(key, maxAge: 30 * 86_400, now: now) { return Self.parseStationList(data) }
        let url = try RadarHTTP.url("\(base)/doc/igra2-station-list.txt", query: [])
        do {
            let response = try await EnvironmentHTTP.get(url, session: session, pacer: Self.pacer, retryDelays: retryDelays)
            let entries = Self.parseStationList(response.data)
            guard entries.count > 100 else { throw EnvironmentError.corruptData("IGRA station list has \(entries.count) stations") }
            cache.store(response.data, key, now: now)
            return entries
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let stale = cache.data(key) { return Self.parseStationList(stale) }
            throw error
        }
    }

    /// `ID(1–11) LAT(13–20) LON(22–30) ELEV(32–37) STATE(39–40) NAME(42–71) FSTYEAR(73–76) LSTYEAR(78–81) NOBS(83–88)`.
    static func parseStationList(_ data: Data) -> [StationEntry] {
        var out: [StationEntry] = []
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            // Fixed width in characters (a few names are UTF-8, e.g. "BEOGRAD/KOŠUTNJAK").
            let b = Array(line.unicodeScalars)
            guard b.count >= 81 else { continue }
            func field(_ a: Int, _ e: Int) -> String {
                var text = String.UnicodeScalarView()
                text.append(contentsOf: b[a..<min(e, b.count)])
                return String(text).trimmingCharacters(in: .whitespaces)
            }
            let id = field(0, 11)
            guard id.count == 11, let lat = Double(field(12, 20)), let lon = Double(field(21, 30)),
                  abs(lat) <= 90, abs(lon) <= 180, let first = Int(field(72, 76)), let last = Int(field(77, 81)) else { continue }
            let elevation = Double(field(31, 37)).flatMap { $0 > -998 ? $0 : nil }
            let name = field(41, 71).capitalized
            // "FIM00002963": the last five digits are the WMO index when the third character is "M".
            let chars = Array(id)
            let wmo = chars[2] == "M" ? String(chars[6...]) : nil
            out.append(StationEntry(station: .init(id: id, name: name, wmo: wmo, latitude: lat, longitude: lon, elevation: elevation),
                                    firstYear: first, lastYear: last))
        }
        return out
    }

    public func soundings(station: AtmosphericProfile.Station, around time: Date, window: TimeInterval,
                          progress: EnvironmentProgressHandler?) async throws -> [AtmosphericProfile] {
        let id = station.id
        guard id.count == 11, id.allSatisfy({ $0.isLetter || $0.isNumber }) else { throw EnvironmentError.invalidRequest("IGRA station id '\(id)'") }
        let now = Date()
        let months = Self.months(DateInterval(start: time.addingTimeInterval(-window), end: time.addingTimeInterval(window)))
        var texts: [String: Data] = [:]
        var missing: [IGRAMonth] = []
        for month in months {
            // A month is final once IGRA's daily update has passed its end by 10 days.
            let final = now.timeIntervalSince(month.end) > 10 * 86_400
            if let data = cache.data(monthKey(id, month), maxAge: final ? nil : 86_400, now: now) { texts[month.name] = data } else { missing.append(month) }
        }
        if !missing.isEmpty {
            let extracted = try await extract(station: id, months: missing, now: now, progress: progress)
            for month in missing {
                let data = extracted[month.name] ?? Data()
                cache.store(data, monthKey(id, month), now: now)
                texts[month.name] = data
            }
        }
        var profiles: [AtmosphericProfile] = []
        for month in months {
            guard let data = texts[month.name] else { continue }
            for sounding in Self.parse(data) {
                guard abs(sounding.nominal.timeIntervalSince(time)) <= window else { continue }
                if let p = profile(sounding, station: station) { profiles.append(p) }
            }
        }
        return profiles.sorted { $0.validTime < $1.validTime }
    }

    func monthKey(_ id: String, _ month: IGRAMonth) -> String { "igra/\(id)/\(month.name).txt" }

    static func months(_ interval: DateInterval) -> [IGRAMonth] {
        var out: [IGRAMonth] = []
        var c = UTC.calendar.dateComponents([.year, .month], from: interval.start)
        while let start = UTC.calendar.date(from: DateComponents(year: c.year, month: c.month, day: 1)), start <= interval.end {
            let next = UTC.calendar.date(byAdding: .month, value: 1, to: start) ?? interval.end.addingTimeInterval(1)
            out.append(IGRAMonth(year: c.year ?? 0, month: c.month ?? 0, start: start, end: next))
            c = UTC.calendar.dateComponents([.year, .month], from: next)
            if out.count > 3 { break }
        }
        return out
    }

    /// Downloads the station's zip (year-to-date for the current year, else period of record), extracts the wanted
    /// months and deletes the zip.
    func extract(station id: String, months: [IGRAMonth], now: Date, progress: EnvironmentProgressHandler?) async throws -> [String: Data] {
        let currentYear = UTC.calendar.component(.year, from: now)
        let wantedYears = Set(months.map(\.year))
        var candidates: [String] = []
        if wantedYears.allSatisfy({ $0 >= currentYear }) {
            candidates = ["data-y2d/\(id)-data-beg\(currentYear).txt.zip", "data-y2d/\(id)-data-beg\(currentYear - 1).txt.zip"]
        }
        candidates.append("data-por/\(id)-data.txt.zip")
        let directory = cache.directory ?? FileManager.default.temporaryDirectory
        let zip = directory.appendingPathComponent("igra-download-\(id)-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: zip) }
        var lastError: Error?
        for path in candidates {
            try Task.checkCancellation()
            do {
                try await Self.pacer.acquire()
                let url = try RadarHTTP.url("\(base)/access/\(path)", query: [])
                _ = try await EnvironmentHTTP.download(url, to: zip, session: session, sourceID: Self.sourceID, progress: progress)
                lastError = nil
                break
            } catch let error as RadarDataError {
                if case .httpStatus(let code, _, _) = error, code == 404 { lastError = error; continue }
                throw error
            }
        }
        if let lastError {
            throw EnvironmentError.noData("IGRA has no data file for station \(id) (\(lastError.localizedDescription))")
        }
        let wanted = Set(months.map(\.key))
        let last = months.map(\.key).max() ?? 0
        return try Self.extractMonths(zip: zip, wanted: wanted, last: last)
    }

    /// Streams the zip's single text file, keeping the lines of soundings whose year·100+month is in `wanted`;
    /// stops after `last`.
    static func extractMonths(zip: URL, wanted: Set<Int>, last: Int) throws -> [String: Data] {
        let entry = try ZipArchive.firstEntry(zip)
        var out: [String: Data] = [:]
        var current: String?
        try ZipArchive.inflateLines(zip, entry: entry) { line in
            if line.first == UInt8(ascii: "#") {
                guard line.count >= 21, let year = asciiInt(line, 13, 17), let month = asciiInt(line, 18, 20) else {
                    current = nil
                    return true
                }
                let key = year * 100 + month
                if key > last { return false }
                current = wanted.contains(key) ? String(format: "%04d-%02d", year, month) : nil
            }
            if let current {
                out[current, default: Data()].append(contentsOf: line)
                out[current, default: Data()].append(0x0A)
            }
            return true
        }
        return out
    }

    static func asciiInt(_ line: ArraySlice<UInt8>, _ a: Int, _ e: Int) -> Int? {
        let start = line.startIndex
        guard line.count >= e else { return nil }
        var value = 0, negative = false, digits = 0
        for b in line[(start + a)..<(start + e)] {
            switch b {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                value = value * 10 + Int(b - UInt8(ascii: "0"))
                digits += 1
                if digits > 9 { return nil }
            case UInt8(ascii: "-"): negative = true
            case UInt8(ascii: " "): continue
            default: return nil
            }
        }
        return digits > 0 ? (negative ? -value : value) : nil
    }

    // MARK: Parsing

    struct Sounding {
        var nominal: Date
        var release: Date?
        var records: [SoundingRecord]
    }

    /// Soundings of IGRA text (whole months, as cached).
    static func parse(_ data: Data) -> [Sounding] {
        var out: [Sounding] = []
        var current: Sounding?
        let bytes = [UInt8](data)
        var lineStart = 0
        func handle(_ line: ArraySlice<UInt8>) {
            if line.first == UInt8(ascii: "#") {
                if let s = current { out.append(s) }
                current = nil
                guard let y = asciiInt(line, 13, 17), let m = asciiInt(line, 18, 20), let d = asciiInt(line, 21, 23),
                      let h = asciiInt(line, 24, 26), (1...12).contains(m), (1...31).contains(d), (0...23).contains(h),
                      let nominal = UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h)) else { return }
                var release: Date?
                if let rel = asciiInt(line, 27, 31), rel != 9999, rel >= 0 {
                    var hh = rel / 100
                    let mm = rel % 100
                    if hh == 99 { hh = h }
                    if hh < 24, mm < 60, let r = UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hh, minute: mm)) {
                        release = r > nominal.addingTimeInterval(12 * 3600) ? r.addingTimeInterval(-86_400) : r
                    }
                }
                current = Sounding(nominal: nominal, release: release, records: [])
                return
            }
            guard current != nil, line.count >= 51 else { return }
            func num(_ a: Int, _ e: Int) -> Int? {
                guard let v = asciiInt(line, a, e), v != -9999, v != -8888 else { return nil }
                return v
            }
            let t = num(22, 27).map { Double($0) / 10 }
            let dpd = num(34, 39).map { Double($0) / 10 }
            let record = SoundingRecord(pressure: num(9, 15).flatMap { $0 > 0 ? Double($0) / 100 : nil },
                                        height: num(16, 21).map(Double.init), temperature: t,
                                        dewPoint: t.flatMap { t in dpd.map { t - $0 } },
                                        relativeHumidity: num(28, 33).map { Double($0) / 10 },
                                        windDirection: num(40, 45).map(Double.init), windSpeed: num(46, 51).map { Double($0) / 10 })
            current?.records.append(record)
        }
        for (i, b) in bytes.enumerated() where b == 0x0A {
            handle(bytes[lineStart..<i])
            lineStart = i + 1
        }
        if lineStart < bytes.count { handle(bytes[lineStart..<bytes.count]) }
        if let s = current { out.append(s) }
        return out
    }

    func profile(_ sounding: Sounding, station: AtmosphericProfile.Station) -> AtmosphericProfile? {
        let (levels, notes) = SoundingAssembly.levels(sounding.records)
        guard levels.count >= 3 else { return nil }
        return AtmosphericProfile(levels: levels, validTime: sounding.nominal,
                                  location: LatLon(latitude: station.latitude, longitude: station.longitude), sourceID: id,
                                  model: "\(station.name) \(station.wmo ?? station.id)", kind: .sounding, attribution: attribution,
                                  station: station, launchTime: sounding.release,
                                  notes: ["IGRA v2: \(sounding.records.count) mandatory and significant levels"] + notes)
    }
}

struct IGRAMonth: Sendable, Hashable {
    var year: Int
    var month: Int
    var start: Date
    var end: Date

    var key: Int { year * 100 + month }
    var name: String { String(format: "%04d-%02d", year, month) }
}

// MARK: - Zip

/// The minimum of the zip format needed for IGRA: the central directory's first entry (stored or deflated, no
/// zip64, no encryption) and a streaming inflate of it, line by line.
enum ZipArchive {
    struct Entry: Sendable {
        var name: String
        var method: Int
        var compressedSize: Int
        var uncompressedSize: Int
        var dataOffset: Int
    }

    static func firstEntry(_ url: URL) throws -> Entry {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw RadarDataError.fileSystem(path: url.path, reason: "cannot read") }
        defer { try? handle.close() }
        let size = Int(clamping: try handle.seekToEnd())
        let tailLength = min(size, 65_557)
        try handle.seek(toOffset: UInt64(size - tailLength))
        let tail = [UInt8](try handle.read(upToCount: tailLength) ?? Data())
        func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ b: [UInt8], _ i: Int) -> Int { u16(b, i) | u16(b, i + 2) << 16 }
        var eocd: Int?
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard let e = eocd else { throw EnvironmentError.corruptData("not a zip file (no end of central directory)") }
        let cdOffset = u32(tail, e + 16), cdSize = u32(tail, e + 12)
        guard cdOffset != 0xFFFF_FFFF, cdOffset + cdSize <= size, cdSize >= 46 else {
            throw EnvironmentError.unsupportedFormat("zip64 or damaged central directory")
        }
        try handle.seek(toOffset: UInt64(cdOffset))
        let cd = [UInt8](try handle.read(upToCount: cdSize) ?? Data())
        guard cd.count >= 46, u32(cd, 0) == 0x0201_4B50 else { throw EnvironmentError.corruptData("zip central directory signature") }
        let flags = u16(cd, 8), method = u16(cd, 10)
        let compressed = u32(cd, 20), uncompressed = u32(cd, 24)
        let nameLength = u16(cd, 28)
        let localOffset = u32(cd, 42)
        guard flags & 0x1 == 0 else { throw EnvironmentError.unsupportedFormat("encrypted zip entry") }
        guard method == 0 || method == 8 else { throw EnvironmentError.unsupportedFormat("zip compression method \(method)") }
        guard compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF, 46 + nameLength <= cd.count else {
            throw EnvironmentError.unsupportedFormat("zip64 entry")
        }
        let name = String(decoding: cd[46..<(46 + nameLength)], as: UTF8.self)
        try handle.seek(toOffset: UInt64(localOffset))
        let local = [UInt8](try handle.read(upToCount: 30) ?? Data())
        guard local.count == 30, u32(local, 0) == 0x0403_4B50 else { throw EnvironmentError.corruptData("zip local header signature") }
        let dataOffset = localOffset + 30 + u16(local, 26) + u16(local, 28)
        guard dataOffset + compressed <= size else { throw EnvironmentError.corruptData("zip entry beyond the file") }
        return Entry(name: name, method: method, compressedSize: compressed, uncompressedSize: uncompressed, dataOffset: dataOffset)
    }

    /// Inflates `entry` and calls `body` with each line (without the newline); `body` returns false to stop.
    static func inflateLines(_ url: URL, entry: Entry, _ body: (ArraySlice<UInt8>) throws -> Bool) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw RadarDataError.fileSystem(path: url.path, reason: "cannot read") }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(entry.dataOffset))
        var pending: [UInt8] = []
        var stop = false
        func feed(_ bytes: UnsafeBufferPointer<UInt8>) throws {
            var start = 0
            for i in 0..<bytes.count where bytes[i] == 0x0A {
                if pending.isEmpty {
                    let line = Array(bytes[start..<i])
                    if try !body(line[...]) { stop = true; return }
                } else {
                    pending.append(contentsOf: bytes[start..<i])
                    if try !body(pending[...]) { stop = true; return }
                    pending.removeAll(keepingCapacity: true)
                }
                start = i + 1
            }
            if start < bytes.count { pending.append(contentsOf: bytes[start..<bytes.count]) }
        }
        let chunk = 1 << 20
        var remaining = entry.compressedSize
        if entry.method == 0 {
            while remaining > 0 && !stop {
                let data = try handle.read(upToCount: min(chunk, remaining)) ?? Data()
                guard !data.isEmpty else { throw EnvironmentError.corruptData("zip entry truncated") }
                remaining -= data.count
                try data.withUnsafeBytes { try feed($0.bindMemory(to: UInt8.self)) }
            }
        } else {
            let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { stream.deallocate() }
            guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw EnvironmentError.corruptData("cannot start inflate")
            }
            defer { compression_stream_destroy(stream) }
            let source = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
            let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
            defer {
                source.deallocate()
                destination.deallocate()
            }
            stream.pointee.src_size = 0
            stream.pointee.src_ptr = UnsafePointer(source)
            var finished = false
            while !finished && !stop {
                if stream.pointee.src_size == 0 && remaining > 0 {
                    let data = try handle.read(upToCount: min(chunk, remaining)) ?? Data()
                    guard !data.isEmpty else { throw EnvironmentError.corruptData("zip entry truncated") }
                    data.copyBytes(to: source, count: data.count)
                    remaining -= data.count
                    stream.pointee.src_ptr = UnsafePointer(source)
                    stream.pointee.src_size = data.count
                }
                stream.pointee.dst_ptr = destination
                stream.pointee.dst_size = chunk
                let flags = remaining == 0 ? Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(stream, flags)
                let produced = chunk - stream.pointee.dst_size
                if produced > 0 { try feed(UnsafeBufferPointer(start: destination, count: produced)) }
                switch status {
                case COMPRESSION_STATUS_END: finished = true
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.pointee.src_size == 0 && remaining == 0 {
                        throw EnvironmentError.corruptData("zip deflate stream ended early")
                    }
                default: throw EnvironmentError.corruptData("zip deflate stream is damaged")
                }
                try Task.checkCancellation()
            }
        }
        if !stop && !pending.isEmpty { _ = try body(pending[...]) }
    }
}
