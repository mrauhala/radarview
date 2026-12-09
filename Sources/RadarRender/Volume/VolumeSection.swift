import CoreGraphics
import Foundation
import RadarModel
import simd

/// The ground path of a vertical section: a polyline of great-circle segments. Distances along the path are
/// metres on the earth sphere (`Sphere.radius`). Positions before the start and after the end extrapolate
/// along the first and last segments.
public struct VolumeSection: Sendable, Hashable {
    /// Vertices (at least two, consecutive ones distinct).
    public let path: [GeoPoint]
    /// Path distance (m) at each vertex; `vertexDistances[0] == 0`.
    public let vertexDistances: [Double]
    let units: [SIMD3<Double>]
    /// Unit normal of each segment's great circle, to the left of the direction of travel.
    let poles: [SIMD3<Double>]

    /// Total length (m).
    public var length: Double { vertexDistances.last ?? 0 }
    public var segmentCount: Int { path.count - 1 }
    /// Segments the shaders accept.
    public static let maxSegments = 32

    /// nil when fewer than two distinct points remain (consecutive duplicates are dropped) or the path has
    /// more than `maxSegments` segments.
    public init?(path: [GeoPoint]) {
        var points: [GeoPoint] = []
        var units: [SIMD3<Double>] = []
        for p in path {
            let u = Sphere.unitVector(p)
            if let last = units.last, simd_length(u - last) < 1e-9 { continue }
            points.append(p)
            units.append(u)
        }
        guard points.count >= 2, points.count - 1 <= Self.maxSegments else { return nil }
        var distances = [0.0]
        var poles: [SIMD3<Double>] = []
        for i in 0..<(units.count - 1) {
            let cross = simd_cross(units[i], units[i + 1])
            let angle = atan2(simd_length(cross), simd_dot(units[i], units[i + 1]))
            guard simd_length(cross) > 1e-12 else { return nil }   // antipodal or identical
            poles.append(simd_normalize(cross))
            distances.append(distances[i] + angle * Sphere.radius)
        }
        self.path = points
        self.units = units
        self.poles = poles
        vertexDistances = distances
    }

    /// Pseudo-RHI: a straight path along the radial at `azimuth` (degrees) from `startRange` to `maxRange`
    /// ground metres from the radar.
    public static func pseudoRHI(site: RadarSite, azimuth: Double, maxRange: Double, startRange: Double = 0) -> VolumeSection? {
        let origin = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let start = startRange > 0 ? Sphere.destination(from: origin, bearing: azimuth, distance: startRange) : origin
        return VolumeSection(path: [start, Sphere.destination(from: origin, bearing: azimuth, distance: maxRange)])
    }

    /// Segment containing path distance `d` (the first/last for positions outside the path).
    func segment(atDistance d: Double) -> Int {
        var k = 0
        for i in 1..<max(1, segmentCount) where vertexDistances[i] <= d { k = i }
        return k
    }

    /// Unit vector of the path point at distance `d`, and the left normal there.
    func unitVector(atDistance d: Double) -> (point: SIMD3<Double>, left: SIMD3<Double>) {
        let k = segment(atDistance: d)
        let a = units[k], n = poles[k]
        let t = (d - vertexDistances[k]) / Sphere.radius
        // Rotate a about n by t: stays on the segment's great circle.
        let tangent = simd_cross(n, a)
        return (a * cos(t) + tangent * sin(t), n)
    }

    /// The path point at distance `d` (m).
    public func point(atDistance d: Double) -> GeoPoint {
        Sphere.geoPoint(unitVector(atDistance: d).point)
    }

    /// The point `across` metres to the left (negative: right) of the path point at distance `d`.
    public func point(atDistance d: Double, across: Double) -> GeoPoint {
        let (p, n) = unitVector(atDistance: d)
        let c = across / Sphere.radius
        return Sphere.geoPoint(p * cos(c) + n * sin(c))
    }

    /// Nearest position on the path to `point`: path distance (m) and signed offset (m, left positive).
    public func locate(_ point: GeoPoint) -> (distance: Double, across: Double) {
        let u = Sphere.unitVector(point)
        var best = (distance: 0.0, across: 0.0, miss: Double.infinity)
        for k in 0..<segmentCount {
            let a = units[k], n = poles[k]
            let segmentLength = (vertexDistances[k + 1] - vertexDistances[k]) / Sphere.radius
            let across = asin(max(-1, min(1, simd_dot(u, n))))
            let inPlane = u - n * simd_dot(u, n)
            var t = atan2(simd_dot(simd_cross(a, inPlane), n), simd_dot(a, inPlane))
            if k > 0 { t = max(t, 0) }
            if k < segmentCount - 1 { t = min(t, segmentLength) }
            let tangent = simd_cross(n, a)
            let foot = a * cos(t) + tangent * sin(t)
            let miss = atan2(simd_length(simd_cross(foot, u)), simd_dot(foot, u))
            if miss < best.miss - 1e-15 {
                let onCircle = t >= (k > 0 ? 0 : -Double.infinity) && t <= (k < segmentCount - 1 ? segmentLength : .infinity)
                let side = across >= 0 ? 1.0 : -1.0
                best = (vertexDistances[k] + t * Sphere.radius, onCircle ? across * Sphere.radius : side * miss * Sphere.radius, miss)
            }
        }
        return (best.distance, best.across)
    }

    /// Points along the path every `spacing` metres (and at every vertex), for drawing the section's trace.
    public func groundTrace(spacing: Double = 1000, across: Double = 0) -> [GeoPoint] {
        var result: [GeoPoint] = []
        let step = max(1, spacing)
        for k in 0..<segmentCount {
            let d0 = vertexDistances[k], d1 = vertexDistances[k + 1]
            let n = max(1, Int(((d1 - d0) / step).rounded(.up)))
            for i in 0..<n { result.append(point(atDistance: d0 + (d1 - d0) * Double(i) / Double(n), across: across)) }
        }
        result.append(point(atDistance: length, across: across))
        return result
    }

    /// Both edges of a thick slab (left, right), for drawing on plan views.
    public func slabEdges(halfWidth: Double, spacing: Double = 1000) -> (left: [GeoPoint], right: [GeoPoint]) {
        (groundTrace(spacing: spacing, across: halfWidth), groundTrace(spacing: spacing, across: -halfWidth))
    }

    /// Segments in the radar's ENU frame for the shader.
    func gpuSegments(radar: LocalFrame, into out: UnsafeMutableBufferPointer<SectionSegmentGPU>) -> Int {
        let count = min(segmentCount, out.count)
        for k in 0..<count {
            let a = radar.local(units[k]), n = radar.local(poles[k])
            let b = radar.local(simd_cross(poles[k], units[k]))
            let length = vertexDistances[k + 1] - vertexDistances[k]
            out[k] = SectionSegmentGPU(a: SIMD4(SIMD3<Float>(a), Float(length / Sphere.radius)),
                                       b: SIMD4(SIMD3<Float>(b), Float(vertexDistances[k])),
                                       pole: SIMD4(SIMD3<Float>(n), Float(length)))
        }
        return count
    }
}

/// A vertical section drawn into a rectangle: horizontal axis = distance along the path, vertical axis =
/// altitude above mean sea level (true altitude along the path, so beams curve upwards with range).
public struct SectionView: Sendable, Hashable {
    public var section: VolumeSection
    /// Framebuffer pixels, origin top-left.
    public var rect: CGRect
    /// Path distances (m) at the left and right edges.
    public var distanceRange: ClosedRange<Double>
    /// Altitudes (m above mean sea level) at the bottom and top edges.
    public var altitudeRange: ClosedRange<Double>

    public init(section: VolumeSection, rect: CGRect, distanceRange: ClosedRange<Double>? = nil,
                altitudeRange: ClosedRange<Double> = 0...12_000) {
        self.section = section
        self.rect = rect
        self.distanceRange = distanceRange ?? 0...section.length
        self.altitudeRange = altitudeRange
    }

    public var metresPerPixelAlong: Double {
        (distanceRange.upperBound - distanceRange.lowerBound) / max(1, Double(rect.width))
    }

    public var metresPerPixelVertical: Double {
        (altitudeRange.upperBound - altitudeRange.lowerBound) / max(1, Double(rect.height))
    }

    /// Framebuffer pixel of (path distance, altitude).
    public func pixel(distance: Double, altitude: Double) -> SIMD2<Double> {
        SIMD2(Double(rect.minX) + (distance - distanceRange.lowerBound) / metresPerPixelAlong,
              Double(rect.minY) + (altitudeRange.upperBound - altitude) / metresPerPixelVertical)
    }

    /// Path distance and altitude at a framebuffer pixel position (pixel centres at +0.5), as the shader maps them.
    public func distanceAndAltitude(atPixel p: SIMD2<Double>) -> (distance: Double, altitude: Double) {
        (distanceRange.lowerBound + (p.x - Double(rect.minX)) * metresPerPixelAlong,
         altitudeRange.upperBound - (p.y - Double(rect.minY)) * metresPerPixelVertical)
    }

    /// Geographic point, altitude (m MSL) and path distance under a pixel: for the shared cursor.
    public func location(atPixel p: SIMD2<Double>) -> (point: GeoPoint, altitude: Double, distance: Double) {
        let (d, altitude) = distanceAndAltitude(atPixel: p)
        return (section.point(atDistance: d), altitude, d)
    }

    /// Pixel of a geographic point and altitude: the point is projected onto the path; `across` is how far
    /// (m, left positive) it lies from the section plane.
    public func pixel(for point: GeoPoint, altitude: Double) -> (pixel: SIMD2<Double>, across: Double) {
        let located = section.locate(point)
        return (pixel(distance: located.distance, altitude: altitude), located.across)
    }
}
