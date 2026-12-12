import Foundation
import RadarModel

/// One file of a volume that is published as several files (DWD: one per sweep and quantity; MeteoGate:
/// one per sweep, or one per quantity). The hints come from the listing or announcement and are not
/// authoritative: the files themselves say what they contain.
public struct VolumePart: Sendable, Hashable, Codable {
    /// Remote https URL or local file URL.
    public var url: URL
    /// Size in bytes, if the listing said so.
    public var byteCount: Int?
    /// Quantities the file is expected to hold (canonical names), if known.
    public var quantities: [Quantity]
    /// Elevations (degrees) of the sweeps the file is expected to hold, if known.
    public var elevations: [Double]
    /// Position of the sweep in the scan strategy (DWD: 0-based sweep number `NN`), if known.
    public var sweepIndex: Int?
    /// Sweep time from the listing or announcement (DWD: sweep end; ORD: the key or announced time), UTC.
    public var time: Date?
    /// Distinguishes successive objects published under the same URL (ORD's FMI 0.7° key is written twice
    /// per volume). When set, the download is cached under its own name.
    public var revision: String?

    public init(url: URL, byteCount: Int? = nil, quantities: [Quantity] = [], elevations: [Double] = [],
                sweepIndex: Int? = nil, time: Date? = nil, revision: String? = nil) {
        self.url = url; self.byteCount = byteCount; self.quantities = quantities; self.elevations = elevations
        self.sweepIndex = sweepIndex; self.time = time; self.revision = revision
    }
}

/// One downloadable (or local) radar volume, as listed by a `RadarSource`: a single file (`url`), or several
/// files (`parts`) that `VolumeStore.volume(for:)` downloads and merges into one `RadarVolume`.
public struct VolumeReference: Sendable, Hashable, Identifiable {
    /// Unique and stable: the URL string for single files; for multi-part volumes
    /// `<source>/<site>/<label>/<nominal time>`, which stays the same while parts are added.
    public var id: String
    /// "fmi", "dmi", "smhi", "dwd", "meteogate", "nexrad", "local".
    public var sourceID: String
    /// ODIM node id, e.g. "fivih", "dkbor".
    public var siteID: String
    /// Nominal (scan start) time, UTC.
    public var nominalTime: Date
    /// Remote https URL or local file URL. For a multi-part volume, the first part's URL.
    public var url: URL
    /// Size in bytes, if the listing said so. For a multi-part volume, the sum of the known part sizes.
    public var byteCount: Int?
    /// Short extra label, e.g. "fullRange" / "doppler" for DMI, "volume" / "precip" for DWD, otherwise "".
    public var label: String
    /// The files of a multi-part volume, in scan order where known. Empty for a single-file volume.
    public var parts: [VolumePart]
    /// How many parts a complete volume has, when the source knows (nil: unknown).
    public var expectedPartCount: Int?
    /// False while a source knows that parts are still to come (a volume being scanned or uploaded).
    /// Single-file volumes are always complete.
    public var isComplete: Bool

    public init(id: String? = nil, sourceID: String, siteID: String, nominalTime: Date, url: URL,
                byteCount: Int? = nil, label: String = "") {
        self.id = id ?? url.absoluteString
        self.sourceID = sourceID
        self.siteID = siteID
        self.nominalTime = nominalTime
        self.url = url
        self.byteCount = byteCount
        self.label = label
        self.parts = []
        self.expectedPartCount = nil
        self.isComplete = true
    }

    /// A multi-part volume. `parts` must not be empty; `isComplete` defaults to "at least
    /// `expectedPartCount` parts" (true when that is unknown).
    public init(id: String? = nil, sourceID: String, siteID: String, nominalTime: Date, parts: [VolumePart],
                expectedPartCount: Int? = nil, isComplete: Bool? = nil, label: String = "") {
        precondition(!parts.isEmpty, "a multi-part volume needs at least one part")
        self.id = id ?? Self.multiPartID(sourceID: sourceID, siteID: siteID, label: label, nominalTime: nominalTime)
        self.sourceID = sourceID
        self.siteID = siteID
        self.nominalTime = nominalTime
        self.url = parts[0].url
        let sizes = parts.compactMap(\.byteCount)
        self.byteCount = sizes.isEmpty ? nil : sizes.reduce(0, +)
        self.label = label
        self.parts = parts
        self.expectedPartCount = expectedPartCount
        self.isComplete = isComplete ?? expectedPartCount.map { parts.count >= $0 } ?? true
    }

    static func multiPartID(sourceID: String, siteID: String, label: String, nominalTime: Date) -> String {
        "\(sourceID)/\(siteID)/\(label)/\(UTC.iso8601(nominalTime))"
    }

    /// True when the volume is published as several files.
    public var isMultiPart: Bool { !parts.isEmpty }

    /// The radar's id as its source gives it, for volumes whose files carry no network id (IRIS RAW:
    /// `IRISReader.adoptingSiteID`); "" for files opened directly, which keep the id their file gives.
    public var sourceSiteID: String { sourceID == "local" ? "" : siteID }

    /// The files to fetch: `parts`, or the single `url` as one part.
    public var allParts: [VolumePart] {
        parts.isEmpty ? [VolumePart(url: url, byteCount: byteCount)] : parts
    }

    /// A reference to a file on disk. `VolumeStore` returns its URL unchanged.
    public static func local(_ fileURL: URL, siteID: String = "", nominalTime: Date = Date(timeIntervalSince1970: 0)) -> VolumeReference {
        VolumeReference(sourceID: "local", siteID: siteID, nominalTime: nominalTime, url: fileURL)
    }

    /// Several files on disk read as one volume (e.g. DWD sweeps saved locally).
    public static func local(_ fileURLs: [URL], siteID: String = "", nominalTime: Date = Date(timeIntervalSince1970: 0)) -> VolumeReference {
        guard fileURLs.count > 1, let first = fileURLs.first else {
            return .local(fileURLs.first ?? URL(fileURLWithPath: "/"), siteID: siteID, nominalTime: nominalTime)
        }
        return VolumeReference(id: "local/" + fileURLs.map(\.path).joined(separator: "|"), sourceID: "local",
                               siteID: siteID, nominalTime: nominalTime,
                               parts: [VolumePart(url: first)] + fileURLs.dropFirst().map { VolumePart(url: $0) })
    }
}

/// A provider of radar volumes: a list of sites, and per site the volumes available in a time range.
public protocol RadarSource: Sendable {
    var id: String { get }
    var name: String { get }
    /// Licence/attribution line to show in the UI.
    var attribution: String { get }
    func sites() async throws -> [RadarSite]
    /// Volumes for a site whose nominal time lies in `interval`, sorted ascending by time.
    func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference]
    /// The newest `count` volumes, sorted ascending by time.
    func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference]
}

/// The remote sources: the built-in ones, then the custom sources the user configured (`CustomSourceRegistry`).
public enum RadarSources {
    public static let builtIn: [any RadarSource] = [FMISource(), DMISource(), SMHISource(), DWDSource(), MeteoGateSource(),
                                                    NEXRADSource()]

    /// Built-in sources first, then the configured custom sources (read at each call: the configuration can change).
    public static var all: [any RadarSource] { builtIn + CustomSourceRegistry.shared.sources }

    /// The source with the given id ("fmi", "dmi", or a custom source's id), if any.
    public static func source(id: String) -> (any RadarSource)? {
        builtIn.first { $0.id == id } ?? CustomSourceRegistry.shared.source(id: id)
    }
}

/// Errors thrown by RadarData.
public enum RadarDataError: Error, LocalizedError, Sendable, Equatable {
    /// The server answered with a non-2xx status. `detail` is a short excerpt of the body, if any.
    case httpStatus(code: Int, url: URL, detail: String)
    /// The response was not HTTP or could not be read.
    case invalidResponse(url: URL, reason: String)
    /// A listing or index document could not be parsed.
    case malformedListing(source: String, reason: String)
    /// The site is not served by this source.
    case unknownSite(source: String, siteID: String)
    /// A local file operation failed.
    case fileSystem(path: String, reason: String)
    /// The basemap resource is missing or malformed.
    case basemap(reason: String)

    public var errorDescription: String? {
        switch self {
        case let .httpStatus(code, url, detail):
            let reason = HTTPURLResponse.localizedString(forStatusCode: code)
            return "HTTP \(code) (\(reason)) for \(url.absoluteString)" + (detail.isEmpty ? "" : ": \(detail)")
        case let .invalidResponse(url, reason):
            return "Invalid response from \(url.absoluteString): \(reason)"
        case let .malformedListing(source, reason):
            return "Could not read the \(source) listing: \(reason)"
        case let .unknownSite(source, siteID):
            return "Site \"\(siteID)\" is not available from \(source)"
        case let .fileSystem(path, reason):
            return "File error at \(path): \(reason)"
        case let .basemap(reason):
            return "Basemap: \(reason)"
        }
    }
}

// MARK: - UTC time helpers

enum UTC {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()

    /// Parses "YYYYMMDDHHMM" (exactly 12 ASCII digits) as a UTC date.
    static func date(compact text: some StringProtocol) -> Date? {
        let digits = Array(text.utf8)
        guard digits.count == 12, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        func number(_ range: Range<Int>) -> Int {
            digits[range].reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        var components = DateComponents()
        components.year = number(0..<4)
        components.month = number(4..<6)
        components.day = number(6..<8)
        components.hour = number(8..<10)
        components.minute = number(10..<12)
        guard let month = components.month, (1...12).contains(month),
              let day = components.day, (1...31).contains(day),
              let hour = components.hour, hour < 24,
              let minute = components.minute, minute < 60,
              let date = calendar.date(from: components) else { return nil }
        // Reject dates the calendar silently rolled over (e.g. 31 February).
        guard calendar.component(.day, from: date) == day else { return nil }
        return date
    }

    /// Start of the UTC day containing `date`.
    static func startOfDay(_ date: Date) -> Date {
        calendar.startOfDay(for: date)
    }

    /// "YYYY/MM/DD" of the UTC day containing `date`.
    static func dayPath(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d/%02d/%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// ISO 8601 with a `Z` suffix and whole seconds, e.g. "2026-12-08T18:10:00Z".
    static func iso8601(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// Parses ISO 8601 with or without fractional seconds.
    static func parseISO8601(_ text: String) -> Date? {
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle()) { return date }
        return try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}
