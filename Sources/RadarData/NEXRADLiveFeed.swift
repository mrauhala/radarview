import Foundation
import RadarCore
import RadarModel

/// Live NEXRAD Level II from the real-time chunk bucket: each sweep as soon as the chunk that completes it
/// is listed, the whole volume when its end chunk (`…-E`) appears.
///
/// While subscribed, the current volume directory is listed every `interval` (20 s; chunks land every
/// 5–15 s). New chunks are fetched into the shared cache and scanned (metadata only) for sweeps that have
/// become complete; for those the feed yields one `.partAvailable` whose files are *all* chunks of the
/// volume so far: a sweep can span chunks and only the first chunk carries the volume's metadata, so the
/// consumer reads the set with `NEXRADReader.read(chunks:)`, which keeps only complete sweeps until the end
/// chunk is there. Sweeps already published come back identical and are ignored by `VirtualVolume`. Every
/// chunk is part of some `.partAvailable` before `.volumeComplete`, so `VirtualVolume.ingest(_:)` has
/// nothing left to fetch for the complete volume, and the timeline reads it from the cache.
///
/// Start: the volume directories are listed once (`delimiter=/`), the newest is found from the chunk times
/// of the candidates (stray old directories are skipped), the previous volume is yielded complete, the
/// current one from its complete sweeps. In every directory only the chunks of its newest volume count, and
/// only with their start chunk (a stray old chunk can sit next to them). After a volume completes, the feed
/// moves to the next directory only once that holds a newer volume that started within the last 30 minutes
/// (until then it may hold a stray volume from days before). When no chunk arrives for 10 minutes (radar
/// down, numbering restarted), the directories are listed again, at most every 5 minutes.
///
/// Requests per 6-minute volume: ~18 listings of one directory (≤ 40 kB each) and ~55 chunk downloads
/// (4–10 MB in all, each once).
public struct NEXRADLiveFeed: VolumeFeed {
    public let source: NEXRADSource
    public let interval: TimeInterval
    let clock: FeedClock
    let api: API

    public var sourceID: String { NEXRADSource.sourceID }

    /// Poll interval floor (fair use of a free bucket; a chunk every 5–15 s gains nothing from faster polls).
    public static let minimumInterval: TimeInterval = 15
    static let quietBeforeRediscovery: TimeInterval = 600
    static let rediscoveryInterval: TimeInterval = 300
    /// The next directory's volume must have started within this of now (a volume lasts 4–10 minutes) to be
    /// moved into; the previous volume at start within this before the current one.
    static let recentVolume: TimeInterval = 1800

    /// A complete sweep as the feed's scan sees it.
    struct SweepSummary: Sendable, Hashable {
        var key: String
        var elevation: Double
        var quantities: [Quantity]
        var time: Date?
    }

    /// Network and decoding, replaceable in tests.
    struct API: Sendable {
        var volumeNumbers: @Sendable (_ icao: String) async throws -> [Int]
        var chunks: @Sendable (_ icao: String, _ volume: Int, _ max: Int?) async throws -> [NEXRADSource.Chunk]
        var scan: @Sendable (_ reference: VolumeReference) async throws -> [SweepSummary]
    }

    public init(source: NEXRADSource = NEXRADSource(), store: VolumeStore = .shared, interval: TimeInterval = 20) {
        let api = API(
            volumeNumbers: { try await source.chunkVolumeNumbers(icao: $0) },
            chunks: { try await source.listChunks(icao: $0, volume: $1, max: $2) },
            scan: { reference in
                let fetched = try await store.fetchParts(of: reference)
                let urls = fetched.files.map(\.url)
                return try await Task.detached(priority: .utility) { try Self.completeSweeps(chunks: urls) }.value
            })
        self.init(source: source, interval: interval, clock: FeedClock(), api: api)
    }

    init(source: NEXRADSource, interval: TimeInterval, clock: FeedClock, api: API) {
        self.source = source
        self.interval = max(Self.minimumInterval, interval)
        self.clock = clock
        self.api = api
    }

    /// The complete sweeps of a chunk set (no planes are filled).
    static func completeSweeps(chunks: [URL]) throws -> [SweepSummary] {
        guard !chunks.isEmpty else { return [] }
        let volume: RadarVolume
        do {
            volume = try NEXRADReader.read(chunks: chunks, quantities: [],
                                           options: NEXRADReader.Options(keepIncompleteSweeps: false))
        } catch NEXRADError.noRadials {
            return []   // only the metadata chunk so far, or no sweep finished yet
        }
        return volume.sweeps.map { sweep in
            let names = sweep.attributes["levelIIMoments"]?.split(separator: ",").map(String.init) ?? []
            let time = sweep.startTime.map { String(format: "%.3f", $0.timeIntervalSince1970) } ?? "-"
            return SweepSummary(key: "\(sweep.attributes["elevationNumber"] ?? "?")/\(time)/\(sweep.rangeStep)",
                                elevation: sweep.elevation, quantities: names.map(NEXRADReader.quantity(forMoment:)),
                                time: sweep.startTime)
        }
    }

    static func next(_ volume: Int) -> Int { volume >= 999 ? 1 : volume + 1 }
    static func previous(_ volume: Int) -> Int { volume <= 1 ? 999 : volume - 1 }

    public func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let api = self.api, clock = self.clock, interval = self.interval
        return .feed { continuation in
            let icao = try NEXRADSource.icao(for: site.id)
            let siteID = site.id.lowercased()

            /// The newest volume directory and its volume time: the candidate whose newest volume (its chunks
            /// listed in full: a stray old chunk sorts first) is newest.
            func discover() async throws -> (volume: Int, time: Date)? {
                let numbers = try await api.volumeNumbers(icao)
                guard !numbers.isEmpty else { return nil }
                var candidates = NEXRADSource.newestVolumeCandidates(numbers)
                if candidates.isEmpty { candidates = Array(numbers.sorted().suffix(8)) }   // all 999 present: rare
                var best: (volume: Int, time: Date)?
                for volume in candidates.prefix(16) {
                    let chunks = NEXRADSource.newestVolumeChunks(try await api.chunks(icao, volume, nil))
                    guard let time = chunks.first?.name.volumeTime else { continue }
                    if time > (best?.time ?? .distantPast) { best = (volume, time) }
                }
                return best
            }

            var volume: Int?
            /// The time of the volume of `volume` once it is complete: the feed then waits for the next
            /// directory to hold a newer, recent volume before moving on.
            var finished: Date?
            var emitted = Set<String>()
            var delivered = 0   // chunks included in the last part
            var scanned = 0     // chunks seen by the last scan
            var lastNewChunk = clock.now()
            var lastDiscovery = Date.distantPast
            var failures = 0
            var completed = RecentKeys(capacity: 64)

            while !Task.isCancelled {
                do {
                    if volume == nil || (clock.now().timeIntervalSince(lastNewChunk) > Self.quietBeforeRediscovery
                                         && clock.now().timeIntervalSince(lastDiscovery) > Self.rediscoveryInterval) {
                        lastDiscovery = clock.now()
                        let found = try await discover()
                        if let found, found.volume != volume {
                            let bootstrap = volume == nil
                            volume = found.volume
                            finished = nil
                            emitted = []
                            delivered = 0
                            scanned = 0
                            lastNewChunk = clock.now()
                            continuation.yield(.status(.connected("real-time chunks, volume \(found.volume)")))
                            // At start, the previous volume complete (if it is, and is the one just before).
                            if bootstrap {
                                let previous = try await api.chunks(icao, Self.previous(found.volume), nil)
                                if let reference = NEXRADSource.chunkReference(siteID: siteID, chunks: previous),
                                   reference.isComplete, reference.nominalTime < found.time,
                                   found.time.timeIntervalSince(reference.nominalTime) < Self.recentVolume,
                                   completed.insert(reference.id) {
                                    continuation.yield(.volumeComplete(reference))
                                }
                            }
                        } else if found == nil {
                            continuation.yield(.status(.interrupted("no real-time chunks for \(icao)")))
                        }
                    }
                    if let current = volume {
                        // After a complete volume, the next directory; it may still hold a stray older volume
                        // (or nothing yet): then wait (and rediscover after `quietBeforeRediscovery`).
                        let target = finished == nil ? current : Self.next(current)
                        var chunks = NEXRADSource.newestVolumeChunks(try await api.chunks(icao, target, nil))
                        failures = 0
                        if let done = finished {
                            if let time = chunks.first?.name.volumeTime, time > done,
                               abs(clock.now().timeIntervalSince(time)) < Self.recentVolume {
                                volume = target
                                finished = nil
                                emitted = []
                                delivered = 0
                                scanned = 0
                            } else {
                                chunks = []
                            }
                        }
                        if finished == nil, chunks.count > scanned,
                           let reference = NEXRADSource.chunkReference(siteID: siteID, chunks: chunks) {
                            lastNewChunk = clock.now()
                            scanned = chunks.count
                            let sweeps = try await api.scan(reference)
                            let fresh = sweeps.filter { !emitted.contains($0.key) }
                            if !fresh.isEmpty || (reference.isComplete && delivered < chunks.count) {
                                var files = reference.parts
                                if var last = files.popLast() {
                                    last.elevations = fresh.map(\.elevation)
                                    last.quantities = Array(Set(fresh.flatMap(\.quantities))).sorted { $0.name < $1.name }
                                    files.append(last)
                                }
                                for sweep in fresh { emitted.insert(sweep.key) }
                                delivered = chunks.count
                                continuation.yield(.partAvailable(FeedPart(
                                    sourceID: NEXRADSource.sourceID, siteID: siteID, files: files,
                                    volumeTime: reference.nominalTime, dataTime: fresh.compactMap(\.time).max(),
                                    publishedAt: chunks.last?.lastModified, receivedAt: clock.now())))
                            }
                            if reference.isComplete {
                                if completed.insert(reference.id) { continuation.yield(.volumeComplete(reference)) }
                                finished = reference.nominalTime
                                continue   // the next volume's first chunk is usually listed already
                            }
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    failures += 1
                    continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                }
                let wait = failures > 0 ? min(300, interval * pow(2, Double(failures))) : interval
                let until = clock.now().addingTimeInterval(wait)
                continuation.yield(.status(.waiting(until: until)))
                try await clock.sleep(until: until)
            }
        }
    }
}
