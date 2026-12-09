import Foundation
import RadarCore

// Source-neutral lightning model: strokes, a provider protocol, the registry, and `LightningData`, the
// time-sorted result of one fetch that doubles as the in-memory index for per-frame queries.

/// One located lightning discharge, as the provider reports it (FMI calls every record a "stroke": a ground
/// stroke or a cloud pulse).
public struct LightningStroke: Sendable, Hashable, Codable {
    /// UTC, whole seconds for FMI.
    public var time: Date
    public var latitude: Double
    public var longitude: Double
    /// Signed peak current in kA (the sign is the polarity); nil when not reported.
    public var peakCurrent: Double?
    /// FMI `multiplicity`: for ground strokes the number of strokes in the flash (0 when not given), 1 for cloud
    /// pulses; nil when the provider does not report it.
    public var multiplicity: Int?
    /// True for cloud-to-ground (FMI `cloud_indicator` 0), false for intra-cloud/cloud pulses (1).
    public var isCloudToGround: Bool
    /// Location accuracy: semi-major axis of the 50 % confidence ellipse in km (FMI `ellipse_major`), if given.
    public var locationAccuracyKm: Double?

    public init(time: Date, latitude: Double, longitude: Double, peakCurrent: Double?, multiplicity: Int? = nil,
                isCloudToGround: Bool, locationAccuracyKm: Double? = nil) {
        self.time = time
        self.latitude = latitude
        self.longitude = longitude
        self.peakCurrent = peakCurrent
        self.multiplicity = multiplicity
        self.isCloudToGround = isCloudToGround
        self.locationAccuracyKm = locationAccuracyKm
    }
}

/// A provider of located lightning.
public protocol LightningSource: Sendable {
    /// Short id, e.g. "fmi".
    var id: String { get }
    var name: String { get }
    /// Credit line to show with any image or result, e.g. "Lightning: FMI open data (CC BY 4.0)".
    var attribution: String { get }
    /// Where the provider has data at all (outside: "no coverage").
    var servedRegion: LatLonBox { get }
    /// Where its network detects well.
    var coreRegion: LatLonBox { get }
    /// How far back the archive goes, for the UI.
    var retention: SourceRetention { get }
    /// Whether `box` is covered (`.none`: the provider has no data there).
    func coverage(of box: LatLonBox) -> ObservationCoverage
    /// Strokes inside `box` with time in `[interval.start, interval.end)`, sorted by time. Outside the served
    /// region this returns no strokes with `coverage == .none` and makes no request. Cancellable.
    func strokes(in box: LatLonBox, during interval: DateInterval) async throws -> LightningData
}

/// The built-in lightning providers. Only FMI so far; DWD, KNMI and others implement `LightningSource` and are
/// added to `all`.
public enum LightningSources {
    public static let all: [any LightningSource] = [FMILightningSource.shared]

    public static func source(id: String) -> (any LightningSource)? {
        all.first { $0.id == id }
    }

    /// The provider that covers `box` best: fully covered first, then partly, else nil.
    public static func best(for box: LatLonBox) -> (any LightningSource)? {
        all.first { $0.coverage(of: box) == .covered } ?? all.first { $0.coverage(of: box).hasData }
    }
}

/// The strokes of one fetch: inside `box`, time in `[interval.start, interval.end)`, sorted by time, with the
/// coverage verdict and attribution. Queries by time window are O(log n + k) (binary search, then a box test
/// over the k strokes of the window), cheap enough to run on every frame change.
public struct LightningData: Sendable {
    public let sourceID: String
    public let attribution: String
    public let box: LatLonBox
    public let interval: DateInterval
    public let coverage: ObservationCoverage
    /// Time-sorted.
    public let strokes: [LightningStroke]
    private let times: [Double]

    /// Keeps the strokes inside `box` and the half-open interval, sorted by time.
    public init(sourceID: String, attribution: String, box: LatLonBox, interval: DateInterval,
                coverage: ObservationCoverage, strokes: [LightningStroke]) {
        self.sourceID = sourceID
        self.attribution = attribution
        self.box = box
        self.interval = interval
        self.coverage = coverage
        let kept = strokes.filter {
            $0.time >= interval.start && $0.time < interval.end && box.contains(latitude: $0.latitude, longitude: $0.longitude)
        }
        self.strokes = kept.sorted { ($0.time, $0.latitude, $0.longitude) < ($1.time, $1.latitude, $1.longitude) }
        times = self.strokes.map(\.time.timeIntervalSinceReferenceDate)
    }

    /// Strokes with `from ≤ time < to`, optionally only those inside `box` (edges inclusive).
    public func strokes(from: Date, to: Date, in box: LatLonBox? = nil) -> [LightningStroke] {
        let lower = firstIndex(atOrAfter: from.timeIntervalSinceReferenceDate)
        let upper = firstIndex(atOrAfter: to.timeIntervalSinceReferenceDate)
        guard lower < upper else { return [] }
        let window = strokes[lower..<upper]
        guard let box else { return Array(window) }
        return window.filter { box.contains(latitude: $0.latitude, longitude: $0.longitude) }
    }

    /// Strokes within ±`minutes` of `time` (`time - minutes ≤ t < time + minutes`), optionally inside `box`.
    public func strokes(around time: Date, minutes: Double, in box: LatLonBox? = nil) -> [LightningStroke] {
        strokes(from: time.addingTimeInterval(-minutes * 60), to: time.addingTimeInterval(minutes * 60), in: box)
    }

    /// Counts for `area` with `from ≤ time < to` (e.g. one storm cell per radar volume).
    public func counts(in area: LatLonArea, from: Date, to: Date) -> LightningCounts {
        LightningCounts(strokes(from: from, to: to, in: area.boundingBox).filter {
            area.contains(latitude: $0.latitude, longitude: $0.longitude)
        })
    }

    private func firstIndex(atOrAfter t: Double) -> Int {
        var low = 0, high = times.count
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < t { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
