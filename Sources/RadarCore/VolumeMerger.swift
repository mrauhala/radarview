import Foundation

/// Something a merge noticed and worked around. None of these stop the merge.
public enum MergeIssue: Sendable, Hashable, CustomStringConvertible {
    /// A file could not be read and was left out.
    case unreadable(file: String, reason: String)
    /// A file belongs to another radar than the first one and was left out.
    case differentSite(file: String, siteID: String)
    /// The same quantity of the same sweep came twice; the first was kept.
    case duplicateMoment(file: String, quantity: Quantity, elevation: Double, startTime: Date?)

    public var description: String {
        switch self {
        case let .unreadable(file, reason): "\(file): unreadable (\(reason))"
        case let .differentSite(file, siteID): "\(file): other radar \(siteID), left out"
        case let .duplicateMoment(file, quantity, elevation, _):
            "\(file): duplicate \(quantity) at \(elevation)°, first kept"
        }
    }
}

/// A volume assembled from several files, with what the merge had to work around.
public struct MergedVolume: Sendable {
    public var volume: RadarVolume
    public var issues: [MergeIssue]
    /// Number of input volumes (files) that went into `volume`.
    public var sourceCount: Int

    public init(volume: RadarVolume, issues: [MergeIssue] = [], sourceCount: Int = 1) {
        self.volume = volume; self.issues = issues; self.sourceCount = sourceCount
    }
}

/// Identity rules for sweeps seen in different files or at different times.
///
/// - **Same sweep** (one antenna revolution delivered in several files, e.g. one DWD file per quantity, an
///   ORD single-sweep file and the full FMI volume): same declared elevation (±0.05°), same rays, bins, gate
///   length and first-gate range, start times within `timeTolerance` when both are known, equal
///   `how/scan_index` when both have one, and the same per-ray azimuths (±0.02°) when both are measured.
/// - **Same slot** (the place a sweep takes in a repeating scan strategy, used by the virtual volume to
///   replace a sweep by the next cycle's): same declared elevation (±0.05°), same gate length, and both
///   terrain-following or both not. Ray and bin counts may change between cycles.
public enum SweepIdentity {
    public static let elevationTolerance = 0.05
    public static let timeTolerance: TimeInterval = 2
    public static let azimuthTolerance: Float = 0.02

    public static func isSameSweep(_ a: Sweep, _ b: Sweep) -> Bool {
        guard abs(a.elevation - b.elevation) <= elevationTolerance,
              a.rayCount == b.rayCount, a.binCount == b.binCount,
              sameGateLength(a, b), abs(a.rangeStart - b.rangeStart) <= 1 else { return false }
        if let ia = a.attributes["scan_index"], let ib = b.attributes["scan_index"], ia != ib { return false }
        if let ta = a.startTime, let tb = b.startTime, abs(ta.timeIntervalSince(tb)) > timeTolerance { return false }
        if a.hasMeasuredAzimuths, b.hasMeasuredAzimuths {
            for ray in 0..<min(a.azimuthStart.count, b.azimuthStart.count) where angularDistance(a.azimuthStart[ray], b.azimuthStart[ray]) > azimuthTolerance {
                return false
            }
        }
        return true
    }

    public static func isSameSlot(_ a: Sweep, _ b: Sweep) -> Bool {
        abs(a.elevation - b.elevation) <= elevationTolerance && sameGateLength(a, b)
            && a.isTerrainFollowing == b.isTerrainFollowing
    }

    static func sameGateLength(_ a: Sweep, _ b: Sweep) -> Bool {
        abs(a.rangeStep - b.rangeStep) <= 1e-6 * max(a.rangeStep, b.rangeStep)
    }

    static func angularDistance(_ a: Float, _ b: Float) -> Float {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d)
    }
}

/// Merges volumes read from separate files of one radar into one `RadarVolume` (see `SweepIdentity`).
///
/// - Inputs are taken in order; that order decides which of two duplicate moments is kept (the first).
/// - A sweep matching one already collected contributes its moments to it; metadata the first copy lacked
///   (Nyquist, PRFs, end time, per-ray elevations, attributes) is filled in from later copies.
/// - Distinct sweeps are ordered by start time, then `scan_index`, then input order; sweeps without a start
///   time come last. `sourceIndex` is renumbered 1…n in that order (stable for a repeating scan strategy);
///   the original file and dataset are kept in `attributes["sourceFile"]` and `attributes["sourceDataset"]`.
/// - Volume metadata comes from the first input, missing values from later ones. Inputs from another
///   radar (different node id) are left out and reported.
/// - Nominal time: `nominalTime` if given, else the earliest input nominal time floored to the minute
///   (DWD roots say slot + 20 s, ORD single-sweep files the sweep's own time).
public enum VolumeMerger {
    public struct Input: Sendable {
        public var name: String
        public var volume: RadarVolume
        public init(name: String, volume: RadarVolume) { self.name = name; self.volume = volume }
    }

    public static func merge(_ inputs: [Input], nominalTime: Date? = nil) throws -> MergedVolume {
        guard let first = inputs.first else { throw ODIMError.noSweeps("no volumes to merge") }
        var issues: [MergeIssue] = []
        var volume = first.volume
        volume.sweeps = []
        var collected: [(sweep: Sweep, order: Int)] = []
        var used = 0
        var order = 0

        for input in inputs {
            let incoming = input.volume
            if !first.volume.site.id.isEmpty, !incoming.site.id.isEmpty, incoming.site.id != first.volume.site.id {
                issues.append(.differentSite(file: input.name, siteID: incoming.site.id))
                continue
            }
            used += 1
            fillVolumeMetadata(&volume, from: incoming)
            for sweep in incoming.sweeps {
                var tagged = sweep
                tagged.attributes["sourceFile"] = tagged.attributes["sourceFile"] ?? input.name
                tagged.attributes["sourceDataset"] = tagged.attributes["sourceDataset"] ?? String(sweep.sourceIndex)
                if let index = collected.firstIndex(where: { SweepIdentity.isSameSweep($0.sweep, tagged) }) {
                    issues += absorb(tagged, into: &collected[index].sweep, file: input.name)
                } else {
                    collected.append((tagged, order))
                    order += 1
                }
            }
        }

        collected.sort { a, b in
            switch (a.sweep.startTime, b.sweep.startTime) {
            case let (ta?, tb?) where ta != tb: return ta < tb
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            let ia = a.sweep.attributes["scan_index"].flatMap(Int.init), ib = b.sweep.attributes["scan_index"].flatMap(Int.init)
            if let ia, let ib, ia != ib { return ia < ib }
            return a.order < b.order
        }
        volume.sweeps = collected.enumerated().map { index, item in
            var sweep = item.sweep
            sweep.sourceIndex = index + 1
            return sweep
        }
        let earliest = inputs.map(\.volume.nominalTime).min() ?? first.volume.nominalTime
        volume.nominalTime = nominalTime ?? floorToMinute(earliest)
        if inputs.count > 1 { volume.attributes["mergedFiles"] = String(used) }
        return MergedVolume(volume: volume, issues: issues, sourceCount: used)
    }

    /// Adds `incoming`'s moments to `target` (first one kept on duplicates) and fills missing metadata.
    public static func absorb(_ incoming: Sweep, into target: inout Sweep, file: String) -> [MergeIssue] {
        var issues: [MergeIssue] = []
        for (quantity, moment) in incoming.moments.sorted(by: { $0.key.name < $1.key.name }) {
            if target.moments[quantity] == nil {
                target.moments[quantity] = moment
            } else {
                issues.append(.duplicateMoment(file: file, quantity: quantity, elevation: target.elevation,
                                               startTime: target.startTime))
            }
        }
        target.endTime = target.endTime ?? incoming.endTime
        target.nyquistVelocity = target.nyquistVelocity ?? incoming.nyquistVelocity
        target.highPRF = target.highPRF ?? incoming.highPRF
        target.lowPRF = target.lowPRF ?? incoming.lowPRF
        target.pulseWidth = target.pulseWidth ?? incoming.pulseWidth
        if target.rayElevationStart == nil {
            target.rayElevationStart = incoming.rayElevationStart
            target.rayElevationStop = incoming.rayElevationStop
        }
        for (key, value) in incoming.attributes where target.attributes[key] == nil { target.attributes[key] = value }
        return issues
    }

    static func fillVolumeMetadata(_ volume: inout RadarVolume, from other: RadarVolume) {
        volume.wavelength = volume.wavelength ?? other.wavelength
        volume.beamWidthH = volume.beamWidthH ?? other.beamWidthH
        volume.beamWidthV = volume.beamWidthV ?? other.beamWidthV
        if volume.conventions.isEmpty { volume.conventions = other.conventions }
        if volume.sourceDescription.isEmpty { volume.sourceDescription = other.sourceDescription }
        for (key, value) in other.attributes where volume.attributes[key] == nil { volume.attributes[key] = value }
    }

    static func floorToMinute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }
}
