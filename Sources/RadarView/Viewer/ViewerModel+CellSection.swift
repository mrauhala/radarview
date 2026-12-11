import Foundation
import RadarCore
import RadarModel
import RadarRender

/// A vertical section through a cell's core (`StormCell.core`): from an observer (default the radar) through the
/// core, on past it.
struct CellSectionLine {
    var start: GeoPoint
    var end: GeoPoint
    /// From `start` towards the core (degrees).
    var bearing: Double
    var core: GeoPoint
    /// The sweep maximum that is the core (nil: the cell's maximum, no per-sweep maxima).
    var coreMaximum: SweepMaximum?
    /// The line starts at the radar (no observer, or one too close to the core to give a direction).
    var fromRadar: Bool

    /// How far the line runs past the core: a quarter of the distance to it, at least 10 km.
    static func past(_ distance: Double) -> Double { max(10_000, distance / 4) }

    /// `observer`: where the line starts (nil: the radar); `length`: the whole line (nil: from the observer to past
    /// the core). At most 600 km, ending past the core.
    static func through(_ cell: StormCell, site: RadarSite, observer: GeoPoint?, length: Double?) -> CellSectionLine {
        let coreMaximum = cell.core()
        let position = coreMaximum?.location.position ?? cell.maxLocation.position
        let core = GeoPoint(latitude: position.latitude, longitude: position.longitude)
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
        return CellSectionLine(start: start, end: end, bearing: d.bearing, core: core, coreMaximum: coreMaximum, fromRadar: fromRadar)
    }

    /// "core 59.849 N 21.407 E (3.0° maximum 57.4 dBZ at 1.9 km MSL)".
    var coreText: String {
        String(format: "core %.3f N %.3f E", core.latitude, core.longitude)
            + (coreMaximum.map { String(format: " (%@° maximum %.1f dBZ at %.1f km MSL)", Self.degrees($0.elevation), $0.value,
                                        $0.location.height / 1000) } ?? "")
    }

    static func degrees(_ e: Double) -> String { e == e.rounded() ? String(format: "%.0f", e) : String(format: "%.1f", e) }
}

extension ViewerModel {
    /// Cells menu: the section (the focused one, else the first; a section layout when there is none) through the
    /// selected cell's core, from the observer if one is placed, else along the radial from the radar.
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
