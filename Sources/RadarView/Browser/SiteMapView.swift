import RadarData
import RadarModel
import SwiftUI

/// Coastlines and borders of the bundled Natural Earth basemap, thinned for a small overview map. Built once,
/// off the main thread.
@Observable
final class OverviewCoastlines {
    static let shared = OverviewCoastlines()

    /// Polylines of (longitude, latitude).
    private(set) var lines: [[SIMD2<Float>]] = []
    private var started = false

    func loadIfNeeded() {
        guard !started else { return }
        started = true
        Task {
            let lines = await Task.detached(priority: .utility) { Self.build() }.value
            self.lines = lines
        }
    }

    nonisolated static func build() -> [[SIMD2<Float>]] {
        guard let data = try? Basemap.load() else { return [] }
        var out: [[SIMD2<Float>]] = []
        for kind in [BasemapLayer.Kind.coastline, .border] {
            guard let layer = data.layer(kind) else { continue }
            for strip in layer.strips {
                var line: [SIMD2<Float>] = []
                for v in layer.vertices[strip] {
                    // About 4 km steps: plenty for a 300-pixel map.
                    if let last = line.last, abs(last.x - v.x) < 0.04, abs(last.y - v.y) < 0.04 { continue }
                    line.append(v)
                }
                if line.count > 1 { out.append(line) }
            }
        }
        return out
    }
}

/// A small map of the source's radars; click one to select it.
struct SiteMapView: View {
    let sites: [RadarSite]
    let highlighted: Set<String>
    let selectedID: String
    let onSelect: (String) -> Void
    @State private var coastlines = OverviewCoastlines.shared

    /// Sites with a known position (a custom source's discovered sites have none until a file is opened).
    private var placed: [RadarSite] { sites.filter { $0.latitude.isFinite && $0.longitude.isFinite } }

    var body: some View {
        GeometryReader { geometry in
            let sites = placed
            let projection = Projection(sites: sites, size: geometry.size)
            Canvas { context, _ in
                var land = Path()
                for line in coastlines.lines {
                    guard let first = line.first, projection.isNear(first) else { continue }
                    land.move(to: projection.point(first))
                    var previous = first
                    for v in line.dropFirst() {
                        // A line crossing the seam restarts on the other side.
                        if abs(projection.unwrap(Double(v.x)) - projection.unwrap(Double(previous.x))) > 180 {
                            land.move(to: projection.point(v))
                        } else {
                            land.addLine(to: projection.point(v))
                        }
                        previous = v
                    }
                }
                context.stroke(land, with: .color(.secondary.opacity(0.45)), lineWidth: 0.6)
                for site in sites {
                    let p = projection.sitePoint(site)
                    let selected = site.id == selectedID
                    let r: CGFloat = selected ? 5 : 3
                    let dot = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                    let color: Color = selected ? .accentColor : (highlighted.contains(site.id) ? .primary : .secondary.opacity(0.4))
                    context.fill(dot, with: .color(color))
                    if selected {
                        context.draw(Text(site.name).font(.caption2.bold()), at: CGPoint(x: p.x, y: p.y - 11))
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                let nearest = sites.min { projection.distance($0, location) < projection.distance($1, location) }
                if let nearest, projection.distance(nearest, location) < 30 { onSelect(nearest.id) }
            }
        }
        .background(Color.black.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { coastlines.loadIfNeeded() }
    }

    /// Equirectangular, scaled by cos(latitude) at the centre. Longitudes are unwrapped at the widest empty
    /// gap between radars, so a network that spans the date line (US radars on Guam, in Japan and Korea) lies
    /// west of the mainland rather than far to the east. The frame fits the bulk of the network; the few
    /// far-flung radars are drawn pinned to the nearest edge and stay clickable.
    struct Projection {
        var minLon = 0.0, maxLon = 1.0, minLat = 0.0, maxLat = 1.0
        var scale = 1.0, cosLat = 1.0
        var offset = CGPoint.zero
        /// Longitudes above this are drawn 360° further west.
        var seam = 180.0
        var size = CGSize.zero

        init(sites: [RadarSite], size: CGSize) {
            guard !sites.isEmpty, size.width > 0, size.height > 0 else { return }
            self.size = size
            let sorted = sites.map(\.longitude).sorted()
            var widest = (sorted[0] + 360) - sorted[sorted.count - 1]
            seam = sorted[sorted.count - 1] + widest / 2
            for i in 1..<max(1, sorted.count) where sorted[i] - sorted[i - 1] > widest {
                widest = sorted[i] - sorted[i - 1]
                seam = sorted[i - 1] + widest / 2
            }
            let lons = sites.map { unwrap($0.longitude) }.sorted()
            let lats = sites.map(\.latitude).sorted()
            // Fit the central 94 %, unless that barely differs from fitting everything.
            func span(_ v: [Double], margin: Double) -> (Double, Double) {
                let lo = v[Int(Double(v.count - 1) * 0.03)], hi = v[Int((Double(v.count - 1) * 0.97).rounded(.up))]
                let full = v[v.count - 1] - v[0]
                if full <= (hi - lo) * 1.6 + 2 * margin { return (v[0] - margin, v[v.count - 1] + margin) }
                return (lo - 2 * margin, hi + 2 * margin)
            }
            (minLon, maxLon) = span(lons, margin: 1.5)
            (minLat, maxLat) = span(lats, margin: 1.0)
            cosLat = cos((minLat + maxLat) / 2 * .pi / 180)
            let width = (maxLon - minLon) * cosLat, height = maxLat - minLat
            scale = min(Double(size.width) / width, Double(size.height) / height)
            offset = CGPoint(x: (Double(size.width) - width * scale) / 2, y: (Double(size.height) - height * scale) / 2)
        }

        func unwrap(_ longitude: Double) -> Double { longitude > seam ? longitude - 360 : longitude }

        /// A site's position, pinned just inside the frame when it lies outside.
        func sitePoint(_ site: RadarSite) -> CGPoint {
            let p = point(SIMD2(Float(site.longitude), Float(site.latitude)))
            return CGPoint(x: min(max(p.x, 4), max(4, size.width - 4)), y: min(max(p.y, 4), max(4, size.height - 4)))
        }

        func point(_ v: SIMD2<Float>) -> CGPoint {
            CGPoint(x: offset.x + (unwrap(Double(v.x)) - minLon) * cosLat * scale, y: offset.y + (maxLat - Double(v.y)) * scale)
        }

        func isNear(_ v: SIMD2<Float>) -> Bool {
            unwrap(Double(v.x)) > minLon - 20 && unwrap(Double(v.x)) < maxLon + 20 && Double(v.y) > minLat - 15 && Double(v.y) < maxLat + 15
        }

        func distance(_ site: RadarSite, _ location: CGPoint) -> Double {
            let p = sitePoint(site)
            return hypot(p.x - location.x, p.y - location.y)
        }
    }
}
