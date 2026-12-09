import Foundation
import RadarCore

// Environmental model data (phase 1a, data layer): the provider protocol, coverage verdicts with reasons, the
// registry and the ranked chooser, progress reporting, errors, and observed soundings as companions.
//
// Rules every provider follows: anonymous requests with the User-Agent "RadarView/0.1" and nothing personal in
// them; UTC throughout; cancellable async; pacing per service; readable errors carrying the service's own text;
// "no data for this time" is an error (`EnvironmentError.noData`), never an empty profile; no force unwraps or
// unchecked numeric conversions on network-derived values.
//
// Phase 2 (not built): US cases from NOAA NCEI THREDDS NCSS point CSV of the RAP 13 km (2012-05 onward) and RUC
// 20 km (2005 onward) analyses, ~5 KB per profile (docs/research/model-data.md §7.4). Its winds are grid-relative
// on a Lambert grid and must be rotated to earth-relative. It would rank above ERA5 for the US.

/// A provider of model (or reanalysis) columns.
public protocol EnvironmentSource: Sendable {
    /// Short id: "era5-arco", "open-meteo", "fmi-meps".
    var id: String { get }
    var name: String { get }
    /// Credit line to show with any value derived from this provider (panel, captions, MCP `credits`).
    var attribution: String { get }
    /// Grid spacing, m.
    var horizontalResolution: Double { get }
    /// Whether the provider has data at this place and time, decided offline from static rules and the last
    /// metadata seen (region, era, publication latency), with the reason.
    func coverage(at point: LatLon, time: Date, now: Date) -> EnvironmentCoverage
    /// The column at `point` and `time`, interpolated in space and linearly in time between the provider's two
    /// bracketing steps where it can. Throws `EnvironmentError.notCovered`/`.noData` instead of returning an empty
    /// profile. Cancellable; `progress` is called from any thread.
    func profile(at point: LatLon, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericProfile
    /// The provider's grid in `box` at `time` (sections, 3-D isotherms); nil when the provider has no grid access.
    func box(_ box: LatLonBox, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericBox?
    /// Fetches everything a case needs (an area over a time range, e.g. a loaded loop) in one planned pass, so the
    /// profile and box calls that follow are served from the cache. Providers without a planner do nothing.
    func prepare(_ box: LatLonBox, during interval: DateInterval, progress: EnvironmentProgressHandler?) async throws -> EnvironmentFetchReport
}

extension EnvironmentSource {
    public func profile(at point: LatLon, time: Date) async throws -> AtmosphericProfile {
        try await profile(at: point, time: time, progress: nil)
    }

    public func box(_ box: LatLonBox, time: Date) async throws -> AtmosphericBox? {
        try await self.box(box, time: time, progress: nil)
    }

    public func box(_ box: LatLonBox, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericBox? { nil }

    public func prepare(_ box: LatLonBox, during interval: DateInterval, progress: EnvironmentProgressHandler?) async throws -> EnvironmentFetchReport {
        EnvironmentFetchReport()
    }
}

/// Whether a provider has data at a place and time, and why (or why not).
public struct EnvironmentCoverage: Sendable, Hashable {
    public var isCovered: Bool
    /// The provider's preference here (higher wins; 0 when not covered). ERA5 80 for the past, FMI MEPS 90 for
    /// live Finland, Open-Meteo 50.
    public var rank: Int
    /// Covered: what is served ("ERA5 reanalysis, 0.25°, hourly (ERA5T, preliminary)"). Not covered: why
    /// ("ERA5 not yet available for the last 6 days (ERA5T ends 2026-12-03 23Z)").
    public var reason: String
    /// The span the provider serves at this place as of `now`, when known.
    public var available: DateInterval?

    public static func covered(rank: Int, _ reason: String, available: DateInterval? = nil) -> EnvironmentCoverage {
        EnvironmentCoverage(isCovered: true, rank: rank, reason: reason, available: available)
    }

    public static func notCovered(_ reason: String, available: DateInterval? = nil) -> EnvironmentCoverage {
        EnvironmentCoverage(isCovered: false, rank: 0, reason: reason, available: available)
    }
}

/// Progress of one fetch: requests and bytes so far against the plan.
public struct EnvironmentProgress: Sendable, Hashable {
    public var sourceID: String
    /// "metadata", "chunk headers", "blocks", "download", "parse".
    public var phase: String
    public var completed: Int
    public var total: Int
    public var bytes: Int64

    public var fraction: Double { total > 0 ? min(1, Double(completed) / Double(total)) : 0 }
}

public typealias EnvironmentProgressHandler = @Sendable (EnvironmentProgress) -> Void

/// What one planned fetch cost.
public struct EnvironmentFetchReport: Sendable, Hashable {
    /// Steps (hours × tiles, or soundings) served from the cache without a request.
    public var cached = 0
    /// Steps fetched.
    public var fetched = 0
    public var requests = 0
    public var bytes: Int64 = 0
    public var seconds: Double = 0
    public var notes: [String] = []

    public init(cached: Int = 0, fetched: Int = 0, requests: Int = 0, bytes: Int64 = 0, seconds: Double = 0, notes: [String] = []) {
        self.cached = cached
        self.fetched = fetched
        self.requests = requests
        self.bytes = bytes
        self.seconds = seconds
        self.notes = notes
    }
}

/// Failures of the environment layer that are not plain HTTP errors (those are `RadarDataError`).
public enum EnvironmentError: Error, LocalizedError, Sendable, Equatable {
    /// The provider does not serve this place or time; the text says why.
    case notCovered(String)
    /// The provider serves the place and era, but has no data for this request (a missing chunk, HTTP 204, no
    /// sounding launched).
    case noData(String)
    /// A format feature this reader does not implement (a Blosc codec, a Zarr filter, F order).
    case unsupportedFormat(String)
    /// Bytes that do not decode as announced.
    case corruptData(String)
    /// Values that fail a physical check (heights inconsistent with the hypsometric equation).
    case implausible(String)
    /// A request the provider will not serve as asked (a box too large, too many hours in one pass).
    case invalidRequest(String)

    public var errorDescription: String? {
        switch self {
        case .notCovered(let text): "Not covered: \(text)"
        case .noData(let text): "No data: \(text)"
        case .unsupportedFormat(let text): "Unsupported format: \(text)"
        case .corruptData(let text): "Corrupt data: \(text)"
        case .implausible(let text): "Implausible values: \(text)"
        case .invalidRequest(let text): "Invalid request: \(text)"
        }
    }
}

// MARK: - Registry and chooser

/// User choices about providers (e.g. switching Open-Meteo off: its free tier is for non-commercial use).
public struct EnvironmentSettings: Sendable, Hashable, Codable {
    public var disabledSources: Set<String>

    public init(disabledSources: Set<String> = []) { self.disabledSources = disabledSources }
}

/// One provider's standing for a place and time.
public struct EnvironmentRanking: Sendable {
    public var source: any EnvironmentSource
    public var coverage: EnvironmentCoverage
    public var disabled: Bool
}

/// The provider chosen for a place and time, with the reasoning to show.
public struct EnvironmentChoice: Sendable {
    /// Nil when nothing covers the place and time (the reason says why for each provider).
    public var source: (any EnvironmentSource)?
    /// One line: "ERA5: only source for 2009-06-28 15Z (FMI MEPS: …; Open-Meteo: …)".
    public var reason: String
    /// Every provider, best first: covering ones by rank, then the rest.
    public var rankings: [EnvironmentRanking]
}

/// The built-in environment providers.
public enum EnvironmentSources {
    /// FMI MEPS (live Finland), ERA5 (the past), Open-Meteo (recent days, 2021+ cross-check, live fallback).
    public static let all: [any EnvironmentSource] = [FMIMEPSSource.shared, ERA5Source.shared, OpenMeteoSource.shared]

    /// Radiosonde providers: FMI first (full resolution, cheap), IGRA v2 for the rest of the world.
    public static let soundingSources: [any SoundingSource] = [FMISoundingSource.shared, IGRASoundingSource.shared]

    public static func source(id: String) -> (any EnvironmentSource)? {
        all.first { $0.id == id }
    }

    /// Every provider's coverage at the place and time, best first.
    public static func rank(at point: LatLon, time: Date, now: Date = Date(), settings: EnvironmentSettings = EnvironmentSettings(),
                            sources: [any EnvironmentSource] = all) -> [EnvironmentRanking] {
        let rankings = sources.map { source in
            EnvironmentRanking(source: source, coverage: source.coverage(at: point, time: time, now: now),
                               disabled: settings.disabledSources.contains(source.id))
        }
        return rankings.enumerated().sorted { a, b in
            let ka = (a.element.coverage.isCovered && !a.element.disabled, a.element.coverage.rank)
            let kb = (b.element.coverage.isCovered && !b.element.disabled, b.element.coverage.rank)
            if ka.0 != kb.0 { return ka.0 }
            if ka.1 != kb.1 { return ka.1 > kb.1 }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// The best provider for the place and time, with a one-line reason built from every provider's verdict.
    public static func choose(at point: LatLon, time: Date, now: Date = Date(), settings: EnvironmentSettings = EnvironmentSettings(),
                              sources: [any EnvironmentSource] = all) -> EnvironmentChoice {
        let rankings = rank(at: point, time: time, now: now, settings: settings, sources: sources)
        let usable = rankings.filter { $0.coverage.isCovered && !$0.disabled }
        let when = EnvironmentFormat.hour(time)
        func why(_ r: EnvironmentRanking) -> String {
            r.disabled ? "\(r.source.name) switched off in the settings" : r.coverage.reason
        }
        guard let best = usable.first else {
            let reasons = rankings.map(why).joined(separator: "; ")
            return EnvironmentChoice(source: nil, reason: "No environmental data for \(when): \(reasons)", rankings: rankings)
        }
        // Sources that would normally rank above the chosen one but cannot serve: say why.
        let skipped = rankings.filter { !($0.coverage.isCovered && !$0.disabled) && nominalRank($0.source.id) > best.coverage.rank }
        var reason: String
        if usable.count == 1 {
            reason = "\(best.source.name): only source for \(when)"
            let others = rankings.filter { $0.source.id != best.source.id }.map(why)
            if !others.isEmpty { reason += " (" + others.joined(separator: "; ") + ")" }
        } else {
            reason = "\(best.source.name): " + (skipped.isEmpty ? best.coverage.reason : skipped.map(why).joined(separator: "; "))
            let next = usable.dropFirst().map(\.source.name)
            if !next.isEmpty { reason += "; also available: " + next.joined(separator: ", ") }
        }
        return EnvironmentChoice(source: best.source, reason: reason, rankings: rankings)
    }

    /// The rank a provider has where it is at its best (for saying why a usually-preferred one was passed over).
    static func nominalRank(_ id: String) -> Int {
        switch id {
        case FMIMEPSSource.sourceID: 90
        case ERA5Source.sourceID: 80
        case OpenMeteoSource.sourceID: 50
        default: 0
        }
    }

    // MARK: Soundings

    /// Observed soundings near a place and time, nearest first (distance and time offset combined: 150 km ≈ 3 h),
    /// at most one per station: the launch closest in time within `window`. FMI's stations are asked before IGRA's
    /// copy of the same station (matched on the WMO index). Soundings are companions to the model value: never
    /// blended into it.
    public static func nearestSoundings(to point: LatLon, time: Date, radiusKm: Double = 300, window: TimeInterval = 6 * 3600,
                                        maximumStations: Int = 3, sources: [any SoundingSource] = soundingSources,
                                        settings: EnvironmentSettings = EnvironmentSettings(),
                                        progress: EnvironmentProgressHandler? = nil) async throws -> [SoundingMatch] {
        var candidates: [(source: any SoundingSource, station: AtmosphericProfile.Station, distance: Double)] = []
        var seenWMO = Set<String>()
        var notes: [String] = []
        for source in sources where !settings.disabledSources.contains(source.id) {
            let stations: [AtmosphericProfile.Station]
            do {
                stations = try await source.stations(near: point, radiusKm: radiusKm, at: time)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                notes.append("\(source.name): \(error.localizedDescription)")
                continue
            }
            for station in stations {
                if let wmo = station.wmo.map(normalisedWMO) {
                    if seenWMO.contains(wmo) { continue }
                    seenWMO.insert(wmo)
                }
                let d = LatLon(latitude: station.latitude, longitude: station.longitude).distanceAndAzimuth(to: point).distance
                candidates.append((source, station, d))
            }
        }
        candidates.sort { $0.distance < $1.distance }
        var matches: [SoundingMatch] = []
        for candidate in candidates.prefix(max(0, maximumStations)) {
            try Task.checkCancellation()
            do {
                let profiles = try await candidate.source.soundings(station: candidate.station, around: time, window: window, progress: progress)
                guard let best = profiles.min(by: { abs($0.validTime.timeIntervalSince(time)) < abs($1.validTime.timeIntervalSince(time)) })
                else { continue }
                var profile = best
                let siteLocation = LatLon(latitude: candidate.station.latitude, longitude: candidate.station.longitude)
                profile.requestedLocation = point
                profile.requestedTime = time
                profile.distance = siteLocation.distanceAndAzimuth(to: point).distance
                profile.timeOffset = profile.validTime.timeIntervalSince(time)
                matches.append(SoundingMatch(profile: profile, distance: profile.distance, timeOffset: profile.timeOffset,
                                             sourceID: candidate.source.id))
            } catch is CancellationError {
                throw CancellationError()
            } catch EnvironmentError.noData {
                continue
            } catch {
                if matches.isEmpty && candidates.count == 1 { throw error }
                continue
            }
        }
        return matches.sorted { $0.score < $1.score }
    }

    static func normalisedWMO(_ text: String) -> String {
        let digits = text.filter(\.isNumber)
        return String(repeating: "0", count: max(0, 5 - digits.count)) + digits
    }
}

// MARK: - Soundings

/// A provider of observed radiosonde profiles.
public protocol SoundingSource: Sendable {
    /// "fmi-sounding", "igra".
    var id: String { get }
    var name: String { get }
    var attribution: String { get }
    /// Stations within `radiusKm` of `point` that may have launched around `time` (by their period of record).
    func stations(near point: LatLon, radiusKm: Double, at time: Date) async throws -> [AtmosphericProfile.Station]
    /// The station's soundings with nominal times within `window` of `time`, as profiles of kind `.sounding`;
    /// empty when none was launched.
    func soundings(station: AtmosphericProfile.Station, around time: Date, window: TimeInterval,
                   progress: EnvironmentProgressHandler?) async throws -> [AtmosphericProfile]
}

/// A sounding near the requested place and time.
public struct SoundingMatch: Sendable {
    public var profile: AtmosphericProfile
    /// m from the requested point to the launch site.
    public var distance: Double
    /// Nominal time − requested time, s.
    public var timeOffset: TimeInterval
    public var sourceID: String

    /// Ordering key: 150 km of distance weighs as much as 3 h of time.
    public var score: Double { distance / 150_000 + abs(timeOffset) / (3 * 3600) }
}
