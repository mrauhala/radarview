import Foundation
import RadarModel

// What the UI needs to know about each built-in source beyond `RadarSource`: how far back it keeps data (so
// a browser can be honest about a time range before asking), its attribution line per radar, short names,
// and site search. Pure values; no network.

/// How far back a source keeps volumes.
public struct SourceRetention: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// A fixed archive start (FMI: 2007).
        case archive(since: Date)
        /// Only the last `depth` seconds are kept.
        case rolling(depth: TimeInterval)
        /// The last `depth` seconds, plus monthly archives from `archiveSince` (MeteoGate).
        case rollingWithArchive(depth: TimeInterval, archiveSince: Date)
    }

    public var kind: Kind
    /// One line for the UI, e.g. "Last 24 hours only (rolling)".
    public var summary: String
    /// Typical delay from a volume's nominal time until it can be listed.
    public var publicationDelay: String

    /// The earliest time that can still be listed.
    public func earliest(now: Date) -> Date {
        switch kind {
        case .archive(let since): since
        case .rolling(let depth): now.addingTimeInterval(-depth)
        case .rollingWithArchive(_, let since): since
        }
    }

    /// Whether `interval` can be listed: fully, partly (with the reason), or not at all (with the reason).
    public func check(_ interval: DateInterval, now: Date, sourceName: String) -> RetentionCheck {
        if interval.start > now.addingTimeInterval(600) {
            return .unavailable("The range starts in the future (\(UTC.iso8601(interval.start)))")
        }
        let earliest = earliest(now: now)
        if interval.end < earliest {
            switch kind {
            case .archive(let since):
                return .unavailable("\(sourceName) archive starts \(UTC.dayPath(since).replacingOccurrences(of: "/", with: "-")): "
                                    + "nothing before that")
            case .rolling(let depth):
                return .unavailable("\(sourceName) keeps only the last \(Self.duration(depth)); the range ended "
                                    + "\(Self.duration(now.timeIntervalSince(interval.end))) ago")
            case .rollingWithArchive(_, let since):
                return .unavailable("\(sourceName) single-site archives start \(Self.month(since)); the range is older")
            }
        }
        if interval.start < earliest {
            return .partly("Only the part after \(UTC.iso8601(earliest)) is still available (\(summary.lowercased()))")
        }
        return .available
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let hours = Int((seconds / 3600).rounded())
        if seconds < 3600 { return "\(max(1, Int((seconds / 60).rounded()))) min" }
        if hours < 72 { return "\(hours) hours" }
        return "\(Int(seconds / 86_400)) days"
    }

    static func month(_ date: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month], from: date)
        let names = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
                     "November", "December"]
        return "\(names[safe: (c.month ?? 1) - 1] ?? "") \(c.year ?? 0)"
    }
}

public enum RetentionCheck: Sendable, Hashable {
    case available
    case partly(String)
    case unavailable(String)

    public var message: String? {
        switch self {
        case .available: nil
        case .partly(let text), .unavailable(let text): text
        }
    }
}

/// Static facts about the built-in sources, and what the configuration says about custom ones.
public enum SourceCatalog {
    /// Preferred order of the built-in sources when a place could be served by several: national services first.
    public static let builtInPreferenceOrder = ["fmi", "dwd", "smhi", "dmi", "meteogate", NEXRADSource.sourceID]

    /// The built-in order, then the custom sources in the order of the configuration.
    public static var preferenceOrder: [String] { builtInPreferenceOrder + CustomSourceRegistry.shared.sources.map(\.id) }

    /// The sources searched when none is named (a radar id of any source, the nearest radar to a place): the public
    /// ones, then the custom sources with a site table. One without a table would have to list its archive (a sign-in,
    /// days of listings) for every such search, and its radars have no position, so it is searched only when named.
    public static var implicitOrder: [String] {
        builtInPreferenceOrder + CustomSourceRegistry.shared.sources.filter(\.hasSiteTable).map(\.id)
    }

    /// `implicitOrder`, or only the named source.
    public static func searchOrder(named sourceID: String?) -> [String] {
        guard let sourceID else { return implicitOrder }
        return preferenceOrder.filter { $0 == sourceID }
    }

    /// "FMI", "DWD", …
    public static func shortName(_ sourceID: String) -> String {
        switch sourceID {
        case "fmi": "FMI"
        case "dmi": "DMI"
        case "smhi": "SMHI"
        case "dwd": "DWD"
        case MeteoGateSource.sourceID: "MeteoGate"
        case NEXRADSource.sourceID: "NEXRAD"
        case "local": "file"
        default: CustomSourceRegistry.shared.source(id: sourceID)?.shortName ?? sourceID
        }
    }

    public static func retention(_ sourceID: String) -> SourceRetention? {
        switch sourceID {
        case "fmi":
            SourceRetention(kind: .archive(since: utc(2007, 1, 1)),
                            summary: "Archive from 2007 (not every radar from the start)",
                            publicationDelay: "a volume every 5 min, listed about 6 min after its time")
        case "dmi":
            SourceRetention(kind: .rolling(depth: 180 * 86_400), summary: "Last 180 days (rolling)",
                            publicationDelay: "a volume every 5 min (240 km and 120 km scans alternate), 8–13 min after its time")
        case "smhi":
            SourceRetention(kind: .rolling(depth: 24 * 3600), summary: "Last 24 hours only (rolling)",
                            publicationDelay: "a volume every 5 min, listed 5–15 min after its time")
        case "dwd":
            SourceRetention(kind: .rolling(depth: 48 * 3600), summary: "Last 48 hours only (rolling)",
                            publicationDelay: "one file per sweep and moment, 15–80 s after the sweep")
        case MeteoGateSource.sourceID:
            SourceRetention(kind: .rollingWithArchive(depth: 48 * 3600, archiveSince: utc(2026, 1, 1)),
                            summary: "Last ~2 days (rolling), older single-site data in monthly archives from January 2026",
                            publicationDelay: "sweeps 1–2 min after they are scanned (FR up to 30 min)")
        case NEXRADSource.sourceID:
            SourceRetention(kind: .archive(since: utc(1991, 6, 5)),
                            summary: "Archive from June 1991 (most radars from the mid-1990s, TDWR later; gaps)",
                            publicationDelay: "a volume every 4–10 min, listed when it ends (5–10 min after its time); "
                                + "live sweeps from real-time chunks as they complete")
        default:
            CustomSourceRegistry.shared.source(id: sourceID)?.retention
        }
    }

    static func utc(_ y: Int, _ m: Int, _ d: Int) -> Date {
        UTC.calendar.date(from: DateComponents(year: y, month: m, day: d)) ?? .distantPast
    }
}

/// The data attribution to show with a volume: the provider's licence line; for MeteoGate, the provider of
/// that radar.
public enum SourceAttribution {
    public static func text(sourceID: String, siteID: String) -> String? {
        switch sourceID {
        case MeteoGateSource.sourceID:
            return MeteoGateSource.attribution(forSiteID: siteID)
        case "local", "":
            return nil
        default:
            return RadarSources.source(id: sourceID)?.attribution
        }
    }

    public static func text(for reference: VolumeReference) -> String? {
        text(sourceID: reference.sourceID, siteID: reference.siteID)
    }

    /// A local file's data credit, kept short: NEXRAD Level II → NOAA; an ODIM file → the national service of the
    /// country its `what/source` names (NOD, else RAD, starts with the country code); otherwise "Data: local file".
    public static func local(_ volume: RadarVolume) -> String {
        if volume.conventions.hasPrefix("NEXRAD") { return "Data: NOAA National Weather Service (NEXRAD Level II), local file" }
        var fields: [String: String] = [:]
        for part in volume.sourceDescription.split(separator: ",") {
            let pair = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, fields[pair[0].uppercased()] == nil { fields[pair[0].uppercased()] = pair[1] }
        }
        for code in [fields["NOD"], fields["RAD"]].compactMap({ $0 }) where code.count >= 2 {
            if let provider = MeteoGateSource.providers[String(code.prefix(2)).uppercased()] {
                return "Data: \(provider), local file"
            }
        }
        return "Data: local file"
    }

    /// Several sources' lines (a live volume assembled from MeteoGate sweeps and an FMI volume), de-duplicated.
    public static func combined(_ pairs: [(sourceID: String, siteID: String)]) -> String? {
        var seen = Set<String>()
        let lines = pairs.compactMap { text(sourceID: $0.sourceID, siteID: $0.siteID) }.filter { seen.insert($0).inserted }
        return lines.isEmpty ? nil : lines.joined(separator: " · ")
    }
}

/// Matching typed text against radar sites.
public enum SiteSearch {
    /// Case- and diacritic-insensitive form ("Utajärvi" → "utajarvi").
    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when `query` is empty or appears in the site's id, name or country name.
    public static func matches(_ query: String, _ site: RadarSite) -> Bool {
        let q = fold(query)
        guard !q.isEmpty else { return true }
        if site.id.contains(q) || fold(site.name).contains(q) { return true }
        if let country = MeteoGateSource.countryNames[String(site.id.prefix(2)).uppercased()] {
            return fold(country).contains(q)
        }
        return false
    }

    /// Great-circle distance in metres.
    public static func distance(latitude a: Double, longitude b: Double, toLatitude c: Double, longitude d: Double) -> Double {
        let r = 6_371_000.0
        let p1 = a * .pi / 180, p2 = c * .pi / 180
        let dp = (c - a) * .pi / 180, dl = (d - b) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }
}

extension MeteoGateSource {
    /// Country names by the two-letter code that starts every ORD node id.
    public static let countryNames: [String: String] = [
        "BE": "Belgium", "CH": "Switzerland", "CZ": "Czechia", "DE": "Germany", "DK": "Denmark", "EE": "Estonia",
        "ES": "Spain", "FI": "Finland", "FR": "France", "HR": "Croatia", "HU": "Hungary", "IE": "Ireland",
        "IS": "Iceland", "LT": "Lithuania", "MT": "Malta", "NL": "Netherlands", "NO": "Norway", "PL": "Poland",
        "RO": "Romania", "SE": "Sweden", "SK": "Slovakia", "SI": "Slovenia", "AT": "Austria", "PT": "Portugal",
        "LV": "Latvia", "GB": "United Kingdom", "IT": "Italy", "RS": "Serbia", "BG": "Bulgaria", "GR": "Greece",
    ]

    /// "Finland" for "fivih" (the country code that starts every ORD node id).
    public static func countryName(forSiteID id: String) -> String {
        let code = String(id.prefix(2)).uppercased()
        return countryNames[code] ?? code
    }
}
