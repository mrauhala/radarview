import Foundation
import Metal
import Synchronization

/// A box in longitude / latitude degrees.
public struct GeoBox: Sendable, Hashable {
    public var minLon: Double
    public var minLat: Double
    public var maxLon: Double
    public var maxLat: Double

    public init(minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) {
        self.minLon = minLon
        self.minLat = minLat
        self.maxLon = maxLon
        self.maxLat = maxLat
    }

    public func intersects(_ other: GeoBox) -> Bool {
        minLon <= other.maxLon && other.minLon <= maxLon && minLat <= other.maxLat && other.minLat <= maxLat
    }

    /// Grown by `fraction` of its size on every side.
    public func expanded(by fraction: Double) -> GeoBox {
        let dx = (maxLon - minLon) * fraction, dy = (maxLat - minLat) * fraction
        return GeoBox(minLon: minLon - dx, minLat: max(-90, minLat - dy), maxLon: maxLon + dx, maxLat: min(90, maxLat + dy))
    }
}

/// A tile of a detail level (RadarData's `BasemapTileID`).
public struct BasemapTileKey: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var level: Int
    public var x: Int
    public var y: Int

    public init(level: Int, x: Int, y: Int) {
        self.level = level
        self.x = x
        self.y = y
    }

    public static func < (a: BasemapTileKey, b: BasemapTileKey) -> Bool { (a.level, a.y, a.x) < (b.level, b.y, b.x) }
    public var description: String { "L\(level)/\(x)/\(y)" }
}

/// Tiled high-detail lines over part of the map (the app adapts RadarData's `BasemapDetail`): coastline and lakes,
/// and per level any of borders, region borders and rivers. Called from the frame path (`levels`, `coverage`,
/// `kinds`, `tiles`: cheap, no tile data read) and from background loads (`polylines`).
public protocol BasemapDetailSource: Sendable {
    /// Levels coarsest first, with the view width (km, longer side) below which each is used.
    var levelWidths: [Double] { get }
    var coverage: GeoBox { get }
    /// The kinds of line each level carries (index = level). Inside the coverage, the coarse Natural Earth lines
    /// of these kinds are left out while the level is drawn.
    var levelKinds: [Set<BasemapLineKind>] { get }
    /// Non-empty tiles of `level` meeting `box`.
    func tiles(level: Int, box: GeoBox) -> [BasemapTileKey]
    /// The tile's lines, (lon, lat) degrees, one entry per kind.
    func polylines(of tile: BasemapTileKey) -> [BasemapPolylines]
}

extension BasemapDetailSource {
    /// Coastline and lakes only (sources from before format v3).
    public var levelKinds: [Set<BasemapLineKind>] { Array(repeating: [.coastline, .lake], count: levelWidths.count) }

    /// The kinds level `level` carries.
    public func kinds(level: Int) -> Set<BasemapLineKind> {
        let all = levelKinds
        return all.indices.contains(level) ? all[level] : [.coastline, .lake]
    }
}

/// Detail tiles resident on the GPU: one vertex buffer per tile (its kinds in drawing order, each one draw), LRU
/// within a vertex budget. Tiles are decoded and uploaded by one background worker, newest request first and the
/// view's own tiles before prefetched neighbours; the frame path only looks up what is resident and queues what is
/// missing, so it never waits. Tiles drawn in the current or the previous frame are never evicted.
final class BasemapDetailCache: Sendable {
    struct Batch: Sendable {
        var kind: BasemapLineKind
        var firstVertex: Int
        var segmentCount: Int
    }

    /// One resident tile. `MTLBuffer` is thread-safe to share once written.
    final class Tile: @unchecked Sendable {
        let buffer: MTLBuffer
        let batches: [Batch]
        let vertexCount: Int

        init(buffer: MTLBuffer, batches: [Batch], vertexCount: Int) {
            self.buffer = buffer
            self.batches = batches
            self.vertexCount = vertexCount
        }
    }

    private struct Entry {
        var tile: Tile
        var lastUsed: UInt64
    }

    private struct Request {
        var frame: UInt64
        /// In view (rather than a prefetched neighbour).
        var inView: Bool
    }

    private struct State {
        var tiles: [BasemapTileKey: Entry] = [:]
        /// Queued, with the latest request.
        var pending: [BasemapTileKey: Request] = [:]
        var working = false
        var vertices = 0
        var frame: UInt64 = 0
        var loads = 0
        var evictions = 0
    }

    /// Requests not repeated for this many frames are dropped (the view moved on).
    static let staleFrames: UInt64 = 120

    let source: any BasemapDetailSource
    private let device: MTLDevice
    private let budget: Int
    private let onLoad: @Sendable () -> Void
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "net.radarview.basemap-detail", qos: .userInitiated)
    var vertexBudget: Int { budget }

    init(source: any BasemapDetailSource, device: MTLDevice, vertexBudget: Int = 4_000_000, onLoad: @escaping @Sendable () -> Void) {
        self.source = source
        self.device = device
        budget = vertexBudget
        self.onLoad = onLoad
    }

    /// Starts a frame: tiles looked up from now on count as in view.
    func beginFrame() {
        state.withLock { $0.frame &+= 1 }
    }

    /// The resident tiles among `keys` (marked as in view), and whether all of them are resident.
    func resident(_ keys: [BasemapTileKey]) -> (tiles: [Tile], complete: Bool) {
        state.withLock { s in
            var tiles: [Tile] = []
            tiles.reserveCapacity(keys.count)
            for key in keys {
                guard var entry = s.tiles[key] else { continue }
                entry.lastUsed = s.frame
                s.tiles[key] = entry
                tiles.append(entry.tile)
            }
            return (tiles, tiles.count == keys.count)
        }
    }

    /// Queues the missing tiles among `keys`: the view's own (`inView`) or neighbours to prefetch.
    func request(_ keys: [BasemapTileKey], inView: Bool) {
        let start = state.withLock { s -> Bool in
            for key in keys where s.tiles[key] == nil {
                let urgent = inView || (s.pending[key].map { $0.inView && $0.frame == s.frame } ?? false)
                s.pending[key] = Request(frame: s.frame, inView: urgent)
            }
            guard !s.working, !s.pending.isEmpty else { return false }
            s.working = true
            return true
        }
        if start { queue.async { [weak self] in self?.work() } }
    }

    /// Loads `keys` now on the calling thread (offscreen renders and tests).
    func loadNow(_ keys: [BasemapTileKey]) {
        for key in keys where state.withLock({ $0.tiles[key] == nil }) {
            insert(key, Self.makeTile(source.polylines(of: key), device: device, label: "Basemap detail \(key)"))
        }
    }

    var residentVertexCount: Int { state.withLock { $0.vertices } }
    var residentTileCount: Int { state.withLock { $0.tiles.count } }
    var loadCount: Int { state.withLock { $0.loads } }
    var evictionCount: Int { state.withLock { $0.evictions } }
    /// The background worker has queued tiles left.
    var isWorking: Bool { state.withLock { $0.working } }
    /// Tiles requested and not yet resident.
    var pendingCount: Int { state.withLock { $0.pending.count } }
    func isResident(_ key: BasemapTileKey) -> Bool { state.withLock { $0.tiles[key] != nil } }

    /// Background: decodes and uploads queued tiles until none is left.
    private func work() {
        while let key = next() {
            insert(key, Self.makeTile(source.polylines(of: key), device: device, label: "Basemap detail \(key)"))
            onLoad()
        }
    }

    /// The most wanted queued tile (latest frame, then in view), dropping stale requests; nil ends the worker.
    private func next() -> BasemapTileKey? {
        state.withLock { s in
            var best: (key: BasemapTileKey, request: Request)?
            for (key, request) in s.pending {
                if s.tiles[key] != nil || s.frame &- request.frame > Self.staleFrames {
                    s.pending[key] = nil
                    continue
                }
                if let b = best, (b.request.frame, b.request.inView ? 1 : 0) >= (request.frame, request.inView ? 1 : 0) { continue }
                best = (key, request)
            }
            guard let best else {
                s.working = false
                return nil
            }
            s.pending[best.key] = nil
            return best.key
        }
    }

    private func insert(_ key: BasemapTileKey, _ tile: Tile?) {
        state.withLock { s in
            s.loads += 1
            guard let tile, s.tiles[key] == nil else { return }
            s.tiles[key] = Entry(tile: tile, lastUsed: s.frame)
            s.vertices += tile.vertexCount
            // Least recently used first; never a tile drawn in this frame or the one before (a frame may be between
            // `beginFrame` and its lookups), nor the one just loaded.
            guard s.vertices > budget else { return }
            let victims = s.tiles.filter { $0.value.lastUsed &+ 1 < s.frame && $0.key != key }
                .sorted { $0.value.lastUsed < $1.value.lastUsed }
            for (victim, entry) in victims {
                guard s.vertices > budget else { break }
                s.tiles[victim] = nil
                s.vertices -= entry.tile.vertexCount
                s.evictions += 1
            }
        }
    }

    /// Every kind in drawing order (rivers, region borders, lakes, coastline, borders), one batch each; each strip's
    /// last vertex ends its segment run.
    static func makeTile(_ polylines: [BasemapPolylines], device: MTLDevice, label: String) -> Tile? {
        var vertices: [GeoVertex] = []
        vertices.reserveCapacity(polylines.reduce(0) { $0 + $1.vertices.count })
        var batches: [Batch] = []
        for kind in BasemapLineKind.drawOrder {
            let first = vertices.count
            for layer in polylines where layer.kind == kind {
                for strip in layer.strips {
                    let lower = max(0, strip.lowerBound), upper = min(layer.vertices.count, strip.upperBound)
                    guard upper - lower >= 2 else { continue }
                    for i in lower..<upper {
                        let ll = layer.vertices[i]
                        let v = Sphere.unitVector(GeoPoint(latitude: Double(ll.y), longitude: Double(ll.x)))
                        vertices.append(GeoVertex(unitVector: v, startsSegment: i < upper - 1))
                    }
                }
            }
            if vertices.count - first >= 2 {
                batches.append(Batch(kind: kind, firstVertex: first, segmentCount: vertices.count - first - 1))
            }
        }
        guard !vertices.isEmpty, let buffer = vertices.withUnsafeBytes({ raw in
            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
        }) else { return nil }
        buffer.label = label
        return Tile(buffer: buffer, batches: batches, vertexCount: vertices.count)
    }
}

/// Which detail level a plan view draws, with hysteresis so the level does not flicker at a threshold, and the level
/// actually shown (the previous one stays until every in-view tile of the new one is resident).
struct BasemapDetailChoice: Equatable {
    var target: Int?
    var shown: Int?

    /// The level for a view `widthKm` wide (longer side): the finest whose threshold exceeds it, nil when wider than
    /// every level. Keeps `current` while the width stays within 0.9…1.1 × the thresholds around it.
    static func level(widthKm: Double, widths: [Double], current: Int?) -> Int? {
        func finest(_ factor: (Int) -> Double) -> Int? {
            widths.indices.last { widthKm < widths[$0] * factor($0) }
        }
        let plain = finest { _ in 1 }
        guard plain != current else { return current }
        if let c = current, widths.indices.contains(c) {
            // Stay while not clearly too wide for c, nor clearly narrow enough for the next finer level.
            let fitsCurrent = widthKm < widths[c] * 1.1
            let finerReached = c + 1 < widths.count && widthKm < widths[c + 1] * 0.9
            if fitsCurrent && !finerReached { return c }
        } else if current == nil, let first = widths.first, widthKm > first * 0.9 {
            return nil
        }
        return plain
    }
}
