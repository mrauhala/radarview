import Foundation
import RadarModel

/// An IRIS RAW file name of the form archives commonly use, `<YYYYMMDDHHMM>_<SITE>.<TASK>.raw`, and the
/// grouping of such names into volumes.
///
/// A volume is the set of files with the same time stamp, site and task family. The family is the task name
/// without a one-letter member suffix after an underscore: the tasks `<family>_A`, `<family>_B`, … of a hybrid task
/// (one file each) are one volume. A task name without such a suffix is a family of its own. Only the name is
/// looked at; `IRISReader` reads the files by content whatever they are called.
public struct IRISFileName: Sendable, Hashable {
    /// The stamp, UTC (the volume's nominal time).
    public var time: Date
    /// The site code as written.
    public var site: String
    /// The task name as written.
    public var task: String
    /// The task name without its one-letter member suffix (`X` for `X_A`); the whole name when it has none.
    public var family: String
    /// The member letter (`A` for `X_A`), upper case; nil when the task has no one-letter suffix.
    public var member: String?

    /// Parses a file name (not a path); nil when it does not have the form.
    public init?(_ fileName: String) {
        guard fileName.count > 4, fileName.lowercased().hasSuffix(".raw") else { return nil }
        let stem = fileName.dropLast(4)
        guard let underscore = stem.firstIndex(of: "_"), let time = UTC.date(compact: stem[..<underscore]) else { return nil }
        let rest = stem[stem.index(after: underscore)...]
        guard let dot = rest.firstIndex(of: ".") else { return nil }
        let site = rest[..<dot], task = rest[rest.index(after: dot)...]
        func isName(_ text: Substring, extra: Set<Character>) -> Bool {
            !text.isEmpty && text.count <= 32 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
        }
        guard isName(site, extra: []), isName(task, extra: ["_", "-"]) else { return nil }
        self.time = time
        self.site = String(site)
        self.task = String(task)
        if let last = task.last, last.isLetter, task.count >= 3,
           task[task.index(before: task.index(before: task.endIndex))] == "_" {
            family = String(task.dropLast(2))
            member = String(last).uppercased()
        } else {
            family = String(task)
            member = nil
        }
    }

    /// The key that makes files one volume: time, site (any case) and family.
    public var volumeKey: String { "\(Int(time.timeIntervalSince1970))/\(site.uppercased())/\(family)" }

    /// Groups `items` into volumes by their names (`name(item)`, a file name without directories): items of one
    /// volume (same time, site and task family) form one group, ordered by member letter, then task name; every
    /// item whose name does not have the form is a group of its own. Groups keep the order in which their first
    /// item appears.
    public static func groupVolumes<T>(_ items: [T], name: (T) -> String) -> [[T]] {
        var groups: [[(item: T, parsed: IRISFileName?)]] = []
        var index: [String: Int] = [:]
        for item in items {
            let parsed = IRISFileName(name(item))
            if let key = parsed?.volumeKey, let g = index[key] {
                groups[g].append((item, parsed))
            } else {
                if let key = parsed?.volumeKey { index[key] = groups.count }
                groups.append([(item, parsed)])
            }
        }
        return groups.map { group in
            group.sorted { a, b in
                let ka = (a.parsed?.member ?? "", a.parsed?.task ?? ""), kb = (b.parsed?.member ?? "", b.parsed?.task ?? "")
                return ka < kb
            }.map(\.item)
        }
    }
}

extension VolumeReference {
    /// Local files as volume references: the IRIS RAW files of one volume (`IRISFileName.groupVolumes`) become
    /// one multi-part reference (nominal time = the stamp, label = the task family), every other file a
    /// single-file reference.
    public static func localVolumes(_ urls: [URL]) -> [VolumeReference] {
        IRISFileName.groupVolumes(urls, name: \.lastPathComponent).map { group in
            guard group.count > 1, let parsed = IRISFileName(group[0].lastPathComponent) else {
                return .local(group[0])
            }
            var reference = VolumeReference.local(group, siteID: parsed.site.lowercased(), nominalTime: parsed.time)
            reference.label = parsed.family
            return reference
        }
    }
}
