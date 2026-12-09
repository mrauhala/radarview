import Foundation
import RadarModel

/// One object key of the MeteoGate Open Radar Data buckets:
/// `YYYY/MM/DD/<CC>/<nod>/<PVOL|SCAN>/<nod>@<YYYYMMDDTHHMM>@<elev[_elev…]>@<QTY[_QTY…]>.h5`.
struct ORDKey: Sendable, Hashable {
    var key: String
    var country: String
    var site: String
    /// "PVOL" or "SCAN".
    var kind: String
    /// The minute in the key: the volume's nominal time for most providers, the sweep's own start minute for
    /// some (FR, CH, IE).
    var time: Date
    /// The elevation list as written (e.g. "0.3" or "0.5_1.5_2.5"), and parsed.
    var elevationText: String
    var elevations: [Double]
    /// ODIM quantity names as written (e.g. ["DBZH", "TH", "VRADH"]).
    var quantities: [String]

    init?(key: String) {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 7, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts[3].count == 2, parts[3].utf8.allSatisfy({ (0x41...0x5a).contains($0) }),
              FMISource.isSiteID(parts[4]), parts[5] == "PVOL" || parts[5] == "SCAN" else { return nil }
        let name = parts[6]
        guard name.hasSuffix(".h5") else { return nil }
        let fields = name.dropLast(3).split(separator: "@", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == parts[4], fields[1].count == 13, fields[1].dropFirst(8).first == "T",
              let time = UTC.date(compact: fields[1].prefix(8) + fields[1].suffix(4)),
              "\(parts[0])\(parts[1])\(parts[2])" == fields[1].prefix(8) else { return nil }
        let elevations = fields[2].split(separator: "_").compactMap { Double($0) }
        let quantities = fields[3].split(separator: "_").map(String.init)
        guard !elevations.isEmpty, elevations.allSatisfy({ $0.isFinite && $0 >= -10 && $0 <= 91 }),
              !quantities.isEmpty else { return nil }
        self.key = key
        self.country = String(parts[3])
        self.site = String(parts[4])
        self.kind = String(parts[5])
        self.time = time
        self.elevationText = String(fields[2])
        self.elevations = elevations
        self.quantities = quantities
    }

    /// `YYYYMMDDTHHMM` for a time, as used in keys and `start-after`.
    static func stamp(_ date: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d%02d%02dT%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }
}

/// A listed object: parsed key plus what the listing says about it.
struct ORDObject: Sendable, Hashable {
    var key: ORDKey
    var url: URL
    var size: Int?
    var etag: String?
    var lastModified: Date?
}

/// Groups the objects of one radar into volumes.
///
/// The rule is data-driven, so a provider changing its scan strategy or a new provider needs no code:
///
/// - **SCAN** objects (one sweep per file, possibly one quantity per file) are grouped into windows of the
///   radar's **repeat cycle**: the shortest median interval at which the same elevation recurs in the
///   listing, in whole minutes (5 minutes for every provider seen), aligned to the UTC day. The window start
///   is the volume's nominal time. This covers both key conventions: the key minute is the volume time for
///   FI, DE, SE, EE, LT (every sweep of a volume shares it) and the sweep's own start minute for FR, CH, IE
///   (5-minute sub-cycles: FR scans 0.4/0.9/1.5° every 5 minutes and the upper elevations every 15).
///   A per-country override fixes the cycle where the listing is too short to measure it.
/// - **PVOL** objects (a whole volume per file, sometimes one file per quantity) with the same key minute
///   form one volume; consecutive groups at most `pvolMergeGap` apart whose quantity sets are disjoint are
///   merged (NO publishes DBZH+TH at :45 and VRADH at :46 for the same scan). Different scan tasks at the same
///   minute (BE: a reflectivity and a Doppler task) end up in one volume with distinct sweeps.
/// - **Completeness:** a SCAN window is complete when it has as many parts as the most common count among the
///   earlier windows; a PVOL group when it has as many as the latest earlier group whose first file has the
///   same elevation list (else the most common count). Without history, a volume counts as complete.
enum ORDGrouping {
    struct Rule: Sendable, Equatable {
        /// Fixed SCAN window length, seconds (nil: measure it).
        var cycle: TimeInterval?
        /// Largest gap between PVOL key minutes merged into one volume, seconds.
        var pvolMergeGap: TimeInterval = 120
    }

    static let defaultCycle: TimeInterval = 300

    /// Countries whose rule is set rather than measured (verified from live listings 2026-12-08).
    static let overrides: [String: Rule] = [
        "FR": Rule(cycle: 300),   // sweep-minute keys, 5-minute sub-cycles of a 15-minute volume
        "CH": Rule(cycle: 300),   // sweep-minute keys, 5 sweeps per 5 minutes (of the 20-sweep 5-minute volume)
        "IE": Rule(cycle: 300),   // sweep-minute keys for SCAN (DBZH, TH); VRADH as a 15-minute PVOL
    ]

    static func rule(country: String) -> Rule { overrides[country] ?? Rule(cycle: nil) }

    /// Volumes from the objects of one site, ascending by time. `minimumTime` drops groups starting earlier
    /// (they may be cut by a `start-after` listing).
    static func volumes(_ objects: [ORDObject], siteID: String, minimumTime: Date? = nil) -> [VolumeReference] {
        guard let country = objects.first?.key.country else { return [] }
        let rule = rule(country: country)
        let scans = objects.filter { $0.key.kind == "SCAN" }
        let pvols = objects.filter { $0.key.kind == "PVOL" }
        var references = scanVolumes(scans, siteID: siteID, cycle: rule.cycle ?? detectCycle(scans) ?? defaultCycle)
        references += pvolVolumes(pvols, siteID: siteID, mergeGap: rule.pvolMergeGap)
        if let minimumTime { references = references.filter { $0.nominalTime >= minimumTime } }
        return references.sorted { ($0.nominalTime, $0.label) < ($1.nominalTime, $1.label) }
    }

    /// The shortest median recurrence interval of any elevation, whole minutes, within 1–60 minutes.
    static func detectCycle(_ objects: [ORDObject]) -> TimeInterval? {
        var timesByElevation: [String: Set<Date>] = [:]
        for object in objects { timesByElevation[object.key.elevationText, default: []].insert(object.key.time) }
        var best: TimeInterval?
        for times in timesByElevation.values where times.count >= 3 {
            let sorted = times.sorted()
            let gaps = zip(sorted, sorted.dropFirst()).map { $1.timeIntervalSince($0) }.sorted()
            let median = gaps[gaps.count / 2]
            guard median >= 60, median <= 3600 else { continue }
            let minutes = (median / 60).rounded() * 60
            best = min(best ?? minutes, minutes)
        }
        return best
    }

    static func windowStart(_ time: Date, cycle: TimeInterval) -> Date {
        let day = UTC.startOfDay(time)
        let offset = (time.timeIntervalSince(day) / cycle).rounded(.down) * cycle
        return day.addingTimeInterval(offset)
    }

    static func scanVolumes(_ objects: [ORDObject], siteID: String, cycle: TimeInterval) -> [VolumeReference] {
        guard !objects.isEmpty else { return [] }
        let windows = Dictionary(grouping: objects) { windowStart($0.key.time, cycle: cycle) }
        let starts = windows.keys.sorted()
        var references: [VolumeReference] = []
        var counts: [Int] = []
        for start in starts {
            guard let members = windows[start] else { continue }
            let expected = mostCommon(counts)
            let parts = members.sorted { ($0.key.time, $0.key.elevations.first ?? 0, $0.key.key) < ($1.key.time, $1.key.elevations.first ?? 0, $1.key.key) }
                .map(part)
            references.append(VolumeReference(sourceID: MeteoGateSource.sourceID, siteID: siteID, nominalTime: start,
                                              parts: parts, expectedPartCount: expected, label: "scan"))
            counts.append(members.count)
        }
        return references
    }

    static func pvolVolumes(_ objects: [ORDObject], siteID: String, mergeGap: TimeInterval) -> [VolumeReference] {
        guard !objects.isEmpty else { return [] }
        let byMinute = Dictionary(grouping: objects) { $0.key.time }
        var groups: [[ORDObject]] = []
        for minute in byMinute.keys.sorted() {
            guard let members = byMinute[minute] else { continue }
            if let last = groups.last, let lastTime = last.first?.key.time,
               minute.timeIntervalSince(lastTime) <= mergeGap,
               Set(last.flatMap(\.key.quantities)).isDisjoint(with: members.flatMap(\.key.quantities)) {
                groups[groups.count - 1] += members
            } else {
                groups.append(members)
            }
        }
        var references: [VolumeReference] = []
        var history: [(signature: String, count: Int)] = []
        for group in groups {
            let sorted = group.sorted { ($0.key.time, $0.key.key) < ($1.key.time, $1.key.key) }
            guard let first = sorted.first else { continue }
            let signature = first.key.elevationText
            let expected = history.last(where: { $0.signature == signature })?.count ?? mostCommon(history.map(\.count))
            history.append((signature, sorted.count))
            if sorted.count == 1, (expected ?? 1) <= 1 {
                // A whole volume in one file: an ordinary single-file reference.
                references.append(VolumeReference(sourceID: MeteoGateSource.sourceID, siteID: siteID,
                                                  nominalTime: first.key.time, url: first.url,
                                                  byteCount: first.size, label: "pvol"))
            } else {
                references.append(VolumeReference(sourceID: MeteoGateSource.sourceID, siteID: siteID,
                                                  nominalTime: first.key.time, parts: sorted.map(part),
                                                  expectedPartCount: expected, label: "pvol"))
            }
        }
        return references
    }

    static func part(_ object: ORDObject) -> VolumePart {
        VolumePart(url: object.url, byteCount: object.size, quantities: object.key.quantities.map { Quantity(odimName: $0) },
                   elevations: object.key.elevations, time: object.key.time, revision: object.etag)
    }

    /// The most frequent value (the larger on a tie), or nil for an empty list.
    static func mostCommon(_ values: [Int]) -> Int? {
        let counts = Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key
    }
}
