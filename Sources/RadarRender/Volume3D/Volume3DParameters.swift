import Foundation
import RadarModel
import simd

/// How the 3D view shows the brick.
public enum Volume3DMode: String, Hashable, Sendable, CaseIterable, Codable {
    /// Direct volume rendering (emission–absorption through the transfer function).
    case dvr
    /// Maximum intensity projection (minimum for correlation coefficient).
    case mip
    /// Up to four isosurfaces.
    case isosurface

    public func title(for family: QuantityFamily) -> String {
        switch self {
        case .dvr: "DVR"
        case .mip: family == .correlation ? "min-IP" : "MIP"
        case .isosurface: "Isosurfaces"
        }
    }
}

/// Voxel budget of the brick.
public enum BrickQuality: String, Hashable, Sendable, CaseIterable, Codable {
    case standard, high

    /// Voxels: horizontal (square), vertical.
    public var dimensions: SIMD3<Int> {
        switch self {
        case .standard: SIMD3(512, 512, 96)
        case .high: SIMD3(1024, 1024, 128)
        }
    }
}

/// The region of interest the brick covers: a square on the radar's azimuthal-equidistant ground plane
/// (east, north in metres from the radar) between two altitudes (m above mean sea level).
public struct VolumeRegion: Hashable, Sendable, Codable {
    public var centre: SIMD2<Double>
    public var halfSize: Double
    public var bottom: Double
    public var top: Double

    public init(centre: SIMD2<Double>, halfSize: Double, bottom: Double = 0, top: Double = 16_000) {
        self.centre = centre
        self.halfSize = max(1_000, halfSize)
        self.bottom = bottom
        self.top = max(bottom + 500, top)
    }

    /// The whole coverage: centred on the radar, out to `reach`, 0–16 km.
    public static func coverage(reach: Double) -> VolumeRegion {
        VolumeRegion(centre: .zero, halfSize: reach, bottom: 0, top: 16_000)
    }

    /// A storm box: 60 × 60 km, 0–15 km by default.
    public static func around(_ point: SIMD2<Double>, halfSize: Double = 30_000, top: Double = 15_000) -> VolumeRegion {
        VolumeRegion(centre: point, halfSize: halfSize, bottom: 0, top: top)
    }

    public var minimum: SIMD3<Double> { SIMD3(centre.x - halfSize, centre.y - halfSize, bottom) }
    public var maximum: SIMD3<Double> { SIMD3(centre.x + halfSize, centre.y + halfSize, top) }

    public func contains(_ p: SIMD3<Double>) -> Bool {
        all(p .>= minimum) && all(p .<= maximum)
    }

    /// Automatic vertical exaggeration: about ×6 for a 500 km domain, ×1.5 for a storm box.
    public var automaticExaggeration: Double {
        let e = 2 * halfSize / 80_000
        return min(8, max(1.5, (e * 2).rounded() / 2))
    }
}

/// A clip plane in true space (east, north, altitude, metres). The kept half is where the normal points.
public struct ClipPlane3D: Hashable, Sendable, Codable {
    public var point: SIMD3<Double>
    public var normal: SIMD3<Double>

    public init(point: SIMD3<Double>, normal: SIMD3<Double>) {
        self.point = point
        let n = simd_length(normal)
        self.normal = n > 0 ? normal / n : SIMD3(0, 1, 0)
    }

    /// A vertical plane through `point` whose kept half lies towards `azimuth` (degrees from north).
    public static func vertical(through point: SIMD3<Double>, facing azimuth: Double) -> ClipPlane3D {
        let a = azimuth * .pi / 180
        return ClipPlane3D(point: point, normal: SIMD3(sin(a), cos(a), 0))
    }

    /// Moved `metres` along its normal.
    public func moved(by metres: Double) -> ClipPlane3D {
        ClipPlane3D(point: point + normal * metres, normal: normal)
    }

    /// Turned about the vertical through its point.
    public func rotated(byDegrees degrees: Double) -> ClipPlane3D {
        let a = degrees * .pi / 180
        let n = SIMD3(normal.x * cos(a) + normal.y * sin(a), -normal.x * sin(a) + normal.y * cos(a), normal.z)
        return ClipPlane3D(point: point, normal: n)
    }

    /// Signed distance (m) of a true-space point; ≥ 0 is kept.
    public func distance(_ p: SIMD3<Double>) -> Double { simd_dot(p - point, normal) }
}

/// What colours isosurfaces besides their own level.
public enum FusionSource: Hashable, Sendable, Codable {
    case none
    /// A second quantity sampled at the surface (velocity, ZDR, …), with its 2D colour scale.
    case quantity(Quantity)
    /// The altitude of the surface.
    case height
}

/// Turntable camera of the 3D view: north-up, orbiting `target`.
public struct OrbitCamera: Hashable, Sendable, Codable {
    /// East, north, altitude (true metres).
    public var target: SIMD3<Double>
    /// Bearing of the camera from the target (degrees from north).
    public var azimuth: Double
    /// Degrees above the horizontal, clamped to `elevationRange`.
    public var elevation: Double
    /// From the target, in world units (metres, vertical exaggerated).
    public var distance: Double

    public static let fieldOfView = 30.0
    public static let elevationRange = 2.0...89.5

    public init(target: SIMD3<Double>, azimuth: Double, elevation: Double, distance: Double) {
        self.target = target
        self.azimuth = azimuth
        self.elevation = min(max(elevation, Self.elevationRange.lowerBound), Self.elevationRange.upperBound)
        self.distance = max(100, distance)
    }

    /// The whole region in view from `azimuth`, `elevation`.
    public static func framing(_ region: VolumeRegion, exaggeration: Double, azimuth: Double = 200, elevation: Double = 30,
                               aspect: Double = 1.5) -> OrbitCamera {
        let size = SIMD3(2 * region.halfSize, 2 * region.halfSize, (region.top - region.bottom) * exaggeration)
        let radius = simd_length(size) / 2
        let half = fieldOfView / 2 * .pi / 180
        let fit = min(half, atan(tan(half) * aspect))
        let target = SIMD3(region.centre.x, region.centre.y, (region.bottom + region.top) / 2 * 0.6)
        return OrbitCamera(target: target, azimuth: azimuth, elevation: elevation, distance: radius / sin(fit) * 0.92)
    }

    /// Canonical views (keys): from the top, from each side, and oblique.
    public enum Canonical: String, CaseIterable, Sendable {
        case top, south, east, north, west, oblique

        public var title: String {
            switch self {
            case .top: "Top"
            case .south: "From south"
            case .east: "From east"
            case .north: "From north"
            case .west: "From west"
            case .oblique: "Oblique 30°"
            }
        }

        public var angles: (azimuth: Double, elevation: Double) {
            switch self {
            case .top: (180, 89.5)
            case .south: (180, 3)
            case .east: (90, 3)
            case .north: (0, 3)
            case .west: (270, 3)
            case .oblique: (200, 30)
            }
        }
    }

    public func viewing(_ view: Canonical, region: VolumeRegion, exaggeration: Double, aspect: Double) -> OrbitCamera {
        let a = view.angles
        return Self.framing(region, exaggeration: exaggeration, azimuth: a.azimuth, elevation: a.elevation, aspect: aspect)
    }

    /// Orbit by a pointer drag (pixels, y down): right turns the scene right, down raises the camera.
    public func orbited(by delta: SIMD2<Double>) -> OrbitCamera {
        var c = self
        c.azimuth = (azimuth - delta.x * 0.3).truncatingRemainder(dividingBy: 360)
        if c.azimuth < 0 { c.azimuth += 360 }
        c.elevation = min(max(elevation + delta.y * 0.25, Self.elevationRange.lowerBound), Self.elevationRange.upperBound)
        return c
    }

    /// Turned about the vertical (trackpad rotation, degrees counter-clockwise).
    public func rotated(byDegrees degrees: Double) -> OrbitCamera {
        orbited(by: SIMD2(degrees / 0.3, 0))
    }
}

/// Everything the 3D view shows besides the data. Optional members resolve against the volume (coverage).
public struct Volume3DParameters: Hashable, Sendable {
    /// nil: the whole coverage.
    public var region: VolumeRegion?
    /// nil: framing the region from the south-south-west.
    public var camera: OrbitCamera?
    /// nil: `region.automaticExaggeration`.
    public var exaggeration: Double?
    public var mode: Volume3DMode
    /// Transfer-function preset id (`TransferPreset.id`); nil = the quantity family's first.
    public var preset: String?
    public var quality: BrickQuality
    public var sampling: VolumeSamplingMode
    public var clipPlane: ClipPlane3D?
    public var clipEnabled: Bool
    /// The active vertical section of another viewport is the clip plane.
    public var sectionClip: Bool
    /// Horizontal clips (m MSL); nil = off.
    public var floor: Double?
    public var ceiling: Double?
    public var fusion: FusionSource
    /// Opacity window (3D window/level): ramp shift in value units and width factor.
    public var opacityShift: Double
    public var opacityGain: Double
    public var showsShadow: Bool
    public var showsSweepCones: Bool
    /// Empty-space skipping (always on; off for tests).
    public var skipping: Bool
    /// Data-driven defaults (`Volume3DAutomatic`), in effect wherever the user has not chosen: the preset while
    /// `preset` is nil, the default region's top while `region` is nil, the exaggeration while `exaggeration` is
    /// nil. Set by the viewer when the data changes; never a user choice.
    public var automatic: Volume3DDefaults?

    public init(region: VolumeRegion? = nil, camera: OrbitCamera? = nil, exaggeration: Double? = nil, mode: Volume3DMode = .dvr,
                preset: String? = nil, quality: BrickQuality = .standard, sampling: VolumeSamplingMode = .interpolated,
                clipPlane: ClipPlane3D? = nil, clipEnabled: Bool = false, sectionClip: Bool = false, floor: Double? = nil,
                ceiling: Double? = nil, fusion: FusionSource = .none, opacityShift: Double = 0, opacityGain: Double = 1,
                showsShadow: Bool = true, showsSweepCones: Bool = false, skipping: Bool = true) {
        self.region = region
        self.camera = camera
        self.exaggeration = exaggeration
        self.mode = mode
        self.preset = preset
        self.quality = quality
        self.sampling = sampling
        self.clipPlane = clipPlane
        self.clipEnabled = clipEnabled
        self.sectionClip = sectionClip
        self.floor = floor
        self.ceiling = ceiling
        self.fusion = fusion
        self.opacityShift = opacityShift
        self.opacityGain = opacityGain
        self.showsShadow = showsShadow
        self.showsSweepCones = showsSweepCones
        self.skipping = skipping
    }

    public func resolvedRegion(reach: Double) -> VolumeRegion { resolvedRegion(coverage: .coverage(reach: reach)) }

    public func resolvedExaggeration(reach: Double) -> Double { resolvedExaggeration(coverage: .coverage(reach: reach)) }

    public func resolvedCamera(reach: Double, aspect: Double) -> OrbitCamera {
        resolvedCamera(coverage: .coverage(reach: reach), aspect: aspect)
    }

    /// As above with any default region (composites: the members' joint coverage around the session centre).
    public func resolvedRegion(coverage: VolumeRegion) -> VolumeRegion {
        if let region { return region }
        var r = coverage
        if let top = automatic?.top { r.top = max(r.bottom + 500, top) }
        return r
    }

    public func resolvedExaggeration(coverage: VolumeRegion) -> Double {
        exaggeration ?? (region == nil ? automatic?.exaggeration : nil) ?? resolvedRegion(coverage: coverage).automaticExaggeration
    }

    /// True while the preset in effect is the data-driven one.
    public var presetIsAutomatic: Bool { preset == nil && automatic?.preset != nil }

    public func resolvedCamera(coverage: VolumeRegion, aspect: Double) -> OrbitCamera {
        camera ?? .framing(resolvedRegion(coverage: coverage), exaggeration: resolvedExaggeration(coverage: coverage), aspect: aspect)
    }

    /// The preset in effect for a quantity: the user's, else the data-driven one, else the family's first.
    public func transferPreset(for quantity: Quantity) -> TransferPreset {
        TransferPreset.preset(id: preset ?? automatic?.preset, for: quantity)
    }

    /// The clip plane in effect: the section's when `sectionClip` (given), else the stored one when enabled.
    public func effectiveClipPlane(section: ClipPlane3D?) -> ClipPlane3D? {
        if sectionClip, let section { return section }
        return clipEnabled ? clipPlane : nil
    }
}
