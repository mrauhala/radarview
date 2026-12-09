import Foundation
import Metal
import RadarModel

/// Range rings (at slant range, so they line up with the bins) and azimuth spokes around one radar,
/// with ring labels giving range and beam-centre height above sea level for the sweep's elevation.
struct RangeRingGeometry {
    struct Key: Hashable {
        var latitude: Double
        var longitude: Double
        var antennaHeight: Double
        var elevation: Double
        var maxRange: Double
        var spacing: Double
        /// False for plan views without a sweep (CAPPI, MAX): ground-range rings labelled with range only.
        var showsHeight = true
    }

    struct Label {
        var unitVector: SIMD3<Double>
        var run: TextRun
    }

    let key: Key
    /// Vertex buffers built once per key (zoomed in there can be 200 rings × 361 vertices).
    let ringBuffer: MTLBuffer?
    let ringVertexCount: Int
    let spokeBuffer: MTLBuffer?
    let spokeVertexCount: Int
    let labels: [Label]

    static let spokeStep = 30.0
    static let labelBearing = 45.0

    /// Ring spacing for a view whose shorter side spans `extent` metres: 50 km normally, 20 km zoomed in,
    /// finer when zoomed further so a few rings stay in view.
    static func spacing(forViewExtent extent: Double) -> Double {
        if extent > 250_000 { return 50_000 }
        if extent > 100_000 { return 20_000 }
        if extent > 40_000 { return 10_000 }
        if extent > 12_000 { return 5_000 }
        return 1_000
    }

    init(key: Key, atlas: GlyphAtlas, device: MTLDevice, geometry: BeamGeometry = .standard) {
        self.key = key
        let site = GeoPoint(latitude: key.latitude, longitude: key.longitude)
        let frame = LocalFrame(origin: site)
        func point(bearing: Double, distance: Double) -> SIMD3<Double> {
            let c = distance / Sphere.radius, b = bearing * .pi / 180
            return frame.world(SIMD3(sin(c) * sin(b), sin(c) * cos(b), cos(c)))
        }

        var rings: [GeoVertex] = []
        var labels: [Label] = []
        let count = min(200, Int((key.maxRange / key.spacing).rounded(.down)))
        if count >= 1 {
            let segments = 360
            rings.reserveCapacity(count * (segments + 1))
            for k in 1...count {
                let slant = Double(k) * key.spacing
                let s = geometry.groundDistance(range: slant, elevation: key.elevation)
                for i in 0...segments {
                    rings.append(GeoVertex(unitVector: point(bearing: Double(i) * 360 / Double(segments), distance: s),
                                           startsSegment: i < segments))
                }
                let height = key.antennaHeight + geometry.heightAboveAntenna(range: slant, elevation: key.elevation)
                let text = key.showsHeight
                    ? "\(RangeRingGeometry.format(km: slant / 1000)) km · \(String(format: "%.1f", height / 1000)) km"
                    : "\(RangeRingGeometry.format(km: slant / 1000)) km"
                labels.append(Label(unitVector: point(bearing: Self.labelBearing, distance: s), run: atlas.layout(text)))
            }
        }
        ringBuffer = Self.buffer(rings, device: device, label: "Range rings")
        ringVertexCount = rings.count
        self.labels = labels

        var spokes: [GeoVertex] = []
        let maxGround = geometry.groundDistance(range: key.maxRange, elevation: key.elevation)
        let steps = 48
        for bearing in stride(from: 0.0, to: 360, by: Self.spokeStep) {
            for i in 0...steps {
                spokes.append(GeoVertex(unitVector: point(bearing: bearing, distance: maxGround * Double(i) / Double(steps)),
                                        startsSegment: i < steps))
            }
        }
        spokeBuffer = Self.buffer(spokes, device: device, label: "Spokes")
        spokeVertexCount = spokes.count
    }

    static func buffer(_ vertices: [GeoVertex], device: MTLDevice, label: String) -> MTLBuffer? {
        guard !vertices.isEmpty else { return nil }
        let buffer = vertices.withUnsafeBytes { raw in
            raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
        }
        buffer?.label = label
        return buffer
    }

    static func format(km: Double) -> String {
        km.rounded() == km ? String(Int(km)) : String(format: "%.1f", km)
    }
}
