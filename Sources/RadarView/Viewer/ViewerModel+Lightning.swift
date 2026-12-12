import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// What the lightning overlay needs to fetch: an area and a time span.
struct LightningRequest: Equatable, Sendable {
    var box: LatLonBox
    var interval: DateInterval
}

/// Where the lightning overlay stands.
enum LightningStatus: Equatable {
    case off
    case loading
    case ready
    /// The area has no lightning provider (or the provider has no data there): nothing is drawn, and the view says
    /// so rather than implying no strokes.
    case noCoverage(String)
    case failed(String)
}

/// The lightning overlay (⌥L): strokes within ±N minutes of each viewport's data time, fetched once per loaded time
/// range off the main thread (not per frame), indexed by time for the per-step query.
struct LightningOverlayState {
    var shown = false
    /// ±minutes around the data time; nil = half the volume interval (`LightningPlanner.windowMinutes`).
    var windowMinutes: Double?
    var ageColours = false
    var status = LightningStatus.off
    /// The strokes fetched, what was asked for, and when (a request reaching past that time is asked again).
    var data: LightningData?
    var fetched: LightningRequest?
    var fetchedAt: Date?
    /// The fetch in flight and what it asks for.
    var pending: LightningRequest?
    var task: Task<Void, Never>?
    /// Bumped whenever `data` changes (the layer cache's key).
    var generation = 0
    /// Layers per (time, window): a time step or a pointer move reuses them.
    var layers: [LightningLayerKey: LightningLayer] = [:]
    /// Replaces the provider choice (tests); nil = `LightningSources.best(for:)`.
    var source: (any LightningSource)?
    /// How many fetches were started (diagnostics, tests).
    var fetchCount = 0
}

struct LightningLayerKey: Hashable {
    var time: Date
    var minutes: Double
    var generation: Int
    var ageColours: Bool
}

/// The overlay's decisions, free of the model (tested on their own).
enum LightningPlanner {
    /// Extra time fetched either side of the loaded span (minutes), so a short step past it needs no new request.
    static let marginMinutes = 10.0
    /// Area fetched around each radar: its farthest gate, at most this (km).
    static let maximumRadiusKm = 300.0

    /// The window half-width in minutes: the user's, else half the typical interval between the volumes (2.5 min
    /// for a 5-minute cadence, so consecutive frames share no stroke), 1…15 min; 2.5 with a single volume.
    static func windowMinutes(user: Double?, times: [Date]) -> Double {
        if let user { return max(0.5, min(60, user)) }
        let sorted = times.sorted()
        let steps = zip(sorted, sorted.dropFirst()).map { $1.timeIntervalSince($0) / 60 }.filter { $0 > 0.2 }.sorted()
        guard !steps.isEmpty else { return 2.5 }
        let cadence = steps[steps.count / 2]
        return max(1, min(15, (cadence / 2 * 2).rounded() / 2))
    }

    /// The strokes of `data` with `time − minutes ≤ t < time + minutes` (sorted by time).
    static func strokes(_ data: LightningData, around time: Date, minutes: Double) -> [LightningStroke] {
        data.strokes(around: time, minutes: minutes)
    }

    /// Age of a stroke within the window: 0 at its start (oldest), 1 at its end (newest).
    static func age(of stroke: LightningStroke, around time: Date, minutes: Double) -> Float {
        guard minutes > 0 else { return 1 }
        return Float((stroke.time.timeIntervalSince(time) + minutes * 60) / (2 * minutes * 60))
    }

    /// The area and time to fetch for `sites` (centre and reach in km) and the loaded volume `times`: every radar's
    /// coverage, the loaded span widened by the window and `marginMinutes`. Nil without volumes.
    static func request(sites: [(centre: LatLon, radiusKm: Double)], times: [Date], minutes: Double) -> LightningRequest? {
        guard let first = times.min(), let last = times.max(), !sites.isEmpty else { return nil }
        let boxes = sites.map { LatLonBox(centre: $0.centre, radiusKm: min(maximumRadiusKm, max(10, $0.radiusKm))) }
        let box = boxes.dropFirst().reduce(boxes[0]) { a, b in
            LatLonBox(south: min(a.south, b.south), west: min(a.west, b.west), north: max(a.north, b.north), east: max(a.east, b.east))
        }
        let pad = (minutes + marginMinutes) * 60
        return LightningRequest(box: box, interval: DateInterval(start: first.addingTimeInterval(-pad), end: last.addingTimeInterval(pad)))
    }

    /// How long a fetch reaching up to the present counts as current (live mode asks again after it, once per new
    /// volume rather than on every list change).
    static let freshness: TimeInterval = 60

    /// Whether data fetched for `have` at `fetchedAt` answers `want`. Strokes after `fetchedAt` had not happened
    /// then, so a span reaching past it is covered only while the fetch is fresh.
    static func covers(_ have: LightningRequest, fetchedAt: Date?, _ want: LightningRequest, now: Date = Date()) -> Bool {
        let end = min(have.interval.end, fetchedAt ?? have.interval.end)
        let needed = min(want.interval.end, now.addingTimeInterval(-freshness))
        return have.box.contains(want.box) && have.interval.start <= want.interval.start && end >= needed
    }

    /// Volumes within this many hours of the shown one share a request.
    static let clusterHours = 12.0
    /// Radars within this many degrees of latitude (twice it in longitude) of the shown one share a request.
    static let siteSpanDegrees = 10.0

    /// Whether `a` and `b` are one case: overlapping areas, and together at most `clusterHours` × 2 long.
    static func joinable(_ a: LightningRequest, _ b: LightningRequest) -> Bool {
        let span = max(a.interval.end, b.interval.end).timeIntervalSince(min(a.interval.start, b.interval.start))
        return a.box.intersects(b.box) && span <= 2 * clusterHours * 3600
    }

    /// `a` and `b` together (the next fetch keeps what is already loaded).
    static func union(_ a: LightningRequest, _ b: LightningRequest) -> LightningRequest {
        let box = LatLonBox(south: min(a.box.south, b.box.south), west: min(a.box.west, b.box.west),
                            north: max(a.box.north, b.box.north), east: max(a.box.east, b.box.east))
        return LightningRequest(box: box, interval: DateInterval(start: min(a.interval.start, b.interval.start),
                                                                 end: max(a.interval.end, b.interval.end)))
    }

    /// "Lightning ±2.5 min: 14 × ground, 67 + cloud" (counts of the strokes in view).
    static func legend(minutes: Double, ground: Int, cloud: Int, partial: Bool) -> String {
        "Lightning " + window(minutes) + ": \(ground) × ground, \(cloud) + cloud" + (partial ? " (partial coverage)" : "")
    }

    /// The legend's compact forms, for small maps (`Renderer.legendPanel(forms:)`): "Lightning ±2.5 min: 14 ×, 67 +",
    /// then without the counts.
    static func compactLegends(minutes: Double, ground: Int, cloud: Int, partial: Bool) -> [String] {
        let rule = "Lightning " + window(minutes)
        return [rule + ": \(ground) ×, \(cloud) +" + (partial ? " (partial)" : ""), rule]
    }

    static func window(_ minutes: Double) -> String {
        minutes == minutes.rounded() ? String(format: "±%.0f min", minutes) : String(format: "±%.1f min", minutes)
    }
}

extension ViewerModel {
    // MARK: Lightning overlay

    /// The credits of what the map overlays show (exported images add them to their credit line).
    var overlayCredits: [String] {
        lightningCredits + stationCredits + environmentCredits + hailCredits + rotationCredits
    }

    /// The lightning overlay's credit while it is shown with data.
    var lightningCredits: [String] {
        guard lightning.shown, let data = lightning.data, data.coverage.hasData else { return [] }
        return [data.attribution]
    }

    /// The window in effect (minutes either side of the data time).
    var lightningWindowMinutes: Double {
        let site = current?.siteID
        return LightningPlanner.windowMinutes(user: lightning.windowMinutes,
                                              times: volumes.filter { $0.siteID == site }.map(\.time))
    }

    func toggleLightning() {
        lightning.shown.toggle()
        if lightning.shown {
            refreshLightning()
            note("Lightning " + LightningPlanner.window(lightningWindowMinutes) + " of the volume time (FMI open data, CC BY 4.0): × ground stroke, + cloud")
        } else {
            lightning.task?.cancel()
            lightning.task = nil
            lightning.pending = nil
            lightning.status = .off
            note("Lightning off")
        }
        notify([.scene, .info])
    }

    func toggleLightningAgeColours() {
        lightning.ageColours.toggle()
        lightning.layers.removeAll()
        note(lightning.ageColours ? "Lightning coloured by age (dark red oldest → white newest)" : "Lightning: one colour")
        notify(.scene)
    }

    /// ±`minutes` (nil: half the volume interval).
    func setLightningWindow(_ minutes: Double?) {
        lightning.windowMinutes = minutes.map { max(0.5, min(60, $0)) }
        lightning.layers.removeAll()
        refreshLightning()
        note("Lightning window " + LightningPlanner.window(lightningWindowMinutes) + (minutes == nil ? " (half the volume interval)" : ""))
        notify(.scene)
    }

    /// What the loaded volumes around `time` need (default: the shown volume's): those within
    /// `LightningPlanner.clusterHours` of it, so an archive case and live data loaded together are two requests of
    /// hours, not one of months; a radar far from the shown one (another continent) is left out likewise.
    func lightningRequest(around time: Date? = nil) -> LightningRequest? {
        guard let anchor = time ?? current?.time ?? volumes.last?.time else { return nil }
        let near = volumes.filter { abs($0.time.timeIntervalSince(anchor)) <= LightningPlanner.clusterHours * 3600 }
        var sites: [String: (centre: LatLon, radiusKm: Double)] = [:]
        for v in near {
            let site = v.volume.site
            let reach = (v.volume.sweeps.map(\.maxRange).max() ?? 250_000) / 1000
            let old = sites[v.siteID]?.radiusKm ?? 0
            sites[v.siteID] = (LatLon(latitude: site.latitude, longitude: site.longitude), max(old, reach))
        }
        if let here = current?.volume.site, sites.count > 1 {
            let centre = LatLon(latitude: here.latitude, longitude: here.longitude)
            sites = sites.filter { abs($0.value.centre.latitude - centre.latitude) <= LightningPlanner.siteSpanDegrees
                && abs($0.value.centre.longitude - centre.longitude) <= 2 * LightningPlanner.siteSpanDegrees }
        }
        return LightningPlanner.request(sites: Array(sites.values), times: near.map(\.time), minutes: lightningWindowMinutes)
    }

    /// Fetches what the loaded volumes need unless it is loaded or on its way. Called when the overlay is turned on and
    /// when the loaded list changes; never per frame.
    func refreshLightning() {
        guard lightning.shown, let want = lightningRequest() else { return }
        if let have = lightning.fetched, LightningPlanner.covers(have, fetchedAt: lightning.fetchedAt, want) { return }
        if let pending = lightning.pending, LightningPlanner.covers(pending, fetchedAt: nil, want) { return }
        // Grown from what is loaded when it is the same case (keeps the strokes already there); else replaced.
        let request = lightning.fetched.flatMap { LightningPlanner.joinable($0, want) ? LightningPlanner.union($0, want) : nil } ?? want
        guard let source = lightning.source ?? LightningSources.best(for: request.box) else {
            lightning.status = .noCoverage("No lightning provider covers this area (FMI lightning: 50–72 N, 5 W–42 E)")
            lightning.layers.removeAll()
            notify([.scene, .info])
            return
        }
        let coverage = source.coverage(of: request.box)
        guard coverage.hasData else {
            lightning.status = .noCoverage(coverage.note ?? "No lightning coverage here")
            lightning.layers.removeAll()
            notify([.scene, .info])
            return
        }
        lightning.task?.cancel()
        lightning.pending = request
        lightning.fetchCount += 1
        if lightning.data == nil { lightning.status = .loading }
        let started = Date()
        // The request runs off the main thread (network, cache files, parsing); only the result comes back here.
        // A short wait first, so the list changes of a batch of files being opened make one request, not one each.
        lightning.task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                let data = try await Self.fetchLightning(source, request)
                guard !Task.isCancelled else { return }
                self?.installLightning(data, request: request, fetchedAt: started)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.lightningFailed(error)
            }
        }
        notify(.info)
    }

    /// User-initiated: the volumes' analysis runs at `.utility` and can fill that priority's threads for minutes while
    /// an event loads; a fetch the user asked for (overlay on, another case shown) is scheduled ahead of it.
    nonisolated private static func fetchLightning(_ source: any LightningSource, _ request: LightningRequest) async throws -> LightningData {
        try await Task.detached(priority: .userInitiated) {
            try await source.strokes(in: request.box, during: request.interval)
        }.value
    }

    /// Puts fetched strokes in place (the app's fetch, or the `--render-png` one).
    func installLightning(_ data: LightningData, request: LightningRequest, fetchedAt: Date) {
        lightning.data = data
        lightning.fetched = request
        lightning.fetchedAt = fetchedAt
        lightning.pending = nil
        lightning.task = nil
        lightning.generation += 1
        lightning.layers.removeAll()
        lightning.status = data.coverage.hasData ? .ready : .noCoverage(data.coverage.note ?? "No lightning coverage here")
        notify([.scene, .info])
    }

    private func lightningFailed(_ error: any Error) {
        lightning.pending = nil
        lightning.task = nil
        lightning.status = .failed(error.localizedDescription)
        note("Lightning: \(error.localizedDescription)", isError: true)
        notify([.scene, .info])
    }

    /// Waits for the fetch in flight, if any (renders that must include the strokes). Polled rather than awaited, so a
    /// caller that is cancelled (a revoked MCP call) returns at once instead of waiting out a slow fetch; every end
    /// of a fetch clears or replaces `lightning.task`.
    func lightningSettled() async {
        guard let task = lightning.task else { return }
        while lightning.task == task, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The layer viewport `i` draws (plan views; nil while the overlay is off).
    func lightningLayer(_ i: Int) -> LightningLayer? {
        guard lightning.shown else { return nil }
        switch lightning.status {
        case .noCoverage: return LightningLayer(marks: [], ageColours: false, legend: "No lightning coverage")
        case .failed: return LightningLayer(marks: [], ageColours: false, legend: "Lightning: fetch failed")
        case .loading where lightning.data == nil: return LightningLayer(marks: [], ageColours: false, legend: "Lightning: loading…")
        default: break
        }
        guard let data = lightning.data, let time = derived[safe: i]?.dataTime ?? loaded(i)?.time else { return nil }
        let minutes = lightningWindowMinutes
        // Another case shown (a time outside what was fetched): asked for after this scene, not from inside it.
        if lightning.pending == nil, !data.interval.contains(time) {
            Task { @MainActor [weak self] in self?.refreshLightning() }
        }
        let key = LightningLayerKey(time: time, minutes: minutes, generation: lightning.generation, ageColours: lightning.ageColours)
        var layer: LightningLayer
        if let cached = lightning.layers[key] {
            layer = cached
        } else {
            let marks = LightningPlanner.strokes(data, around: time, minutes: minutes).map {
                LightningMark(latitude: $0.latitude, longitude: $0.longitude, cloudToGround: $0.isCloudToGround,
                              age: LightningPlanner.age(of: $0, around: time, minutes: minutes))
            }
            layer = LightningLayer(marks: marks, ageColours: lightning.ageColours, legend: "")
            if lightning.layers.count > 256 { lightning.layers.removeAll() }
            lightning.layers[key] = layer
        }
        let counts = lightningCountsInView(layer, viewport: i)
        var partial = false
        if case .partial = lightningCoverageInView(i, data: data) { partial = true }
        layer.legend = LightningPlanner.legend(minutes: minutes, ground: counts.ground, cloud: counts.cloud, partial: partial)
        layer.compactLegends = LightningPlanner.compactLegends(minutes: minutes, ground: counts.ground, cloud: counts.cloud, partial: partial)
        return layer
    }

    /// The provider's coverage of what viewport `i` shows: the test `lightning_summary` makes for its area, here for
    /// the visible map rather than the whole area fetched (a radar's reach, up to 300 km, leaves FMI's core network
    /// while a view of Helsinki does not). The fetch's verdict where the viewport has no map.
    func lightningCoverageInView(_ i: Int, data: LightningData) -> ObservationCoverage {
        guard let camera = viewports[safe: i]?.camera,
              let source = lightning.source ?? LightningSources.source(id: data.sourceID) else { return data.coverage }
        let r = rect(i)
        let halfW = Double(r.width) / 2 * camera.metresPerPixel, halfH = Double(r.height) / 2 * camera.metresPerPixel
        let lat = camera.centre.latitude, lon = camera.centre.longitude
        let dLat = halfH / LatLon.earthRadius * 180 / .pi
        let dLon = min(180, halfW / (LatLon.earthRadius * max(cos(lat * .pi / 180), 1e-6)) * 180 / .pi)
        let box = LatLonBox(south: max(-90, lat - dLat), west: max(-180, lon - dLon), north: min(90, lat + dLat), east: min(180, lon + dLon))
        return source.coverage(of: box)
    }

    /// Ground and cloud strokes of `layer` inside viewport `i`'s map.
    func lightningCountsInView(_ layer: LightningLayer, viewport i: Int) -> (ground: Int, cloud: Int) {
        guard let camera = viewports[safe: i]?.camera else { return (0, 0) }
        let r = rect(i)
        let frame = LocalFrame(origin: camera.centre)
        let halfW = Double(r.width) / 2 * camera.metresPerPixel, halfH = Double(r.height) / 2 * camera.metresPerPixel
        var ground = 0, cloud = 0
        for m in layer.marks {
            let local = frame.local(m.unitVector)
            guard local.z > 0 else { continue }
            let h = (local.x * local.x + local.y * local.y).squareRoot()
            let rho = atan2(h, local.z) * Sphere.radius
            let x = h > 0 ? local.x * rho / h : 0, y = h > 0 ? local.y * rho / h : 0
            guard abs(x) <= halfW, abs(y) <= halfH else { continue }
            if m.cloudToGround { ground += 1 } else { cloud += 1 }
        }
        return (ground, cloud)
    }

    /// The status bar's lightning part: the window and counts in the focused view, or why nothing is drawn.
    var lightningStatusText: String? {
        guard lightning.shown else { return nil }
        switch lightning.status {
        case .off: return nil
        case .loading: return "Lightning: loading…"
        case .noCoverage: return "No lightning coverage here"
        case .failed(let text): return "Lightning failed: " + text
        case .ready:
            guard let layer = lightningLayer(focused) else { return nil }
            return layer.legend + " in view"
        }
    }
}
