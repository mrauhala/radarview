import Foundation
import RadarCore

// Source-neutral surface-observation model: parameters, stations, time series, a provider protocol and the registry.

/// A surface-observation quantity, named independently of any provider.
public enum SurfaceObsParameter: String, Sendable, Hashable, Codable, CaseIterable, CodingKeyRepresentable {
    /// Maximum gust over the 10 minutes ending at the time, m/s.
    case windGust = "wind_gust"
    /// 10-minute mean wind speed, m/s.
    case windSpeed = "wind_speed"
    /// 10-minute mean wind direction, degrees the wind blows from.
    case windDirection = "wind_direction"
    /// Air temperature, °C.
    case temperature
    /// Dew point, °C.
    case dewPoint = "dew_point"
    /// Relative humidity, %.
    case relativeHumidity = "relative_humidity"
    /// Pressure reduced to mean sea level, hPa.
    case pressureMSL = "pressure_msl"
    /// 10-minute mean precipitation intensity, mm/h (few stations).
    case precipitationIntensity = "precipitation_intensity"

    public var unit: String {
        switch self {
        case .windGust, .windSpeed: "m/s"
        case .windDirection: "deg"
        case .temperature, .dewPoint: "°C"
        case .relativeHumidity: "%"
        case .pressureMSL: "hPa"
        case .precipitationIntensity: "mm/h"
        }
    }

    /// Gust, direction, speed and temperature: what gust-front detection needs.
    public static let standard: [SurfaceObsParameter] = [.windGust, .windDirection, .windSpeed, .temperature]
}

/// Which time steps to keep.
public enum SurfaceObsResolution: String, Sendable, Hashable, Codable {
    /// The standard 10-minute observations: only times at whole 10 minutes (a gust value then covers the 10 min
    /// ending at its time).
    case tenMinutes
    /// Every time step the provider returns (many FMI stations report rolling 10-minute values every minute).
    case native
}

public struct SurfaceObsStation: Sendable, Hashable, Codable {
    /// Provider id (FMI: fmisid). When the provider's station list does not know the coordinates, "lat,lon".
    public var id: String
    public var name: String?
    public var latitude: Double
    public var longitude: Double
    /// Metres above sea level, when the provider publishes it (FMI's open-data services do not).
    public var elevation: Double?

    public init(id: String, name: String?, latitude: Double, longitude: Double, elevation: Double? = nil) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.elevation = elevation
    }
}

/// One station's observations: `values[p][i]` belongs to `times[i]` (nil: missing).
public struct SurfaceObsSeries: Sendable, Hashable, Codable {
    public var station: SurfaceObsStation
    /// UTC, ascending.
    public var times: [Date]
    public var values: [SurfaceObsParameter: [Double?]]

    public init(station: SurfaceObsStation, times: [Date], values: [SurfaceObsParameter: [Double?]]) {
        self.station = station
        self.times = times
        self.values = values
    }

    /// The non-missing values of one parameter with their times.
    public func samples(_ parameter: SurfaceObsParameter) -> [(time: Date, value: Double)] {
        guard let column = values[parameter] else { return [] }
        return zip(times, column).compactMap { time, value in value.map { (time, $0) } }
    }

    /// Precipitation over `interval` (mm) from the 10-minute mean intensities (mm/h) at whole 10 minutes: each covers
    /// the 10 minutes ending at its time, so those with `start ≤ t − 10 min` and `t ≤ end` add intensity / 6. `missing`
    /// counts the 10-minute steps of that span without a value (the total is then a lower bound). Nil without the
    /// parameter or without a whole 10-minute step in the interval.
    public func precipitationTotal(during interval: DateInterval) -> (millimetres: Double, steps: Int, missing: Int)? {
        guard let column = values[.precipitationIntensity] else { return nil }
        let step = 600.0
        let first = ((interval.start.timeIntervalSince1970 + step) / step).rounded(.up) * step
        let last = (interval.end.timeIntervalSince1970 / step).rounded(.down) * step
        guard last >= first else { return nil }
        let expected = Int(((last - first) / step).rounded()) + 1
        var total = 0.0, found = 0
        for (t, v) in zip(times, column) {
            let x = t.timeIntervalSince1970
            guard x >= first, x <= last, x.truncatingRemainder(dividingBy: step) == 0, let v else { continue }
            total += max(0, v) / 6
            found += 1
        }
        return (total, expected, max(0, expected - found))
    }

    /// The largest value and the **first** time it occurs; nil when there is no value.
    public func maximum(_ parameter: SurfaceObsParameter) -> (time: Date, value: Double)? {
        var best: (time: Date, value: Double)?
        for sample in samples(parameter) where sample.value > (best?.value ?? -.infinity) { best = sample }
        return best
    }
}

/// The result of one observation query.
public struct SurfaceObsData: Sendable, Codable {
    public var sourceID: String
    /// Credit line, e.g. "Observations: FMI open data (CC BY 4.0)".
    public var attribution: String
    public var area: LatLonArea
    /// Times `start ≤ t ≤ end` are kept (both ends inclusive, like the FMI EDR).
    public var interval: DateInterval
    public var resolution: SurfaceObsResolution
    /// The parameters requested and served.
    public var parameters: [SurfaceObsParameter]
    /// Stations inside the area with at least one time step, sorted by id.
    public var series: [SurfaceObsSeries]
    public var coverage: ObservationCoverage
    /// Caveats for the reader: parameters the provider does not serve, the service used, and so on.
    public var notes: [String]

    public init(sourceID: String, attribution: String, area: LatLonArea, interval: DateInterval,
                resolution: SurfaceObsResolution, parameters: [SurfaceObsParameter], series: [SurfaceObsSeries],
                coverage: ObservationCoverage, notes: [String]) {
        self.sourceID = sourceID
        self.attribution = attribution
        self.area = area
        self.interval = interval
        self.resolution = resolution
        self.parameters = parameters
        self.series = series
        self.coverage = coverage
        self.notes = notes
    }

    /// The series of the station with this id or (case- and diacritic-insensitive) name fragment.
    public func series(station query: String) -> SurfaceObsSeries? {
        if let exact = series.first(where: { $0.station.id == query }) { return exact }
        let q = SiteSearch.fold(query)
        return series.first { $0.station.name.map { SiteSearch.fold($0).contains(q) } ?? false }
    }
}

/// A provider of surface station observations.
public protocol SurfaceObsSource: Sendable {
    var id: String { get }
    var name: String { get }
    var attribution: String { get }
    /// Where the provider has stations (outside: "no coverage").
    var servedRegion: LatLonBox { get }
    func coverage(of box: LatLonBox) -> ObservationCoverage
    /// The parameters the provider can serve right now (validated against its metadata where it has one).
    func supportedParameters() async throws -> [SurfaceObsParameter]
    /// Stations inside `area` and their observations with `interval.start ≤ t ≤ interval.end`. Parameters the
    /// provider cannot serve are left out and named in `notes`; outside `servedRegion` the result is empty with
    /// `coverage == .none` and no request is made. Cancellable.
    func observations(in area: LatLonArea, during interval: DateInterval, parameters: [SurfaceObsParameter],
                      resolution: SurfaceObsResolution) async throws -> SurfaceObsData
}

/// The built-in surface-observation providers (FMI so far).
public enum SurfaceObsSources {
    public static let all: [any SurfaceObsSource] = [FMISurfaceObsSource.shared]

    public static func source(id: String) -> (any SurfaceObsSource)? {
        all.first { $0.id == id }
    }

    /// The provider that covers `box` best: fully covered first, then partly, else nil.
    public static func best(for box: LatLonBox) -> (any SurfaceObsSource)? {
        all.first { $0.coverage(of: box) == .covered } ?? all.first { $0.coverage(of: box).hasData }
    }
}
