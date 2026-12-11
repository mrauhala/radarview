import Foundation
import RadarModel
import simd

/// One surface station's observation to plot, station-model style: a wind barb (m/s, the Nordic convention) from the
/// station circle towards where the wind comes from, the gust beside it (m/s), temperature upper left and dew point
/// lower left (°C).
public struct StationPlot: Sendable, Hashable {
    /// Provider id (FMI: fmisid) and name (the id when the provider gives none).
    public var id: String
    public var name: String
    public var position: GeoPoint
    /// `Sphere.unitVector` of `position`.
    public var unitVector: SIMD3<Double>
    /// Degrees the 10-minute mean wind blows from; its speed and the 10-minute maximum gust (m/s).
    public var windDirection: Double?
    public var windSpeed: Double?
    public var gust: Double?
    /// °C.
    public var temperature: Double?
    public var dewPoint: Double?
    /// 10-minute mean precipitation intensity, mm/h.
    public var precipitation: Double?
    /// Pressure reduced to mean sea level, hPa (the readout only).
    public var pressure: Double?
    /// When the values were observed, and that time minus the view's data time (s; 0 when they agree).
    public var time: Date
    public var offset: TimeInterval

    public init(id: String, name: String, position: GeoPoint, windDirection: Double? = nil, windSpeed: Double? = nil,
                gust: Double? = nil, temperature: Double? = nil, dewPoint: Double? = nil, precipitation: Double? = nil,
                pressure: Double? = nil, time: Date, offset: TimeInterval) {
        self.id = id
        self.name = name
        self.position = position
        unitVector = Sphere.unitVector(position)
        self.windDirection = windDirection
        self.windSpeed = windSpeed
        self.gust = gust
        self.temperature = temperature
        self.dewPoint = dewPoint
        self.precipitation = precipitation
        self.pressure = pressure
        self.time = time
        self.offset = offset
    }

    /// Precipitation worth writing on the plot (the readout gives every value).
    public var showsPrecipitation: Bool { (precipitation ?? 0) >= 0.05 }
    /// Whether the plot draws a barb (a staff, or the calm circle) and a gust ("G0" is not written).
    public var showsWind: Bool {
        guard let speed = windSpeed else { return false }
        return windDirection != nil || StationLayer.barb(metresPerSecond: speed).calm
    }
    public var showsGust: Bool { (gust ?? 0) >= 0.5 }
}

/// The station plots of a plan view: the stations in view after thinning, most important first, and the legend
/// lines (the matching rule, the units; or why nothing is drawn: no coverage, loading, a failed fetch).
public struct StationLayer: Sendable {
    public let plots: [StationPlot]
    public var legend: [String]
    /// Shorter legends for small maps, most compact last (`Renderer.legendPanel(forms:)` takes the first that fits).
    public var compactLegends: [[String]]

    public init(plots: [StationPlot], legend: [String], compactLegends: [[String]] = []) {
        self.plots = plots
        self.legend = legend
        self.compactLegends = compactLegends
    }

    /// The least distance between two plotted stations (points, in x and in y): a plot (barb, numbers) reaches
    /// about half of it from its station, so thinned plots do not overlap.
    public static let spacingPoints: Double = 52
    /// Barb staff length from the station circle (points).
    public static let staffPoints: Double = 18

    /// Greedy thinning of `points` (pixels) taken in order: the indices kept, none closer than `spacing` in both x
    /// and y to one kept before it. The order is the priority, so a stable order keeps the same stations as the view
    /// pans and as time steps.
    public static func thin(_ points: [SIMD2<Double>], spacing: Double) -> [Int] {
        guard spacing > 0 else { return Array(points.indices) }
        struct Cell: Hashable { var x: Int, y: Int }
        var grid: [Cell: [Int]] = [:]
        var kept: [Int] = []
        for (i, p) in points.enumerated() {
            let cell = Cell(x: Int((p.x / spacing).rounded(.down)), y: Int((p.y / spacing).rounded(.down)))
            var clear = true
            search: for dx in -1...1 {
                for dy in -1...1 {
                    for j in grid[Cell(x: cell.x + dx, y: cell.y + dy)] ?? [] {
                        let q = points[j]
                        if abs(q.x - p.x) < spacing, abs(q.y - p.y) < spacing { clear = false; break search }
                    }
                }
            }
            guard clear else { continue }
            grid[cell, default: []].append(i)
            kept.append(i)
        }
        return kept
    }

    /// The barb of a wind speed (m/s) by the Nordic convention, rounded to the nearest 2.5 m/s: pennants (25 m/s),
    /// full barbs (5 m/s) and a half barb (2.5 m/s), so the barb and the gust share a unit. Below 0.5 m/s the
    /// station is calm (a circle round it); 0.5–1.2 m/s is a staff without barbs.
    public static func barb(metresPerSecond speed: Double) -> (calm: Bool, pennants: Int, full: Int, half: Bool) {
        guard speed >= 0.5 else { return (true, 0, 0, false) }
        let halves = Int((speed / 2.5).rounded())
        return (false, halves / 10, halves % 10 / 2, halves % 2 == 1)
    }

    /// The readout gives the wind in knots too.
    public static let knotsPerMetrePerSecond = 1.943_844

    /// The legend's units line: only what `plots` draw (barb, gust, temperature, dew point, precipitation, the
    /// grey observation age), nil when they draw no values.
    public static func units(_ plots: [StationPlot]) -> String? {
        var parts: [String] = []
        if plots.contains(where: \.showsWind) { parts.append("barb m/s (full 5)") }
        if plots.contains(where: \.showsGust) { parts.append("G gust m/s") }
        let t = plots.contains { $0.temperature != nil }, td = plots.contains { $0.dewPoint != nil }
        if t || td { parts.append((t && td ? "T Td" : t ? "T" : "Td") + " °C") }
        if plots.contains(where: \.showsPrecipitation) { parts.append("precip mm/h") }
        if plots.contains(where: { $0.offset != 0 }) { parts.append("grey: obs − volume time") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// `units` for a small map: "barb G m/s · T Td °C" (and "mm/h", "grey: Δt" when drawn).
    public static func shortUnits(_ plots: [StationPlot]) -> String? {
        var parts: [String] = []
        let wind = plots.contains(where: \.showsWind), gust = plots.contains(where: \.showsGust)
        if wind || gust { parts.append((wind && gust ? "barb G" : wind ? "barb" : "G") + " m/s") }
        let t = plots.contains { $0.temperature != nil }, td = plots.contains { $0.dewPoint != nil }
        if t || td { parts.append((t && td ? "T Td" : t ? "T" : "Td") + " °C") }
        if plots.contains(where: \.showsPrecipitation) { parts.append("mm/h") }
        if plots.contains(where: { $0.offset != 0 }) { parts.append("grey: Δt") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "−5 min", "+10 min": the observation time minus the view's data time, written under a plot whose observation
    /// is not at the view's time.
    public static func age(_ offset: TimeInterval) -> String {
        let minutes = Int((offset / 60).rounded())
        return (minutes < 0 ? "−" : "+") + "\(abs(minutes)) min"
    }

    /// "12", "−3", "0": a temperature as station plots write it (whole degrees, a real minus sign).
    public static func degrees(_ value: Double) -> String {
        let n = Int(value.rounded())
        return n < 0 ? "−\(-n)" : "\(n)"
    }

    /// "0.4" below 10 mm/h, "12" above.
    public static func intensity(_ value: Double) -> String {
        value < 9.95 ? String(format: "%.1f", value) : String(format: "%.0f", value)
    }
}
