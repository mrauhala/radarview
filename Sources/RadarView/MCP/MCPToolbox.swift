import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Synchronization

// MARK: MCP (M7)

/// The RadarView tools behind the MCP server. Every tool runs on the main actor against the host's model;
/// downloads, decoding, analysis and searches run in detached tasks so the main thread stays free (the window
/// keeps drawing while Claude works). Tool calls are serialised by the server (one viewer state).
final class MCPToolbox {
    let host: any MCPViewerHost
    let output: OutputDirectory
    var model: ViewerModel { host.model }

    /// Planes loaded by `open_event` may not exceed this (the model also keeps at most 36 volumes per radar and
    /// 144 in all).
    static let maximumSessionBytes = 4 << 30
    /// Cells of the last `list_cells` per (radar, threshold, freezing level, volume set).
    var cellRuns: [String: MCPCellRun] = [:]
    /// What `open_event` loaded last (for `session_status`).
    var lastEvent: JSONValue?
    /// The newest `open_event` load (running or finished), and the number of loads so far (job ids).
    var loadJob: MCPLoadJob?
    var loadCount = 0
    /// Bumped when the session is replaced or closed: a call that waited with the gate handed back checks it.
    var sessionEpoch = 0
    /// Longest a tool waits for a background load or analysis before it returns saying what it waits for and about
    /// how long that takes (s): below the ~2 min after which clients move a call to the background.
    var waitLimit: TimeInterval = 90
    /// Lists the archives `find_radars` checks for volumes at a time (tests give a fake lister).
    var presence = VolumePresenceChecker()
    /// The annotation labels the last `renderScene` left out although their point was on the map, as notes.
    var labelsLeftOut: [String] = []

    init(host: any MCPViewerHost, output: OutputDirectory) {
        self.host = host
        self.output = output
    }

    /// The output folder: `--output-dir`, else `RADARVIEW_MCP_OUTPUT_DIR`, else ~/Pictures/RadarView (a temporary
    /// folder when that cannot be created).
    static func outputDirectory(argument: String?) -> OutputDirectory {
        let env = ProcessInfo.processInfo.environment["RADARVIEW_MCP_OUTPUT_DIR"]
        if let path = argument ?? env, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            return OutputDirectory(root: URL(fileURLWithPath: expanded, isDirectory: true))
        }
        let preferred = OutputDirectory(root: OutputDirectory.defaultRoot())
        if (try? preferred.prepare()) != nil { return preferred }
        return OutputDirectory(root: FileManager.default.temporaryDirectory.appendingPathComponent("RadarView", isDirectory: true))
    }

    /// Every tool, in the order `tools/list` shows them.
    func tools() -> [MCPTool] {
        discoveryTools() + sessionTools() + viewTools() + imageTools() + analysisTools() + columnTools() + observationTools()
            + environmentTools() + liveTools()
    }

    /// A tool whose handler runs on the main actor. `.concurrent` tools skip the server's one-at-a-time gate: only
    /// for read-only status tools (they run on the main actor between the awaits of a long call).
    func tool(_ name: String, _ title: String, _ description: String, input: JSONValue, output: JSONValue? = nil,
              annotations: ToolAnnotations, scheduling: MCPTool.Scheduling = .serial,
              _ body: @escaping @MainActor (MCPToolbox, MCPArguments, ToolContext) async throws -> ToolResult) -> MCPTool {
        MCPTool(name: name, title: title, description: description, inputSchema: input, outputSchema: output,
                annotations: annotations, scheduling: scheduling) { [self] arguments, context in
            try await body(self, MCPArguments(arguments), context)
        }
    }

    // MARK: Times

    func parseTime(_ raw: String?, name: String, relativeTo base: Date? = nil, isEnd: Bool = false) throws -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let date = EventTime.parse(raw, relativeTo: base, now: Date(), isEnd: isEnd) else {
            throw ToolFailure("\(name) \"\(raw)\" is not a time I can read. Use ISO-8601 UTC such as 2009-06-28T14:55Z "
                              + "(an offset like +03:00 is converted to UTC; \"now-2h\" also works).")
        }
        return date
    }

    static func iso(_ date: Date?) -> JSONValue {
        guard let date else { return .null }
        return .string(ISOTime.string(date))
    }

    // MARK: Loaded data

    /// The radars of the session (site ids, in arrival order).
    var radarIDs: [String] { model.radars.map(\.id) }

    func requireData() throws {
        guard !model.volumes.isEmpty else {
            throw ToolFailure("No radar data is loaded. Call open_event first (find_radars and list_volumes help choose).")
        }
    }

    /// The radar a call is about: the argument, else the focused viewport's radar, else the first.
    func radar(_ requested: String?) throws -> String {
        try requireData()
        if let requested {
            let folded = SiteSearch.fold(requested)
            guard let id = radarIDs.first(where: { SiteSearch.fold($0) == folded }) else {
                throw ToolFailure("Radar \(requested) is not loaded; loaded radars: \(radarIDs.joined(separator: ", ")).")
            }
            return id
        }
        return model.radarID(model.focused) ?? model.volumes.last?.siteID ?? radarIDs[0]
    }

    /// The radar's volumes, oldest first.
    func volumes(of radar: String) -> [LoadedVolume] {
        model.volumes.filter { $0.siteID == radar }
    }

    /// The volume of `radar` nearest `time` (the shown one when no time is given).
    func volume(radar requested: String?, time: Date?) throws -> LoadedVolume {
        let radar = try radar(requested)
        if let time {
            guard let v = model.nearestVolume(site: radar, to: time) else { throw ToolFailure("No volume of \(radar) is loaded.") }
            if abs(v.time.timeIntervalSince(time)) > 900 {
                throw ToolFailure("The volume of \(radar) nearest \(ISOTime.string(time)) is at \(ISOTime.string(v.time)), more than 15 min away. "
                                  + "Loaded: \(timeSpan(volumes(of: radar))). Load that time with open_event.")
            }
            return v
        }
        if let shown = model.loaded(model.focused), shown.siteID == radar { return shown }
        if let shown = model.viewports.indices.lazy.compactMap({ self.model.loaded($0) }).first(where: { $0.siteID == radar }) {
            return shown
        }
        guard let last = volumes(of: radar).last else { throw ToolFailure("No volume of \(radar) is loaded.") }
        return last
    }

    func timeSpan(_ volumes: [LoadedVolume]) -> String {
        guard let first = volumes.first, let last = volumes.last else { return "nothing" }
        return "\(volumes.count) volume\(volumes.count == 1 ? "" : "s") \(ISOTime.string(first.time)) – \(ISOTime.string(last.time))"
    }

    /// Runs `body` off the main actor and returns its value; throws `CancellationError` when the calling tool call is
    /// cancelled (a client's cancel, a disconnect, control turned off). A plain `Task.detached` does not inherit
    /// cancellation: here the detached task is cancelled too and `flag` is set, which long loops in `body` check
    /// (also on `concurrentPerform` threads, where `Task.isCancelled` is always false).
    nonisolated static func offMain<T: Sendable>(_ body: @escaping @Sendable (CancellationFlag) throws -> T) async throws -> T {
        let flag = CancellationFlag()
        let task = Task.detached(priority: .userInitiated) { try body(flag) }
        let value = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            flag.set()
            task.cancel()
        }
        try Task.checkCancellation()
        return value
    }

    /// Waits (with progress) until the analysis (dealiased velocity, VAD, SRV, shear) of `keys` exists; after
    /// `waitLimit` it fails saying how many are left and about how long they take. `releasingGate`: the call has
    /// changed nothing yet, so other calls may run meanwhile (the gate is handed back while it waits).
    func waitForAnalysis(_ keys: [String], context: ToolContext, releasingGate: Bool = false) async throws {
        // An analysis whose shear products predate an LLSD mask or kernel change counts as missing while work is queued.
        func missing() -> Int { model.analysis.pendingCount == 0 ? 0 : keys.count { !model.analysis.shearCurrent($0) } }
        // Keys the store no longer holds (volume removed meanwhile) cannot finish: pendingCount 0 ends the wait.
        guard missing() > 0 else { return }
        let start = Date()
        let first = missing()
        let epoch = sessionEpoch
        // The analysis this call waits for runs at user-initiated priority meanwhile (`AnalysisStore.beginWaiting`).
        let store = model.analysis
        store.beginWaiting()
        defer { store.endWaiting() }
        let wait = {
            var lastDone = -1
            while true {
                let left = missing()
                if left == 0 { return }
                let done = keys.count - left
                if done != lastDone {
                    await context.progress(Double(done), of: Double(keys.count),
                                           "Analysing volumes (dealiasing, VAD, SRV, shear): \(done) of \(keys.count) done")
                    lastDone = done
                }
                let elapsed = Date().timeIntervalSince(start)
                if elapsed >= self.waitLimit {
                    // The rate so far (per volume of this call), else of the whole queue.
                    let finished = first - left
                    let eta = finished > 0 ? elapsed / Double(finished) * Double(left) : nil
                    let text = "Not finished: the analysis (dealiasing) of \(left) of \(keys.count) volume(s) this call needs is still "
                        + "running after \(Int(elapsed)) s (\(self.model.analysis.pendingCount) queued in all). Call again "
                        + (eta.map { String(format: "in about %.0f s", $0) } ?? "in a minute or two") + "."
                    throw ToolFailure(text, data: ["queued_behind": "analysis", "volumes_left": .int(left),
                                                   "queued_in_all": .int(self.model.analysis.pendingCount),
                                                   "eta_s": eta.map { .rounded($0, 0) } ?? .null])
                }
                try context.checkCancellation()
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        if releasingGate {
            try await context.whileGateReleased { try await wait() }
            try checkSession(epoch)
        } else {
            try await wait()
        }
    }

    // MARK: Geometry and reliability context

    /// Beam geometry at a ground range (and azimuth) on a sweep (4/3-earth model): heights MSL in km. On a
    /// terrain-following sweep the elevation is the measured one of the ray at `azimuth` (the declared elevation is a
    /// placeholder there). Bottom and top use the vertical beam width (else the horizontal one); `beam_width_km` is
    /// the horizontal width across the beam.
    static func beam(_ volume: RadarVolume, sweep: Sweep, groundRange: Double, azimuth: Double? = nil) -> JSONValue {
        let geometry = BeamGeometry.standard
        let antenna = volume.site.height
        let terrainFollowing = sweep.isTerrainFollowing
        var elevation = sweep.elevation
        if terrainFollowing, let azimuth, let ray = SweepGeometry(sweep).ray(azimuth: azimuth) { elevation = sweep.rayElevation(ray) }
        guard let slant = geometry.slantRange(groundDistance: groundRange, elevation: elevation) else { return .null }
        let horizontal = volume.beamWidthH ?? volume.beamWidthV ?? 1.0
        let vertical = volume.beamWidthV ?? volume.beamWidthH ?? 1.0
        let centre = antenna + geometry.heightAboveAntenna(range: slant, elevation: elevation)
        let bottom = antenna + geometry.heightAboveAntenna(range: slant, elevation: elevation - vertical / 2)
        let top = antenna + geometry.heightAboveAntenna(range: slant, elevation: elevation + vertical / 2)
        var result: [String: JSONValue] = [
            "elevation_deg": .rounded(elevation, 2),
            "beam_centre_km_msl": .rounded(centre / 1000, 2),
            "beam_bottom_km_msl": .rounded(bottom / 1000, 2),
            "beam_top_km_msl": .rounded(top / 1000, 2),
            "beam_width_km": .rounded(slant * horizontal * .pi / 180 / 1000, 2),
            "gate_length_m": .rounded(sweep.rangeStep, 0),
        ]
        if terrainFollowing {
            result["terrain_following"] = .bool(true)
            result["declared_elevation_deg"] = .rounded(sweep.elevation, 2)
        }
        return .object(result)
    }

    nonisolated static func isDualPRF(_ sweep: Sweep) -> Bool {
        (sweep.highPRF ?? 0) > 0 && (sweep.lowPRF ?? 0) > 0 && sweep.highPRF != sweep.lowPRF
    }

    /// Caveats of one sweep at one range, as sentences (empty when none apply).
    /// `azimuth` (with `groundRange`): where the point is, for the beam height of a terrain-following sweep.
    func sweepFlags(_ loaded: LoadedVolume, sweepIndex: Int, groundRange: Double?, azimuth: Double? = nil, velocity: Bool) -> [String] {
        let volume = loaded.volume
        guard volume.sweeps.indices.contains(sweepIndex) else { return [] }
        let sweep = volume.sweeps[sweepIndex]
        var flags: [String] = []
        if velocity {
            let analysis = model.analysis.analysis(loaded.key)
            if let info = analysis?.dealias[sweepIndex] {
                // The dealiaser's own grade (SweepDealiasInfo.grade): poor makes a velocity finding unreliable.
                let reasons = info.gradeReasons.joined(separator: "; ")
                switch info.grade {
                case .poor:
                    flags.append(String(format: "dealiasing grade POOR (NI %.1f m/s: %@): velocities may be off by multiples of 2×NI",
                                        info.nyquist, reasons))
                case .fair:
                    flags.append(String(format: "dealiasing grade fair (NI %.1f m/s: %@)", info.nyquist, reasons))
                case .good:
                    break
                }
            } else if let reason = analysis?.skippedSweeps[sweepIndex] {
                flags.append("velocity not dealiased (\(reason)): aliasing possible")
            } else if analysis == nil, (sweep.nyquistVelocity ?? 99) < 25 {
                flags.append("velocity not yet dealiased (analysis pending): aliasing possible")
            }
            if Self.isDualPRF(sweep) {
                flags.append(sweep.rangeStep <= 130 ? "125 m dual-PRF sweep: velocity noisy (dual-PRF unfolding errors, often 25–56 m/s spikes)"
                             : "dual-PRF sweep: isolated unfolding errors possible")
            }
        }
        if let s = groundRange {
            let width = (volume.beamWidthH ?? 1.0) * .pi / 180 * s
            if s < 20_000 { flags.append("within 20 km of the radar: few gates across features, ground clutter, cone of silence above") }
            if s > 150_000 {
                // A terrain-following sweep: the elevation of the ray over the point (the declared one is nominal).
                let e = sweep.isTerrainFollowing ? azimuth.flatMap { SweepGeometry(sweep).ray(azimuth: $0) }.map(sweep.rayElevation)
                    ?? sweep.elevation : sweep.elevation
                let h = BeamGeometry.standard.slantRange(groundDistance: s, elevation: e)
                    .map { volume.site.height + BeamGeometry.standard.heightAboveAntenna(range: $0, elevation: e) } ?? 0
                flags.append(String(format: "far range (%.0f km): beam centre %.1f km above sea level and %.1f km wide; "
                                    + "low-level features are overshot and small ones smoothed", s / 1000, h / 1000, width / 1000))
            } else if width > 2000 {
                flags.append(String(format: "beam %.1f km wide here: features smaller than ~%.0f km are under-resolved", width / 1000,
                                    2 * width / 1000))
            }
        }
        return flags
    }

    /// Point → ground range (m) and azimuth (degrees) from the radar of `volume`.
    static func polar(_ volume: RadarVolume, _ point: LatLon) -> (range: Double, azimuth: Double) {
        let r = LatLon(volume.site).distanceAndAzimuth(to: point)
        return (r.distance, r.azimuth)
    }

    /// PPI sweeps (birdbath scans excluded) in elevation order.
    static func ppiSweeps(_ volume: RadarVolume) -> [Int] {
        volume.sweeps.indices.filter { !SweepMatching.isBirdbath(volume.sweeps[$0]) }
            .sorted { (volume.sweeps[$0].elevation, $0) < (volume.sweeps[$1].elevation, $1) }
    }

    func radarDescription(_ loaded: LoadedVolume) -> JSONValue {
        let site = loaded.volume.site
        return [
            "id": .string(loaded.siteID), "name": .string(site.name), "source": .string(loaded.reference.sourceID),
            "lat": .rounded(site.latitude, 4), "lon": .rounded(site.longitude, 4), "antenna_m_msl": .rounded(site.height, 0),
        ]
    }
}

/// Typed access to tool arguments (already validated against the schema).
struct MCPArguments {
    let raw: JSONValue
    init(_ raw: JSONValue) { self.raw = raw }

    subscript(_ key: String) -> JSONValue? {
        guard let v = raw[key], v != .null else { return nil }
        return v
    }

    func string(_ key: String) -> String? { self[key]?.stringValue }
    func double(_ key: String) -> Double? { self[key]?.doubleValue }
    func int(_ key: String) -> Int? { self[key]?.intValue }
    func bool(_ key: String) -> Bool? { self[key]?.boolValue }
    func strings(_ key: String) -> [String]? { self[key]?.arrayValue?.compactMap(\.stringValue) }

    /// lat/lon given as two numbers.
    func point(lat: String = "lat", lon: String = "lon") -> LatLon? {
        guard let a = double(lat), let b = double(lon) else { return nil }
        return LatLon(latitude: a, longitude: b)
    }
}

extension LatLon {
    var geoPoint: GeoPoint { GeoPoint(latitude: latitude, longitude: longitude) }
    var json: JSONValue { ["lat": .rounded(latitude, 4), "lon": .rounded(longitude, 4)] }
}

extension GeoPoint {
    var latLon: LatLon { LatLon(latitude: latitude, longitude: longitude) }
}

/// Set once when a tool call is cancelled; read from any thread (see `MCPToolbox.offMain`).
nonisolated final class CancellationFlag: Sendable {
    private let state = Atomic<Bool>(false)
    init() {}
    var isSet: Bool { state.load(ordering: .relaxed) }
    func set() { state.store(true, ordering: .relaxed) }
}
