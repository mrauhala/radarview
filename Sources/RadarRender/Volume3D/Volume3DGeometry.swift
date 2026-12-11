import CoreGraphics
import Foundation
import simd

/// The 3D view's camera resolved for one viewport: world space is (east, north, altitude · exaggeration) in
/// metres from the radar at sea level; true space has the altitude unscaled.
public struct Volume3DGeometry: Sendable {
    public let region: VolumeRegion
    public let exaggeration: Double
    public let camera: OrbitCamera
    /// World position of the eye and the camera basis.
    public let eye: SIMD3<Double>
    public let right: SIMD3<Double>
    public let up: SIMD3<Double>
    public let forward: SIMD3<Double>
    public let tanHalfFieldOfView: Double
    /// Viewport size in pixels and width / height.
    public let size: SIMD2<Double>
    public let aspect: Double
    public let near: Double
    public let far: Double
    /// Half the scene's diagonal (box and ground footprint, world units) plus 1 km.
    public let sceneRadius: Double

    public init(region: VolumeRegion, exaggeration: Double, camera: OrbitCamera, size: SIMD2<Double>) {
        self.region = region
        self.exaggeration = exaggeration
        self.camera = camera
        self.size = SIMD2(max(1, size.x), max(1, size.y))
        aspect = self.size.x / self.size.y
        tanHalfFieldOfView = tan(OrbitCamera.fieldOfView / 2 * .pi / 180)
        let az = camera.azimuth * .pi / 180, el = camera.elevation * .pi / 180
        let towardsEye = SIMD3(sin(az) * cos(el), cos(az) * cos(el), sin(el))
        let target = SIMD3(camera.target.x, camera.target.y, camera.target.z * exaggeration)
        eye = target + towardsEye * camera.distance
        forward = -towardsEye
        right = simd_normalize(SIMD3(-cos(az), sin(az), 0))
        up = simd_cross(right, forward)
        // Depth range: the whole scene (box and ground footprint) in front of the eye.
        let lo = SIMD3(region.minimum.x, region.minimum.y, 0), hi = SIMD3(region.maximum.x, region.maximum.y, region.top * exaggeration)
        let radius = simd_length(hi - lo) / 2 + 1_000
        sceneRadius = radius
        let centreDistance = simd_length((lo + hi) / 2 - eye)
        far = max(10_000, centreDistance + 2 * radius)
        near = max(1, (centreDistance - radius) * 0.5, far * 1e-5)
    }

    /// True (east, north, altitude) → world.
    public func world(_ p: SIMD3<Double>) -> SIMD3<Double> { SIMD3(p.x, p.y, p.z * exaggeration) }
    /// World → true.
    public func trueSpace(_ w: SIMD3<Double>) -> SIMD3<Double> { SIMD3(w.x, w.y, w.z / exaggeration) }

    /// World-space ray through a pixel (relative to the viewport's top-left corner).
    public func ray(atPixel p: SIMD2<Double>) -> (origin: SIMD3<Double>, direction: SIMD3<Double>) {
        let ndc = SIMD2(p.x / size.x * 2 - 1, 1 - p.y / size.y * 2)
        let d = forward + right * (ndc.x * tanHalfFieldOfView * aspect) + up * (ndc.y * tanHalfFieldOfView)
        return (eye, simd_normalize(d))
    }

    /// World → viewport clip space (x, y in −1…1 across the viewport, z in 0…1 from near to far, w = depth).
    public var viewProjection: simd_double4x4 {
        let sx = 1 / (tanHalfFieldOfView * aspect), sy = 1 / tanHalfFieldOfView
        let a = far / (far - near), b = -far * near / (far - near)
        let rows = [
            SIMD4(right * sx, -simd_dot(right, eye) * sx),
            SIMD4(up * sy, -simd_dot(up, eye) * sy),
            SIMD4(forward * a, -simd_dot(forward, eye) * a + b),
            SIMD4(forward, -simd_dot(forward, eye)),
        ]
        return simd_double4x4(rows: rows)
    }

    /// World → drawable clip space for a viewport at `rect` in a drawable of `drawable` pixels.
    public func drawableMatrix(rect: CGRect, drawable: SIMD2<Double>) -> simd_float4x4 {
        let w = drawable.x, h = drawable.y
        let sx = Double(rect.width) / w, ox = (2 * Double(rect.minX) + Double(rect.width)) / w - 1
        let sy = Double(rect.height) / h, oy = 1 - (2 * Double(rect.minY) + Double(rect.height)) / h
        let place = simd_double4x4(rows: [SIMD4(sx, 0, 0, ox), SIMD4(0, sy, 0, oy), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)])
        let m = place * viewProjection
        return simd_float4x4(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2),
                                       SIMD4<Float>(m.columns.3)))
    }

    /// Pixel (relative to the viewport) of a true-space point, nil behind the camera.
    public func pixel(of p: SIMD3<Double>) -> SIMD2<Double>? {
        let c = viewProjection * SIMD4(world(p), 1)
        guard c.w > near * 0.5 else { return nil }
        return SIMD2((c.x / c.w + 1) / 2 * size.x, (1 - c.y / c.w) / 2 * size.y)
    }

    /// World metres per pixel at a world point's depth.
    public func worldPerPixel(at w: SIMD3<Double>) -> Double {
        max(1, simd_dot(w - eye, forward)) * 2 * tanHalfFieldOfView / size.y
    }

    /// Where a world ray meets the ground (altitude 0), if ahead.
    public static func groundHit(origin: SIMD3<Double>, direction: SIMD3<Double>) -> SIMD3<Double>? {
        guard direction.z < -1e-9 else { return nil }
        let t = -origin.z / direction.z
        return t > 0 ? origin + direction * t : nil
    }

    /// The ray's parameter range inside the box (world), if it meets it.
    public func boxInterval(origin: SIMD3<Double>, direction: SIMD3<Double>, minimum: SIMD3<Double>,
                            maximum: SIMD3<Double>) -> ClosedRange<Double>? {
        var t0 = 0.0, t1 = Double.infinity
        for axis in 0..<3 {
            let d = direction[axis], o = origin[axis]
            if abs(d) < 1e-12 {
                if o < minimum[axis] || o > maximum[axis] { return nil }
                continue
            }
            var a = (minimum[axis] - o) / d, b = (maximum[axis] - o) / d
            if a > b { swap(&a, &b) }
            t0 = max(t0, a)
            t1 = min(t1, b)
        }
        return t0 < t1 ? t0...t1 : nil
    }

    // MARK: Camera edits that keep a point fixed

    /// How far `zoomed` goes out, in scene radii.
    public static let zoomOutRadii = 20.0

    /// Zoomed by `factor` (< 1 closer) about a world point (the pick under the pointer).
    public func zoomed(by factor: Double, about point: SIMD3<Double>?) -> OrbitCamera {
        var c = camera
        let f = min(max(factor, 0.2), 5)
        let target = world(camera.target)
        // Out to 20 scene radii (the box a small fraction of the view); `far` grows with the distance, so a limit of
        // `far * 4` let each zoom-out go 5× further, without end (3e31 m after 40 steps).
        let newDistance = min(max(camera.distance * f, 500), max(camera.distance, Self.zoomOutRadii * sceneRadius))
        let applied = newDistance / camera.distance
        if let point {
            let moved = point + (target - point) * applied
            c.target = trueSpace(moved)
        }
        c.distance = newDistance
        return c
    }

    /// Panned by a pointer drag (pixels): the scene follows the pointer at the target's depth.
    public func panned(by delta: SIMD2<Double>) -> OrbitCamera {
        var c = camera
        let target = world(camera.target)
        let wpp = worldPerPixel(at: target)
        let moved = target + (-delta.x * right + delta.y * up) * wpp
        c.target = trueSpace(moved)
        c.target.z = min(max(c.target.z, region.bottom - 5_000), region.top + 5_000)
        return c
    }

    /// The eye kept, looking at `point` (world): double-click to orbit about the first opaque hit.
    public func centred(on point: SIMD3<Double>) -> OrbitCamera {
        let v = eye - point
        let d = simd_length(v)
        guard d > 1 else { return camera }
        let el = asin(min(1, max(-1, v.z / d))) * 180 / .pi
        var az = atan2(v.x, v.y) * 180 / .pi
        if az < 0 { az += 360 }
        return OrbitCamera(target: trueSpace(point), azimuth: az, elevation: el, distance: d)
    }
}
