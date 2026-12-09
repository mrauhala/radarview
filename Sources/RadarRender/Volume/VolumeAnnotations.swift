import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

/// A text label for the integrator to draw (the volume views draw grid lines but no text).
public struct VolumeAxisLabel: Sendable, Hashable {
    /// Which point of the text's bounding box sits at `position`.
    public enum Anchor: Sendable, Hashable {
        case centre, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight
    }

    public var text: String
    /// Framebuffer pixel of the anchor point.
    public var position: SIMD2<Double>
    public var anchor: Anchor

    public init(text: String, position: SIMD2<Double>, anchor: Anchor) {
        self.text = text
        self.position = position
        self.anchor = anchor
    }
}

/// Labels of a section: distance ticks along the bottom edge, altitude ticks along the left edge, reference
/// lines at the right edge, the radar marker.
public struct SectionAnnotations: Sendable, Hashable {
    public var labels: [VolumeAxisLabel]
    /// Apex pixel of the radar marker, when the path passes near the radar.
    public var radarMarker: SIMD2<Double>?
    /// Grid spacing (m) the shader uses.
    public var distanceStep: Double
    public var altitudeStep: Double
}

enum AxisFormat {
    /// 1, 2, 2.5 or 5 × 10ⁿ, at least `rough`.
    static func niceStep(_ rough: Double) -> Double {
        guard rough > 0, rough.isFinite else { return 1 }
        let magnitude = pow(10, floor(log10(rough)))
        for m in [1.0, 2.0, 2.5, 5.0] where m * magnitude >= rough * (1 - 1e-9) { return m * magnitude }
        return 10 * magnitude
    }

    static func kilometres(_ metres: Double) -> String {
        let km = metres / 1000
        if abs(km - km.rounded()) < 1e-6 { return "\(Int(km.rounded())) km" }
        return String(format: "%.1f km", km)
    }

    /// Multiples of `step` inside `range`.
    static func ticks(_ range: ClosedRange<Double>, step: Double) -> [Double] {
        guard step > 0 else { return [] }
        var result: [Double] = []
        var k = (range.lowerBound / step).rounded(.up)
        while k * step <= range.upperBound + step * 1e-9, result.count < 1000 {
            result.append(k * step)
            k += 1
        }
        return result
    }
}

extension SectionView {
    /// Grid spacing: at least 80 points between distance lines and 30 points between altitude lines.
    public func gridSteps(uiScale: Double) -> (distance: Double, altitude: Double) {
        (AxisFormat.niceStep(80 * uiScale * metresPerPixelAlong),
         max(100, AxisFormat.niceStep(30 * uiScale * metresPerPixelVertical)))
    }

    /// The radar marker when the path passes within max(2 km, 2 % of the visible distance) of the radar:
    /// apex pixel at the antenna altitude and opacity (fading with the offset).
    public func radarMarker(site: RadarSite) -> (pixel: SIMD2<Double>, opacity: Double)? {
        let located = section.locate(GeoPoint(latitude: site.latitude, longitude: site.longitude))
        let limit = max(2000, 0.02 * (distanceRange.upperBound - distanceRange.lowerBound))
        let offset = abs(located.across)
        let slack = 0.5 * metresPerPixelAlong
        guard offset <= limit, located.distance >= distanceRange.lowerBound - slack,
              located.distance <= distanceRange.upperBound + slack else { return nil }
        let opacity = offset <= 500 ? 1 : max(0.25, 1 - (offset - 500) / (limit - 500))
        return (pixel(distance: located.distance, altitude: site.height), opacity)
    }

    /// Labels for the integrator to draw (allocates: call when the view changes, not per frame).
    /// `siteLabel`: the radar's id as shown (`RadarVolume.shownSiteID`); the site's id when nil.
    public func annotations(options: SectionOptions, site: RadarSite, siteLabel: String? = nil) -> SectionAnnotations {
        let steps = gridSteps(uiScale: options.uiScale)
        let inset = 4 * options.uiScale
        var labels: [VolumeAxisLabel] = []
        for d in AxisFormat.ticks(distanceRange, step: steps.distance) {
            labels.append(VolumeAxisLabel(text: AxisFormat.kilometres(d),
                                          position: SIMD2(pixel(distance: d, altitude: 0).x, Double(rect.maxY) - inset),
                                          anchor: .bottom))
        }
        for h in AxisFormat.ticks(altitudeRange, step: steps.altitude) {
            labels.append(VolumeAxisLabel(text: AxisFormat.kilometres(h),
                                          position: SIMD2(Double(rect.minX) + inset, pixel(distance: 0, altitude: h).y),
                                          anchor: .left))
        }
        for line in options.referenceLines.prefix(4) where !line.label.isEmpty && altitudeRange.contains(line.altitude) {
            labels.append(VolumeAxisLabel(text: line.label,
                                          position: SIMD2(Double(rect.maxX) - inset, pixel(distance: 0, altitude: line.altitude).y - inset / 2),
                                          anchor: .bottomRight))
        }
        let marker = options.radarMarker ? radarMarker(site: site)?.pixel : nil
        if let marker, !site.id.isEmpty {
            labels.append(VolumeAxisLabel(text: siteLabel ?? site.id, position: marker + SIMD2(0, 10 * options.uiScale + inset),
                                          anchor: .top))
        }
        return SectionAnnotations(labels: labels, radarMarker: marker, distanceStep: steps.distance, altitudeStep: steps.altitude)
    }
}

// MARK: MAX side panels

/// Which side panel: the horizontal axis of the panel, the projection runs along the other one.
public enum MaxPanelAxis: Sendable, Hashable, CaseIterable {
    /// Horizontal axis = the box's east axis; maximum along its north axis (drawn below/above the plan).
    case eastWest
    /// Horizontal axis = the box's north axis; maximum along its east axis (drawn beside the plan, transposed).
    case northSouth
}

/// The region the side panels project: a box in its own azimuthal-equidistant frame (centre, axes rotated by
/// `rotation`), and an altitude range. With the plan view's camera centre and rect extents (`covering`), the
/// panels' axes coincide with the plan's pixel columns and rows.
public struct MaxProjectionBox: Sendable, Hashable {
    public var centre: GeoPoint
    /// Half extent along the box's east axis (m).
    public var halfWidth: Double
    /// Half extent along the box's north axis (m).
    public var halfHeight: Double
    /// Bearing of the box's north axis (degrees), e.g. along the storm motion.
    public var rotation: Double
    /// Metres above mean sea level.
    public var altitudeRange: ClosedRange<Double>

    public init(centre: GeoPoint, halfWidth: Double, halfHeight: Double, rotation: Double = 0,
                altitudeRange: ClosedRange<Double> = 0...12_000) {
        self.centre = centre
        self.halfWidth = halfWidth
        self.halfHeight = halfHeight
        self.rotation = rotation
        self.altitudeRange = altitudeRange
    }

    /// The box under a plan view's rect (camera as in `Viewport`).
    public static func covering(camera: Camera, centrePixel: SIMD2<Double>, rect: CGRect,
                                altitudeRange: ClosedRange<Double> = 0...12_000) -> MaxProjectionBox {
        let centre = camera.geoPoint(atPixel: SIMD2(Double(rect.midX), Double(rect.midY)), centrePixel: centrePixel)
        return MaxProjectionBox(centre: centre, halfWidth: Double(rect.width) / 2 * camera.metresPerPixel,
                                halfHeight: Double(rect.height) / 2 * camera.metresPerPixel, altitudeRange: altitudeRange)
    }

    func axes() -> (east: SIMD3<Double>, north: SIMD3<Double>, up: SIMD3<Double>) {
        let frame = LocalFrame(origin: centre)
        let beta = radians(rotation)
        return (frame.east * cos(beta) - frame.north * sin(beta), frame.north * cos(beta) + frame.east * sin(beta), frame.up)
    }

    /// The point at box coordinates (east, north) in metres.
    public func point(east: Double, north: Double) -> GeoPoint {
        let (e, n, up) = axes()
        let rho = (east * east + north * north).squareRoot()
        guard rho > 0 else { return centre }
        let c = rho / Sphere.radius
        return Sphere.geoPoint(up * cos(c) + (e * east + n * north) * (sin(c) / rho))
    }

    /// Box coordinates (east, north) of a point.
    public func coordinates(of point: GeoPoint) -> (east: Double, north: Double) {
        let (e, n, up) = axes()
        let u = Sphere.unitVector(point)
        let x = simd_dot(u, e), y = simd_dot(u, n), z = simd_dot(u, up)
        let h = (x * x + y * y).squareRoot()
        guard h > 0 else { return (0, 0) }
        let rho = atan2(h, z) * Sphere.radius
        return (x / h * rho, y / h * rho)
    }

    func halfAlong(_ axis: MaxPanelAxis) -> Double { axis == .eastWest ? halfWidth : halfHeight }

    /// Panel pixel → (position along the panel axis (m, box coordinates), altitude (m MSL)).
    public func panelLocation(_ axis: MaxPanelAxis, rect: CGRect, transposed: Bool, pixel p: SIMD2<Double>)
        -> (along: Double, altitude: Double) {
        let fx = (p.x - Double(rect.minX)) / Double(rect.width), fy = (p.y - Double(rect.minY)) / Double(rect.height)
        let a = transposed ? 1 - fy : fx
        let b = transposed ? fx : 1 - fy
        let half = halfAlong(axis)
        return (-half + 2 * half * a, altitudeRange.lowerBound + (altitudeRange.upperBound - altitudeRange.lowerBound) * b)
    }

    /// Inverse of `panelLocation`.
    public func panelPixel(_ axis: MaxPanelAxis, rect: CGRect, transposed: Bool, along: Double, altitude: Double) -> SIMD2<Double> {
        let half = halfAlong(axis)
        let a = (along + half) / (2 * half)
        let b = (altitude - altitudeRange.lowerBound) / (altitudeRange.upperBound - altitudeRange.lowerBound)
        let (fx, fy) = transposed ? (b, 1 - a) : (a, 1 - b)
        return SIMD2(Double(rect.minX) + fx * Double(rect.width), Double(rect.minY) + fy * Double(rect.height))
    }

    /// Grid spacing (m) along the panel axis and in altitude.
    public func gridSteps(_ axis: MaxPanelAxis, rect: CGRect, transposed: Bool, uiScale: Double) -> (along: Double, altitude: Double) {
        let alongPixels = Double(transposed ? rect.height : rect.width)
        let heightPixels = Double(transposed ? rect.width : rect.height)
        let span = altitudeRange.upperBound - altitudeRange.lowerBound
        return (AxisFormat.niceStep(80 * uiScale * 2 * halfAlong(axis) / max(1, alongPixels)),
                max(100, AxisFormat.niceStep(30 * uiScale * span / max(1, heightPixels))))
    }

    /// Altitude tick labels of a panel (allocates: call when the layout changes).
    public func panelAnnotations(_ axis: MaxPanelAxis, rect: CGRect, transposed: Bool, uiScale: Double) -> [VolumeAxisLabel] {
        let steps = gridSteps(axis, rect: rect, transposed: transposed, uiScale: uiScale)
        let inset = 4 * uiScale
        // Labels at the ends of the height axis stay inside the panel.
        let halfHeight = 8 * uiScale, halfWidth = 18 * uiScale
        return AxisFormat.ticks(altitudeRange, step: steps.altitude).map { h in
            let p = panelPixel(axis, rect: rect, transposed: transposed, along: 0, altitude: h)
            if transposed {
                let x = min(max(p.x, Double(rect.minX) + halfWidth), Double(rect.maxX) - halfWidth)
                return VolumeAxisLabel(text: AxisFormat.kilometres(h), position: SIMD2(x, Double(rect.maxY) - inset), anchor: .bottom)
            }
            let y = min(max(p.y, Double(rect.minY) + halfHeight), Double(rect.maxY) - halfHeight)
            return VolumeAxisLabel(text: AxisFormat.kilometres(h), position: SIMD2(Double(rect.minX) + inset, y), anchor: .left)
        }
    }
}

public struct MaxPanelOptions: Sendable, Hashable {
    public var mode: VolumeSamplingMode
    public var `operator`: VolumeOperator
    /// Table resolution along the panel axis and in height.
    public var cellsAlong: Int
    public var cellsHeight: Int
    /// Samples along the projection axis; nil = one per 500 m of the box's longer side (64…1024). The
    /// computation costs about 0.1 ns per (cell × step): the defaults over a 500 km box take ~50 ms of GPU
    /// time once per change of volume, box or options (not per frame).
    public var steps: Int?

    public init(mode: VolumeSamplingMode = .beam, operator op: VolumeOperator = .max, cellsAlong: Int = 1024,
                cellsHeight: Int = 256, steps: Int? = nil) {
        self.mode = mode
        self.operator = op
        self.cellsAlong = cellsAlong
        self.cellsHeight = cellsHeight
        self.steps = steps
    }

    /// The options the renderer uses for a MAX view's panels at rest (one cell per pixel, capped).
    public static func idle(layout: MAXLayout, mode: VolumeSamplingMode, operator op: VolumeOperator) -> MaxPanelOptions {
        let along = Int(max(layout.plan.width, layout.plan.height)), height = Int(layout.eastWest.height)
        return MaxPanelOptions(mode: mode, operator: op, cellsAlong: max(64, min(1024, along)), cellsHeight: max(32, min(256, height)))
    }

    func resolved(for box: MaxProjectionBox) -> MaxPanelOptions {
        var o = self
        o.cellsAlong = max(1, min(4096, cellsAlong))
        o.cellsHeight = max(1, min(2048, cellsHeight))
        o.steps = max(1, min(4096, steps ?? Int((2 * max(box.halfWidth, box.halfHeight) / 500).rounded(.up))))
        if steps == nil { o.steps = max(64, min(1024, o.steps!)) }
        return o
    }
}

/// The side-panel tables of one MAX view (two `rg32Float` textures: value, state). Owned by the integrator
/// per view; `VolumeRenderer.prepareMaxPanels` refreshes it when its inputs change.
public final class MaxPanelCache: @unchecked Sendable {
    var sampler: VolumeSampler?
    public internal(set) var box: MaxProjectionBox?
    var options: MaxPanelOptions?
    var eastWest: MTLTexture?
    var northSouth: MTLTexture?

    public init() {}

    /// Texture memory held (bytes).
    public var byteCount: Int {
        [eastWest, northSouth].compactMap { $0 }.reduce(0) { $0 + $1.width * $1.height * 8 }
    }

    /// Forgets the tables (e.g. when the volume is released).
    public func invalidate() {
        sampler = nil
        box = nil
        options = nil
    }

    func texture(_ axis: MaxPanelAxis, width: Int, height: Int, device: MTLDevice) -> MTLTexture? {
        let current = axis == .eastWest ? eastWest : northSouth
        if let current, current.width == width, current.height == height { return current }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        texture.label = axis == .eastWest ? "MAX panel E–W" : "MAX panel N–S"
        if axis == .eastWest { eastWest = texture } else { northSouth = texture }
        return texture
    }

    /// Reads a panel table back (tests): row-major (value, state), row 0 = bottom altitude.
    func readBack(_ axis: MaxPanelAxis, context: RenderContext) -> [SIMD2<Float>] {
        guard let texture = axis == .eastWest ? eastWest : northSouth,
              let commandBuffer = context.queue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder(),
              let buffer = context.device.makeBuffer(length: texture.width * texture.height * 8, options: .storageModeShared)
        else { return [] }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: texture.width * 8,
                  destinationBytesPerImage: texture.width * texture.height * 8)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let pointer = buffer.contents().bindMemory(to: SIMD2<Float>.self, capacity: texture.width * texture.height)
        return Array(UnsafeBufferPointer(start: pointer, count: texture.width * texture.height))
    }
}
