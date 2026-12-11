import Foundation
import RadarCore
import RadarModel
import RadarRender

/// Which point of a cell a section through it aims at. Never chosen silently: the results name it.
enum CellSectionAim: String, CaseIterable, Sendable {
    /// The column of the cell's maximum reflectivity, point targets left out (`StormCell.maxLocation`): the
    /// reflectivity core, where the heaviest rain and any hail are, and what an observer means by "the core" (Utö,
    /// 18 Jul 2017 10:05: 60.5 dBZ 7 km from the island at 29°). The default.
    case max
    /// The tallest strong echo (`StormCell.core`: the maximum of the highest sweep within 10 dB of the cell's): the
    /// updraft's column in a tilted storm, which can lie kilometres from the maximum (Utö: 51 dBZ on 5° at 339°).
    case top

    /// For results.
    var rule: String {
        switch self {
        case .max: "aim max: through the cell's maximum reflectivity (point targets left out); aim top: through its tallest strong echo"
        case .top: "aim top: through the maximum of the highest sweep within 10 dB of the cell's maximum (the tallest strong echo); "
            + "aim max: through the maximum itself"
        }
    }
}

/// A vertical section through a cell (its maximum, or its tallest strong echo: `CellSectionAim`): from an observer
/// (default the radar) through that point, on past it.
struct CellSectionLine {
    var start: GeoPoint
    var end: GeoPoint
    /// From `start` towards the point aimed at (degrees).
    var bearing: Double
    /// The point aimed at, its value (dBZ) and height (m MSL), and its sweep's maximum (nil: not known per sweep).
    var core: GeoPoint
    var aim: CellSectionAim
    var value: Double
    var height: Double
    var coreMaximum: SweepMaximum?
    var cellMaximum: Double
    /// Every gate of the cell is a point target (`StormCell.maxIsPointTarget`): clutter or ships, no storm core.
    var pointTarget: Bool
    /// The line starts at the radar (no observer, or one too close to the core to give a direction).
    var fromRadar: Bool

    /// How far the line runs past the core: a quarter of the distance to it, at least 10 km.
    static func past(_ distance: Double) -> Double { max(10_000, distance / 4) }

    /// The point of `cell` that `aim` names, its value and its sweep's maximum.
    static func aimed(_ cell: StormCell, aim: CellSectionAim) -> (point: CellPoint, value: Double, sweep: SweepMaximum?) {
        switch aim {
        case .max:
            return (cell.maxLocation, cell.maxReflectivity, cell.sweepMaxima.first { $0.location == cell.maxLocation })
        case .top:
            let core = cell.core()
            return (core?.location ?? cell.maxLocation, core?.value ?? cell.maxReflectivity, core)
        }
    }

    /// `observer`: where the line starts (nil: the radar); `length`: the whole line (nil: from the observer to past
    /// the core). At most 600 km, ending past the core.
    static func through(_ cell: StormCell, site: RadarSite, observer: GeoPoint?, length: Double?, aim: CellSectionAim = .max) -> CellSectionLine {
        let aimed = aimed(cell, aim: aim)
        let core = GeoPoint(latitude: aimed.point.position.latitude, longitude: aimed.point.position.longitude)
        let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        var origin = observer ?? radar
        var d = Sphere.distanceAndBearing(from: origin, to: core)
        var fromRadar = observer == nil
        if d.distance < 2000, observer != nil {
            origin = radar
            d = Sphere.distanceAndBearing(from: radar, to: core)
            fromRadar = true
        }
        let total = d.distance + past(d.distance)
        let end = Sphere.destination(from: origin, bearing: d.bearing, distance: total)
        let shown = min(600_000, length ?? total)
        let start = shown < total ? Sphere.destination(from: origin, bearing: d.bearing, distance: total - shown) : origin
        return CellSectionLine(start: start, end: end, bearing: d.bearing, core: core, aim: aim, value: aimed.value,
                               height: aimed.point.height, coreMaximum: aimed.sweep, cellMaximum: cell.maxReflectivity,
                               pointTarget: cell.maxIsPointTarget, fromRadar: fromRadar)
    }

    /// "maximum 60.5 dBZ at 59.835 N 21.430 E (0.4° 125 m, 0.4 km MSL)", "tallest strong echo 51.1 dBZ at 59.854 N
    /// 21.314 E (5° 500 m, 3.3 km MSL; cell maximum 60.5 dBZ)".
    var coreText: String {
        var detail = coreMaximum.map { String(format: "%@° %.0f m, ", Self.degrees($0.elevation), $0.gateLength) } ?? ""
        detail += String(format: "%.1f km MSL", height / 1000)
        if aim == .top { detail += String(format: "; cell maximum %.1f dBZ", cellMaximum) }
        return String(format: "%@ %.1f dBZ at %.3f N %.3f E (%@)", aim == .max ? "maximum" : "tallest strong echo", value,
                      core.latitude, core.longitude, detail)
            + (pointTarget ? "; every gate of this cell is a point target (clutter or ships), not a storm core" : "")
    }

    static func degrees(_ e: Double) -> String { e == e.rounded() ? String(format: "%.0f", e) : String(format: "%.1f", e) }
}

extension ViewerModel {
    /// Cells menu: the section (the focused one, else the first; a section layout when there is none) through the
    /// selected cell's maximum, from the observer if one is placed, else along the radial from the radar.
    func sectionThroughSelectedCell() {
        guard let id = analysis.settings.selectedTrack else { return note("Select a cell first (cell table, ⌥⇧C)", isError: true) }
        guard let (cells, f) = cellFrame(focused), let c = cells.cellIndex(track: id, frame: f), let volume = current?.volume else {
            return note("Cell \(id) is not present at this time", isError: true)
        }
        if sectionViewports.isEmpty, let n = HangingProtocol.all.firstIndex(of: .ppiAndSection) { applyProtocol(n + 1) }
        guard let i = sectionTarget(), let p = sectionParameters(i) else { return note("No section view", isError: true) }
        let observer = userAnnotations.first { $0.id == "observer" && $0.kind == .point }.map { GeoPoint(latitude: $0.lat, longitude: $0.lon) }
        let line = CellSectionLine.through(cells.frames[f].cells[c], site: volume.site, observer: observer, length: nil)
        viewports[i].sectionBearing = nil
        setSection(p.with(start: line.start, end: line.end), viewport: i, interactive: false)
        rebuildDerived(i)
        notify(.all)
        note(String(format: "Section through cell %d: %@, bearing %.0f° from the %@", id, line.coreText, line.bearing,
                    line.fromRadar ? "radar" : "observer"), duration: 6)
    }
}
