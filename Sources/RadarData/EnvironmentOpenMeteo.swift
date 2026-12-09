import Foundation
import RadarCore

/// Open-Meteo's historical-forecast API (the first hours of successive model runs stitched into an hourly series)
/// for the days ERA5 has not reached yet, a second opinion from 2021 on, and its forecast API as the live fallback
/// outside Finland. Keyless.
///
/// Terms (open-meteo.com/en/terms, checked 2026-12-09): data CC BY 4.0; the free API is for non-commercial use
/// only, 600 calls/min, 5 000/h, 10 000/day; a call with many variables counts as several (per 10 variables). A
/// profile here is one call of ~90 variables (≈ 9 counted calls) for one UTC day, cached on disk. The provider can be
/// switched off (`EnvironmentSettings.disabledSources`, id "open-meteo"), e.g. for commercial use without a plan.
///
/// Model by date: ECMWF IFS 0.25° from 2024-02-03, NOAA GFS from 2021-03-23 (no pressure levels before that, in any
/// Open-Meteo model). The column is the nearest grid cell (Open-Meteo does not interpolate); its distance from the
/// requested point is in the profile.
public struct OpenMeteoSource: EnvironmentSource {
    public static let sourceID = "open-meteo"
    public static let shared = OpenMeteoSource()

    public let id = OpenMeteoSource.sourceID
    public let name = "Open-Meteo"
    public var attribution: String { "Weather data by Open-Meteo.com (CC BY 4.0); model: ECMWF IFS / NOAA GFS" }
    public let horizontalResolution = 25_000.0

    static let levels: [Int] = [1000, 975, 950, 925, 900, 850, 800, 700, 600, 500, 400, 300, 250, 200, 150, 100]
    static let pacer = RequestPacer(limit: 30, per: 60)

    /// A model of the historical-forecast API.
    struct Model: Sendable, Hashable {
        var id: String
        var label: String
        var since: Date
        var resolution: Double
    }

    static let models: [Model] = [
        Model(id: "ecmwf_ifs025", label: "ECMWF IFS 0.25°", since: date(2024, 2, 3), resolution: 25_000),
        Model(id: "gfs_seamless", label: "NOAA GFS", since: date(2021, 3, 23), resolution: 25_000),
    ]

    static func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        UTC.calendar.date(from: DateComponents(year: y, month: m, day: d)) ?? Date(timeIntervalSince1970: 0)
    }

    public var session: URLSession
    public var cache: EnvironmentCache
    public var historicalBase: String
    public var forecastBase: String
    var retryDelays: [Duration]

    public init(session: URLSession = RadarHTTP.session, cache: EnvironmentCache = .shared,
                historicalBase: String = "https://historical-forecast-api.open-meteo.com/v1/forecast",
                forecastBase: String = "https://api.open-meteo.com/v1/forecast") {
        self.session = session
        self.cache = cache
        self.historicalBase = historicalBase
        self.forecastBase = forecastBase
        retryDelays = [.seconds(2), .seconds(6)]
    }

    static func model(for time: Date) -> Model? { models.first { time >= $0.since } }

    public func coverage(at point: LatLon, time: Date, now: Date) -> EnvironmentCoverage {
        let span = DateInterval(start: Self.models.last?.since ?? now, end: now.addingTimeInterval(7 * 86_400))
        guard let model = Self.model(for: time) else {
            return .notCovered("Open-Meteo has no pressure levels before \(EnvironmentFormat.hour(span.start).prefix(10))", available: span)
        }
        guard time <= span.end else { return .notCovered("Open-Meteo forecasts reach 7 days ahead", available: span) }
        let what = time > now ? "forecast" : "historical forecast (first hours of successive runs, not an analysis)"
        return .covered(rank: 50, "Open-Meteo \(model.label) \(what)", available: span)
    }

    public func profile(at point: LatLon, time: Date, progress: EnvironmentProgressHandler?) async throws -> AtmosphericProfile {
        let now = Date()
        let coverage = coverage(at: point, time: time, now: now)
        guard coverage.isCovered, let model = Self.model(for: time) else { throw EnvironmentError.notCovered(coverage.reason) }
        let hours = ERA5Hours.bracketing(time).map(ERA5Hours.date)
        guard !hours.isEmpty else { throw EnvironmentError.invalidRequest("Open-Meteo: invalid time") }
        var days: [Date: OpenMeteoDay] = [:]
        for hour in hours {
            let day = UTC.startOfDay(hour)
            if days[day] == nil {
                days[day] = try await fetchDay(point, day: day, model: model, now: now, progress: progress)
            }
        }
        var profiles: [AtmosphericProfile] = []
        for hour in hours {
            guard let day = days[UTC.startOfDay(hour)], let p = day.profile(at: hour, requested: point, requestedTime: time, model: model, now: now) else {
                throw EnvironmentError.noData("Open-Meteo \(model.label) has no pressure-level values for \(EnvironmentFormat.hour(hour))")
            }
            profiles.append(p)
        }
        guard var profile = profiles.first else { throw EnvironmentError.noData("Open-Meteo: no hours") }
        if profiles.count == 2 {
            guard let mixed = AtmosphericProfile.interpolate(profiles[0], profiles[1], at: time) else {
                throw EnvironmentError.noData("Open-Meteo: the two hours around \(EnvironmentFormat.hour(time)) could not be matched")
            }
            profile = mixed
        }
        profile.timeOffset = profile.validTime.timeIntervalSince(time)
        return profile
    }

    /// One UTC day of hourly values at the point (cached: days that ended more than 2 days ago forever, others 1 h).
    func fetchDay(_ point: LatLon, day: Date, model: Model, now: Date, progress: EnvironmentProgressHandler?) async throws -> OpenMeteoDay {
        let lat = String(format: "%.3f", point.latitude), lon = String(format: "%.3f", point.longitude)
        let dayText = String(UTC.iso8601(day).prefix(10))
        let key = "open-meteo/\(model.id)/\(UTC.dayPath(day))/\(lat)_\(lon).json"
        let final = now.timeIntervalSince(day) > 3 * 86_400
        if let data = cache.data(key, maxAge: final ? nil : 3600, now: now), let parsed = try? OpenMeteoDay(data) { return parsed }
        var variables: [String] = []
        for level in Self.levels {
            for name in ["temperature", "geopotential_height", "dew_point", "wind_speed", "wind_direction"] { variables.append("\(name)_\(level)hPa") }
        }
        variables += ["temperature_2m", "dew_point_2m", "surface_pressure", "wind_speed_10m", "wind_direction_10m", "cape", "freezing_level_height"]
        // The forecast API serves recent days too; the historical-forecast API lags by a day or two.
        let base = now.timeIntervalSince(day) > 2 * 86_400 ? historicalBase : forecastBase
        let url = try RadarHTTP.url(base, query: [
            ("latitude", lat), ("longitude", lon), ("hourly", variables.joined(separator: ",")), ("models", model.id),
            ("start_date", dayText), ("end_date", dayText), ("timezone", "GMT"), ("wind_speed_unit", "ms"),
        ])
        progress?(EnvironmentProgress(sourceID: Self.sourceID, phase: "download", completed: 0, total: 1, bytes: 0))
        let response = try await EnvironmentHTTP.get(url, session: session, accept: "application/json", pacer: Self.pacer, retryDelays: retryDelays)
        progress?(EnvironmentProgress(sourceID: Self.sourceID, phase: "download", completed: 1, total: 1, bytes: Int64(response.data.count)))
        let parsed = try OpenMeteoDay(response.data)
        cache.store(response.data, key, now: now)
        return parsed
    }
}

/// One Open-Meteo response (one day, hourly).
struct OpenMeteoDay: Sendable {
    var latitude: Double
    var longitude: Double
    var elevation: Double?
    var times: [Date]
    var hourly: [String: [Double?]]
    var units: [String: String]

    init(_ data: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EnvironmentError.corruptData("Open-Meteo answer is not JSON")
        }
        if let error = object["error"] as? Bool, error {
            throw EnvironmentError.noData("Open-Meteo: \(object["reason"] as? String ?? "error")")
        }
        guard let lat = JSONNumber.double(object["latitude"]), let lon = JSONNumber.double(object["longitude"]),
              abs(lat) <= 90, abs(lon) <= 360,
              let hourly = object["hourly"] as? [String: Any], let times = hourly["time"] as? [String] else {
            throw EnvironmentError.corruptData("Open-Meteo answer without position or hourly times")
        }
        latitude = lat
        longitude = lon
        elevation = JSONNumber.double(object["elevation"])
        self.times = try times.map { text in
            // "2026-08-16T13:00" in GMT.
            guard let date = UTC.parseISO8601(text + ":00Z") else { throw EnvironmentError.corruptData("Open-Meteo time '\(text)'") }
            return date
        }
        var values: [String: [Double?]] = [:]
        for (name, array) in hourly where name != "time" {
            if let v = JSONNumber.doubles(array), v.count == times.count { values[name] = v }
        }
        self.hourly = values
        units = (object["hourly_units"] as? [String: String]) ?? [:]
    }

    func value(_ name: String, _ i: Int) -> Double? {
        guard let series = hourly[name], i < series.count, let v = series[i], v.isFinite else { return nil }
        return v
    }

    /// Wind speed in m/s whatever unit was served.
    func speed(_ name: String, _ i: Int) -> Double? {
        guard let v = value(name, i) else { return nil }
        switch units[name] {
        case "km/h": return v / 3.6
        case "kn": return v * 0.514444
        case "mp/h": return v * 0.44704
        default: return v
        }
    }

    func profile(at time: Date, requested point: LatLon, requestedTime: Date, model: OpenMeteoSource.Model, now: Date) -> AtmosphericProfile? {
        guard let i = times.firstIndex(of: time) else { return nil }
        var levels: [AtmosphericProfile.Level] = []
        for p in OpenMeteoSource.levels {
            guard let t = value("temperature_\(p)hPa", i), let z = value("geopotential_height_\(p)hPa", i) else { continue }
            var wind: WindVector?
            if let s = speed("wind_speed_\(p)hPa", i), let d = value("wind_direction_\(p)hPa", i) { wind = WindVector(speed: s, directionFrom: d) }
            levels.append(.init(pressure: Double(p), height: z, temperature: t, dewPoint: value("dew_point_\(p)hPa", i).map { min($0, t) }, wind: wind))
        }
        guard levels.count >= 3 else { return nil }
        var surface: AtmosphericProfile.Surface?
        if let elevation {
            var wind: WindVector?
            if let s = speed("wind_speed_10m", i), let d = value("wind_direction_10m", i) { wind = WindVector(speed: s, directionFrom: d) }
            surface = .init(elevation: elevation, pressure: value("surface_pressure", i), temperature: value("temperature_2m", i),
                            dewPoint: value("dew_point_2m", i), wind: wind)
        }
        let cell = LatLon(latitude: latitude, longitude: longitude)
        var diagnostics: [String: Double] = [:]
        if let cape = value("cape", i) { diagnostics["cape"] = cape }
        if let fl = value("freezing_level_height", i) { diagnostics["freezing_level_height"] = fl }
        let kind: AtmosphericProfile.Kind = time > now ? .forecast(leadTime: time.timeIntervalSince(now)) : .analysis
        var notes = ["Open-Meteo \(model.label): nearest grid cell \(String(format: "%.3f°N %.3f°E", latitude, longitude)), \(EnvironmentFormat.distance(cell.distanceAndAzimuth(to: point).distance)) from the point",
                     "Historical forecast: the first hours of successive runs stitched together, not an analysis"]
        if case .forecast = kind { notes[1] = "Forecast; lead time given from the request time (the run time is not reported)" }
        return AtmosphericProfile(levels: levels, surface: surface, validTime: time, location: cell, requestedLocation: point,
                                  requestedTime: requestedTime, distance: cell.distanceAndAzimuth(to: point).distance,
                                  timeOffset: time.timeIntervalSince(requestedTime), sourceID: OpenMeteoSource.sourceID,
                                  model: model.label, kind: kind, horizontalResolution: model.resolution,
                                  attribution: "Weather data by Open-Meteo.com (CC BY 4.0); model: \(model.label)", notes: notes,
                                  providerDiagnostics: diagnostics)
    }
}
