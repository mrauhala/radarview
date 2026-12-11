import CoreGraphics
import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import simd

/// The station-plot overlay (⌥⇧S): surface observations at each viewport's data time, built like the lightning
/// overlay (`LightningOverlayState`): off by default and nothing fetched until it is turned on; one fetch per loaded
/// time range (`StationPlanner.request`: the lightning overlay's area, from an hour before the loaded span to half an
/// hour after it, for the wind-shift front) off the main thread, never per frame; plots matched per time step and
/// cached.
struct StationOverlayState {
    var shown = false
    /// ± minutes from the data time within which a station's observation is used.
    var toleranceMinutes = StationPlanner.defaultToleranceMinutes
    var status = LightningStatus.off
    /// The observations fetched, what was asked for, and when (a request reaching past that time is asked again).
    var data: SurfaceObsData?
    var fetched: LightningRequest?
    var fetchedAt: Date?
    /// The fetch in flight and what it asks for.
    var pending: LightningRequest?
    var task: Task<Void, Never>?
    /// Bumped whenever `data` changes (the plot cache's key).
    var generation = 0
    /// Every station's plot per (time, tolerance), most important first: a time step or a pan reuses them.
    var plots: [StationPlotKey: [StationPlot]] = [:]
    /// Replaces the provider choice (tests); nil = `SurfaceObsSources.best(for:)`.
    var source: (any SurfaceObsSource)?
    /// How many fetches were started (diagnostics, tests).
    var fetchCount = 0
}

struct StationPlotKey: Hashable {
    var time: Date
    var minutes: Double
    var generation: Int
}

/// The overlay's decisions, free of the model (tested on their own).
enum StationPlanner {
    static let defaultToleranceMinutes = 10.0
    /// What is fetched: the plotted values, precipitation (plotted when it is falling) and pressure (the readout).
    nonisolated static let parameters: [SurfaceObsParameter] = [.windDirection, .windSpeed, .windGust, .temperature, .dewPoint,
                                                    .precipitationIntensity, .pressureMSL]
    /// The values a plot is made of; a time step with more of them is preferred.
    static let plotted: [SurfaceObsParameter] = [.windDirection, .windSpeed, .windGust, .temperature, .dewPoint]
    /// How far (points) from a plotted station the cursor reads it.
    static let probeRadiusPoints = 14.0

    static func tolerance(_ minutes: Double) -> String { LightningPlanner.window(minutes) }

    /// Minutes of observations fetched before the first loaded volume and after the last (at least the tolerance
    /// and `LightningPlanner.marginMinutes`). The wind-shift front needs the 30 min before a turn (40 for the
    /// temperature) and the 20 min it holds (40 for the temperature), so a single loaded volume shows a front
    /// passing within about half an hour of it. FMI is fetched in whole 6-hour chunks, so this usually costs no
    /// request: one more chunk only when the span crosses 00, 06, 12 or 18Z.
    static let historyMinutes = 60.0
    static let followMinutes = 30.0

    /// The area and time to fetch for `sites` and the loaded volume `times`: the lightning overlay's area, and
    /// `historyMinutes` before the first time to `followMinutes` after the last.
    static func request(sites: [(centre: LatLon, radiusKm: Double)], times: [Date], minutes: Double) -> LightningRequest? {
        guard let area = LightningPlanner.request(sites: sites, times: times, minutes: minutes),
              let first = times.min(), let last = times.max() else { return nil }
        let pad = minutes + LightningPlanner.marginMinutes
        return LightningRequest(box: area.box, interval: DateInterval(start: first.addingTimeInterval(-max(pad, historyMinutes) * 60),
                                                                      end: last.addingTimeInterval(max(pad, followMinutes) * 60)))
    }

    /// How far (s) an observation may be from the view's data time and still count as at it: a volume's data time
    /// is its first ray's (13:45:03), observations are at whole minutes. Beyond it the plot shows its age.
    static let sameTimeSeconds: TimeInterval = 120
    /// An observation up to this much (s) after the data time counts as at or before it (a scan starting a few
    /// seconds before its nominal minute).
    static let notLaterSeconds: TimeInterval = 30

    /// The index of `series`' time step used at `time`: the observation as it stood at `time`. Of the steps within
    /// ± `minutes` that carry a plotted value, those at or before `time` (up to `notLaterSeconds` after it) are
    /// taken first: of them the ones with the most plotted values, and of these the latest. Only when none is earlier
    /// within the tolerance is a later one used: the most complete, then the nearest. So at 13:45:01 a station shows
    /// its 13:40 or 13:45 values, never 13:50. Nil when no step is within the tolerance. One step for all values, so
    /// a plot has one observation time.
    static func match(_ series: SurfaceObsSeries, at time: Date, minutes: Double) -> Int? {
        let limit = minutes * 60 + 0.5
        var best: (index: Int, earlier: Bool, count: Int, recency: Double)?
        for (i, t) in series.times.enumerated() {
            let dt = t.timeIntervalSince(time)
            guard abs(dt) <= limit else {
                if dt > limit { break }
                continue
            }
            let count = plotted.count { series.values[$0]?[safe: i].flatMap { $0 } != nil }
            guard count > 0 else { continue }
            let earlier = dt <= notLaterSeconds
            let recency = earlier ? dt : -dt   // the latest of the earlier steps, the nearest of the later ones
            if let b = best, (b.earlier ? 1 : 0, b.count, b.recency) >= (earlier ? 1 : 0, count, recency) { continue }
            best = (i, earlier, count, recency)
        }
        return best?.index
    }

    /// The plot of `series`' step `index`, for a view at `time`.
    static func plot(_ series: SurfaceObsSeries, index: Int, at time: Date) -> StationPlot {
        func value(_ p: SurfaceObsParameter) -> Double? { series.values[p]?[safe: index].flatMap { $0 } }
        let station = series.station
        let observed = series.times[index]
        // Observations are at whole minutes, a volume's data time is its first ray's (13:40:03): within a minute
        // or two they agree.
        let offset = observed.timeIntervalSince(time)
        return StationPlot(id: station.id, name: station.name ?? station.id,
                           position: GeoPoint(latitude: station.latitude, longitude: station.longitude),
                           windDirection: value(.windDirection), windSpeed: value(.windSpeed), gust: value(.windGust),
                           temperature: value(.temperature), dewPoint: value(.dewPoint),
                           precipitation: value(.precipitationIntensity), pressure: value(.pressureMSL),
                           time: observed, offset: abs(offset) <= sameTimeSeconds ? 0 : offset.rounded())
    }

    /// Every station's plot at `time`, most important first: stations that report wind, then temperature, then by
    /// id. The order depends on the stations, not on the time, so thinning keeps the same stations from frame to frame.
    static func plots(_ data: SurfaceObsData, at time: Date, minutes: Double) -> [StationPlot] {
        func rank(_ s: SurfaceObsSeries) -> Int {
            let wind = s.values[.windDirection]?.contains { $0 != nil } ?? false
            let temperature = s.values[.temperature]?.contains { $0 != nil } ?? false
            return (wind ? 0 : 2) + (temperature ? 0 : 1)
        }
        let ordered = data.series.map { (rank: rank($0), series: $0) }.sorted { ($0.rank, $0.series.station.id) < ($1.rank, $1.series.station.id) }
        return ordered.compactMap { entry in
            match(entry.series, at: time, minutes: minutes).map { plot(entry.series, index: $0, at: time) }
        }
    }

    /// The legend's lines: the matching rule and counts, then the units of what `plots` (those drawn) show.
    static func legend(minutes: Double, inView: Int, thinned: Bool, plots: [StationPlot]) -> [String] {
        let head = "Stations " + tolerance(minutes) + ": " + (inView == 0 ? "none in view" : "\(inView) in view")
            + (thinned ? " (thinned)" : "")
        return [head] + (StationLayer.units(plots).map { [$0] } ?? [])
    }

    /// The legend's compact forms, for small maps (`Renderer.legendPanel(forms:)`): shorter text ("Stations ±10 min:
    /// 12 (thinned)", "barb G m/s · T Td °C"), then without the units line, then without the count.
    static func compactLegends(minutes: Double, inView: Int, thinned: Bool, plots: [StationPlot]) -> [[String]] {
        let rule = "Stations " + tolerance(minutes)
        let head = rule + ": " + (inView == 0 ? "none" : "\(inView)") + (thinned ? " (thinned)" : "")
        return (StationLayer.shortUnits(plots).map { [[head, $0]] } ?? []) + [[head], [rule]]
    }
}

extension ViewerModel {
    // MARK: Station overlay

    /// The station overlay's credit while it is shown with data.
    var stationCredits: [String] {
        guard stations.shown, let data = stations.data, data.coverage.hasData else { return [] }
        return [data.attribution]
    }

    func toggleStations() {
        stations.shown.toggle()
        if stations.shown {
            refreshStations()
            note("Station observations " + StationPlanner.tolerance(stations.toleranceMinutes)
                 + " of the volume time (FMI open data, CC BY 4.0): barb m/s (full 5), G gust m/s, T Td °C")
        } else {
            stations.task?.cancel()
            stations.task = nil
            stations.pending = nil
            stations.status = .off
            note("Station observations off")
        }
        notify([.scene, .info])
    }

    /// ± `minutes` (1…30) between the data time and the observation used.
    func setStationTolerance(_ minutes: Double) {
        stations.toleranceMinutes = max(1, min(30, minutes))
        stations.plots.removeAll()
        refreshStations()
        notify(.scene)
    }

    /// What the loaded volumes around the shown one need: the lightning overlay's area (each radar's reach), and
    /// their span with an hour before it and half an hour after (`StationPlanner.request`).
    func stationRequest() -> LightningRequest? {
        guard let anchor = current?.time ?? volumes.last?.time else { return nil }
        let near = volumes.filter { abs($0.time.timeIntervalSince(anchor)) <= LightningPlanner.clusterHours * 3600 }
        var sites: [String: (centre: LatLon, radiusKm: Double)] = [:]
        for v in near {
            let site = v.volume.site
            let reach = (v.volume.sweeps.map(\.maxRange).max() ?? 250_000) / 1000
            sites[v.siteID] = (LatLon(latitude: site.latitude, longitude: site.longitude), max(sites[v.siteID]?.radiusKm ?? 0, reach))
        }
        if let here = current?.volume.site, sites.count > 1 {
            sites = sites.filter { abs($0.value.centre.latitude - here.latitude) <= LightningPlanner.siteSpanDegrees
                && abs($0.value.centre.longitude - here.longitude) <= 2 * LightningPlanner.siteSpanDegrees }
        }
        return StationPlanner.request(sites: Array(sites.values), times: near.map(\.time), minutes: stations.toleranceMinutes)
    }

    /// Fetches what the loaded volumes need unless it is loaded or on its way. Called when the overlay is turned on
    /// and when the loaded list changes; never per frame. Nothing is asked of the network while the overlay is off.
    func refreshStations() {
        guard stations.shown, let want = stationRequest() else { return }
        if let have = stations.fetched, LightningPlanner.covers(have, fetchedAt: stations.fetchedAt, want) { return }
        if let pending = stations.pending, LightningPlanner.covers(pending, fetchedAt: nil, want) { return }
        let request = stations.fetched.flatMap { LightningPlanner.joinable($0, want) ? LightningPlanner.union($0, want) : nil } ?? want
        guard let source = stations.source ?? SurfaceObsSources.best(for: request.box) else {
            stations.status = .noCoverage("No station provider covers this area (FMI stations: Finland)")
            stations.plots.removeAll()
            notify([.scene, .info])
            return
        }
        let coverage = source.coverage(of: request.box)
        guard coverage.hasData else {
            stations.status = .noCoverage(coverage.note ?? "No station observations here")
            stations.plots.removeAll()
            notify([.scene, .info])
            return
        }
        stations.task?.cancel()
        stations.pending = request
        stations.fetchCount += 1
        if stations.data == nil { stations.status = .loading }
        let started = Date()
        // Off the main thread (network, cache files, parsing); after a short wait, so the list changes of a batch of
        // files being opened make one request.
        stations.task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                let data = try await Self.fetchStations(source, request)
                guard !Task.isCancelled else { return }
                self?.installStations(data, request: request, fetchedAt: started)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.stationsFailed(error)
            }
        }
        notify(.info)
    }

    nonisolated private static func fetchStations(_ source: any SurfaceObsSource, _ request: LightningRequest) async throws -> SurfaceObsData {
        try await Task.detached(priority: .utility) {
            try await source.observations(in: .box(request.box), during: request.interval, parameters: StationPlanner.parameters,
                                          resolution: .native)
        }.value
    }

    /// Puts fetched observations in place (the app's fetch, the `--render-png` one, or a test's).
    func installStations(_ data: SurfaceObsData, request: LightningRequest, fetchedAt: Date) {
        stations.task?.cancel()   // a fetch still on its way would replace these (none when called from the fetch)
        stations.data = data
        stations.fetched = request
        stations.fetchedAt = fetchedAt
        stations.pending = nil
        stations.task = nil
        stations.generation += 1
        stations.plots.removeAll()
        stations.status = data.coverage.hasData ? .ready : .noCoverage(data.coverage.note ?? "No station observations here")
        notify([.scene, .info])
    }

    private func stationsFailed(_ error: any Error) {
        stations.pending = nil
        stations.task = nil
        stations.status = .failed(error.localizedDescription)
        note("Station observations: \(error.localizedDescription)", isError: true)
        notify([.scene, .info])
    }

    /// Waits for the fetch in flight, if any (renders that must include the plots); polled like `lightningSettled`.
    func stationsSettled() async {
        guard let task = stations.task else { return }
        while stations.task == task, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Every station's plot at viewport `i`'s data time (cached per time step), or nil without data.
    private func allStationPlots(_ i: Int) -> [StationPlot]? {
        guard let data = stations.data, let time = derived[safe: i]?.dataTime ?? loaded(i)?.time else { return nil }
        // Another case shown (a time outside what was fetched): asked for after this scene, not from inside it.
        if stations.pending == nil, !data.interval.contains(time) {
            Task { @MainActor [weak self] in self?.refreshStations() }
        }
        let key = StationPlotKey(time: time, minutes: stations.toleranceMinutes, generation: stations.generation)
        if let cached = stations.plots[key] { return cached }
        let plots = StationPlanner.plots(data, at: time, minutes: stations.toleranceMinutes)
        if stations.plots.count > 256 { stations.plots.removeAll() }
        stations.plots[key] = plots
        return plots
    }

    /// The plots viewport `i` draws: those inside its map (`map`, pixels), thinned to `StationLayer.spacingPoints`
    /// in the layer's priority order, and how many were in the map before thinning.
    func stationPlotsInView(_ i: Int, map: CGRect, camera: Camera) -> (plots: [StationPlot], pixels: [SIMD2<Double>], inView: Int)? {
        guard let all = allStationPlots(i) else { return nil }
        let centre = SIMD2(Double(map.midX), Double(map.midY))
        var inside: [StationPlot] = []
        var pixels: [SIMD2<Double>] = []
        for plot in all {
            let p = camera.pixel(for: plot.position, centrePixel: centre)
            guard p.x >= Double(map.minX), p.x <= Double(map.maxX), p.y >= Double(map.minY), p.y <= Double(map.maxY) else { continue }
            inside.append(plot)
            pixels.append(p)
        }
        let kept = StationLayer.thin(pixels, spacing: StationLayer.spacingPoints * uiScale)
        return (kept.map { inside[$0] }, kept.map { pixels[$0] }, inside.count)
    }

    /// The layer a plan viewport `i` with map `map` and `camera` draws (nil while the overlay is off).
    func stationLayer(_ i: Int, map: CGRect, camera: Camera) -> StationLayer? {
        guard stations.shown else { return nil }
        switch stations.status {
        case .noCoverage: return StationLayer(plots: [], legend: ["No station observations here"])
        case .failed: return StationLayer(plots: [], legend: ["Stations: fetch failed"])
        case .loading where stations.data == nil: return StationLayer(plots: [], legend: ["Stations: loading…"])
        default: break
        }
        guard let view = stationPlotsInView(i, map: map, camera: camera) else { return nil }
        let thinned = view.plots.count < view.inView
        let legend = StationPlanner.legend(minutes: stations.toleranceMinutes, inView: view.inView, thinned: thinned, plots: view.plots)
        return StationLayer(plots: view.plots, legend: legend,
                            compactLegends: StationPlanner.compactLegends(minutes: stations.toleranceMinutes, inView: view.inView,
                                                                          thinned: thinned, plots: view.plots))
    }

    /// Viewport `i`'s layer with its own map and camera (status text, tests).
    func stationLayer(_ i: Int) -> StationLayer? {
        guard let state = viewports[safe: i], state.content.isPlanView, let camera = state.camera else { return nil }
        return stationLayer(i, map: Viewport.mapRect(rect: rect(i), content: state.content), camera: camera)
    }

    /// The station the cursor is on: the plotted station nearest the cursor in its viewport, within
    /// `StationPlanner.probeRadiusPoints`.
    func stationUnderCursor() -> (plot: StationPlot, viewport: Int)? {
        guard stations.shown, let (cursor, source) = pinned ?? hover,
              let state = viewports[safe: source], state.content.isPlanView, let camera = state.camera else { return nil }
        let map = Viewport.mapRect(rect: rect(source), content: state.content)
        guard let view = stationPlotsInView(source, map: map, camera: camera) else { return nil }
        let p = camera.pixel(for: cursor.point, centrePixel: SIMD2(Double(map.midX), Double(map.midY)))
        let radius = StationPlanner.probeRadiusPoints * uiScale
        var best: (index: Int, distance: Double)?
        for (k, q) in view.pixels.enumerated() {
            let d = simd_distance(p, q)
            if d <= radius, d < (best?.distance ?? .infinity) { best = (k, d) }
        }
        return best.map { (view.plots[$0.index], source) }
    }

    /// The readout of a station: its name and id, observation time (and how far it is from the view's time), every
    /// value with its unit, and the credit.
    func stationProbeLines(_ plot: StationPlot) -> [String] {
        // FMI stations missing from its station list have their coordinates for an id and no name.
        var lines = [plot.name == plot.id ? "Station at " + plot.id.replacingOccurrences(of: ",", with: " N, ") + " E"
                     : "\(plot.name) (\(plot.id))"]
        let minutes = Int((abs(plot.offset) / 60).rounded())
        lines.append(Presentation.utcTime(plot.time) + (plot.offset == 0 ? " · at the volume time"
            : " · \(minutes) min \(plot.offset < 0 ? "before" : "after") the volume time"))
        var wind: [String] = []
        if let speed = plot.windSpeed {
            let direction = plot.windDirection.map { String(format: "%03.0f° ", $0) } ?? ""
            wind.append(String(format: "Wind %@%.1f m/s (%.0f kt)", direction, speed, speed * StationLayer.knotsPerMetrePerSecond))
        } else if let direction = plot.windDirection {
            wind.append(String(format: "Wind from %03.0f°", direction))
        }
        if let gust = plot.gust { wind.append(String(format: "gust %.1f m/s", gust)) }
        if !wind.isEmpty { lines.append(wind.joined(separator: " · ")) }
        var air: [String] = []
        if let t = plot.temperature { air.append(String(format: "T %.1f °C", t)) }
        if let td = plot.dewPoint { air.append(String(format: "Td %.1f °C", td)) }
        if let p = plot.pressure { air.append(String(format: "MSL %.1f hPa", p)) }
        if !air.isEmpty { lines.append(air.joined(separator: " · ")) }
        if let r = plot.precipitation { lines.append(String(format: "Precipitation %.1f mm/h (10-min mean)", r)) }
        if let credit = stationCredits.first { lines.append(credit) }
        return lines
    }

    /// The status bar's station part: the count in the focused view, or why nothing is drawn.
    var stationStatusText: String? {
        guard stations.shown else { return nil }
        switch stations.status {
        case .off: return nil
        case .loading: return "Stations: loading…"
        case .noCoverage: return "No station observations here"
        case .failed(let text): return "Stations failed: " + text
        case .ready:
            return stationLayer(focused)?.legend.first
        }
    }
}
