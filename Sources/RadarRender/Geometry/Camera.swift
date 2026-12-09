import Foundation
import simd

/// A 2D map camera: azimuthal equidistant projection on a sphere of radius `Sphere.radius`, centred on
/// `centre`, north up, `metresPerPixel` at the centre. Pixel coordinates are y-down (framebuffer).
public struct Camera: Hashable, Sendable {
    public var centre: GeoPoint
    public var metresPerPixel: Double

    public init(centre: GeoPoint, metresPerPixel: Double) {
        self.centre = centre
        self.metresPerPixel = metresPerPixel
    }

    /// Projection-plane coordinates (metres east, metres north of the centre) of `point`.
    public func project(_ point: GeoPoint) -> SIMD2<Double> {
        project(unitVector: Sphere.unitVector(point))
    }

    public func project(unitVector v: SIMD3<Double>) -> SIMD2<Double> {
        let local = LocalFrame(origin: centre).local(v)
        let h = (local.x * local.x + local.y * local.y).squareRoot()
        guard h > 0 else { return .zero }
        let rho = atan2(h, local.z) * Sphere.radius
        return SIMD2(local.x, local.y) * (rho / h)
    }

    /// Inverse of `project`.
    public func unproject(_ xy: SIMD2<Double>) -> GeoPoint {
        let rho = simd_length(xy)
        guard rho > 0 else { return centre }
        let c = rho / Sphere.radius
        let local = SIMD3(xy.x / rho * sin(c), xy.y / rho * sin(c), cos(c))
        return Sphere.geoPoint(LocalFrame(origin: centre).world(local))
    }

    /// Framebuffer pixel of `point`, given where the camera centre falls on screen.
    public func pixel(for point: GeoPoint, centrePixel: SIMD2<Double>) -> SIMD2<Double> {
        let xy = project(point)
        return SIMD2(centrePixel.x + xy.x / metresPerPixel, centrePixel.y - xy.y / metresPerPixel)
    }

    /// Geographic point under a framebuffer pixel position (pixel centres are at +0.5).
    public func geoPoint(atPixel p: SIMD2<Double>, centrePixel: SIMD2<Double>) -> GeoPoint {
        unproject(SIMD2((p.x - centrePixel.x) * metresPerPixel, (centrePixel.y - p.y) * metresPerPixel))
    }

    /// The camera that shows `anchor` at `pixel` (keeping the scale), solved by fixed-point iteration.
    /// Used for drift-free drag panning and for zooming about the pointer.
    public func placing(_ anchor: GeoPoint, atPixel pixel: SIMD2<Double>, centrePixel: SIMD2<Double>) -> Camera {
        let offset = SIMD2((pixel.x - centrePixel.x) * metresPerPixel, (centrePixel.y - pixel.y) * metresPerPixel)
        var result = self
        for _ in 0..<4 {
            let current = result.project(anchor)
            result.centre = result.unproject(current - offset)
        }
        return result
    }

    /// Zooms by `factor` (> 1 zooms in) keeping the point under `pixel` fixed.
    public func zoomed(by factor: Double, aboutPixel pixel: SIMD2<Double>, centrePixel: SIMD2<Double>,
                       limits: ClosedRange<Double> = Camera.scaleLimits) -> Camera {
        let anchor = geoPoint(atPixel: pixel, centrePixel: centrePixel)
        var zoomed = self
        zoomed.metresPerPixel = max(limits.lowerBound, min(limits.upperBound, metresPerPixel / factor))
        return zoomed.placing(anchor, atPixel: pixel, centrePixel: centrePixel)
    }

    /// Moves the content by `delta` pixels (y down).
    public func panned(byPixels delta: SIMD2<Double>, centrePixel: SIMD2<Double>) -> Camera {
        var moved = self
        moved.centre = geoPoint(atPixel: centrePixel - delta, centrePixel: centrePixel)
        return moved
    }

    /// From 1 cm to 20 km per pixel.
    public static let scaleLimits: ClosedRange<Double> = 0.01...20_000

    /// A camera centred on `point` showing a circle of `radius` metres inside a viewport of `size` pixels.
    public static func fitting(radius: Double, around point: GeoPoint, viewportSize size: SIMD2<Double>,
                               margin: Double = 0.03) -> Camera {
        let pixels = max(1, min(size.x, size.y)) * (1 - 2 * margin)
        return Camera(centre: point, metresPerPixel: max(Camera.scaleLimits.lowerBound, 2 * radius / pixels))
    }
}
