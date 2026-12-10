import Foundation
import RadarCore
import RadarModel
import RadarRender

/// What a hail map of one volume depends on besides the volume: the reflectivity used and the 0 and −20 °C levels by
/// the freezing-level precedence (`AnalysisStore.freezingChoice`, `minus20`), the same inputs as the cells and
/// `--hail-maps`, with where they came from for the captions.
nonisolated struct HailMapInputs: Sendable, Hashable {
    var quantity: Quantity
    /// m MSL where `freezingField` has no value; nil: no POH and no MESH.
    var freezingLevel: Double?
    /// The model's 0 °C surface (POH takes it at each column); nil under a user's, sounding or bright-band value.
    var freezingField: IsothermSurface?
    var freezingOrigin: FreezingLevelCandidate.Origin?
    /// "ERA5 0.25° 15:00Z", "yours", "Jokioinen 12Z sounding", "bright band 14:55".
    var freezingLabel: String?
    /// m MSL where `minus20Field` has no value; nil: no MESH.
    var minus20: Double?
    var minus20Field: IsothermSurface?
    var minus20Label: String?

    /// Identifies a computed map: the volume (`CellAnalyzer.fingerprint`) and these inputs.
    func signature(key: String, volume: RadarVolume) -> String {
        "\(key)|\(CellAnalyzer.fingerprint(volume))|\(quantity.name)|" + (freezingLevel.map { String(Int($0.rounded())) } ?? "-")
            + CellAnalyzer.fieldTag(freezingField)
            + (freezingLevel == nil ? "" : minus20.map { "|m\(Int($0.rounded()))" + CellAnalyzer.fieldTag(minus20Field) } ?? "")
    }
}

/// The POH and MESH maps of one volume, ready to draw, and what the probe needs to read a column of them again.
nonisolated struct HailMapFrame: Sendable {
    var key: String
    var signature: String
    var inputs: HailMapInputs
    var grid: GroundGrid
    /// POH % and MESH mm with their reliability (`ProductGridLayer.probabilityOfHail`, `maximumExpectedHailSize`);
    /// nil when undefined (no freezing level; no −20 °C height for MESH).
    var poh: ProductGridLayer?
    var mesh: ProductGridLayer?
    /// The column geometry and options of the map: a probe evaluates the grid point under the cursor with them
    /// (`column(at:volume:)`), so it reads exactly the value drawn there with all its diagnostics.
    var geometry: ColumnGeometry?
    var options: ColumnProducts.Options
    var freezingUse: IsothermUse
    var minus20Use: IsothermUse?
    var milliseconds: Double
    /// Why there is no map at all ("no sweep carries DBZH").
    var failure: String?

    /// Bytes held (the grids' values and reliability, their textures once drawn, the geometry's tables).
    var byteCount: Int {
        let points = grid.count * MemoryLayout<Float>.stride
        let layers = [poh, mesh].compactMap { $0 }.reduce(0) { $0 + points * (($1.grid.reliability == nil ? 1 : 2) * 2) }
        return layers + 1 << 20
    }

    /// "hail maps 500×500 points (1 km) in 812 ms; max POH 100 % at 63.351 N 27.302 E; max MESH 29 mm at …".
    var summary: String {
        var parts = [String(format: "hail maps %d×%d points (%.0f km) in %.0f ms", grid.nx, grid.ny, grid.spacing / 1000, milliseconds)]
        for (name, layer, format) in [("POH", poh, "%.0f %%"), ("MESH", mesh, "%.0f mm")] {
            guard let layer, let p = layer.grid.values.indices.filter({ layer.grid.values[$0].isFinite })
                .max(by: { layer.grid.values[$0] < layer.grid.values[$1] }) else { continue }
            let x = grid.x(column: p % grid.nx), y = grid.y(row: p / grid.nx)
            let at = LatLon(latitude: layer.grid.site.latitude, longitude: layer.grid.site.longitude).point(x: x, y: y)
            parts.append("max \(name) " + String(format: format, layer.grid.values[p])
                         + String(format: " at %.3f %@ %.3f %@ (%.0f km)", abs(at.latitude), at.latitude < 0 ? "S" : "N", abs(at.longitude),
                                  at.longitude < 0 ? "W" : "E", (x * x + y * y).squareRoot() / 1000))
        }
        return parts.joined(separator: "; ")
    }

    /// The grid point the map draws at `point` (the shader's nearest-point lookup), evaluated alone: one column of
    /// every product, the same numbers as the map's. nil outside the grid.
    func column(at point: GeoPoint, volume: RadarVolume) -> (result: ColumnProducts.Result, distance: Double)? {
        guard let geometry, let layer = poh ?? mesh, let p = layer.grid.index(at: point) else { return nil }
        let x = grid.x(column: p % grid.nx), y = grid.y(row: p / grid.nx)
        let one = GroundGrid(spacing: grid.spacing, nx: 1, ny: 1, originX: x, originY: y)
        let result = ColumnPlan(geometry: geometry, grid: one).evaluate(volume: volume, options: options)
        return (result, (x * x + y * y).squareRoot())
    }
}

/// The hail maps of the loaded volumes: `ColumnProducts` on a 1 km grid over the radar's reach (at most ±250 km, as
/// `--hail-maps`), POH and MESH with their reliability. Computed one volume at a time off the main thread (the
/// shown volumes first, then the shown radar's other volumes outward in time, so stepping and loops find them
/// ready), cached per volume and inputs (a new environment or freezing level recomputes), at most `budget` bytes
/// (the volumes farthest from the shown ones go first). Offscreen renders compute at once (`synchronous`).
final class HailMapStore {
    struct Job: Sendable {
        var key: String
        var volume: RadarVolume
        var inputs: HailMapInputs
        var signature: String
    }

    static let budget = 384 << 20
    /// Volumes of a shown radar computed ahead, nearest in time first (the shown one included).
    static let prefetch = 24
    /// Grid spacing and the farthest reach (m), as `--hail-maps` and the cells' 1 km columns.
    nonisolated static let spacing = 1000.0
    nonisolated static let maximumReach = 250_000.0

    private(set) var frames: [String: HailMapFrame] = [:]
    /// The last column a probe read (frame signature and grid point).
    private var lastColumn: (id: String, result: ColumnProducts.Result, distance: Double)?
    private var queue: [Job] = []
    private var busy: Job?
    /// The keys wanted, in order of priority (the trim keeps the first ones).
    private var priority: [String] = []
    /// Offscreen renders: `want` computes at once on the calling thread.
    var synchronous = false
    /// A frame is in (main thread).
    var onFrame: ((String) -> Void)?

    /// The map of `key` computed with exactly these inputs.
    func frame(_ key: String, signature: String) -> HailMapFrame? {
        guard let f = frames[key], f.signature == signature else { return nil }
        return f
    }

    var isIdle: Bool { busy == nil && queue.isEmpty }

    /// Whether the map with `signature` is being computed or waits for it.
    func isPending(_ signature: String) -> Bool {
        busy?.signature == signature || queue.contains { $0.signature == signature }
    }

    /// The maps wanted now, most urgent first: replaces what was queued (a running computation finishes).
    func want(_ jobs: [Job]) {
        priority = jobs.map(\.key)
        queue = jobs.filter { frames[$0.key]?.signature != $0.signature && $0.signature != busy?.signature }
        if synchronous {
            while !queue.isEmpty {
                let job = queue.removeFirst()
                install(Self.compute(job))
            }
        } else {
            pump()
        }
    }

    /// The column of `frame` under `point` (`HailMapFrame.column`), the last one kept: the probe asks on every
    /// pointer move.
    func column(_ frame: HailMapFrame, at point: GeoPoint, volume: RadarVolume) -> (result: ColumnProducts.Result, distance: Double)? {
        guard let p = (frame.poh ?? frame.mesh)?.grid.index(at: point) else { return nil }
        let id = frame.signature + "#\(p)"
        if let last = lastColumn, last.id == id { return (last.result, last.distance) }
        guard let column = frame.column(at: point, volume: volume) else { return nil }
        lastColumn = (id, column.result, column.distance)
        return column
    }

    /// Drops the maps of volumes no longer loaded.
    func retain(_ keys: Set<String>) {
        frames = frames.filter { keys.contains($0.key) }
        queue.removeAll { !keys.contains($0.key) }
    }

    private func pump() {
        guard busy == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        busy = job
        Task.detached(priority: .userInitiated) {
            let frame = Self.compute(job)
            await MainActor.run { self.finish(frame) }
        }
    }

    private func finish(_ frame: HailMapFrame) {
        busy = nil
        install(frame)
        onFrame?(frame.key)
        pump()
    }

    private func install(_ frame: HailMapFrame) {
        frames[frame.key] = frame
        // Over the budget: the frames least wanted go first (never the one just made).
        var total = frames.values.reduce(0) { $0 + $1.byteCount }
        guard total > Self.budget else { return }
        let rank = Dictionary(priority.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        for key in frames.keys.sorted(by: { (rank[$0] ?? .max) > (rank[$1] ?? .max) }) where key != frame.key {
            guard total > Self.budget else { break }
            total -= frames[key]?.byteCount ?? 0
            frames[key] = nil
        }
    }

    /// The grid over the radar's reach.
    nonisolated static func grid(for volume: RadarVolume) -> GroundGrid {
        let reach = min(maximumReach, volume.sweeps.map(\.maxRange).max() ?? maximumReach)
        return GroundGrid(spacing: spacing, halfExtent: reach)
    }

    nonisolated static func compute(_ job: Job) -> HailMapFrame {
        let start = ContinuousClock.now
        let volume = job.volume, inputs = job.inputs
        let grid = grid(for: volume)
        var options = ColumnProducts.Options()
        options.quantity = inputs.quantity
        options.freezingLevel = inputs.freezingLevel
        options.freezingLevelField = inputs.freezingLevel == nil ? nil : inputs.freezingField
        if inputs.freezingLevel != nil, let m20 = inputs.minus20 {
            options.minus20Level = m20
            options.minus20Field = inputs.minus20Field
        }
        var frame = HailMapFrame(key: job.key, signature: job.signature, inputs: inputs, grid: grid, poh: nil, mesh: nil,
                                 geometry: nil, options: options, freezingUse: .none, minus20Use: nil, milliseconds: 0)
        do {
            let geometry = try ColumnGeometry(volume: volume, quantity: options.quantity, beamWidth: options.beamWidth,
                                              sweeps: options.sweeps, beam: options.beam)
            let result = ColumnPlan(geometry: geometry, grid: grid).evaluate(volume: volume, options: options)
            frame.geometry = geometry
            frame.poh = ProductGridLayer.probabilityOfHail(result, site: volume.site)
            frame.mesh = ProductGridLayer.maximumExpectedHailSize(result, site: volume.site)
            frame.freezingUse = result.freezingLevelUse
            frame.minus20Use = result.hail?.minus20Use
        } catch {
            frame.failure = (error as? ProductError).map { "\($0)" } ?? error.localizedDescription
        }
        frame.milliseconds = start.duration(to: .now).milliseconds
        return frame
    }
}
