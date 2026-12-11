import Foundation
import RadarCore
import RadarModel
import RadarRender
import Synchronization

/// The cells of one volume and their outlines.
nonisolated struct CellFrame: Sendable {
    var key: String
    var time: Date
    var cells: [StormCell]
    /// Closed outline rings of each cell's 1 km footprint (lat/lon), index-aligned with `cells`.
    var outlines: [[[GeoPoint]]]
    /// The sweeps segmented (nil: all).
    var sweeps: Set<Int>?
    /// `CellAnalyzer.fingerprint` of the volume segmented.
    var fingerprint: String
    /// The freezing level POH was computed with (nil: POH undefined).
    var freezingLevel: Double?
    /// The 0 °C surface POH took each column's freezing level from (nil: `freezingLevel` everywhere).
    var freezingField: IsothermSurface? = nil
    /// The −20 °C height the hail indices used (nil: none computed).
    var minus20: CellAnalyzer.Minus20? = nil
    var milliseconds: Double
}

/// Cells of the loaded time series of one radar, tracked.
nonisolated struct CellAnalysis: Sendable {
    var site: String
    var threshold: Double
    var likeWithLike: Bool
    /// Time order.
    var frames: [CellFrame]
    var tracking: CellTracker.Result
    /// Elevations of the like-with-like sweep set (empty when off).
    var commonElevations: [Double]
    /// Segmentation time of the frames computed in this run (the others came from the cache), and tracking time.
    var segmentationMilliseconds: Double
    var segmentedFrames: Int
    var trackingMilliseconds: Double

    func frameIndex(key: String) -> Int? { frames.firstIndex { $0.key == key } }

    func track(id: Int) -> CellTracker.Track? { tracking.tracks.first { $0.id == id } }

    /// Track id of cell `c` of frame `f`.
    func trackID(frame f: Int, cell c: Int) -> Int? {
        guard tracking.trackIDs.indices.contains(f), tracking.trackIDs[f].indices.contains(c) else { return nil }
        return tracking.trackIDs[f][c]
    }

    /// The cell of track `id` in frame `f`.
    func cellIndex(track id: Int, frame f: Int) -> Int? {
        guard tracking.trackIDs.indices.contains(f) else { return nil }
        return tracking.trackIDs[f].firstIndex(of: id)
    }
}

/// Segmentation (`CellSegmentation`) of each volume, cached per (volume, threshold, sweep set), and tracking
/// (`CellTracker`) over the frames. Synchronous: run it in a detached task.
nonisolated enum CellAnalyzer {
    static let thresholds: [Double] = [35, 40, 45]

    /// The −20 °C height (m MSL at the radar) and its sloping surface, for the hail indices.
    struct Minus20: Sendable, Hashable {
        var height: Double
        var field: IsothermSurface?
    }

    static func cacheKey(_ key: String, fingerprint: String, threshold: Double, sweeps: Set<Int>?, freezingLevel: Double?,
                         field: IsothermSurface? = nil, minus20: Minus20? = nil) -> String {
        "\(key)|\(fingerprint)|\(threshold)|" + (sweeps.map { $0.sorted().map(String.init).joined(separator: ",") } ?? "all")
            + "|" + (freezingLevel.map { String(Int($0.rounded())) } ?? "-") + fieldTag(field)
            + (minus20.map { "|m\(Int($0.height.rounded()))" + fieldTag($0.field) } ?? "")
    }

    /// Identifies a freezing-level field in the cache key (its grid and a few heights).
    static func fieldTag(_ field: IsothermSurface?) -> String {
        guard let field else { return "" }
        var hasher = Hasher()
        hasher.combine(field.latitudes)
        hasher.combine(field.longitudes)
        for h in field.heights { hasher.combine(h.isFinite ? Int(h.rounded()) : -1) }
        return "|f\(UInt(bitPattern: hasher.finalize()) % 1_000_000_007)"
    }

    /// Changes when a volume under the same key gets new data (a live volume growing sweep by sweep): the sweep count
    /// and the reflectivity planes' addresses (the derived moments added later share them).
    static func fingerprint(_ volume: RadarVolume) -> String {
        var hasher = Hasher()
        for sweep in volume.sweeps {
            hasher.combine(sweep.moments[.dbzh].map { Int(bitPattern: $0.plane.baseAddress) } ?? 0)
        }
        return "\(volume.sweeps.count).\(UInt(bitPattern: hasher.finalize()))"
    }

    /// - Parameter freezingLevels: the freezing level (m MSL) per volume key for POH (`FreezingLevel.level`: the
    ///   user's value, else a confident bright-band estimate); POH is undefined for volumes without one.
    /// - Parameter minus20: the −20 °C height per volume key for the hail indices (`AnalysisStore.minus20`).
    static func run(volumes: [(key: String, volume: RadarVolume)], threshold: Double, likeWithLike: Bool,
                    freezingLevels: [String: Double] = [:], freezingFields: [String: IsothermSurface] = [:],
                    minus20: [String: Minus20] = [:],
                    cache: [String: CellFrame],
                    isCancelled: @escaping @Sendable () -> Bool = { false }) -> (analysis: CellAnalysis, computed: [String: CellFrame]) {
        let ordered = volumes.sorted { ($0.volume.nominalTime, $0.key) < ($1.volume.nominalTime, $1.key) }
        let common = likeWithLike && ordered.count > 1 ? CellTracker.commonSweeps(ordered.map(\.volume)) : nil
        let slots = Mutex<[Int: CellFrame]>([:])
        let reused = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: ordered.count) { k in
            // Cancelled (`AnalysisStore`): the volumes left are skipped; the frames done stay valid for the cache.
            guard !isCancelled() else { return }
            let (key, volume) = ordered[k]
            let sweeps = common?[k]
            let fingerprint = fingerprint(volume)
            let m20 = freezingLevels[key] == nil ? nil : minus20[key]
            let cacheKey = cacheKey(key, fingerprint: fingerprint, threshold: threshold, sweeps: sweeps,
                                    freezingLevel: freezingLevels[key], field: freezingFields[key], minus20: m20)
            if let hit = cache[cacheKey] {
                slots.withLock { $0[k] = hit }
                reused.withLock { $0 += 1 }
                return
            }
            let t = ContinuousClock.now
            var o = CellSegmentation.Options()
            o.threshold = threshold
            o.sweeps = sweeps
            o.freezingLevel = freezingLevels[key]
            o.freezingLevelField = freezingLevels[key] == nil ? nil : freezingFields[key]
            o.minus20Level = m20?.height
            o.minus20Field = m20?.field
            let cells = (try? CellSegmentation(volume: volume, options: o).segment()) ?? []
            let origin = LatLon(volume.site)
            let outlines = cells.map { outline(footprint: $0.footprint, origin: origin) }
            let frame = CellFrame(key: key, time: volume.nominalTime, cells: cells, outlines: outlines, sweeps: sweeps,
                                  fingerprint: fingerprint, freezingLevel: freezingLevels[key],
                                  freezingField: freezingLevels[key] == nil ? nil : freezingFields[key], minus20: m20,
                                  milliseconds: t.duration(to: .now).milliseconds)
            slots.withLock { $0[k] = frame }
        }
        let byIndex = slots.withLock { $0 }
        let frames = ordered.indices.compactMap { byIndex[$0] }
        var computed: [String: CellFrame] = [:]
        var segmentation = 0.0
        for f in frames {
            let k = cacheKey(f.key, fingerprint: f.fingerprint, threshold: threshold, sweeps: f.sweeps, freezingLevel: f.freezingLevel,
                             field: f.freezingField, minus20: f.minus20)
            if cache[k] == nil {
                computed[k] = f
                segmentation += f.milliseconds
            }
        }
        let tracking = CellTracker.track(frames: frames.map(\.cells))
        let elevations: [Double]
        if let common, let first = ordered.first, let set = common.first {
            elevations = set.map { first.volume.sweeps[$0].elevation }.sorted()
        } else {
            elevations = []
        }
        let site = ordered.first.map { $0.volume.site.id.isEmpty ? $0.volume.site.name : $0.volume.site.id } ?? ""
        return (CellAnalysis(site: site, threshold: threshold, likeWithLike: likeWithLike, frames: frames, tracking: tracking,
                             commonElevations: elevations, segmentationMilliseconds: segmentation,
                             segmentedFrames: computed.count, trackingMilliseconds: tracking.milliseconds), computed)
    }

    /// Outline rings of a footprint of 1 km plane-grid cells (`CellMask.footprintKey`) around `origin`: the
    /// boundary edges of the cell set chained into closed rings, collinear vertices dropped, corners cut once
    /// (Chaikin) so the 1 km steps read as a contour rather than a staircase.
    static func outline(footprint: [Int64], origin: LatLon) -> [[GeoPoint]] {
        struct V: Hashable { var i: Int64; var j: Int64 }
        let cells = Set(footprint.map { V(i: $0 / 2_000_000 - 1_000_000, j: $0 % 2_000_000 - 1_000_000) })
        guard !cells.isEmpty else { return [] }
        var next: [V: [V]] = [:]
        func edge(_ a: V, _ b: V) { next[a, default: []].append(b) }
        for c in cells {
            let (i, j) = (c.i, c.j)
            if !cells.contains(V(i: i, j: j - 1)) { edge(V(i: i, j: j), V(i: i + 1, j: j)) }
            if !cells.contains(V(i: i + 1, j: j)) { edge(V(i: i + 1, j: j), V(i: i + 1, j: j + 1)) }
            if !cells.contains(V(i: i, j: j + 1)) { edge(V(i: i + 1, j: j + 1), V(i: i, j: j + 1)) }
            if !cells.contains(V(i: i - 1, j: j)) { edge(V(i: i, j: j + 1), V(i: i, j: j)) }
        }
        var rings: [[GeoPoint]] = []
        while let start = next.keys.min(by: { ($0.j, $0.i) < ($1.j, $1.i) }) {
            var ring: [V] = [start]
            var current = start
            while var outs = next[current], let to = outs.popLast() {
                next[current] = outs.isEmpty ? nil : outs
                if to == start { break }
                ring.append(to)
                current = to
                if ring.count > 100_000 { break }
            }
            // Drop collinear vertices.
            var corners: [V] = []
            for (k, v) in ring.enumerated() {
                let a = ring[(k + ring.count - 1) % ring.count], b = ring[(k + 1) % ring.count]
                if (v.i - a.i) * (b.j - v.j) != (v.j - a.j) * (b.i - v.i) { corners.append(v) }
            }
            guard corners.count >= 3 else { continue }
            var smooth: [SIMD2<Double>] = []
            for (k, v) in corners.enumerated() {
                let p = SIMD2(Double(v.i), Double(v.j)) * 1000
                let n = corners[(k + 1) % corners.count]
                let q = SIMD2(Double(n.i), Double(n.j)) * 1000
                smooth.append(p + (q - p) * 0.25)
                smooth.append(p + (q - p) * 0.75)
            }
            rings.append(smooth.map { p in
                let ll = origin.point(x: p.x, y: p.y)
                return GeoPoint(latitude: ll.latitude, longitude: ll.longitude)
            })
        }
        return rings
    }
}
