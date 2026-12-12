import Foundation
import RadarCore
import RadarModel
import RadarRender

/// One volume's rotation-track layers (`RotationTrack.compute`), ready to accumulate.
nonisolated struct RotationTrackFrame: Sendable {
    var key: String
    var signature: String
    var frame: RotationTrack.Frame
    var milliseconds: Double

    var byteCount: Int { frame.byteCount }
}

/// The rotation tracks of the loaded volumes (`ViewportContent.rotationTrack`): per volume the layer maxima of the ASHR
/// the analysis made (`RotationTrack.compute` on a 1 km grid over the velocity sweeps' reach, at most ±250 km), and per
/// radar and layer their maximum over the volumes a view's window holds (`accumulation`).
///
/// Volumes are computed one at a time off the main thread, in the order `want` gives (the views' windows first), and
/// cached per volume and shear analysis (`ViewerModel.rotationJob`'s signature: a recomputed analysis recomputes the
/// frame), at most `budget` bytes. A computation whose volume is no longer wanted when it ends — removed, its analysis
/// redone, the series changed — is discarded, and one running for a volume dropped meanwhile is stopped (`work`
/// counts both). Offscreen renders compute at once (`synchronous`).
///
/// The accumulation of a window is cached per radar, layer and view and extended with the frames it lacks when the window
/// grows (stepping on, a frame arriving); a window that lost a frame (stepping back) is accumulated again from the
/// cached frames. `RotationTrack.Accumulation` does not depend on the order of its frames.
final class RotationTrackStore {
    nonisolated struct Job: Sendable {
        var key: String
        var volume: RadarVolume
        /// Per sweep index: the ASHR was made from dealiased velocity (`VolumeAnalysis.shear`).
        var dealiased: [Int: Bool]
        var signature: String
    }

    static let budget = 384 << 20
    /// Grid spacing and the farthest reach (m), as the hail maps.
    nonisolated static let spacing = 1000.0
    nonisolated static let maximumReach = 250_000.0
    /// The product's options: the analysis' ASHR only (no shear is computed here from raw velocity).
    nonisolated static let options: RotationTrack.Options = {
        var o = RotationTrack.Options()
        o.shear = nil
        return o
    }()

    private(set) var frames: [String: RotationTrackFrame] = [:]
    private var queue: [Job] = []
    private var running: (job: Job, flag: CancellationFlag)?
    /// The signature wanted per key (`want`): a frame finishing with another is discarded.
    private var wanted: [String: String] = [:]
    /// The keys wanted, in order of priority (the trim keeps the first ones).
    private var priority: [String] = []
    /// Volumes a view's window holds whose frames the budget leaves out (`ViewerModel.scheduleRotationTracks`).
    var overBudget: Set<String> = []
    /// Offscreen renders: `want` computes at once on the calling thread.
    var synchronous = false
    /// A frame is in (main thread).
    var onFrame: ((String) -> Void)?
    /// The background computations, for their cancellation and for tests (event counts).
    let work = AnalysisWork()
    /// Tests: awaited before each background computation starts.
    var runGate: (@Sendable () async -> Void)?

    private struct Accumulated {
        var signatures: Set<String>
        var track: RotationTrack.Accumulation
        var layers: [RotationSense: ProductGridLayer] = [:]
    }

    /// Per radar, layer and viewport (`accumulationID` and the viewport's index).
    private var accumulations: [String: Accumulated] = [:]

    deinit { work.cancelAll() }

    /// The frame of `key` computed with exactly this signature.
    func frame(_ key: String, signature: String) -> RotationTrackFrame? {
        guard let f = frames[key], f.signature == signature else { return nil }
        return f
    }

    var isIdle: Bool { running == nil && queue.isEmpty }

    /// Whether the frame with `signature` is being computed or waits for it.
    func isPending(_ signature: String) -> Bool {
        (running.map { $0.job.signature == signature && !$0.flag.isSet } ?? false) || queue.contains { $0.signature == signature }
    }

    /// The frames wanted now, most urgent first: replaces what was queued. A running computation whose volume is not
    /// among them (or is with another signature) is stopped and its result discarded.
    func want(_ jobs: [Job]) {
        priority = jobs.map(\.key)
        wanted = Dictionary(jobs.map { ($0.key, $0.signature) }, uniquingKeysWith: { a, _ in a })
        if let running, wanted[running.job.key] != running.job.signature { running.flag.set() }
        let busy = running.flatMap { $0.flag.isSet ? nil : $0.job.signature }
        queue = jobs.filter { frames[$0.key]?.signature != $0.signature && $0.signature != busy }
        if synchronous {
            while !queue.isEmpty {
                let job = queue.removeFirst()
                install(Self.compute(job, isCancelled: { false }))
            }
        } else {
            pump()
        }
    }

    /// Drops the frames of volumes no longer loaded, and stops the computation of one.
    func retain(_ keys: Set<String>) {
        frames = frames.filter { keys.contains($0.key) }
        queue.removeAll { !keys.contains($0.key) }
        wanted = wanted.filter { keys.contains($0.key) }
        if let running, !keys.contains(running.job.key) { running.flag.set() }
    }

    private func pump() {
        guard running == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        let flag = CancellationFlag(), work = work, gate = runGate
        running = (job, flag)
        work.begin(flag)
        Task.detached(priority: .userInitiated) { [weak self] in
            await gate?()
            let frame = Self.compute(job, isCancelled: { flag.isSet })
            await self?.finish(frame, flag: flag)
            // After `finish`, which decides whether the frame is discarded (and then sets the flag): counted then.
            work.returned(flag)
            work.end(flag)
        }
    }

    private func finish(_ frame: RotationTrackFrame, flag: CancellationFlag) {
        running = nil
        // Stopped, or no longer wanted with this signature (the volume removed or re-analysed, the series changed).
        if flag.isSet || wanted[frame.key] != frame.signature {
            flag.set()
        } else {
            install(frame)
            onFrame?(frame.key)
        }
        pump()
    }

    private func install(_ frame: RotationTrackFrame) {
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

    // MARK: Accumulation

    /// "fikuo|0-2000".
    nonisolated static func accumulationID(site: String, layer: RotationTrack.Layer) -> String {
        "\(site)|\(Int(layer.bottom))-\(Int(layer.top))"
    }

    /// The maximum of `layer` over `frames` (one radar's), cached under `id`: extended when only frames were added,
    /// made again when one was taken away. nil without frames.
    func accumulation(_ id: String, layer: RotationTrack.Layer, frames: [RotationTrackFrame]) -> RotationTrack.Accumulation? {
        guard !frames.isEmpty else {
            accumulations[id] = nil
            return nil
        }
        let signatures = Set(frames.map(\.signature))
        if var cached = accumulations[id], cached.signatures.isSubset(of: signatures),
           frames.allSatisfy({ cached.signatures.contains($0.signature) || cached.track.covers($0.frame) }) {
            guard cached.signatures != signatures else { return cached.track }
            for f in frames where !cached.signatures.contains(f.signature) { cached.track.add(f.frame) }
            cached.signatures = signatures
            cached.layers = [:]
            accumulations[id] = cached
            return cached.track
        }
        guard let track = RotationTrack.Accumulation.accumulate(frames.map(\.frame), layer: layer) else { return nil }
        accumulations[id] = Accumulated(signatures: signatures, track: track)
        return track
    }

    /// The drawn layer of the accumulation cached under `id` (made once per accumulation and sense).
    func gridLayer(_ id: String, sense: RotationSense) -> ProductGridLayer? {
        guard var cached = accumulations[id] else { return nil }
        if let layer = cached.layers[sense] { return layer }
        guard let layer = Self.gridLayer(cached.track, sense: sense) else { return nil }
        cached.layers[sense] = layer
        accumulations[id] = cached
        return layer
    }

    /// Drops the accumulations of radars no longer loaded.
    func retainAccumulations(sites: Set<String>) {
        accumulations = accumulations.filter { sites.contains(String($0.key.split(separator: "|").first ?? "")) }
    }

    /// The accumulation as a product grid: the value of `sense` where a frame had shear, a value beyond the scale's weak
    /// end (the grey veil) where the layer was sampled without one, NaN (nothing drawn) where it was never sampled.
    nonisolated static func gridLayer(_ track: RotationTrack.Accumulation, sense: RotationSense) -> ProductGridLayer? {
        let n = track.grid.count
        let veil: Float = sense == .cyclonic ? -1e6 : 1e6
        var values = [Float](repeating: .nan, count: n)
        let core: RotationTrack.Sense = sense == .cyclonic ? .cyclonic : .anticyclonic
        for p in 0..<n {
            switch track.coverage(at: p) {
            case .notSampled: continue
            case .sampled: values[p] = veil
            case .shear:
                let v = track.value(core, at: p)
                values[p] = v.isFinite ? v : veil
            }
        }
        let g = track.grid
        guard let grid = ProductGrid(site: GeoPoint(latitude: track.site.latitude, longitude: track.site.longitude), spacing: g.spacing,
                                     nx: g.nx, ny: g.ny, originX: g.originX, originY: g.originY, values: values) else { return nil }
        let scale = sense == .cyclonic ? VolumeColorScales.rotationCyclonic : VolumeColorScales.rotationAnticyclonic
        return ProductGridLayer(grid: grid, scale: scale, note: "grey: sampled, weaker · clear: not sampled")
    }

    // MARK: Computation

    /// The grid over the reach of the sweeps carrying shear or velocity (rounded up to 10 km, so the grids of one
    /// radar's volumes are concentric and aligned).
    nonisolated static func grid(for volume: RadarVolume) -> GroundGrid {
        let beam = BeamGeometry.standard
        let reach = volume.sweeps.filter { $0.moments[.azimuthalShear] != nil || VelocityInput.choose($0) != nil }
            .map { beam.groundDistance(range: $0.maxRange, elevation: $0.elevation) }.max() ?? 0
        let rounded = min(maximumReach, max(10_000, (reach / 10_000).rounded(.up) * 10_000))
        return GroundGrid(spacing: spacing, halfExtent: rounded)
    }

    /// Bytes a frame of `volume` holds (`RotationTrack.Frame.byteCount`), for the budget before it is computed.
    nonisolated static func estimatedBytes(_ volume: RadarVolume) -> Int {
        grid(for: volume).count * options.layers.count * (2 * MemoryLayout<Float>.stride + 1)
    }

    nonisolated static func compute(_ job: Job, isCancelled: @Sendable () -> Bool) -> RotationTrackFrame {
        let start = ContinuousClock.now
        let frame = RotationTrack.compute(volume: job.volume, grid: grid(for: job.volume), options: options, dealiased: job.dealiased,
                                          isCancelled: isCancelled)
        return RotationTrackFrame(key: job.key, signature: job.signature, frame: frame, milliseconds: start.duration(to: .now).milliseconds)
    }
}
