import Foundation

/// Water temperature near a point and its difference to the 850 hPa temperature, ΔT(water − T850): how strongly the
/// water heats the air above it (the environment tool's `water_temperature`).
///
/// Sources, in order: the nearest FMI buoy (open water) or tide gauge (harbour water at the shore), within
/// `maximumDistance` and `maximumAge`; else ERA5's sea-surface temperature at the nearest sea grid point (a daily
/// analysis, not a measurement; none over lakes).
public enum WaterTemperature {
    /// One reading as a provider gives it.
    public struct Observation: Sendable, Hashable, Codable {
        public var latitude: Double
        public var longitude: Double
        public var time: Date
        /// °C.
        public var celsius: Double
        public var kind: Kind
        /// The provider's station id (FMI: fmisid) and name, when its station list has them.
        public var station: String?
        public var name: String?

        public init(latitude: Double, longitude: Double, time: Date, celsius: Double, kind: Kind, station: String? = nil,
                    name: String? = nil) {
            self.latitude = latitude
            self.longitude = longitude
            self.time = time
            self.celsius = celsius
            self.kind = kind
            self.station = station
            self.name = name
        }
    }

    public enum Kind: String, Sendable, Hashable, Codable {
        /// A wave buoy's water temperature: open water.
        case buoy
        /// A tide gauge's water temperature: harbour water at the shore.
        case tideGauge = "tide_gauge"
        /// ERA5 sea-surface temperature at a 0.25° grid point: a daily analysis.
        case era5 = "era5_sst"

        public var text: String {
            switch self {
            case .buoy: "buoy"
            case .tideGauge: "tide gauge"
            case .era5: "ERA5 sea-surface temperature"
            }
        }
    }

    /// The reading used, where it is from the point and how far from the time asked.
    public struct Reading: Sendable, Hashable {
        public var observation: Observation
        /// m from the point asked.
        public var distance: Double
        /// Degrees from the point to the reading.
        public var bearing: Double
        /// Reading time − time asked, s.
        public var offset: TimeInterval

        public init(observation: Observation, distance: Double, bearing: Double, offset: TimeInterval) {
            self.observation = observation
            self.distance = distance
            self.bearing = bearing
            self.offset = offset
        }
    }

    /// Farther than this a reading does not stand for the water at the point (m).
    public static let maximumDistance = 150_000.0
    /// Older or newer than this (s) a station reading is not used.
    public static let maximumAge: TimeInterval = 3 * 3600

    /// How the reading is chosen (`nearest`).
    public static let choiceRule = "the nearest buoy or tide gauge within 150 km and ±3 h, a tide gauge counted at twice its distance "
        + "(harbour water at the shore stands less well for open water), its reading nearest in time; else ERA5's sea-surface "
        + "temperature at the nearest sea grid point within 60 km"

    /// The reading nearest to `point` among `observations` within `maximumDistance` and ±`maximumAge` of `time`:
    /// the nearest place first (a tide gauge counted at twice its distance), then its reading nearest in time.
    public static func nearest(_ observations: [Observation], to point: LatLon, at time: Date,
                               maximumDistance: Double = maximumDistance, maximumAge: TimeInterval = maximumAge) -> Reading? {
        let timely = observations.filter { abs($0.time.timeIntervalSince(time)) <= maximumAge && $0.celsius.isFinite }
        let placed = timely.map { o in (o, point.distanceAndAzimuth(to: LatLon(latitude: o.latitude, longitude: o.longitude))) }
            .filter { $0.1.distance <= maximumDistance }
        // Nearest place (to the metre; a tide gauge at twice its distance), then nearest time, then a buoy first.
        func weighted(_ o: Observation, _ d: Double) -> Double { (o.kind == .tideGauge ? 2 * d : d).rounded() }
        guard let best = placed.min(by: { a, b in
            let da = weighted(a.0, a.1.distance), db = weighted(b.0, b.1.distance)
            if da != db { return da < db }
            let ta = abs(a.0.time.timeIntervalSince(time)), tb = abs(b.0.time.timeIntervalSince(time))
            if ta != tb { return ta < tb }
            return a.0.kind == .buoy && b.0.kind != .buoy
        }) else { return nil }
        return Reading(observation: best.0, distance: best.1.distance, bearing: best.1.azimuth, offset: best.0.time.timeIntervalSince(time))
    }

    /// "good", "fair" or "poor", with the reasons: distance and age for a station (a tide gauge at best fair: harbour
    /// water at the shore can differ by several kelvin from open water); a model analysis at best fair.
    public static func reliability(_ r: Reading) -> (grade: String, reasons: [String]) {
        let km = r.distance / 1000, hours = abs(r.offset) / 3600
        var grade = km <= 30 && hours <= 1 ? 2 : km <= 100 && hours <= 3 ? 1 : 0
        var reasons = [String(format: "%.0f km away", km)]
        switch r.observation.kind {
        case .buoy:
            reasons.append(String(format: "measured %.0f min %@ the time asked", abs(r.offset) / 60, r.offset < 0 ? "before" : "after"))
        case .tideGauge:
            grade = min(grade, 1)
            reasons.append(String(format: "measured %.0f min %@ the time asked", abs(r.offset) / 60, r.offset < 0 ? "before" : "after"))
            reasons.append("a tide gauge measures harbour water at the shore, which can differ by several K from open water")
        case .era5:
            grade = min(grade, 1)
            reasons.append("a daily analysis on the 0.25° grid (satellite and in-situ data), not a measurement: coastal detail and upwelling are smoothed")
        }
        return (["poor", "fair", "good"][grade], reasons)
    }

    /// Temperature at `pressure` (hPa, °C) interpolated linearly in ln p between the profile's levels; nil when the
    /// profile has no levels around it (below ground, or heights only).
    public static func temperature(_ profile: AtmosphericProfile, atPressure pressure: Double) -> Double? {
        let levels = profile.levels.compactMap { l in l.pressure.map { (p: $0, t: l.temperature) } }.sorted { $0.p > $1.p }
        if let exact = levels.first(where: { abs($0.p - pressure) < 0.01 }) { return exact.t }
        guard let below = levels.last(where: { $0.p > pressure }), let above = levels.first(where: { $0.p < pressure }) else { return nil }
        let f = (log(below.p) - log(pressure)) / (log(below.p) - log(above.p))
        return below.t + f * (above.t - below.t)
    }

    /// ΔT(water − T850) of at least this (K) means the water alone can drive convection in the layer below 850 hPa:
    /// the lake-effect rule of thumb (about the dry-adiabatic lapse rate over that depth).
    public static let convectiveDifference = 13.0

    public static let differenceNote = "ΔT(water − T850) of 13 K or more: the water alone can drive convection below 850 hPa (the "
        + "lake-effect rule of thumb, about a dry-adiabatic lapse rate); waterspout guidance combines it with the depth of the convective cloud."
}
