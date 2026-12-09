import Foundation

/// Storm-cell tracking over consecutive volumes by footprint overlap after motion extrapolation, with a
/// nearest-centroid fallback (the TITAN approach, Dixon & Wiener 1993, JTECH 10, 785–797, simplified; SCIT,
/// Johnson et al. 1998, matches centroids only).
///
/// For each pair of consecutive frames:
/// 1. every old cell's footprint is shifted by its track's motion × Δt;
/// 2. old and new cells are linked when the shifted footprint overlaps the new one by at least
///    `minimumOverlap` of the smaller footprint and their centroids are within `maximumSpeed`·Δt plus the
///    old cell's radius; old cells without any link are linked to the nearest unlinked new centroid within
///    `maximumSpeed`·Δt;
/// 3. a new cell continues the track of the parent it overlaps most (by area) when it is also that parent's
///    main child (largest overlapping area);
///    other parents end there, `mergedInto` that track (a **merge**); other children of a parent start new
///    tracks with `splitFrom` set (a **split**).
///
/// Motion is the least-squares centroid velocity over the track's points within `motionWindow` since its
/// last merge or split (centroid jumps at those events are not motion). Frames further apart than
/// `maximumGap` break all tracks.
///
/// **Comparing volumes with different scan strategies** (FMI alternates three or four sweep sets): statistics
/// such as echo tops, VIL, the height of the maximum or the volume change with the sweeps present, so a time
/// series can show a 15-minute "sawtooth" that is not in the storm. `segmentAndTrack(likeWithLike: true)`
/// segments every volume on only the sweeps common to all (same elevation and gate length); each `Point`
/// records `scanElevations` either way, so the UI can mark which points used which sweeps.
public enum CellTracker {
    public struct Options: Sendable, Hashable {
        /// Fastest plausible cell motion (m/s).
        public var maximumSpeed: Double = 35
        /// Overlap as a fraction of the smaller footprint.
        public var minimumOverlap: Double = 0.1
        /// Frames further apart (s) break every track.
        public var maximumGap: TimeInterval = 960
        /// History used for the motion vector (s).
        public var motionWindow: TimeInterval = 1800
        public init() {}
    }

    public enum Event: String, Sendable, Hashable, Codable {
        /// First point of a new track.
        case start
        case continued
        /// The cell absorbed other tracks here (their `mergedInto` is this track).
        case merger
        /// First point of a track that split off another (`splitFrom`).
        case split
    }

    /// One observation of a tracked cell (summary statistics; the full cell is `frames[frame][cellIndex]`).
    public struct Point: Sendable {
        public var frame: Int
        public var time: Date
        public var cellIndex: Int
        public var event: Event
        /// Tracks that merged into this one at this point.
        public var mergedFrom: [Int]
        public var centroid: CellPoint
        public var maxReflectivity: Double
        public var maxLocation: CellPoint
        public var volume: Double
        public var footprintArea: Double
        public var vil: Double
        public var vilDensity: Double
        public var echoTops: [Double: Double]
        public var echoTopsOpen: [Double: Bool]
        public var probabilityOfHail: Double?
        public var dualPolarisation: DualPolarisationStatistics?
        public var scanElevations: [Double]
        /// The track's motion estimated up to and including this point (m/s), nil before two points.
        public var motion: WindVector?
    }

    public struct Track: Sendable, Identifiable {
        public var id: Int
        public var points: [Point]
        public var splitFrom: Int?
        public var mergedInto: Int?
        /// Latest motion (m/s, u east, v north); nil until the track has two points after its last event. For the
        /// motion at a given time use that point's `motion`.
        public var motion: WindVector?
        public var start: Date { points.first?.time ?? .distantPast }
        public var end: Date { points.last?.time ?? .distantPast }
        public var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    public struct Result: Sendable {
        public var tracks: [Track]
        public var frameTimes: [Date]
        /// Track id of every cell, `trackIDs[frame][cellIndex]`.
        public var trackIDs: [[Int]]
        public var milliseconds: Double

        /// Tracks alive in `frame`.
        public func tracks(inFrame frame: Int) -> [Track] {
            tracks.filter { t in t.points.contains { $0.frame == frame } }
        }
    }

    /// Tracks cells over frames (each frame one volume's cells, in time order).
    public static func track(frames: [[StormCell]], options: Options = Options()) -> Result {
        let clock = ContinuousClock.now
        var tracks: [Track] = []
        var trackIDs: [[Int]] = []
        let times = frames.map { $0.first?.time }
        var frameTimes: [Date] = []
        var lastTime: Date? = nil
        for (f, cells) in frames.enumerated() {
            let time = times[f] ?? lastTime ?? .distantPast
            frameTimes.append(time)
            var ids = [Int](repeating: -1, count: cells.count)
            let previousIDs = f > 0 ? trackIDs[f - 1] : []
            let previous = f > 0 ? frames[f - 1] : []
            let dt = f > 0 ? time.timeIntervalSince(frameTimes[f - 1]) : 0
            if f > 0 && dt > 0 && dt <= options.maximumGap && !previous.isEmpty && !cells.isEmpty {
                let links = link(previous: previous, previousMotion: previousIDs.map { tracks[$0].motion },
                                 current: cells, dt: dt, options: options)
                // Main child of each parent, main parent of each child (largest overlap; ties by volume).
                var mainChild = [Int](repeating: -1, count: previous.count)
                var mainParent = [Int](repeating: -1, count: cells.count)
                var bestChild = [Double](repeating: -1, count: previous.count)
                var bestParent = [Double](repeating: -1, count: cells.count)
                for l in links {
                    let childScore = l.score + cells[l.current].volume * 1e-9
                    if childScore > bestChild[l.previous] { bestChild[l.previous] = childScore; mainChild[l.previous] = l.current }
                    let parentScore = l.score + previous[l.previous].volume * 1e-9
                    if parentScore > bestParent[l.current] { bestParent[l.current] = parentScore; mainParent[l.current] = l.previous }
                }
                // Continuations first (a parent's main child that has it as its main parent), then splits.
                for j in cells.indices {
                    let i = mainParent[j]
                    guard i >= 0 else { continue }
                    if mainChild[i] == j {
                        ids[j] = previousIDs[i]
                    }
                }
                for j in cells.indices where ids[j] < 0 {
                    // A child that is not its main parent's main child: a fragment split off that parent.
                    let i = mainParent[j]
                    guard i >= 0 else { continue }
                    let id = tracks.count
                    tracks.append(Track(id: id, points: [], splitFrom: previousIDs[i], mergedInto: nil, motion: nil))
                    ids[j] = id
                    appendPoint(&tracks[id], cells[j], frame: f, cellIndex: j, event: .split)
                }
                // Merges: parents whose main child continues another track.
                var mergedFrom = [Int: [Int]]()
                for i in previous.indices {
                    let j = mainChild[i]
                    guard j >= 0, ids[j] >= 0, ids[j] != previousIDs[i] else { continue }
                    tracks[previousIDs[i]].mergedInto = ids[j]
                    mergedFrom[j, default: []].append(previousIDs[i])
                }
                for j in cells.indices {
                    let i = mainParent[j]
                    guard i >= 0, mainChild[i] == j, ids[j] == previousIDs[i] else { continue }
                    let merged = mergedFrom[j] ?? []
                    appendPoint(&tracks[ids[j]], cells[j], frame: f, cellIndex: j,
                                event: merged.isEmpty ? .continued : .merger, mergedFrom: merged)
                }
                for (j, merged) in mergedFrom where tracks[ids[j]].points.last?.frame == f {
                    let last = tracks[ids[j]].points.count - 1
                    if tracks[ids[j]].points[last].mergedFrom.isEmpty {
                        tracks[ids[j]].points[last].mergedFrom = merged
                        if tracks[ids[j]].points[last].event == .continued { tracks[ids[j]].points[last].event = .merger }
                    }
                }
            }
            for j in cells.indices where ids[j] < 0 {
                let id = tracks.count
                tracks.append(Track(id: id, points: [], splitFrom: nil, mergedInto: nil, motion: nil))
                ids[j] = id
                appendPoint(&tracks[id], cells[j], frame: f, cellIndex: j, event: .start)
            }
            for id in Set(ids) {
                let m = motion(of: tracks[id], window: options.motionWindow)
                tracks[id].motion = m
                if !tracks[id].points.isEmpty { tracks[id].points[tracks[id].points.count - 1].motion = m }
            }
            trackIDs.append(ids)
            lastTime = time
        }
        let elapsed = ContinuousClock.now - clock
        return Result(tracks: tracks, frameTimes: frameTimes, trackIDs: trackIDs,
                      milliseconds: Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
    }

    /// Segments every volume (in parallel) and tracks the cells. With `likeWithLike`, every volume is segmented
    /// on only the sweeps common to all of them (`commonSweeps`).
    public static func segmentAndTrack(volumes: [RadarVolume],
                                       segmentation: CellSegmentation.Options = CellSegmentation.Options(),
                                       tracking: Options = Options(),
                                       likeWithLike: Bool = false) throws -> (cells: [[StormCell]], result: Result) {
        let ordered = volumes.sorted { $0.nominalTime < $1.nominalTime }
        let common = likeWithLike ? commonSweeps(ordered, quantity: segmentation.quantity) : nil
        let slots = ConcurrentSlots<[StormCell]>(count: ordered.count)
        let errors = ConcurrentSlots<Error>(count: ordered.count)
        parallelFor(ordered.count) { k in
            var o = segmentation
            if let common { o.sweeps = common[k] }
            do {
                slots.set(k, try CellSegmentation(volume: ordered[k], options: o).segment())
            } catch {
                errors.set(k, error)
            }
        }
        if let error = errors.values().first { throw error }
        let frames = slots.values()
        return (frames, track(frames: frames, options: tracking))
    }

    /// Indices of each volume's sweeps whose (elevation ± 0.05°, gate length) occurs in every volume:
    /// the like-with-like sweep set for time series over volumes with different scan strategies.
    public static func commonSweeps(_ volumes: [RadarVolume], quantity: Quantity = .dbzh) -> [Set<Int>] {
        func usable(_ v: RadarVolume) -> [Int] {
            v.sweeps.indices.filter { v.sweeps[$0].moments[quantity] != nil && abs(v.sweeps[$0].elevation) < ElevationGroups.maxElevation }
        }
        func same(_ a: Sweep, _ b: Sweep) -> Bool {
            abs(a.elevation - b.elevation) <= ElevationGroups.elevationTolerance && abs(a.rangeStep - b.rangeStep) < 1
        }
        guard let first = volumes.first else { return [] }
        let lists = volumes.map(usable)
        let common = usable(first).map { first.sweeps[$0] }.filter { s in
            zip(volumes, lists).allSatisfy { v, list in list.contains { same(v.sweeps[$0], s) } }
        }
        return zip(volumes, lists).map { v, list in Set(list.filter { i in common.contains { same(v.sweeps[i], $0) } }) }
    }

    // MARK: Internals

    struct Link {
        let previous: Int
        let current: Int
        /// Ranks the parents of a child and the children of a parent: overlapping area (km², 1 km cells) for
        /// overlap links, below 0.01 for centroid fallback links.
        let score: Double
    }

    static func link(previous: [StormCell], previousMotion: [WindVector?], current: [StormCell], dt: Double,
                     options: Options) -> [Link] {
        var owners: [Int64: [Int]] = [:]
        for (j, c) in current.enumerated() { for key in c.footprint { owners[key, default: []].append(j) } }
        var links: [Link] = []
        var linkedPrevious = Set<Int>(), linkedCurrent = Set<Int>()
        let reach = options.maximumSpeed * dt
        var predicted: [(x: Double, y: Double)] = []
        for (i, p) in previous.enumerated() {
            let m = previousMotion[i] ?? WindVector(u: 0, v: 0)
            let dx = m.u * dt, dy = m.v * dt
            predicted.append((p.centroid.x + dx, p.centroid.y + dy))
            let di = Int64((dx / 1000).rounded()), dj = Int64((dy / 1000).rounded())
            var counts: [Int: Int] = [:]
            for key in p.footprint {
                if let list = owners[key + di * 2_000_000 + dj] { for j in list { counts[j, default: 0] += 1 } }
            }
            let radius = (p.footprintArea / .pi).squareRoot() * 1000
            for (j, n) in counts {
                let smaller = min(p.footprint.count, current[j].footprint.count)
                guard smaller > 0 else { continue }
                let fraction = Double(n) / Double(smaller)
                let distance = hypot(current[j].centroid.x - predicted[i].x, current[j].centroid.y - predicted[i].y)
                if fraction >= options.minimumOverlap && distance <= reach + radius {
                    links.append(Link(previous: i, current: j, score: Double(n)))
                    linkedPrevious.insert(i)
                    linkedCurrent.insert(j)
                }
            }
        }
        // Nearest-centroid fallback for cells without overlap (small or fast cells).
        var candidates: [(distance: Double, i: Int, j: Int)] = []
        for i in previous.indices where !linkedPrevious.contains(i) {
            for j in current.indices where !linkedCurrent.contains(j) {
                let d = hypot(current[j].centroid.x - predicted[i].x, current[j].centroid.y - predicted[i].y)
                if d <= reach { candidates.append((d, i, j)) }
            }
        }
        candidates.sort { $0.distance < $1.distance }
        for c in candidates where !linkedPrevious.contains(c.i) && !linkedCurrent.contains(c.j) {
            // Score below any overlap link: fallback links never outrank overlaps.
            links.append(Link(previous: c.i, current: c.j, score: 0.01 * (1 - c.distance / max(reach, 1))))
            linkedPrevious.insert(c.i)
            linkedCurrent.insert(c.j)
        }
        return links
    }

    static func appendPoint(_ track: inout Track, _ cell: StormCell, frame: Int, cellIndex: Int, event: Event,
                            mergedFrom: [Int] = []) {
        track.points.append(Point(frame: frame, time: cell.time, cellIndex: cellIndex, event: event,
                                  mergedFrom: mergedFrom, centroid: cell.centroid,
                                  maxReflectivity: cell.maxReflectivity, maxLocation: cell.maxLocation,
                                  volume: cell.volume, footprintArea: cell.footprintArea, vil: cell.vil,
                                  vilDensity: cell.vilDensity, echoTops: cell.echoTops, echoTopsOpen: cell.echoTopsOpen,
                                  probabilityOfHail: cell.probabilityOfHail, dualPolarisation: cell.dualPolarisation,
                                  scanElevations: cell.scanElevations, motion: nil))
    }

    /// Least-squares centroid velocity over the points since the last merge/split within `window`.
    static func motion(of track: Track, window: TimeInterval) -> WindVector? {
        guard let last = track.points.last else { return nil }
        var points: [Point] = []
        for p in track.points.reversed() {
            if last.time.timeIntervalSince(p.time) > window { break }
            points.append(p)
            if p.event == .merger || p.event == .split { break }
        }
        guard points.count >= 2 else { return nil }
        let t0 = last.time
        var st = 0.0, stt = 0.0, sx = 0.0, sy = 0.0, stx = 0.0, sty = 0.0
        for p in points {
            let t = p.time.timeIntervalSince(t0)
            st += t; stt += t * t; sx += p.centroid.x; sy += p.centroid.y; stx += t * p.centroid.x; sty += t * p.centroid.y
        }
        let n = Double(points.count)
        let denominator = n * stt - st * st
        guard denominator > 1e-6 else { return nil }
        return WindVector(u: (n * stx - st * sx) / denominator, v: (n * sty - st * sy) / denominator)
    }
}
