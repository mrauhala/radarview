import Foundation

/// Reader for NEXRAD Level II (Archive II): WSR-88D and TDWR volumes from the NOAA/Unidata archive, local
/// files, and real-time chunks. Fills the same `RadarVolume` as `ODIMReader`.
///
/// **Inputs.** Message 31 volumes (2008 on, `AR2V0002`–`AR2V0008`), legacy Message 1 volumes (`ARCHIVE2`, 1991
/// to 2008), with or without the archive's gzip wrapper, with bzip2 LDM records or uncompressed messages; a
/// partial or complete set of real-time chunks (`read(chunks:)`).
///
/// **Speed.** Records are decompressed and indexed in parallel (one bzip2 stream per record, ≈ 80 per
/// volume), then every (sweep, moment) plane is filled in parallel straight from the decompressed records,
/// one pass, into page-aligned planes.
///
/// **Mapping to the model** (see `MomentEncoding`):
/// - Quantities: REF → `DBZH`, VEL → `VRADH`, SW → `WRADH`, ZDR → `ZDR`, PHI → `PHIDP`, RHO → `RHOHV`,
///   CFP → `CFP` (clutter filter power removed, dB). Velocity is positive away from the radar, as in ODIM.
/// - Codes are the Level II codes unchanged: 0 (below threshold) = undetect, 1 = range folded
///   (`MomentEncoding.rangeFoldedCode`), every other code a value, `gain = 1/scale`, `offset = −offset/scale`.
///   Except CFP, whose codes 0–7 are clutter-filter states (none, point filter, dual-pol-only filter), not
///   powers and not range folding: they become undetect, and CFP has no range-folded state.
///   Gates beyond a moment's own range (VEL ends at 300 km where REF goes to 460 km) are nodata. A 16-bit
///   code 65535 (never seen) becomes 65534 so that it stays a value.
/// - Sweeps: one per elevation cut, in scan order (`sourceIndex`), so split cuts (surveillance CS, then
///   Doppler CD at the same angle) and SAILS/MRLE repeats of the lowest angles are separate sweeps with their
///   own times. The elevation is the coverage pattern's angle for the cut (Message 5; legacy files: the
///   nominal angle of VCP 11/12/21/121/31/32, else the measured median), the measured range is in
///   `attributes["measuredElevation"]`. Rays are sorted by azimuth, `firstRayIndex` is the first radial
///   scanned, azimuths are measured (centre ± half the azimuthal spacing).
/// - Moments of one cut share one range grid when their gate spacings agree and their first gates differ
///   by whole gates: the grid spans all of them and each moment is nodata outside its own gates. Moments with
///   another spacing (legacy Message 1: 1 km reflectivity, 250 m velocity) become a second sweep of the same
///   cut, so the model's one-geometry-per-sweep holds without resampling.
/// - Range: Level II gives the centre of the first gate; `rangeStart` is its near edge. Gates whose near
///   edge would lie behind the antenna (legacy and TDWR files put the first gate centre at or before 0 m)
///   are dropped instead of shifting the grid.
/// - Per-ray elevations are not filled in: the WSR-88D's elevation settles by 0.2–0.4° at the start of a cut,
///   which `Sweep.isTerrainFollowing` would mistake for a terrain-following scan.
///
/// Damaged input: a record that does not decompress, a radial with impossible values, or a file cut short
/// lose only what they contain; the count is in the volume's attributes (`corruptRecords`, `skippedRadials`,
/// `truncated`). Only input that yields no radial at all throws, or a legacy file of a radar that is not in
/// the built-in table and carries no location.
public enum NEXRADReader {

    public struct Options: Sendable, Hashable {
        /// Keep sweeps whose first or last radial is missing (a file cut short, a volume still being scanned).
        /// The live feed turns this off: a sweep is published only once it is complete.
        public var keepIncompleteSweeps: Bool

        public init(keepIncompleteSweeps: Bool = true) {
            self.keepIncompleteSweeps = keepIncompleteSweeps
        }
    }

    /// Reads a Level II file (gzip-wrapped or not). `quantities == nil` loads every moment.
    public static func read(url: URL, quantities: Set<Quantity>? = nil, options: Options = Options()) throws -> RadarVolume {
        let buffer = try ByteBuffer.read(contentsOf: url, limit: ArchiveIIContainer.inflateLimit)
        let name = url.lastPathComponent
        return try decode([Input(buffer: buffer, name: name)], quantities: quantities, options: options,
                          siteHint: parseArchiveFileName(name)?.icao ?? siteHint(fromPath: url),
                          timeHint: parseArchiveFileName(name)?.time)
    }

    /// Reads a Level II file from memory (copied). `siteID` places legacy files, which carry no radar id.
    public static func read(data: Data, quantities: Set<Quantity>? = nil, options: Options = Options(),
                            siteID: String? = nil) throws -> RadarVolume {
        try decode([Input(buffer: ByteBuffer.copy(of: data), name: "<in-memory Level II>")], quantities: quantities,
                   options: options, siteHint: siteID?.uppercased(), timeHint: nil)
    }

    /// Reads real-time chunks of one volume (`YYYYMMDD-HHMMSS-NNN-{S,I,E}`, all or some of them). Chunks are
    /// ordered by their sequence number when every name parses, otherwise taken in the given order. A chunk
    /// that cannot be read is skipped (`attributes["unreadableChunks"]`); throws only when none can be.
    ///
    /// `options == nil`: a volume still being scanned (no end chunk `…-E` among the names) keeps only its
    /// complete sweeps, so a sweep is never published half-scanned; a finished volume keeps everything.
    public static func read(chunks: [URL], quantities: Set<Quantity>? = nil, options: Options? = nil) throws -> RadarVolume {
        let ordered = orderedChunks(chunks)
        let options = options ?? Options(keepIncompleteSweeps: !isChunkSet(chunks) || containsEndChunk(chunks))
        var inputs: [Input] = []
        var failures = 0
        var firstError: (any Error)?
        for url in ordered {
            do {
                inputs.append(Input(buffer: try ByteBuffer.read(contentsOf: url, limit: ArchiveIIContainer.inflateLimit),
                                    name: url.lastPathComponent))
            } catch {
                failures += 1
                firstError = firstError ?? error
            }
        }
        guard !inputs.isEmpty else { throw firstError ?? NEXRADError.noRadials("no chunks") }
        let time = ordered.lazy.compactMap { parseChunkName($0.lastPathComponent)?.volumeTime }.first
        var volume = try decode(inputs, quantities: quantities, options: options,
                                siteHint: ordered.lazy.compactMap { siteHint(fromPath: $0) }.first, timeHint: time)
        volume.attributes["chunks"] = String(inputs.count)
        if failures > 0 { volume.attributes["unreadableChunks"] = String(failures) }
        return volume
    }

    /// Chunks held in memory, in scan order.
    public static func read(chunkData: [Data], quantities: Set<Quantity>? = nil, options: Options = Options(),
                            siteID: String? = nil) throws -> RadarVolume {
        let inputs = try chunkData.enumerated().map { Input(buffer: try ByteBuffer.copy(of: $1), name: "chunk \($0 + 1)") }
        guard !inputs.isEmpty else { throw NEXRADError.noRadials("no chunks") }
        return try decode(inputs, quantities: quantities, options: options, siteHint: siteID?.uppercased(), timeHint: nil)
    }

    // MARK: Format detection

    /// True when the file starts like Level II: an Archive II header, a real-time chunk (bzip2 LDM record) or
    /// gzip. Reads 8 bytes. Used by `ODIMReader.read(url:)` to hand Level II files over.
    public static func isLevelII(url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var prefix = [UInt8](repeating: 0, count: 8)
        let n = prefix.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 8) }
        guard n >= 4 else { return false }
        return prefix.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return ArchiveIIContainer.looksLikeLevelII(BigEndianBytes(base: base, count: n))
        }
    }

    /// True when `data` starts like Level II (see `isLevelII(url:)`).
    public static func isLevelII(data: Data) -> Bool {
        data.prefix(8).withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 4 else { return false }
            return ArchiveIIContainer.looksLikeLevelII(BigEndianBytes(base: base, count: raw.count))
        }
    }

    // MARK: Names

    /// The canonical quantity for a Level II moment name.
    public static func quantity(forMoment name: String) -> Quantity {
        switch name.trimmingCharacters(in: .whitespaces).uppercased() {
        case "REF": .dbzh
        case "VEL": .vradh
        case "SW": .wradh
        case "ZDR": .zdr
        case "PHI": .phidp
        case "RHO": .rhohv
        case "CFP": .cfp
        case let other: Quantity(other)
        }
    }

    /// `KTLX20130520_200356_V06.gz`, `KTLX19990503_233134.gz`, `TDFW20261208_000334_V08` → radar id and volume
    /// start. Nil for anything else (model data `…_MDM`, `….001` duplicates).
    public static func parseArchiveFileName(_ name: String) -> (icao: String, time: Date, version: String?)? {
        var stem = Substring(name)
        if stem.hasSuffix(".gz") { stem = stem.dropLast(3) }
        let bytes = Array(stem.utf8)
        guard bytes.count == 19 || bytes.count == 23 else { return nil }
        func isUpperAlnum(_ b: UInt8) -> Bool { (0x41...0x5a).contains(b) || (0x30...0x39).contains(b) }
        func isDigit(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) }
        guard bytes[0..<4].allSatisfy(isUpperAlnum), bytes[4..<12].allSatisfy(isDigit), bytes[12] == 0x5f,
              bytes[13..<19].allSatisfy(isDigit) else { return nil }
        var version: String?
        if bytes.count == 23 {
            guard bytes[19] == 0x5f, bytes[20] == 0x56, bytes[21..<23].allSatisfy(isDigit) else { return nil }
            version = String(decoding: bytes[20..<23], as: UTF8.self)
        }
        func number(_ range: Range<Int>) -> Int { bytes[range].reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        var components = DateComponents()
        components.year = number(4..<8); components.month = number(8..<10); components.day = number(10..<12)
        components.hour = number(13..<15); components.minute = number(15..<17); components.second = number(17..<19)
        guard let month = components.month, (1...12).contains(month), let day = components.day, (1...31).contains(day),
              let hour = components.hour, hour < 24, let minute = components.minute, minute < 60,
              let second = components.second, second < 61,
              let date = utcCalendar.date(from: components), utcCalendar.component(.day, from: date) == day else { return nil }
        return (String(decoding: bytes[0..<4], as: UTF8.self), date, version)
    }

    /// A real-time chunk name, `20261209-005741-001-S`.
    public struct ChunkName: Sendable, Hashable {
        public var volumeTime: Date
        public var sequence: Int
        /// "S" (start: volume header and metadata), "I" (intermediate), "E" (end of volume).
        public var kind: Character
    }

    public static func parseChunkName(_ name: String) -> ChunkName? {
        let fields = name.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0].count == 8, fields[1].count == 6, (1...4).contains(fields[2].count),
              fields[3].count == 1, let kind = fields[3].first, "SIE".contains(kind),
              let sequence = Int(fields[2]), sequence > 0,
              let parsed = parseArchiveFileName("XXXX" + fields[0] + "_" + fields[1]) else { return nil }
        return ChunkName(volumeTime: parsed.time, sequence: sequence, kind: kind)
    }

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        return calendar
    }()

    /// True when every name is a real-time chunk name (`20261209-005741-001-S`).
    public static func isChunkSet(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { parseChunkName($0.lastPathComponent) != nil }
    }

    /// True when the end-of-volume chunk (`…-E`) is among `urls`.
    public static func containsEndChunk(_ urls: [URL]) -> Bool {
        urls.contains { parseChunkName($0.lastPathComponent)?.kind == "E" }
    }

    /// Chunks by (volume time, sequence) when every name parses; otherwise as given.
    static func orderedChunks(_ urls: [URL]) -> [URL] {
        let parsed = urls.map { ($0, parseChunkName($0.lastPathComponent)) }
        guard parsed.allSatisfy({ $0.1 != nil }) else { return urls }
        return parsed.sorted { a, b in
            guard let x = a.1, let y = b.1 else { return false }
            return (x.volumeTime, x.sequence) < (y.volumeTime, y.sequence)
        }.map(\.0)
    }

    /// The radar id from a chunk path `…/KTLX/123/<chunk>` (or a cache path `…/ktlx/<chunk>`).
    static func siteHint(fromPath url: URL) -> String? {
        let components = url.pathComponents
        for candidate in components.reversed().dropFirst().prefix(2).map({ $0.uppercased() }) {
            let bytes = Array(candidate.utf8)
            if bytes.count == 4, bytes.allSatisfy({ (0x41...0x5a).contains($0) || (0x30...0x39).contains($0) }),
               bytes.contains(where: { (0x41...0x5a).contains($0) }) {
                return candidate
            }
        }
        return nil
    }
}

extension NEXRADReader {
    /// A radar of the reader's built-in location table, which places files without a VOL block (legacy
    /// Message 1). The same radars as RadarData's `nexrad-sites.json`.
    public struct KnownSite: Sendable, Hashable {
        public let icao: String
        /// "Oklahoma City, OK".
        public let name: String
        public let latitude: Double
        public let longitude: Double
        /// Antenna height above MSL, metres.
        public let height: Double
        public let isTDWR: Bool
    }

    /// The built-in location table, by ICAO id.
    public static let knownSites: [KnownSite] = NEXRADSiteLocations.table.map { icao, entry in
        KnownSite(icao: icao, name: entry.name, latitude: entry.latitude, longitude: entry.longitude, height: entry.height,
                  isTDWR: entry.isTDWR)
    }.sorted { $0.icao < $1.icao }
}

extension Quantity {
    /// NEXRAD clutter filter power removed (dB).
    public static let cfp = Quantity("CFP")
}
