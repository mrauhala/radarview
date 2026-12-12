import CoreGraphics
import Foundation
import RadarModel

/// Where a viewport draws the shared cursor.
public struct CursorMark: Hashable, Sendable {
    /// When the cursor has no height in a vertical view: draw a line through `rect` instead of a cross.
    public enum Line: Hashable, Sendable {
        case vertical(CGRect)
        case horizontal(CGRect)
    }

    /// Framebuffer pixel.
    public var pixel: SIMD2<Double>
    /// False when the cursor has no height: a vertical view then draws only `line`.
    public var hasHeight: Bool
    /// Distance (m) of the cursor from this view's plane: cross-track for sections, 0 for plan views.
    public var offPlane: Double
    public var line: Line?

    public init(pixel: SIMD2<Double>, hasHeight: Bool, offPlane: Double, line: Line? = nil) {
        self.pixel = pixel
        self.hasHeight = hasHeight
        self.offPlane = offPlane
        self.line = line
    }
}

/// Height (top) of the title strip in points; content starts below it in non-map views.
public let titleStripPoints = 22.0

/// Layout of a MAX viewport with side panels: the plan view, the east–west panel below it (heights upwards)
/// and the north–south panel to its right (heights to the right), sharing the plan's columns and rows.
public struct MAXLayout: Hashable, Sendable {
    public var plan: CGRect
    public var eastWest: CGRect
    public var northSouth: CGRect
    /// The square below the north–south panel.
    public var corner: CGRect
}

extension Viewport {
    /// Margins of a section's plot in points: title strip and a gap on top, height labels on the left,
    /// distance labels below, the colour bar on the right.
    public static let sectionMargins = (top: titleStripPoints + 12, left: 46.0, bottom: 22.0, right: 72.0)

    /// The data time this viewport shows.
    public var dataTime: Date? {
        if let layer = layers.first { return layer.sweep?.startTime ?? layer.volume.volume.nominalTime }
        return volumeLayers.first?.volume.volume.nominalTime
    }

    /// The section drawn by a vertical-section viewport: the single pixel ↔ (distance, altitude) mapping that
    /// the renderer, the localizers and the cursor all use.
    public func sectionView(uiScale: Double) -> SectionView? {
        guard case .verticalSection(let p) = content, let section = p.section else { return nil }
        let m = Self.sectionMargins
        let s = uiScale
        let x0 = (rect.minX + m.left * s).rounded(), x1 = (rect.maxX - m.right * s).rounded()
        let y0 = (rect.minY + m.top * s).rounded(), y1 = (rect.maxY - m.bottom * s).rounded()
        let plot = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
        return SectionView(section: section, rect: plot, distanceRange: 0...section.length,
                           altitudeRange: p.bottom...max(p.bottom + 100, p.top))
    }

    /// The MAX layout when side panels are on (nil otherwise). Independent of the UI scale.
    public var maxLayout: MAXLayout? { Self.maxLayout(rect: rect, content: content) }

    /// The plan and side-panel rectangles of a MAX view with side panels in `rect` (nil: no panels, or too small).
    public static func maxLayout(rect: CGRect, content: ViewportContent) -> MAXLayout? {
        guard case .max(let p) = content, p.sidePanels else { return nil }
        let panel = (min(rect.width, rect.height) * 0.24).rounded()
        let gap = max(2, (min(rect.width, rect.height) * 0.004).rounded())
        guard rect.width > 3 * panel, rect.height > 2 * panel else { return nil }
        let plan = CGRect(x: rect.minX, y: rect.minY, width: rect.width - panel - gap, height: rect.height - panel - gap)
        return MAXLayout(plan: plan,
                         eastWest: CGRect(x: plan.minX, y: plan.maxY + gap, width: plan.width, height: panel),
                         northSouth: CGRect(x: plan.maxX + gap, y: plan.minY, width: panel, height: plan.height),
                         corner: CGRect(x: plan.maxX + gap, y: plan.maxY + gap, width: panel, height: panel))
    }

    /// The part of the viewport showing the map (plan views): all of it, or a MAX view's plan beside its panels.
    public var mapRect: CGRect { maxLayout?.plan ?? rect }

    /// `mapRect` of a viewport with `content` in `rect`.
    public static func mapRect(rect: CGRect, content: ViewportContent) -> CGRect {
        maxLayout(rect: rect, content: content)?.plan ?? rect
    }

    /// Framebuffer pixel where the camera centre is drawn.
    public var centrePixel: SIMD2<Double> { SIMD2(Double(mapRect.midX), Double(mapRect.midY)) }

    /// The box the MAX side panels project (the plan's extent), for a layer `bottom…top`.
    public func maxProjectionBox(altitudeRange: ClosedRange<Double>) -> MaxProjectionBox {
        MaxProjectionBox.covering(camera: camera, centrePixel: centrePixel, rect: mapRect, altitudeRange: altitudeRange)
    }

    /// The 4D cursor under framebuffer pixel `p`, or nil outside the viewport's content.
    /// In a PPI the height is the beam-centre height of the shown sweep at that point.
    public func cursor(atPixel p: SIMD2<Double>, uiScale: Double, geometry: BeamGeometry = .standard) -> Cursor4D? {
        guard rect.contains(CGPoint(x: p.x, y: p.y)) else { return nil }
        let inMap = mapRect.contains(CGPoint(x: p.x, y: p.y))
        switch content {
        case .ppi:
            let point = camera.geoPoint(atPixel: p, centrePixel: centrePixel)
            var height: Double?
            if let layer = layers.first, let sweep = layer.sweep {
                height = Self.beamCentreHeight(at: point, site: layer.volume.volume.site, elevation: sweep.elevation,
                                               geometry: geometry)
            }
            return Cursor4D(point: point, height: height, time: dataTime)
        case .cappi(let parameters):
            return Cursor4D(point: camera.geoPoint(atPixel: p, centrePixel: centrePixel), height: parameters.height,
                            time: dataTime)
        case .max, .echoTop, .vil, .hail, .rotationTrack:
            guard inMap else { return nil }
            return Cursor4D(point: camera.geoPoint(atPixel: p, centrePixel: centrePixel), height: nil, time: dataTime)
        case .verticalSection:
            guard let view = sectionView(uiScale: uiScale), view.rect.contains(CGPoint(x: p.x, y: p.y)) else { return nil }
            let location = view.location(atPixel: p)
            return Cursor4D(point: location.point, height: location.altitude, time: dataTime)
        case .volume3D, .hodograph:
            return nil
        }
    }

    /// Where this viewport draws `cursor` (several marks for a MAX view with side panels).
    public func cursorMarks(for cursor: Cursor4D, uiScale: Double) -> [CursorMark] {
        switch content {
        case .ppi, .cappi, .echoTop, .vil, .hail, .rotationTrack:
            return [CursorMark(pixel: camera.pixel(for: cursor.point, centrePixel: centrePixel), hasHeight: true, offPlane: 0)]
        case .max(let p):
            var marks = [CursorMark(pixel: camera.pixel(for: cursor.point, centrePixel: centrePixel), hasHeight: true,
                                    offPlane: 0)]
            if let layout = maxLayout {
                let box = maxProjectionBox(altitudeRange: p.bottom...p.top)
                let c = box.coordinates(of: cursor.point)
                let altitude = cursor.height ?? (p.bottom + p.top) / 2
                let ew = box.panelPixel(.eastWest, rect: layout.eastWest, transposed: false, along: c.east, altitude: altitude)
                let ns = box.panelPixel(.northSouth, rect: layout.northSouth, transposed: true, along: c.north, altitude: altitude)
                let has = cursor.height != nil
                marks.append(CursorMark(pixel: ew, hasHeight: has, offPlane: 0, line: has ? nil : .vertical(layout.eastWest)))
                marks.append(CursorMark(pixel: ns, hasHeight: has, offPlane: 0, line: has ? nil : .horizontal(layout.northSouth)))
            }
            return marks
        case .verticalSection:
            guard let view = sectionView(uiScale: uiScale) else { return [] }
            let altitude = cursor.height ?? (view.altitudeRange.lowerBound + view.altitudeRange.upperBound) / 2
            let (pixel, across) = view.pixel(for: cursor.point, altitude: altitude)
            return [CursorMark(pixel: pixel, hasHeight: cursor.height != nil, offPlane: abs(across),
                               line: cursor.height == nil ? .vertical(view.rect) : nil)]
        case .volume3D, .hodograph:
            return []
        }
    }

    /// Beam-centre height (m ASL) of a sweep at `elevation` above `point`.
    public static func beamCentreHeight(at point: GeoPoint, site: RadarSite, elevation: Double,
                                        geometry: BeamGeometry = .standard) -> Double? {
        let s = PolarSampler.polar(of: point, from: site).groundRange
        guard let r = geometry.slantRange(groundDistance: s, elevation: elevation) else { return nil }
        return site.height + geometry.heightAboveAntenna(range: r, elevation: elevation)
    }
}

extension SectionView {
    /// Beam-centre altitude of a sweep along the section, as pixels (`samples + 1` points; points the beam
    /// does not reach are left out).
    public func beamCentreTrace(site: RadarSite, elevation: Double, samples: Int = 96,
                                geometry: BeamGeometry = .standard) -> [SIMD2<Double>] {
        let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let d0 = distanceRange.lowerBound, d1 = distanceRange.upperBound
        return (0...samples).compactMap { i in
            let d = d0 + (d1 - d0) * Double(i) / Double(samples)
            let s = Sphere.distanceAndBearing(from: radar, to: section.point(atDistance: d)).distance
            guard let r = geometry.slantRange(groundDistance: s, elevation: elevation) else { return nil }
            return pixel(distance: d, altitude: site.height + geometry.heightAboveAntenna(range: r, elevation: elevation))
        }
    }
}
