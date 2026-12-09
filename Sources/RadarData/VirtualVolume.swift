import Foundation
import RadarCore
import RadarModel

/// The newest available sweep of every place in a radar's scan strategy, assembled from whatever arrives:
/// single sweeps (ORD, DWD), whole volumes (FMI, SMHI, DMI, ORD PVOL) or both for the same radar.
///
/// Identity rules (`SweepIdentity` in RadarCore):
/// - A **slot** is a place in the scan strategy: declared elevation (±0.05°), gate length, and
///   terrain-following or not. FMI's two 0.7° sweeps (500 m and 250 m gates) are two slots; DWD's
///   precipitation scan (terrain-following, 0.8° nominal) does not collide with the 0.5° volume sweep.
///   Within one ingested volume, two sweeps never share a slot (a second sweep of the same kind gets a slot
///   of its own), so strategies with repeated elevations stay complete.
/// - An incoming sweep that is the **same physical sweep** as the slot's (same geometry and start time
///   within 2 s, see `SweepIdentity.isSameSweep`) adds its moments to it; moments already there are kept
///   (an ORD 0.3° file and then the FMI volume give one sweep with the FMI dual-pol moments added).
/// - A **newer** sweep (start time later by more than 2 s) replaces the slot's sweep with all its
///   moments, and an **older** one is ignored. A sweep without a start time counts as the volume's
///   nominal time.
/// - Slots whose sweep is more than `maximumAge` older than the newest sweep are dropped (a changed scan
///   strategy, a radar that stopped sending one elevation).
///
/// So the volume is never a mix of moments from different revolutions within one sweep, but different
/// sweeps may be minutes apart: each sweep's time and age are in `Snapshot.sweeps`, and the UI should
/// show them. Snapshots list sweeps by elevation, then gate length (longest range first); `slotID` stays
/// the same for a slot across snapshots.
public actor VirtualVolume {
    public struct SweepInfo: Sendable, Hashable {
        /// Stable identifier of the slot across snapshots.
        public var slotID: Int
        public var elevation: Double
        public var gateLength: Double
        public var isTerrainFollowing: Bool
        /// Sweep start time (from the file; the volume's nominal time if the file has none), UTC.
        public var sweepTime: Date
        /// When the sweep (or its latest moment) was ingested.
        public var receivedAt: Date
        /// Source of the sweep's first moments ("fmi", "meteogate", "dwd", …).
        public var sourceID: String
        public var quantities: [Quantity]
        /// Moments merged in later from another source (FMI's dual-pol into a MeteoGate sweep).
        public var mergedSources: [Quantity: String] = [:]

        /// Where `quantity` of this sweep came from.
        public func source(of quantity: Quantity?) -> String { quantity.flatMap { mergedSources[$0] } ?? sourceID }

        /// Every source with moments in this sweep, the first one first.
        public var allSources: [String] {
            [sourceID] + Set(mergedSources.values).subtracting([sourceID]).sorted()
        }

        /// Seconds since the sweep was measured.
        public func age(at now: Date = Date()) -> TimeInterval { now.timeIntervalSince(sweepTime) }
    }

    public struct Snapshot: Sendable {
        /// Sweeps by elevation; `nominalTime` is the newest sweep's start, floored to the minute.
        public var volume: RadarVolume
        /// Parallel to `volume.sweeps`.
        public var sweeps: [SweepInfo]
        /// Indices into `volume.sweeps` that were added, replaced or got new moments in this update; empty
        /// when only `feedStatus` changed.
        public var changedSweeps: [Int]
        /// Increases with every snapshot.
        public var generation: Int
        public var updatedAt: Date
        /// The latest status per feed (source id).
        public var feedStatus: [String: FeedStatus]

        public var newestSweepTime: Date? { sweeps.map(\.sweepTime).max() }
        public var oldestSweepTime: Date? { sweeps.map(\.sweepTime).min() }
    }

    /// What happened to one incoming sweep.
    public enum Change: Sendable, Hashable {
        case added(slotID: Int)
        case replaced(slotID: Int)
        /// The same sweep was already there; these moments were new.
        case merged(slotID: Int, quantities: [Quantity])
        /// The same sweep with nothing new.
        case duplicate(slotID: Int)
        /// Older than the slot's sweep.
        case older(slotID: Int)
    }

    private struct Slot {
        var id: Int
        var sweep: Sweep
        var info: SweepInfo
    }

    public nonisolated let site: RadarSite
    public nonisolated let maximumAge: TimeInterval
    let store: VolumeStore
    let now: @Sendable () -> Date

    private var slots: [Slot] = []
    private var template: RadarVolume?
    private var nextSlotID = 0
    private var generation = 0
    private var changed: Set<Int> = []
    private var latest: Snapshot?
    private var status: [String: FeedStatus] = [:]
    private var subscribers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
    /// Parts already ingested (url + revision), so `.volumeComplete` fetches only what is new.
    /// Bounded (a live session runs for days): the parts' keys, oldest forgotten first.
    private var ingestedParts = RecentKeys(capacity: 20_000)

    public init(site: RadarSite, store: VolumeStore = .shared, maximumAge: TimeInterval = 1800) {
        self.init(site: site, store: store, maximumAge: maximumAge, now: { Date() })
    }

    init(site: RadarSite, store: VolumeStore, maximumAge: TimeInterval, now: @escaping @Sendable () -> Date) {
        self.site = site; self.store = store; self.maximumAge = maximumAge; self.now = now
    }

    /// The current snapshot (nil until the first sweep).
    public var current: Snapshot? { latest }

    /// Snapshots from now on, starting with the current one if any. Only the newest unread snapshot is
    /// kept for a slow consumer.
    public func snapshots() -> AsyncStream<Snapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        if let latest { continuation.yield(latest) }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.unsubscribe(id) }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    // MARK: - Ingest

    /// Adds every sweep of `volume` (see the type's identity rules) and publishes a snapshot if anything
    /// changed.
    @discardableResult
    public func ingest(_ volume: RadarVolume, sourceID: String, receivedAt: Date? = nil) -> [Change] {
        let received = receivedAt ?? now()
        if !site.id.isEmpty, !volume.site.id.isEmpty, volume.site.id != site.id { return [] }
        mergeMetadata(from: volume)
        var changes: [Change] = []
        var touched: Set<Int> = []
        for sweep in volume.sweeps {
            let time = sweep.startTime ?? volume.nominalTime
            let candidates = slots.indices.filter { !touched.contains(slots[$0].id) && SweepIdentity.isSameSlot(slots[$0].sweep, sweep) }
            // Prefer the slot holding this very sweep, then the first slot of its kind.
            guard let index = candidates.first(where: { SweepIdentity.isSameSweep(slots[$0].sweep, sweep) }) ?? candidates.first else {
                let id = nextSlotID
                nextSlotID += 1
                slots.append(Slot(id: id, sweep: sweep, info: info(id: id, sweep: sweep, time: time, received: received, sourceID: sourceID)))
                touched.insert(id)
                changed.insert(id)
                changes.append(.added(slotID: id))
                continue
            }
            let id = slots[index].id
            touched.insert(id)
            if SweepIdentity.isSameSweep(slots[index].sweep, sweep) {
                let before = Set(slots[index].sweep.moments.keys)
                _ = VolumeMerger.absorb(sweep, into: &slots[index].sweep, file: sourceID)
                let added = Set(slots[index].sweep.moments.keys).subtracting(before)
                if added.isEmpty {
                    changes.append(.duplicate(slotID: id))
                } else {
                    slots[index].info.quantities = slots[index].sweep.moments.keys.sorted { $0.name < $1.name }
                    slots[index].info.receivedAt = received
                    if sourceID != slots[index].info.sourceID {
                        for q in added { slots[index].info.mergedSources[q] = sourceID }
                    }
                    changed.insert(id)
                    changes.append(.merged(slotID: id, quantities: added.sorted { $0.name < $1.name }))
                }
            } else if time.timeIntervalSince(slots[index].info.sweepTime) > SweepIdentity.timeTolerance {
                slots[index].sweep = sweep
                slots[index].info = info(id: id, sweep: sweep, time: time, received: received, sourceID: sourceID)
                changed.insert(id)
                changes.append(.replaced(slotID: id))
            } else {
                changes.append(.older(slotID: id))
            }
        }
        prune()
        if !changed.isEmpty { publish() }
        return changes
    }

    /// Downloads and ingests a feed part (one sweep or volume file, or the files of one sweep).
    @discardableResult
    public func ingest(_ part: FeedPart) async throws -> [Change] {
        let assembled = try await store.volume(for: part.reference)
        for file in part.files { _ = ingestedParts.insert(Self.partKey(file)) }
        return ingest(assembled.volume, sourceID: part.sourceID, receivedAt: part.receivedAt)
    }

    /// Downloads and ingests a volume; for a multi-part reference only the parts not ingested before.
    @discardableResult
    public func ingest(_ reference: VolumeReference) async throws -> [Change] {
        var reference = reference
        if reference.isMultiPart {
            let remaining = reference.parts.filter { !ingestedParts.contains(Self.partKey($0)) }
            guard !remaining.isEmpty else { return [] }
            reference = VolumeReference(id: reference.id, sourceID: reference.sourceID, siteID: reference.siteID,
                                        nominalTime: reference.nominalTime, parts: remaining,
                                        expectedPartCount: reference.expectedPartCount, isComplete: reference.isComplete,
                                        label: reference.label)
        }
        let assembled = try await store.volume(for: reference)
        for file in reference.allParts { _ = ingestedParts.insert(Self.partKey(file)) }
        return ingest(assembled.volume, sourceID: reference.sourceID)
    }

    /// Feeds every event of `feeds` into the volume until cancelled. A failed download is reported as the
    /// feed's status and skipped.
    public func run(_ feeds: [any VolumeFeed]) async throws {
        let site = self.site
        try await withThrowingTaskGroup(of: Void.self) { group in
            for feed in feeds {
                group.addTask { [self] in
                    for try await event in feed.updates(for: site) {
                        await self.handle(event, sourceID: feed.sourceID)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func handle(_ event: FeedEvent, sourceID: String) async {
        do {
            switch event {
            case .partAvailable(let part):
                try await ingest(part)
            case .volumeComplete(let reference):
                try await ingest(reference)
            case .status(let feedStatus):
                status[sourceID] = feedStatus
                if latest != nil { publish() }
            }
        } catch is CancellationError {
        } catch {
            // Shown at once, not only with the next sweep.
            status[sourceID] = .interrupted(RadarErrorText.describe(error))
            if latest != nil { publish() }
        }
    }

    // MARK: - Internals

    static func partKey(_ part: VolumePart) -> String { part.url.absoluteString + "#" + (part.revision ?? "") }

    private func info(id: Int, sweep: Sweep, time: Date, received: Date, sourceID: String) -> SweepInfo {
        SweepInfo(slotID: id, elevation: sweep.elevation, gateLength: sweep.rangeStep,
                  isTerrainFollowing: sweep.isTerrainFollowing, sweepTime: time, receivedAt: received,
                  sourceID: sourceID, quantities: sweep.moments.keys.sorted { $0.name < $1.name })
    }

    private func mergeMetadata(from volume: RadarVolume) {
        guard var template else {
            var copy = volume
            copy.sweeps = []
            template = copy
            return
        }
        template.wavelength = template.wavelength ?? volume.wavelength
        template.beamWidthH = template.beamWidthH ?? volume.beamWidthH
        template.beamWidthV = template.beamWidthV ?? volume.beamWidthV
        if template.conventions.isEmpty { template.conventions = volume.conventions }
        if template.sourceDescription.isEmpty { template.sourceDescription = volume.sourceDescription }
        if template.site.height == 0, volume.site.height != 0 { template.site.height = volume.site.height }
        self.template = template
    }

    private func prune() {
        guard let newest = slots.map(\.info.sweepTime).max() else { return }
        let cutoff = newest.addingTimeInterval(-maximumAge)
        slots.removeAll { $0.info.sweepTime < cutoff }
    }

    private func publish() {
        guard var volume = template else { return }
        let ordered = slots.sorted {
            ($0.sweep.elevation, -$0.sweep.rangeStep, $0.id) < ($1.sweep.elevation, -$1.sweep.rangeStep, $1.id)
        }
        volume.sweeps = ordered.enumerated().map { index, slot in
            var sweep = slot.sweep
            sweep.sourceIndex = index + 1
            return sweep
        }
        if let newest = ordered.map(\.info.sweepTime).max() {
            volume.nominalTime = Date(timeIntervalSince1970: (newest.timeIntervalSince1970 / 60).rounded(.down) * 60)
        }
        volume.attributes["virtualVolume"] = "true"
        generation += 1
        let snapshot = Snapshot(volume: volume, sweeps: ordered.map(\.info),
                                changedSweeps: ordered.indices.filter { changed.contains(ordered[$0].id) },
                                generation: generation, updatedAt: now(), feedStatus: status)
        changed.removeAll()
        latest = snapshot
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }
}
