import Foundation
import RadarData
import RadarModel
import RadarRender

/// What the viewer knows about a live volume: the assembled (virtual) volume with each sweep's time and
/// source, or a completed volume that live mode appended to the timeline.
struct LiveVolumeInfo {
    enum Kind {
        /// The virtual volume (newest sweep of every slot); `sweeps` is parallel to `volume.sweeps`.
        case virtual
        /// A whole volume that arrived while live mode ran.
        case completed(sourceID: String)
    }

    var kind: Kind
    var sweeps: [VirtualVolume.SweepInfo] = []
    /// Sweeps older than this are flagged stale.
    var staleAfter: TimeInterval = LivePreferences.staleAfter
    var generation = 0
    /// False once live mode stopped: the volume stays as it was assembled.
    var isRunning = true

    var isVirtual: Bool {
        if case .virtual = kind { return true }
        return false
    }
}

/// A place in the scan strategy: elevation, gate length, terrain-following (as `VirtualVolume` slots).
struct SweepSlot: Hashable {
    var elevation: Double
    var gateLength: Double
    var isTerrainFollowing: Bool

    init(_ sweep: Sweep) {
        elevation = sweep.elevation
        gateLength = sweep.rangeStep
        isTerrainFollowing = sweep.isTerrainFollowing
    }

    func matches(_ sweep: Sweep) -> Bool {
        abs(sweep.elevation - elevation) <= 0.05 && sweep.rangeStep == gateLength && sweep.isTerrainFollowing == isTerrainFollowing
    }

    /// A geometry-only sweep for `SweepMatching` (nearest elevation, then the same gate length).
    var likeSweep: Sweep {
        Sweep(sourceIndex: -1, elevation: elevation, rayCount: 0, binCount: 0, rangeStart: 0, rangeStep: gateLength,
              azimuthStart: [], azimuthStop: [], hasMeasuredAzimuths: false)
    }

    var text: String { Presentation.elevation(elevation) + " " + Presentation.gate(gateLength) }
}

/// Title-strip decorations for live and partial volumes: the LIVE tag, the sweep's own age and source,
/// stale sweeps flagged, and "n of m parts" for volumes with parts missing.
enum LiveAnnotations {
    /// Dark red, for sweeps past the stale threshold.
    static let staleColor = RGBA8(hex: 0x8a2c2c)

    /// Adjusts the derived title of viewport content showing `loaded` (called at the end of `makeDerived`).
    static func decorate(_ d: inout ViewportDerived, loaded: LoadedVolume, sweepIndex: Int?, content: ViewportContent,
                         quantity: Quantity? = nil, now: Date) {
        if content.kind == .ppi, let s = sweepIndex, let sweep = loaded.volume.sweeps[safe: s], sweep.isTerrainFollowing {
            // DWD's precipitation scan: the elevation in the title is nominal; heights vary with azimuth.
            let elevations = (0..<sweep.rayCount).map(sweep.rayElevation)
            let note = String(format: "terrain-following: elevation varies by azimuth (%.1f–%.1f°)",
                              elevations.min() ?? sweep.elevation, elevations.max() ?? sweep.elevation)
            d.detail = ([d.detail, note]).filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if let parts = loaded.parts, !parts.isWhole {
            var notes = [parts.shortText]
            if !parts.issues.isEmpty { notes.append("\(parts.issues.count) merge issue\(parts.issues.count == 1 ? "" : "s")") }
            d.detail = ([d.detail] + notes).filter { !$0.isEmpty }.joined(separator: " · ")
        }
        guard let live = loaded.live else { return }
        switch live.kind {
        case .completed(let sourceID):
            d.detail = ([d.detail, "live · \(SourceCatalog.shortName(sourceID))"]).filter { !$0.isEmpty }.joined(separator: " · ")
        case .virtual:
            decorateVirtual(&d, live: live, sweepIndex: content.kind == .ppi ? sweepIndex : nil, quantity: quantity, now: now)
        }
    }

    private static func decorateVirtual(_ d: inout ViewportDerived, live: LiveVolumeInfo, sweepIndex: Int?, quantity: Quantity?, now: Date) {
        guard !d.title.isEmpty else { return }
        // After the viewport letter ("B  ") when there is one.
        let tag = live.isRunning ? "LIVE " : "LIVE (stopped) "
        if let match = d.title.prefixMatch(of: /[A-Z] {2}/) {
            d.title = String(match.output) + tag + d.title[match.range.upperBound...]
        } else {
            d.title = tag + d.title.trimmingCharacters(in: .whitespaces)
        }
        if let s = sweepIndex, let info = live.sweeps[safe: s] {
            // One sweep: its own time, age and the source of the quantity shown.
            let age = info.age(at: now)
            let via = "via " + SourceCatalog.shortName(info.source(of: quantity))
            d.detail = ([Presentation.utcStamp(info.sweepTime), via] + (info.isTerrainFollowing ? ["terrain-following"] : []))
                .joined(separator: " · ")
            d.dataTime = info.sweepTime
            if age > live.staleAfter {
                d.badge = TitleBadge(text: "STALE · age " + Presentation.age(from: info.sweepTime, to: now), color: staleColor)
            } else {
                d.badge = Presentation.ageBadge(from: info.sweepTime, now: now)
            }
        } else if let newest = live.sweeps.map(\.sweepTime).max(), let oldest = live.sweeps.map(\.sweepTime).min() {
            // A product over several sweeps: the spread of their ages.
            let sources = Set(live.sweeps.flatMap(\.allSources)).map(SourceCatalog.shortName).sorted().joined(separator: "+")
            let stale = live.sweeps.filter { $0.age(at: now) > live.staleAfter }.count
            var detail = ["sweeps \(Presentation.age(from: newest, to: now))–\(Presentation.age(from: oldest, to: now)) old", sources]
            if stale > 0 { detail.append("\(stale) stale") }
            d.detail = detail.joined(separator: " · ")
            d.dataTime = newest
            d.badge = stale > 0 ? TitleBadge(text: "\(stale) STALE", color: staleColor) : Presentation.ageBadge(from: newest, now: now)
        }
    }
}
