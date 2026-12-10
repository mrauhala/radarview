import Foundation
import RadarCore

// What fetching a case's environment will cost, decided before anything is downloaded (phase 1b): the app asks once
// per case when a fetch is large, and fetches cached and cheap data without asking.

/// The expected cost of a fetch.
public struct EnvironmentCost: Sendable, Hashable {
    /// Estimated download (bytes); 0 when everything is cached.
    public var bytes: Int64
    /// Estimated time (s).
    public var seconds: Double
    /// Everything needed is in the disk cache.
    public var cached: Bool
    /// Small enough to fetch without asking (cached, or a few hundred kilobytes).
    public var cheap: Bool
    /// "about 160 MB, ~1 min (4 hours of ERA5 at 0.25°)", "cached", "≈ 0.2 MB".
    public var text: String

    public init(bytes: Int64, seconds: Double, cached: Bool, cheap: Bool, text: String) {
        self.bytes = bytes
        self.seconds = seconds
        self.cached = cached
        self.cheap = cheap
        self.text = text
    }

    public static let free = EnvironmentCost(bytes: 0, seconds: 0, cached: true, cheap: true, text: "cached")

    /// "160 MB", "0.2 MB".
    public static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000
        return mb >= 10 ? String(format: "%.0f MB", mb) : String(format: "%.1f MB", mb)
    }

    /// "~40 s", "~2 min".
    public static func duration(_ seconds: Double) -> String {
        seconds < 90 ? String(format: "~%.0f s", max(1, seconds)) : String(format: "~%.0f min", seconds / 60)
    }

    /// "~26–90 s", "~2–8 min".
    public static func duration(_ low: Double, _ high: Double) -> String {
        high < 90 ? String(format: "~%.0f–%.0f s", max(1, low), high)
            : String(format: "~%.0f–%.0f min", max(1, (low / 60).rounded(.down)), (high / 60).rounded(.up))
    }
}

public enum EnvironmentPlanner {
    /// ERA5 bytes per uncached hour of a radar's area (measured 35–70 MB for a point-hour, 48–63 MB for the Kuopio,
    /// Kankaanpää and Moore cases; a 500 km box costs about the same: a Blosc block holds ~91 whole rows of the globe).
    public static let era5BytesPerHour: Int64 = 55_000_000
    /// ERA5 seconds per uncached hour (measured 13–45 s; 18 s for an hour at Vihti, 10 Dec 2026), and the spread the
    /// cost text gives (a fetch that is not the only one on the link is slower).
    public static let era5SecondsPerHour = 25.0
    public static let era5SecondsPerHourRange: ClosedRange<Double> = 13...45
    /// Hours one ERA5 pass may fetch (`ERA5Source.prepare` refuses more than 72).
    public static let maximumERA5Hours = 48

    /// The area fetched for a radar: `reachKm` around it (capped at 250 km), as a lat/lon box.
    public static func box(around site: LatLon, reachKm: Double) -> LatLonBox {
        LatLonBox(centre: site, radiusKm: max(30, min(250, reachKm)))
    }

    /// The span fetched for volume times: their range widened to whole hours, cut to `maximumERA5Hours` around
    /// `focus` (the shown volume).
    public static func interval(times: [Date], focus: Date?) -> DateInterval? {
        guard var start = times.min(), var end = times.max() else { return nil }
        let half = Double(maximumERA5Hours) / 2 * 3600
        if let focus, end.timeIntervalSince(start) > 2 * half {
            start = max(start, focus.addingTimeInterval(-half))
            end = min(end, focus.addingTimeInterval(half))
        }
        return DateInterval(start: start, end: max(start, end))
    }

    /// The cost of `source` over `box` and `interval`: ERA5 from its offline plan (uncached hours × typical
    /// bytes); the point providers (Open-Meteo, MEPS) are cheap (one call of ~100–300 KB per day or run).
    public static func modelCost(_ source: any EnvironmentSource, box: LatLonBox, interval: DateInterval, now: Date = Date()) -> EnvironmentCost {
        if let era5 = source as? ERA5Source {
            let plan = era5.plan(box, during: interval, now: now)
            let variables = ERA5Source.pressureVariables.count + ERA5Source.surfaceVariables.count
            let missingHours = variables > 0 ? plan.chunks / variables : 0
            let hours = max(1, Int((interval.end.timeIntervalSince(interval.start) / 3600).rounded(.up)) + 1)
            guard missingHours > 0 else {
                return EnvironmentCost(bytes: 0, seconds: 1, cached: true, cheap: true, text: "cached (\(hours) hour\(hours == 1 ? "" : "s") of ERA5)")
            }
            let bytes = Int64(missingHours) * era5BytesPerHour
            let seconds = Double(missingHours) * era5SecondsPerHour
            return EnvironmentCost(bytes: bytes, seconds: seconds, cached: false, cheap: false,
                                   text: "about " + EnvironmentCost.megabytes(bytes) + ", "
                                       + EnvironmentCost.duration(Double(missingHours) * era5SecondsPerHourRange.lowerBound,
                                                                  Double(missingHours) * era5SecondsPerHourRange.upperBound)
                                       + " (\(missingHours) hour\(missingHours == 1 ? "" : "s") of ERA5 0.25° not cached)")
        }
        let days = max(1, Int((interval.end.timeIntervalSince(interval.start) / 86_400).rounded(.up)) + 1)
        let bytes = Int64(days) * 250_000
        return EnvironmentCost(bytes: bytes, seconds: Double(days) * 2, cached: false, cheap: true,
                               text: "≈ " + EnvironmentCost.megabytes(bytes) + " (\(source.name), \(days) request\(days == 1 ? "" : "s"))")
    }
}

extension IGRASoundingSource {
    /// Whether every month the soundings around `time` (± `window`) fall in is in the disk cache (no download).
    public func hasCachedSoundings(stationID: String, around time: Date, window: TimeInterval, now: Date = Date()) -> Bool {
        let months = Self.months(DateInterval(start: time.addingTimeInterval(-window), end: time.addingTimeInterval(window)))
        return !months.isEmpty && months.allSatisfy { month in
            let final = now.timeIntervalSince(month.end) > 10 * 86_400
            return cache.data(monthKey(stationID, month), maxAge: final ? nil : 86_400, now: now) != nil
        }
    }

    /// Size (bytes) of the station's period-of-record archive, from a HEAD request (nothing downloaded); nil when
    /// the server does not say. The first sounding of a station downloads it once (31–82 MB for long records).
    public func archiveSize(stationID: String) async -> Int64? {
        guard stationID.count == 11, stationID.allSatisfy({ $0.isLetter || $0.isNumber }),
              let url = try? RadarHTTP.url("\(base)/access/data-por/\(stationID)-data.txt.zip", query: []) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse,
              http.statusCode == 200 else { return nil }
        let length = http.expectedContentLength
        return length > 0 ? length : nil
    }
}

/// The sounding companions a case would fetch, and their cost.
public struct SoundingPlan: Sendable {
    public struct Station: Sendable {
        public var station: AtmosphericProfile.Station
        public var sourceID: String
        public var distance: Double
        public var cost: EnvironmentCost

        public init(station: AtmosphericProfile.Station, sourceID: String, distance: Double, cost: EnvironmentCost) {
            self.station = station
            self.sourceID = sourceID
            self.distance = distance
            self.cost = cost
        }
    }

    public var stations: [Station]
    public var cost: EnvironmentCost
    public var notes: [String]

    public init(stations: [Station], cost: EnvironmentCost, notes: [String]) {
        self.stations = stations
        self.cost = cost
        self.notes = notes
    }

    /// The stations `EnvironmentSources.nearestSoundings` would ask (same order and de-duplication), each with its
    /// cost: FMI's are cheap; IGRA's are free when the months are cached, else the station archive (HEAD-request size).
    public static func make(near point: LatLon, time: Date, radiusKm: Double, window: TimeInterval, maximumStations: Int,
                            settings: EnvironmentSettings, sources: [any SoundingSource] = EnvironmentSources.soundingSources,
                            now: Date = Date()) async -> SoundingPlan {
        var found: [Station] = []
        var seen = Set<String>()
        var notes: [String] = []
        for source in sources where !settings.disabledSources.contains(source.id) {
            do {
                for station in try await source.stations(near: point, radiusKm: radiusKm, at: time) {
                    if let wmo = station.wmo.map(EnvironmentSources.normalisedWMO) {
                        if seen.contains(wmo) { continue }
                        seen.insert(wmo)
                    }
                    let d = LatLon(latitude: station.latitude, longitude: station.longitude).distanceAndAzimuth(to: point).distance
                    found.append(Station(station: station, sourceID: source.id, distance: d,
                                         cost: EnvironmentCost(bytes: 30_000, seconds: 2, cached: false, cheap: true, text: "≈ 0.03 MB")))
                }
            } catch is CancellationError {
                break
            } catch {
                notes.append("\(source.name): \(error.localizedDescription)")
            }
        }
        found.sort { $0.distance < $1.distance }
        // IGRA archives are large: at most one station that needs one, the nearest, and only when no nearer station
        // is cheap; others only when cached.
        let igra = sources.first { $0.id == IGRASoundingSource.sourceID } as? IGRASoundingSource ?? IGRASoundingSource.shared
        var chosen: [Station] = []
        var archiveTaken = false
        for var candidate in found {
            guard chosen.count < max(0, maximumStations) else { break }
            if candidate.sourceID == IGRASoundingSource.sourceID {
                if igra.hasCachedSoundings(stationID: candidate.station.id, around: time, window: window, now: now) {
                    candidate.cost = .free
                } else if archiveTaken {
                    notes.append(String(format: "%@ (%.0f km) left out: its IGRA archive is not cached", candidate.station.name,
                                        candidate.distance / 1000))
                    continue
                } else if let nearer = chosen.first(where: { $0.cost.cheap }) {
                    notes.append(String(format: "%@ (%.0f km) left out: its IGRA archive is not cached and %@ (%.0f km) is nearer",
                                        candidate.station.name, candidate.distance / 1000, nearer.station.name, nearer.distance / 1000))
                    continue
                } else {
                    let size = await igra.archiveSize(stationID: candidate.station.id) ?? 60_000_000
                    candidate.cost = EnvironmentCost(bytes: size, seconds: Double(size) / 4_000_000, cached: false, cheap: false,
                                                     text: EnvironmentCost.megabytes(size) + " IGRA archive of " + candidate.station.name
                                                         + " (downloaded once; the months are kept)")
                    archiveTaken = true
                }
            }
            chosen.append(candidate)
        }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.cost.bytes }
        let cheap = chosen.allSatisfy(\.cost.cheap)
        let cached = chosen.allSatisfy(\.cost.cached)
        let text = chosen.isEmpty ? "no station within \(Int(radiusKm)) km"
            : cheap ? (cached ? "cached" : "≈ " + EnvironmentCost.megabytes(bytes))
            : chosen.filter { !$0.cost.cheap }.map(\.cost.text).joined(separator: "; ")
        return SoundingPlan(stations: chosen, cost: EnvironmentCost(bytes: bytes, seconds: chosen.reduce(0) { $0 + $1.cost.seconds },
                                                                     cached: cached, cheap: cheap, text: text),
                            notes: notes)
    }

    /// The planned stations' soundings nearest `time` within `window`, as `EnvironmentSources.nearestSoundings` makes
    /// them (nearest first by distance and time; a station without a launch in the window is left out).
    public func fetch(near point: LatLon, time: Date, window: TimeInterval, sources: [any SoundingSource] = EnvironmentSources.soundingSources,
                      progress: EnvironmentProgressHandler? = nil) async throws -> (matches: [SoundingMatch], notes: [String]) {
        var matches: [SoundingMatch] = []
        var notes = self.notes
        for planned in stations {
            try Task.checkCancellation()
            guard let source = sources.first(where: { $0.id == planned.sourceID }) else { continue }
            do {
                let profiles = try await source.soundings(station: planned.station, around: time, window: window, progress: progress)
                guard var profile = profiles.min(by: { abs($0.validTime.timeIntervalSince(time)) < abs($1.validTime.timeIntervalSince(time)) })
                else {
                    notes.append("\(planned.station.name): no launch within \(Int(window / 3600)) h")
                    continue
                }
                profile.requestedLocation = point
                profile.requestedTime = time
                profile.distance = planned.distance
                profile.timeOffset = profile.validTime.timeIntervalSince(time)
                matches.append(SoundingMatch(profile: profile, distance: profile.distance, timeOffset: profile.timeOffset,
                                             sourceID: planned.sourceID))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                notes.append("\(planned.station.name): \(error.localizedDescription)")
            }
        }
        return (matches.sorted { $0.score < $1.score }, notes)
    }
}
