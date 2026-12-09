import Foundation
import RadarCore
import RadarModel

/// What a multi-part volume load got, in words for the UI: "76 of 80 parts", which parts are missing
/// (grouped by quantity and sweep), whether the scan was still being published, and the merge issues.
public struct PartsSummary: Sendable, Hashable {
    /// Parts listed for the volume.
    public var listed: Int
    /// Parts a complete volume has, if the source knows.
    public var expected: Int?
    /// Parts fetched and read.
    public var fetched: Int
    public var missing: [VolumePart]
    public var issues: [MergeIssue]
    /// The source considered the volume complete when it was listed.
    public var listedComplete: Bool
    /// Listed within 20 minutes of its nominal time: an incomplete volume may still be growing.
    public var isRecent: Bool

    public init(listed: Int, expected: Int?, fetched: Int, missing: [VolumePart], issues: [MergeIssue], listedComplete: Bool,
                isRecent: Bool = true) {
        self.listed = listed; self.expected = expected; self.fetched = fetched; self.missing = missing
        self.issues = issues; self.listedComplete = listedComplete; self.isRecent = isRecent
    }

    public init(_ assembled: AssembledVolume, now: Date = Date()) {
        let reference = assembled.reference
        self.init(listed: reference.allParts.count, expected: reference.expectedPartCount,
                  fetched: reference.allParts.count - assembled.missingParts.count, missing: assembled.missingParts,
                  issues: assembled.issues, listedComplete: reference.isComplete,
                  isRecent: now.timeIntervalSince(reference.nominalTime) < 20 * 60)
    }

    /// Every expected part arrived and nothing had to be worked around.
    public var isWhole: Bool { listedComplete && missing.isEmpty && issues.isEmpty && fetched >= (expected ?? listed) }

    /// The total the "n of m" counts against.
    public var total: Int { max(expected ?? listed, listed) }

    /// "80 parts", "76 of 80 parts", "34 of 80 parts (scan in progress)".
    public var shortText: String {
        if fetched == total, listedComplete { return "\(total) part\(total == 1 ? "" : "s")" }
        if listedComplete { return "\(fetched) of \(total) parts" }
        return "\(fetched) of \(total) parts" + (isRecent ? " (still being published)" : " (incomplete on the server)")
    }

    /// Missing parts grouped: "TV: 10 sweeps; KDP: 25°". Empty when nothing is missing.
    public var missingText: String {
        guard !missing.isEmpty else { return "" }
        var byQuantity: [String: [VolumePart]] = [:]
        var unknown: [VolumePart] = []
        for part in missing {
            if part.quantities.isEmpty { unknown.append(part) } else {
                for q in part.quantities { byQuantity[q.name, default: []].append(part) }
            }
        }
        var lines: [String] = byQuantity.keys.sorted().map { name in
            let parts = byQuantity[name] ?? []
            let elevations = Set(parts.flatMap(\.elevations)).sorted()
            if elevations.isEmpty || elevations.count > 4 {
                return "\(name): \(parts.count) sweep\(parts.count == 1 ? "" : "s")"
            }
            return "\(name): " + elevations.map { String(format: "%g°", $0) }.joined(separator: ", ")
        }
        if !unknown.isEmpty {
            lines.append(unknown.prefix(3).map(\.url.lastPathComponent).joined(separator: ", ")
                         + (unknown.count > 3 ? " and \(unknown.count - 3) more" : ""))
        }
        return lines.joined(separator: "; ")
    }

    /// One line per merge issue.
    public var issueLines: [String] { issues.map(\.description) }

    /// Everything, for a tooltip or a log line.
    public var detailText: String {
        var lines = [shortText]
        if !missing.isEmpty { lines.append("Missing (not on the server): " + missingText) }
        if !issues.isEmpty { lines.append("Merge issues:\n" + issueLines.map { "• " + $0 }.joined(separator: "\n")) }
        return lines.joined(separator: "\n")
    }
}
