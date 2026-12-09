import Foundation
import RadarModel

// Live updates for one radar: new sweeps (or whole volumes) as they are published.
//
// Every feed starts with one listing ("bootstrap"): it yields the newest complete volume and the parts of a
// newer, still incomplete one, so a consumer has something to show at once. After that it yields only new
// data. Feeds do nothing until their stream is iterated, and stop all network activity as soon as the
// consumer stops iterating (or its task is cancelled). Errors of single polls are reported as `.status` and
// retried with backoff; the stream itself only ends on cancellation or when the site is unknown.

/// One newly available piece of a volume: a sweep (in one or several files, e.g. DWD's one file per
/// quantity) or a whole volume file.
public struct FeedPart: Sendable, Hashable {
    public var sourceID: String
    public var siteID: String
    /// The files, read together.
    public var files: [VolumePart]
    /// Nominal time of the volume the part belongs to, by the source's grouping rule, if known.
    public var volumeTime: Date?
    /// Data time as the source announces it (ORD: sweep start; DWD: sweep end), UTC.
    public var dataTime: Date?
    /// When the provider published it (ORD `pubtime`; DWD index time), if known.
    public var publishedAt: Date?
    /// When this client learned about it.
    public var receivedAt: Date

    public init(sourceID: String, siteID: String, files: [VolumePart], volumeTime: Date? = nil, dataTime: Date? = nil,
                publishedAt: Date? = nil, receivedAt: Date = Date()) {
        self.sourceID = sourceID; self.siteID = siteID; self.files = files; self.volumeTime = volumeTime
        self.dataTime = dataTime; self.publishedAt = publishedAt; self.receivedAt = receivedAt
    }

    /// The part as a (multi-part) volume reference, for `VolumeStore.volume(for:)`.
    public var reference: VolumeReference {
        let time = volumeTime ?? dataTime ?? receivedAt
        let id = "\(sourceID)/\(siteID)/part/" + files.map { $0.url.absoluteString + ($0.revision.map { "#" + $0 } ?? "") }
            .joined(separator: "|")
        return VolumeReference(id: id, sourceID: sourceID, siteID: siteID, nominalTime: time, parts: files,
                               expectedPartCount: files.count, isComplete: true, label: "part")
    }
}

public enum FeedStatus: Sendable, Hashable {
    /// Connected (MQTT) or a poll succeeded.
    case connected(String)
    /// The connection dropped or a poll failed; the feed retries.
    case interrupted(String)
    /// The feed is waiting for the next expected data until the given time.
    case waiting(until: Date)
}

public enum FeedEvent: Sendable, Hashable {
    /// A sweep or a whole-volume file is available.
    case partAvailable(FeedPart)
    /// All parts of a volume are available. For single-file sources this is the only data event.
    case volumeComplete(VolumeReference)
    case status(FeedStatus)
}

/// A live source of new data for one radar.
public protocol VolumeFeed: Sendable {
    var sourceID: String { get }
    /// New data for `site` until the consumer stops iterating. Throws only if the site cannot be served.
    func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error>
}

/// Injectable clock for tests.
struct FeedClock: Sendable {
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        guard seconds > 0 else { return try Task.checkCancellation() }
        try await Task.sleep(for: .seconds(seconds))
    }
    func sleep(until date: Date) async throws { try await sleep(date.timeIntervalSince(now())) }
}

extension AsyncThrowingStream where Failure == any Error {
    /// A stream fed by `body`; cancelling the consumer cancels `body`.
    static func feed(_ body: @escaping @Sendable (Continuation) async throws -> Void) -> Self {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: .bufferingNewest(1000))
        let task = Task {
            do {
                try await body(continuation)
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

// MARK: - Polling

/// When to poll a source that publishes one volume per `period`, typically `arrivalWindow` after its
/// nominal time.
public struct PollSchedule: Sendable, Hashable {
    /// Volume cadence, seconds.
    public var period: TimeInterval
    /// Seconds after the nominal time during which the next volume usually appears.
    public var arrivalWindow: ClosedRange<TimeInterval>
    /// Poll interval inside the window.
    public var interval: TimeInterval
    /// Never poll more often than this (fair-use floor).
    public var minimumInterval: TimeInterval

    public init(period: TimeInterval, arrivalWindow: ClosedRange<TimeInterval>, interval: TimeInterval,
                minimumInterval: TimeInterval) {
        self.period = period; self.arrivalWindow = arrivalWindow; self.interval = interval
        self.minimumInterval = minimumInterval
    }

    /// FMI S3: volumes appear 5¾ min after nominal time; poll every 25 s from +5 to +8 min.
    public static let fmi = PollSchedule(period: 300, arrivalWindow: 300...480, interval: 25, minimumInterval: 20)
    /// SMHI: published ≈ 4¾ min after nominal time but listed 5–15 min late (CDN); fair use: ≥ 5 min.
    public static let smhi = PollSchedule(period: 300, arrivalWindow: 300...900, interval: 300, minimumInterval: 300)
    /// DMI: appears 8–13 min after nominal time; fair use: ≥ 5 min.
    public static let dmi = PollSchedule(period: 300, arrivalWindow: 480...900, interval: 300, minimumInterval: 300)

    /// The next poll time. Without a known volume, poll now (or `minimumInterval` after the last poll).
    /// Otherwise poll inside the window of the first expected volume whose window has not closed yet
    /// (a skipped volume does not make the feed poll continuously), never earlier than `minimumInterval`
    /// after the last poll.
    public func nextPoll(lastPoll: Date?, latestNominal: Date?, now: Date) -> Date {
        let floor = lastPoll.map { $0.addingTimeInterval(minimumInterval) } ?? now
        guard let latestNominal else { return max(now, floor) }
        // The first expected volume (latest + k·period) whose arrival window has not closed yet.
        let overdue = now.timeIntervalSince(latestNominal) - arrivalWindow.upperBound
        let steps = max(1, (overdue / period).rounded(.up))
        let expected = latestNominal.addingTimeInterval(steps * period)
        let open = expected.addingTimeInterval(arrivalWindow.lowerBound)
        let next: Date
        if now < open {
            next = open
        } else {
            next = lastPoll.map { $0.addingTimeInterval(interval) } ?? now
        }
        return max(now, floor, next)
    }
}

/// Polls a single-file source (FMI, SMHI, DMI, or any `RadarSource`) on a `PollSchedule` and yields
/// `.volumeComplete` for every new volume.
public struct PollingFeed: VolumeFeed {
    public let source: any RadarSource
    public let schedule: PollSchedule
    let list: @Sendable (RadarSite, Date?) async throws -> [VolumeReference]
    let clock: FeedClock

    public var sourceID: String { source.id }

    /// Polls `latestVolumes(site:count:)` (sources with their own fair-use caches answer repeated calls
    /// from memory).
    public init(source: any RadarSource, schedule: PollSchedule) {
        self.init(source: source, schedule: schedule, clock: FeedClock()) { site, _ in
            try await source.latestVolumes(site: site, count: 4)
        }
    }

    init(source: any RadarSource, schedule: PollSchedule, clock: FeedClock,
         list: @escaping @Sendable (RadarSite, Date?) async throws -> [VolumeReference]) {
        self.source = source; self.schedule = schedule; self.clock = clock; self.list = list
    }

    /// FMI with one `start-after` request per poll.
    public static func fmi(_ source: FMISource = FMISource()) -> PollingFeed {
        PollingFeed(source: source, schedule: .fmi, clock: FeedClock()) { site, after in
            if let after { return try await source.volumes(site: site, after: after) }
            return try await source.latestVolumes(site: site, count: 4)
        }
    }

    public static func smhi(_ source: SMHISource = SMHISource()) -> PollingFeed { PollingFeed(source: source, schedule: .smhi) }
    public static func dmi(_ source: DMISource = DMISource()) -> PollingFeed { PollingFeed(source: source, schedule: .dmi) }

    public func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let schedule = self.schedule, clock = self.clock, list = self.list
        return .feed { continuation in
            var latest: Date?
            var lastPoll: Date?
            var emitted = Set<String>()
            var failures = 0
            while !Task.isCancelled {
                let next = failures > 0
                    ? max(clock.now(), (lastPoll ?? clock.now()).addingTimeInterval(
                        max(schedule.minimumInterval, min(600, schedule.interval * pow(2, Double(failures))))))
                    : schedule.nextPoll(lastPoll: lastPoll, latestNominal: latest, now: clock.now())
                if next > clock.now().addingTimeInterval(1) { continuation.yield(.status(.waiting(until: next))) }
                try await clock.sleep(until: next)
                lastPoll = clock.now()
                let references: [VolumeReference]
                do {
                    references = try await list(site, latest)
                    failures = 0
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as RadarDataError {
                    if case .unknownSite = error { throw error }
                    failures += 1
                    continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                    continue
                } catch {
                    failures += 1
                    continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                    continue
                }
                let complete = references.filter(\.isComplete).sorted { $0.nominalTime < $1.nominalTime }
                // Bootstrap: only the newest volume; afterwards every volume newer than the newest seen.
                let fresh = latest.map { latest in complete.filter { $0.nominalTime > latest } } ?? Array(complete.suffix(1))
                for reference in fresh where emitted.insert(reference.id).inserted {
                    continuation.yield(.volumeComplete(reference))
                }
                if let newest = complete.last?.nominalTime { latest = max(latest ?? newest, newest) }
                if emitted.count > 512 { emitted = Set(complete.map(\.id)) }
            }
        }
    }
}

// MARK: - DWD

/// Live DWD sweeps: one anchor listing at start, then each next sweep is predicted from the previous cycle
/// (the scan strategy repeats every 300 s to the second, so a sweep's file name is the one of 5 minutes
/// earlier plus 300 s) and confirmed with a HEAD request (≤ 4 per attempt: ±0, +1, −1, +2 s). After two
/// failed attempts the directory is listed again (at most every 60 s via the source's cache); after three
/// failed sweeps in a row the feed backs off to listings only, up to 10 minutes apart.
///
/// Requests per 10-sweep volume when the prediction holds: 10 HEAD + 10 × (number of moments) GET (by the
/// consumer), no listing.
public struct DWDLiveFeed: VolumeFeed {
    public let source: DWDSource
    public let product: DWDSource.Product
    let clock: FeedClock

    public var sourceID: String { "dwd" }

    public init(source: DWDSource = DWDSource(), product: DWDSource.Product = .volume) {
        self.init(source: source, product: product, clock: FeedClock())
    }

    init(source: DWDSource, product: DWDSource.Product, clock: FeedClock) {
        self.source = source; self.product = product; self.clock = clock
    }

    /// Offsets (seconds) tried around a predicted end time.
    static let probeOffsets: [TimeInterval] = [0, 1, -1, 2]
    /// When to probe after the predicted end time: sweeps appear 25–50 s after they end (index times
    /// 2026-12-08; live run: found at +45 s, not yet at +20 s).
    static let probeDelays: [TimeInterval] = [30, 55]
    static let relistDelay: TimeInterval = 90

    /// The next sweep expected after `after`: the earliest "same sweep, 5 minutes later" among the newest
    /// file of every sweep number.
    static func predictNext(latestBySweep: [Int: DWDFile], after: Date) -> DWDFile? {
        latestBySweep.values.compactMap { file -> DWDFile? in
            var next = file
            while next.endTime <= after { next = next.shifted(by: 300) }
            return next.endTime.timeIntervalSince(after) <= 900 ? next : nil
        }.min { ($0.endTime, $0.sweep) < ($1.endTime, $1.sweep) }
    }

    public func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let source = self.source, product = self.product, clock = self.clock
        return .feed { continuation in
            let code = try DWDSource.code(for: site.id)
            let configuration = source.configuration
            var latestBySweep: [Int: DWDFile] = [:]
            // Bounded: a live session runs for days (10 sweeps every 5 minutes).
            var emitted = RecentKeys(capacity: 4096)
            var completed = RecentKeys(capacity: 512)
            func slotKey(_ slot: Date) -> String { String(slot.timeIntervalSince1970) }
            var lastEnd = Date.distantPast
            var misses = 0

            func anchors(_ files: [DWDFile]) -> [DWDFile] {
                files.filter { $0.product == product && $0.code == code && $0.moment == .dbzh
                    && $0.isSimpleFilter == (configuration.filter == .simple) }
            }
            func part(_ file: DWDFile, publishedAt: Date?) -> FeedPart {
                let files = configuration.moments.compactMap { moment -> VolumePart? in
                    guard let url = URL(string: source.baseURL + file.path(for: moment, filter: configuration.filter)) else { return nil }
                    return VolumePart(url: url, byteCount: moment == .dbzh ? file.size : nil, quantities: [moment.quantity],
                                      elevations: product.elevation(sweep: file.sweep).map { [$0] } ?? [],
                                      sweepIndex: file.sweep, time: file.endTime)
                }
                return FeedPart(sourceID: "dwd", siteID: site.id, files: files, volumeTime: file.slot,
                                dataTime: file.endTime, publishedAt: publishedAt, receivedAt: clock.now())
            }
            /// Yields a newly seen sweep and, when its slot is then complete, the volume.
            func accept(_ file: DWDFile, publishedAt: Date?) {
                guard emitted.insert(file.name(for: .dbzh, filter: configuration.filter)) else { return }
                latestBySweep[file.sweep] = newer(file, latestBySweep[file.sweep])
                lastEnd = max(lastEnd, file.endTime)
                continuation.yield(.partAvailable(part(file, publishedAt: publishedAt)))
                let slotFiles = latestBySweep.values.filter { $0.slot == file.slot }
                if !completed.contains(slotKey(file.slot)), Set(slotFiles.map(\.sweep)) == Set(0..<product.sweepCount),
                   let reference = DWDSource.reference(slot: file.slot, anchors: slotFiles.sorted { $0.sweep < $1.sweep },
                                                       product: product, siteID: site.id, configuration: configuration,
                                                       baseURL: source.baseURL) {
                    _ = completed.insert(slotKey(file.slot))
                    continuation.yield(.volumeComplete(reference))
                }
            }
            /// Lists the directory; returns whether anything new was found.
            func relist(bootstrap: Bool) async throws -> Bool {
                let files = anchors(try await source.anchorListing(product: product, code: code))
                continuation.yield(.status(.connected("listed \(files.count) sweep files")))
                if bootstrap {
                    for file in files { latestBySweep[file.sweep] = newer(file, latestBySweep[file.sweep]) }
                    let references = DWDSource.volumes(from: files, product: product, siteID: site.id, code: code,
                                                       configuration: configuration, baseURL: source.baseURL)
                    if let complete = references.last(where: \.isComplete) {
                        _ = completed.insert(slotKey(complete.nominalTime))
                        continuation.yield(.volumeComplete(complete))
                        for file in files where file.slot <= complete.nominalTime {
                            _ = emitted.insert(file.name(for: .dbzh, filter: configuration.filter))
                            lastEnd = max(lastEnd, file.endTime)
                        }
                    }
                    for file in files.sorted(by: { $0.endTime < $1.endTime }) where !emitted.contains(file.name(for: .dbzh, filter: configuration.filter)) {
                        accept(file, publishedAt: file.modified)
                    }
                    return true
                }
                let fresh = files.filter { !emitted.contains($0.name(for: .dbzh, filter: configuration.filter))
                    && $0.endTime > lastEnd.addingTimeInterval(-600) }
                for file in fresh.sorted(by: { $0.endTime < $1.endTime }) { accept(file, publishedAt: file.modified) }
                return !fresh.isEmpty
            }

            // Bootstrap, retried with backoff.
            var attempt = 0
            while true {
                do {
                    _ = try await relist(bootstrap: true)
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    attempt += 1
                    continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                    try await clock.sleep(min(600, 30 * pow(2, Double(attempt - 1))))
                }
            }

            while !Task.isCancelled {
                guard misses < 3, let predicted = Self.predictNext(latestBySweep: latestBySweep, after: lastEnd) else {
                    // No prediction (empty directory) or the radar is not keeping its schedule: list only.
                    let wait = min(600, 60 * pow(2, Double(max(0, misses - 3))))
                    continuation.yield(.status(.waiting(until: clock.now().addingTimeInterval(wait))))
                    try await clock.sleep(wait)
                    do {
                        if try await relist(bootstrap: false) { misses = 0 } else { misses += 1 }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        misses += 1
                        continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                    }
                    continue
                }
                var found: DWDFile?
                for delay in Self.probeDelays where found == nil {
                    let at = predicted.endTime.addingTimeInterval(delay)
                    if at > clock.now() { continuation.yield(.status(.waiting(until: at))) }
                    try await clock.sleep(until: at)
                    for offset in Self.probeOffsets where found == nil {
                        let candidate = offset == 0 ? predicted : predicted.shifted(by: offset)
                        if let url = URL(string: source.baseURL + candidate.path(for: .dbzh, filter: configuration.filter)),
                           await source.exists(url) {
                            found = candidate
                        }
                    }
                }
                if let found {
                    misses = 0
                    accept(found, publishedAt: nil)
                    continue
                }
                try await clock.sleep(until: predicted.endTime.addingTimeInterval(Self.relistDelay))
                do {
                    if try await relist(bootstrap: false) { misses = 0 } else { misses += 1 }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    misses += 1
                    continuation.yield(.status(.interrupted(RadarErrorText.describe(error))))
                }
                // Do not predict the same sweep again.
                lastEnd = max(lastEnd, predicted.endTime)
            }
        }
    }
}

extension DWDFile: Comparable {
    static func < (a: DWDFile, b: DWDFile) -> Bool { (a.endTime, a.stamp) < (b.endTime, b.stamp) }
}

private func newer(_ file: DWDFile, _ other: DWDFile?) -> DWDFile {
    guard let other else { return file }
    return max(file, other)
}

extension DWDSource {
    /// HEAD request: true for 2xx, false for anything else (including network errors).
    func exists(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}

// MARK: - MeteoGate (MQTT)

/// Live ORD data for one radar from MeteoGate's MQTT announcements (`ORD/+/<platform>/#`, a few messages
/// per minute per radar; never the whole `ORD/#` firehose of ≈ 22 messages/s).
///
/// Each file is announced once per sweep and quantity it holds; announcements are de-duplicated (see
/// `ORDNotification.deduplicationKey`). Volumes are grouped with the same rule as `MeteoGateSource`
/// listings, seeded by one listing of the last hour at start, and `.volumeComplete` is yielded when a group
/// reaches the expected part count.
public struct MeteoGateLiveFeed: VolumeFeed {
    public let source: MeteoGateSource
    let client: MQTTClient
    let clock: FeedClock

    public var sourceID: String { MeteoGateSource.sourceID }

    public init(source: MeteoGateSource = MeteoGateSource(), client: MQTTClient = MQTTClient()) {
        self.init(source: source, client: client, clock: FeedClock())
    }

    init(source: MeteoGateSource, client: MQTTClient, clock: FeedClock) {
        self.source = source; self.client = client; self.clock = clock
    }

    /// The narrow topic filter for one radar.
    public static func topic(platform: String) -> String { "ORD/+/\(platform)/#" }

    public func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let source = self.source, client = self.client, clock = self.clock
        return .feed { continuation in
            let siteID = try FMISource.validated(site.id)
            guard let platform = await source.platform(forSiteID: siteID) else {
                throw RadarDataError.unknownSite(source: "MeteoGate", siteID: siteID)
            }
            // Start listening before the bootstrap listing so nothing published meanwhile is lost.
            let messages = client.events(subscribing: [Self.topic(platform: platform)])
            var objects: [String: ORDObject] = [:]
            var emittedVolumes = RecentKeys(capacity: 1024)
            var dedupe = RecentKeys(capacity: 4096)
            /// Files already yielded from the bootstrap listing, and when they were listed: an announcement
            /// published before that is the same upload.
            var listedAt: [URL: Date] = [:]

            func regroup() -> [VolumeReference] {
                let horizon = clock.now().addingTimeInterval(-3 * 3600)
                objects = objects.filter { $0.value.key.time >= horizon }
                return ORDGrouping.volumes(Array(objects.values), siteID: siteID)
            }

            do {
                let now = clock.now()
                let listed = try await source.objects(siteID: siteID, from: now.addingTimeInterval(-3600), to: now)
                for object in listed { listedAt[object.url] = now }
                for object in listed { objects[object.key.key] = object }
                let references = regroup()
                if let complete = references.last(where: \.isComplete) {
                    continuation.yield(.volumeComplete(complete))
                    for reference in references where reference.nominalTime <= complete.nominalTime {
                        _ = emittedVolumes.insert(reference.id)
                    }
                    for reference in references where reference.nominalTime > complete.nominalTime {
                        for file in reference.allParts {
                            continuation.yield(.partAvailable(FeedPart(sourceID: MeteoGateSource.sourceID, siteID: siteID,
                                                                       files: [file], volumeTime: reference.nominalTime,
                                                                       dataTime: file.time, receivedAt: clock.now())))
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continuation.yield(.status(.interrupted("listing: \(RadarErrorText.describe(error))")))
            }

            for await event in messages {
                switch event {
                case .connected(let endpoint):
                    continuation.yield(.status(.connected(endpoint.host() ?? endpoint.absoluteString)))
                case .disconnected(let endpoint, let reason):
                    continuation.yield(.status(.interrupted("\(endpoint.host() ?? "MQTT"): \(reason)")))
                case .message(let message):
                    guard let note = ORDNotification(payload: message.payload, topic: message.topic),
                          note.siteID == siteID, let key = ORDKey(key: note.key),
                          dedupe.insert(note.deduplicationKey) else { continue }
                    if let listed = listedAt[note.href], let published = note.publishedAt, published <= listed { continue }
                    let object = ORDObject(key: key, url: note.href, size: note.length, etag: note.revision,
                                           lastModified: note.publishedAt)
                    objects[key.key] = object
                    let references = regroup()
                    let volume = references.first { $0.allParts.contains { $0.url == note.href } }
                    var file = ORDGrouping.part(object)
                    if let elevation = note.elevation, key.kind == "SCAN" { file.elevations = [elevation] }
                    continuation.yield(.partAvailable(FeedPart(sourceID: MeteoGateSource.sourceID, siteID: siteID,
                                                               files: [file], volumeTime: volume?.nominalTime,
                                                               dataTime: note.dataTime, publishedAt: note.publishedAt,
                                                               receivedAt: message.receivedAt)))
                    // A multi-part group is complete only against a known expected count (history).
                    for reference in references where reference.isComplete
                        && (!reference.isMultiPart || reference.expectedPartCount != nil)
                        && emittedVolumes.insert(reference.id)
                        && reference.nominalTime >= (volume?.nominalTime ?? .distantFuture).addingTimeInterval(-900) {
                        continuation.yield(.volumeComplete(reference))
                    }
                }
            }
        }
    }
}

/// A bounded set of recently seen keys (FIFO eviction).
struct RecentKeys: Sendable {
    let capacity: Int
    private var members = Set<String>()
    private var order: [String] = []
    private var head = 0

    init(capacity: Int) { self.capacity = max(1, capacity) }

    /// Inserts `key`; false if it was already present.
    mutating func insert(_ key: String) -> Bool {
        guard members.insert(key).inserted else { return false }
        order.append(key)
        if members.count > capacity {
            members.remove(order[head])
            head += 1
            if head > capacity { order.removeFirst(head); head = 0 }
        }
        return true
    }

    func contains(_ key: String) -> Bool { members.contains(key) }

    var count: Int { members.count }
}

/// One ORD MQTT announcement, parsed defensively (every field optional except the data link).
///
/// Payload (GeoJSON Feature, `version` v4.0): `properties.platform` "0-246-0-fivih", `datetime` (sweep
/// start), `pubtime`, `level` / `radar_meta.elangle`, `content.standard_name` (one quantity per message),
/// `radar_meta.{object, nbins, nrays, rscale}`, and the data link: the `links` entry of type
/// `application/x-odim` (its `href` and `length`). `geometry.coordinates` is `{lat, lon}` here but
/// `[lon, lat]` in WIS2 messages; both are accepted. A wrapper `{"topic", "payload"}` (as saved by capture
/// tools) is unwrapped.
public struct ORDNotification: Sendable, Hashable {
    public var topic: String
    public var href: URL
    /// The object key (path below the bucket).
    public var key: String
    public var platform: String?
    public var siteID: String
    public var quantity: String?
    public var elevation: Double?
    public var dataTime: Date?
    public var publishedAt: Date?
    /// "SCAN" or "PVOL".
    public var object: String?
    public var nbins: Int?
    public var nrays: Int?
    public var rscale: Double?
    public var length: Int?
    public var latitude: Double?
    public var longitude: Double?

    /// SCAN files are announced once per quantity: the same href, time and geometry. The FMI 0.7° key is
    /// written twice per volume (500 m, then 250 m gates) and announced with a different time and geometry,
    /// so time and geometry are part of the key. PVOL files are announced once per sweep and quantity and
    /// de-duplicated on the href (and publication minute, for a later re-upload).
    public var deduplicationKey: String {
        if object == "PVOL" {
            return href.absoluteString + "|" + (publishedAt.map { UTC.iso8601($0).prefix(16) }.map(String.init) ?? "")
        }
        return [href.absoluteString, dataTime.map(UTC.iso8601) ?? "", rscale.map { String($0) } ?? "",
                nbins.map(String.init) ?? ""].joined(separator: "|")
    }

    /// Distinguishes successive uploads under the same key (for the cache): the announced data time of
    /// SCAN files.
    public var revision: String? {
        guard object != "PVOL", let dataTime else { return nil }
        // rscale comes from the network: only a plausible gate length becomes part of the revision.
        let gate = rscale.flatMap { $0 > 0 && $0 <= Self.maximumRangeScale ? Int(exactly: $0.rounded()) : nil }
        return UTC.iso8601(dataTime) + (gate.map { "-\($0)m" } ?? "")
    }

    public init?(payload: Data, topic: String) {
        guard payload.count < 1 << 20,
              var root = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return nil }
        if root["properties"] == nil, let inner = root["payload"] as? [String: Any] { root = inner }
        let properties = root["properties"] as? [String: Any] ?? [:]
        let meta = properties["radar_meta"] as? [String: Any] ?? [:]
        let links = root["links"] as? [[String: Any]] ?? []
        guard let link = links.first(where: { ($0["type"] as? String) == "application/x-odim" }),
              let hrefText = link["href"] as? String, let href = URL(string: hrefText),
              href.scheme == "https", let host = href.host(), !host.isEmpty else { return nil }
        // Path-style: /<bucket>/<key>.
        let components = href.path().split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 8 else { return nil }
        let key = components.dropFirst().joined(separator: "/")
        let platform = properties["platform"] as? String ?? properties["wigos_station_identifier"] as? String
        let node = platform?.split(separator: "-").last.map(String.init) ?? String(components[5])
        guard FMISource.isSiteID(node) else { return nil }

        self.topic = topic
        self.href = href
        self.key = key
        self.platform = platform
        self.siteID = node
        let content = properties["content"] as? [String: Any]
        self.quantity = content?["standard_name"] as? String ?? properties["standard_name"] as? String
        self.elevation = Self.number(meta["elangle"]) ?? Self.number(properties["level"])
        self.dataTime = (properties["datetime"] as? String).flatMap(UTC.parseISO8601)
        self.publishedAt = (properties["pubtime"] as? String).flatMap(UTC.parseISO8601)
        self.object = meta["object"] as? String
        self.nbins = Self.count(meta["nbins"])
        self.nrays = Self.count(meta["nrays"])
        self.rscale = Self.number(meta["rscale"]).flatMap { $0 > 0 && $0 <= Self.maximumRangeScale ? $0 : nil }
        self.length = Self.number(link["length"]).flatMap { $0 >= 0 && $0 < 1e10 ? Int($0) : nil }
        let geometry = root["geometry"] as? [String: Any]
        if let point = geometry?["coordinates"] as? [String: Any] {
            latitude = Self.number(point["lat"]); longitude = Self.number(point["lon"])
        } else if let pair = geometry?["coordinates"] as? [Any], pair.count >= 2 {
            longitude = Self.number(pair[0]); latitude = Self.number(pair[1])
        }
    }

    /// Largest gate length (m) taken from an announcement; anything else is treated as missing.
    static let maximumRangeScale = 100_000.0

    /// A whole count in 1…1 000 000 (bins, rays) from a JSON number or numeric string; nil otherwise (a
    /// fraction, a huge or negative value would otherwise trap in `Int(_:)`).
    static func count(_ value: Any?) -> Int? {
        guard let n = number(value), n >= 1, n <= 1_000_000 else { return nil }
        return Int(exactly: n)
    }

    /// A finite number from a JSON number or numeric string.
    static func number(_ value: Any?) -> Double? {
        let result: Double?
        switch value {
        case let n as NSNumber: result = n.doubleValue
        case let s as String: result = Double(s)
        default: result = nil
        }
        return result.flatMap { $0.isFinite ? $0 : nil }
    }
}
