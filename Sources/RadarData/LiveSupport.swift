import Foundation
import RadarModel

// The pieces of live mode that are not UI: which feeds serve a radar, a feed wrapper that lets the app see
// what a `VirtualVolume` consumes, the rule for which completed volumes join the timeline, and the per-sweep
// rows the live panel lists.

// MARK: - Feed plan

/// The live feeds for one radar, by the source the user picked.
///
/// - FMI radars (from FMI or MeteoGate): MeteoGate MQTT sweeps (TH/DBZH/VRADH, 1–2 min after each sweep) and
///   FMI S3 polling for the full volume with dual-pol (≈ 6 min after nominal time).
/// - DWD: `DWDLiveFeed` for the volume scan and, if configured, the terrain-following precipitation scan.
/// - SMHI, DMI: polling at their fair-use cadence.
/// - Other MeteoGate radars: MQTT announcements with an S3 listing at start.
/// - NEXRAD: `NEXRADLiveFeed` over the real-time chunk bucket (sweeps as they complete, then the volume).
public struct LiveFeedPlan: Sendable {
    public struct Entry: Sendable {
        /// Stable id ("meteogate-mqtt", "fmi-s3", "dwd-volume", …).
        public var id: String
        public var title: String
        public var detail: String
        public var feed: any VolumeFeed
    }

    public var sourceID: String
    public var site: RadarSite
    public var entries: [Entry]
    /// A full volume with dual-pol moments follows the first sweeps (FMI S3, DWD specialist/complete, SMHI):
    /// sweeps without them are "dual-pol pending" rather than single-pol.
    public var dualPolExpected: Bool

    public static func make(sourceID: String, site: RadarSite,
                            dwdConfiguration: DWDSource.Configuration = DWDSource.Configuration(products: [.volume, .precip]),
                            sources: [any RadarSource] = RadarSources.all) throws -> LiveFeedPlan {
        let meteoGate = sources.first { $0.id == MeteoGateSource.sourceID } as? MeteoGateSource ?? MeteoGateSource()
        let mqtt = Entry(id: "meteogate-mqtt", title: "MeteoGate MQTT",
                         detail: "sweep announcements (ORD/+/<platform>/#), files 1–2 min after each sweep",
                         feed: MeteoGateLiveFeed(source: meteoGate))
        if site.id.hasPrefix("fi"), sourceID == "fmi" || sourceID == MeteoGateSource.sourceID {
            let fmi = sources.first { $0.id == "fmi" } as? FMISource ?? FMISource()
            let poll = Entry(id: "fmi-s3", title: "FMI S3",
                             detail: "full volume with dual-pol, polled every 25 s from 5 to 8 min after its time",
                             feed: PollingFeed.fmi(fmi))
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: [mqtt, poll], dualPolExpected: true)
        }
        switch sourceID {
        case "dwd":
            _ = try DWDSource.code(for: site.id)
            let source = DWDSource(configuration: dwdConfiguration)
            var entries = [Entry(id: "dwd-volume", title: "DWD sweeps",
                                 detail: "volume scan, each sweep predicted and confirmed 30–55 s after it ends",
                                 feed: DWDLiveFeed(source: source, product: .volume))]
            if dwdConfiguration.products.contains(.precip) {
                entries.append(Entry(id: "dwd-precip", title: "DWD precipitation scan",
                                     detail: "terrain-following sweep every 5 min",
                                     feed: DWDLiveFeed(source: source, product: .precip)))
            }
            let dualPol = !Set(dwdConfiguration.moments).isDisjoint(with: [.zdr, .kdp, .uzdr, .urhohv, .uphidp])
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: entries, dualPolExpected: dualPol)
        case "smhi":
            let smhi = sources.first { $0.id == "smhi" } as? SMHISource ?? SMHISource()
            _ = try SMHISource.areaKey(for: site.id)
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: [
                Entry(id: "smhi", title: "SMHI", detail: "quality-controlled volume, polled every 5 min (fair use)",
                      feed: PollingFeed.smhi(smhi)),
            ], dualPolExpected: true)
        case "dmi":
            let dmi = sources.first { $0.id == "dmi" } as? DMISource ?? DMISource()
            _ = try DMISource.stationID(for: site.id)
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: [
                Entry(id: "dmi", title: "DMI", detail: "volume, polled every 5 min from 8 min after its time (fair use)",
                      feed: PollingFeed.dmi(dmi)),
            ], dualPolExpected: false)
        case MeteoGateSource.sourceID:
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: [mqtt], dualPolExpected: false)
        case NEXRADSource.sourceID:
            let nexrad = sources.first { $0.id == NEXRADSource.sourceID } as? NEXRADSource ?? NEXRADSource()
            _ = try NEXRADSource.icao(for: site.id)
            return LiveFeedPlan(sourceID: sourceID, site: site, entries: [
                Entry(id: "nexrad-chunks", title: "NEXRAD real-time",
                      detail: "Level II chunks polled every 20 s; each sweep as it completes, the volume at its end chunk",
                      feed: NEXRADLiveFeed(source: nexrad)),
            ], dualPolExpected: false)
        default:
            if let custom = sources.first(where: { $0.id == sourceID }) as? CustomRadarSource {
                throw CustomSourceError.noLiveMode(source: custom.name)
            }
            throw RadarDataError.unknownSite(source: sourceID, siteID: site.id)
        }
    }
}

// MARK: - Tapped feed

/// Forwards another feed's events unchanged and shows each one to `tap` first (the app sees completed
/// volumes and connection states of the feeds a `VirtualVolume` runs). A failure of the inner feed (e.g. a
/// radar MeteoGate does not announce) is reported as `.interrupted` and ends only this feed, so the other
/// feeds of a `VirtualVolume.run` keep going.
public struct TappedFeed: VolumeFeed {
    public let inner: any VolumeFeed
    let tap: @Sendable (FeedEvent) -> Void

    public var sourceID: String { inner.sourceID }

    public init(_ inner: any VolumeFeed, tap: @escaping @Sendable (FeedEvent) -> Void) {
        self.inner = inner
        self.tap = tap
    }

    public func updates(for site: RadarSite) -> AsyncThrowingStream<FeedEvent, any Error> {
        let inner = self.inner, tap = self.tap
        return .feed { continuation in
            do {
                for try await event in inner.updates(for: site) {
                    tap(event)
                    continuation.yield(event)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                let event = FeedEvent.status(.interrupted("stopped: \(reason)"))
                tap(event)
                continuation.yield(event)
            }
        }
    }
}

// MARK: - Timeline

/// Which completed live volumes join the timeline. One entry per nominal time; a fuller source replaces a
/// sparser one (FMI's S3 volume with 17 quantities replaces the MeteoGate sweeps of the same scan, which
/// carry 3); single-sweep products (DWD precipitation scan) and feed parts stay out. At most `capacity`
/// entries are kept.
public struct LiveTimelineLedger: Sendable {
    public struct Entry: Sendable, Hashable {
        public var key: String
        public var nominalTime: Date
        public var sourceID: String
        public var rank: Int
        public var referenceID: String
    }

    public enum Decision: Sendable, Hashable {
        case append(key: String)
        case replace(key: String)
        case ignore
    }

    public let siteID: String
    public var capacity: Int
    /// Ascending by nominal time.
    public private(set) var entries: [Entry] = []

    public init(siteID: String, capacity: Int) {
        self.siteID = siteID
        self.capacity = max(1, capacity)
    }

    /// Timeline key of a live volume: `live/<site>/<nominal time>`.
    public static func key(siteID: String, nominalTime: Date) -> String {
        "live/\(siteID)/\(UTC.iso8601(nominalTime))"
    }

    /// The key of the assembled live (virtual) volume; sorts after every completed volume of the same minute.
    public static func virtualKey(siteID: String) -> String { "live/\(siteID)/~now" }

    /// Full-volume sources rank above MeteoGate (subsets for FMI, sweeps for others).
    public static func rank(sourceID: String) -> Int { sourceID == MeteoGateSource.sourceID ? 1 : 2 }

    /// Whether a completed reference is a whole volume of this radar (not a part, not the 1-sweep DWD precip scan).
    public static func isTimelineVolume(_ reference: VolumeReference, siteID: String) -> Bool {
        reference.siteID == siteID && reference.label != "part" && reference.label != "precip" && reference.isComplete
    }

    /// Records `reference` if it adds to the timeline; the caller then loads it under the returned key.
    public mutating func offer(_ reference: VolumeReference) -> Decision {
        guard Self.isTimelineVolume(reference, siteID: siteID) else { return .ignore }
        let key = Self.key(siteID: siteID, nominalTime: reference.nominalTime)
        let entry = Entry(key: key, nominalTime: reference.nominalTime, sourceID: reference.sourceID,
                          rank: Self.rank(sourceID: reference.sourceID), referenceID: reference.id)
        if let index = entries.firstIndex(where: { $0.key == key }) {
            guard entry.rank > entries[index].rank else { return .ignore }
            entries[index] = entry
            return .replace(key: key)
        }
        // Older than everything kept, with the timeline full: not worth loading.
        if entries.count >= capacity, let oldest = entries.first, entry.nominalTime < oldest.nominalTime { return .ignore }
        entries.append(entry)
        entries.sort { $0.nominalTime < $1.nominalTime }
        return .append(key: key)
    }

    /// Forgets an entry whose load failed.
    public mutating func remove(key: String) {
        entries.removeAll { $0.key == key }
    }

    /// Drops the oldest entries beyond `capacity`, never one in `protecting`; returns the dropped keys.
    public mutating func trim(protecting: Set<String> = []) -> [String] {
        var dropped: [String] = []
        while entries.count > capacity, let index = entries.firstIndex(where: { !protecting.contains($0.key) }) {
            dropped.append(entries.remove(at: index).key)
        }
        return dropped
    }
}

// MARK: - Sweep rows

/// One row of the live panel: a slot of the virtual volume.
public struct LiveSweepRow: Sendable, Hashable, Identifiable {
    public var id: Int
    public var elevation: Double
    public var gateLength: Double
    public var maxRange: Double
    public var isTerrainFollowing: Bool
    public var sweepTime: Date
    public var receivedAt: Date
    public var sourceID: String
    /// Every source with moments in the sweep, the first one first.
    public var sources: [String] = []
    public var quantities: [String]
    /// Seconds since the sweep was measured.
    public var age: TimeInterval
    /// Older than the stale threshold.
    public var isStale: Bool
    /// No dual-pol moment yet although a full volume with them is expected.
    public var awaitingDualPol: Bool
    /// Added, replaced or completed in the latest snapshot.
    public var isChanged: Bool
}

extension VirtualVolume.Snapshot {
    /// Dual-pol moments (canonical names) as delivered by FMI, SMHI and DWD.
    public static let dualPolQuantities: Set<String> = ["ZDR", "RHOHV", "KDP", "PHIDP", "UZDR", "URHOHV", "UPHIDP", "ZDRC"]

    /// The panel's rows, in snapshot order (elevation, then longest range first).
    public func rows(now: Date, staleAfter: TimeInterval, dualPolExpected: Bool) -> [LiveSweepRow] {
        let changed = Set(changedSweeps)
        let anyDualPol = sweeps.contains { !Self.dualPolQuantities.isDisjoint(with: $0.quantities.map(\.name)) }
        return sweeps.enumerated().map { index, info in
            let names = info.quantities.map(\.name)
            let sweep = volume.sweeps[safe: index]
            return LiveSweepRow(id: info.slotID, elevation: info.elevation, gateLength: info.gateLength,
                                maxRange: sweep?.maxRange ?? 0, isTerrainFollowing: info.isTerrainFollowing,
                                sweepTime: info.sweepTime, receivedAt: info.receivedAt, sourceID: info.sourceID,
                                sources: info.allSources, quantities: names, age: info.age(at: now), isStale: info.age(at: now) > staleAfter,
                                awaitingDualPol: (dualPolExpected || anyDualPol) && Self.dualPolQuantities.isDisjoint(with: names),
                                isChanged: changed.contains(index))
        }
    }

    /// Ages of the oldest and newest sweep.
    public func ageRange(now: Date) -> ClosedRange<TimeInterval>? {
        guard let newest = newestSweepTime, let oldest = oldestSweepTime else { return nil }
        return now.timeIntervalSince(newest)...now.timeIntervalSince(oldest)
    }
}

// MARK: - Text

extension FeedStatus {
    /// "connected (radar-mqtt.meteogate.eu)", "interrupted: …", "waiting until 12:34:56Z".
    public var text: String {
        switch self {
        case .connected(let detail): detail.isEmpty ? "connected" : "connected (\(detail))"
        case .interrupted(let reason): "interrupted: \(reason)"
        case .waiting(let until): "waiting until \(UTC.timeOfDay(until))"
        }
    }

    public var isInterrupted: Bool {
        if case .interrupted = self { return true }
        return false
    }
}

extension UTC {
    /// "12:34:56Z".
    static func timeOfDay(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02dZ", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

/// Clear one-line messages for network and data errors (offline, DNS, timeouts, HTTP status, truncation).
public enum RadarErrorText {
    public static func describe(_ error: any Error) -> String {
        if let url = error as? URLError {
            let host = url.failingURL?.host() ?? "the server"
            switch url.code {
            case .notConnectedToInternet: return "Offline: no network connection"
            case .networkConnectionLost: return "The connection to \(host) was lost"
            case .cannotFindHost, .dnsLookupFailed: return "Cannot find \(host) (DNS lookup failed)"
            case .cannotConnectToHost: return "Cannot connect to \(host)"
            case .timedOut: return "\(host) did not answer in time"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
                return "Secure connection to \(host) failed"
            case .cancelled: return "Cancelled"
            default: return url.localizedDescription
            }
        }
        if let data = error as? RadarDataError {
            switch data {
            case let .httpStatus(code, url, detail) where code == 404 || code == 410:
                return "Not on the server (HTTP \(code)): \(url.lastPathComponent)" + (detail.hasPrefix("none of") ? " — \(detail)" : "")
            case let .invalidResponse(url, reason) where reason.hasPrefix("truncated"):
                return "Download of \(url.lastPathComponent) was cut short (\(reason)); try again"
            default:
                return data.errorDescription ?? String(describing: data)
            }
        }
        if error is CancellationError { return "Cancelled" }
        if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
        return String(describing: error)
    }
}
