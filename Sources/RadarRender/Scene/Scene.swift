import CoreGraphics
import Foundation
import RadarModel

/// One sweep of one quantity drawn as a PPI.
public struct PPILayer {
    public var volume: GPUVolume
    public var sweepIndex: Int
    public var quantity: Quantity
    public var scale: ColorScale
    /// Display smoothing requested; only applied when the scale allows it.
    public var smoothing: Bool
    /// Gates whose value of another quantity of the same sweep is low are drawn dimmed (low-confidence dealiased
    /// velocity: VCONF < 50 %). Nil, or a quantity without a plane of the same size: nothing dimmed.
    public var dim: PPIDim?

    public init(volume: GPUVolume, sweepIndex: Int, quantity: Quantity, scale: ColorScale, smoothing: Bool = false,
                dim: PPIDim? = nil) {
        self.volume = volume
        self.sweepIndex = sweepIndex
        self.quantity = quantity
        self.scale = scale
        self.smoothing = smoothing
        self.dim = dim
    }

    public var sweep: Sweep? {
        volume.volume.sweeps.indices.contains(sweepIndex) ? volume.volume.sweeps[sweepIndex] : nil
    }
}

/// Dims the gates of a layer where `quantity` (same sweep, same gates) is below `below`: the colour is mixed
/// `strength` of the way towards the background. Used by every view of a velocity-family moment (PPI, sections,
/// CAPPI, MAX, 3D, composites, the gate loupe): where a view combines gates (interpolation, slabs, layers, 3D
/// filtering) the result is dimmed when any gate that carries weight in it is (the minimum confidence of the
/// contributing gates is below the threshold); a max / min shows one gate, and only that gate counts.
public struct PPIDim: Hashable, Sendable {
    public var quantity: Quantity
    public var below: Double
    public var strength: Double

    public init(quantity: Quantity, below: Double, strength: Double = 0.7) {
        self.quantity = quantity
        self.below = below
        self.strength = strength
    }

    /// The threshold as a code of a plane with `encoding`: codes below it (sentinels excepted) are dimmed. Nil when
    /// no value code can be below it, or every one is (then nothing is dimmed, as the PPI has always done).
    public func belowCode(_ encoding: MomentEncoding) -> UInt32? {
        guard encoding.gain > 0 else { return nil }
        let code = ((below - encoding.offset) / encoding.gain).rounded(.up)
        guard code > 1, code < 65535 else { return nil }
        return UInt32(code)
    }

    /// Whether a value of the companion quantity is below the threshold.
    public func isLow(_ value: Double?) -> Bool { value.map { $0 < below } ?? false }
}

/// How densely plan views name places (off: `OverlayOptions.placeLabels` false).
public enum PlaceLabelDensity: String, Hashable, Sendable, CaseIterable {
    /// Cities and towns for the scale; small places only where the view has room.
    case normal
    /// One step of map scale further: villages appear sooner as the view narrows.
    case dense
}

/// Which overlays a viewport draws.
public struct OverlayOptions: Hashable, Sendable {
    public var basemap = true
    public var placeLabels = true
    public var placeLabelDensity = PlaceLabelDensity.normal
    public var rangeRings = true
    public var spokes = false
    public var siteMarker = true
    public var colorBar = true
    public var titleStrip = true

    public init() {}
}

/// A small coloured pill at the right of a title strip (the data-age badge).
public struct TitleBadge: Hashable, Sendable {
    public var text: String
    public var color: RGBA8
    public init(text: String, color: RGBA8) {
        self.text = text
        self.color = color
    }
}

/// A line, markers and labels on the map of a plan view (cell outlines and tracks, couplet calipers).
public struct MapAnnotation: Sendable {
    public let points: [GeoPoint]
    /// Closes `points` into a polygon.
    public let closed: Bool
    public var color: RGBA8
    /// Line width (points); 0 draws no line.
    public var width: Double
    /// Small square markers (points of a track; the picked gates of a caliper).
    public var markers: [GeoPoint]
    public var markerSize: Double
    /// Text lines stacked below `labelPoint` (above it with `labelAbove`), offset to the right.
    public var label: [String]
    public var labelPoint: GeoPoint?
    public var labelAbove: Bool
    /// A dark panel behind the label (readouts).
    public var labelPanel: Bool
    /// Where the label may go, in order of preference: the first inside the map is used (a ray's bearing where the
    /// ray leaves the view, a ring's radius on its visible arc). Empty: `labelPoint`.
    public var labelCandidates: [GeoPoint]
    /// Readout panels: points the panel must not cover (a caliper's gate pair), kept `labelClearance` points clear;
    /// the panel goes beside them (right, left, below, above, then the corners), inside the map and clear of the
    /// colour bar and other panels.
    public var labelAvoid: [GeoPoint] = []
    public var labelClearance: Double = 0
    /// Readout panels: lines wider than this (points) are wrapped between words (0: never).
    public var labelWrapWidth: Double = 0

    public init(points: [GeoPoint] = [], closed: Bool = false, color: RGBA8, width: Double = 1.5, markers: [GeoPoint] = [],
                markerSize: Double = 3, label: [String] = [], labelPoint: GeoPoint? = nil, labelAbove: Bool = false,
                labelPanel: Bool = false, labelCandidates: [GeoPoint] = []) {
        self.labelCandidates = labelCandidates
        self.points = points
        self.closed = closed
        self.color = color
        self.width = width
        self.markers = markers
        self.markerSize = markerSize
        self.label = label
        self.labelPoint = labelPoint
        self.labelAbove = labelAbove
        self.labelPanel = labelPanel
        // The line's GPU vertices, once: annotations are kept across frames (the app caches them), so the frame path
        // only copies them.
        var strip = points
        if closed, let first = points.first { strip.append(first) }
        vertices = width > 0 && strip.count >= 2 ? strip.indices.map { i in
            GeoVertex(unitVector: Sphere.unitVector(strip[i]), startsSegment: i < strip.count - 1)
        } : []
    }

    /// One strip of `points` (closed when `closed`); empty without a line.
    let vertices: [GeoVertex]
}

/// One view of the scene: a rectangle of the drawable with its own camera, content, data and overlays.
/// Several viewports are laid out in one drawable and encoded in the same frame.
public struct Viewport {
    /// Framebuffer pixels, origin top-left.
    public var rect: CGRect
    /// Map camera of plan views (PPI, CAPPI, MAX); ignored by vertical sections and 3D.
    public var camera: Camera
    public var content: ViewportContent
    /// PPI sweeps drawn in order (one today; several radars later).
    public var layers: [PPILayer]
    /// Whole-volume data for the other content kinds.
    public var volumeLayers: [VolumeLayer]
    public var overlays: OverlayOptions
    /// Plane traces of the other viewports to draw here (only those `Localizer.isDrawn(in:)` this kind).
    public var localizers: [Localizer]
    /// Gate loupe to draw (⌥ held over this viewport).
    public var loupe: GateLoupe?
    /// Title strip text, left and right aligned, and the data-age badge.
    public var title: String
    public var titleDetail: String
    public var badge: TitleBadge?
    /// Shorter forms of `titleDetail`, tried in order when it does not fit beside the title and tags; the last is
    /// essential (the data time): tags are left out, then the title is shortened, before it is.
    public var titleDetailAlternatives: [String] = []
    /// A notice drawn in the middle (e.g. "VRADH is not in this volume").
    public var message: String?
    /// A hint drawn near the bottom, over the content (e.g. a 3D view its transfer function leaves empty).
    public var hint: String?
    /// The focused viewport gets a subtle highlight when there are several.
    public var isFocused: Bool
    /// Further pills in the title strip, right to left before the age badge ("derived", warnings).
    public var tags: [TitleBadge] = []
    /// Analysis annotations of plan views (cell outlines and tracks, couplet calipers), drawn over the map.
    public var annotations: [MapAnnotation] = []
    /// Lightning strokes around the data time, with their legend (plan views).
    public var lightning: LightningLayer?
    /// Surface station plots at the data time, thinned, with their legend (plan views).
    public var stations: StationLayer?
    /// Several radars combined (M6): the content is drawn from every member — a PPI as the lowest-sweep
    /// composite, CAPPI / MAX / echo top / VIL, sections and 3D of the composite. `layers` and `volumeLayers`
    /// are then ignored by the content (the map overlays still use the members' sites).
    public var composite: CompositeLayer?
    /// Isotherms sloping along a vertical section (environment overlay; flat ones are `Localizer.height`).
    public var isotherms: [SectionIsotherm] = []
    /// Products on a ground grid (POH, echo top…) drawn over a plan view's data, with their reliability; the
    /// colour bar shows the last one's scale and its note.
    public var productGrids: [ProductGridLayer] = []
    /// A chart drawn by the app (`ViewportContent.hodograph`); nil: the placeholder says why.
    public var chart: ViewportChart?

    public init(rect: CGRect, camera: Camera, content: ViewportContent = .ppi, layers: [PPILayer] = [],
                volumeLayers: [VolumeLayer] = [], overlays: OverlayOptions = OverlayOptions(),
                localizers: [Localizer] = [], loupe: GateLoupe? = nil,
                title: String = "", titleDetail: String = "", badge: TitleBadge? = nil, message: String? = nil,
                isFocused: Bool = false) {
        self.rect = rect
        self.camera = camera
        self.content = content
        self.layers = layers
        self.volumeLayers = volumeLayers
        self.overlays = overlays
        self.localizers = localizers
        self.loupe = loupe
        self.title = title
        self.titleDetail = titleDetail
        self.badge = badge
        self.message = message
        self.isFocused = isFocused
    }

    /// The scale shown in the colour bar.
    public var primaryScale: ColorScale? {
        // Isosurfaces coloured by a second quantity or by height: the legend is that colouring.
        if case .volume3D(let p) = content, p.mode == .isosurface {
            switch p.fusion {
            case .none: break
            case .height: return VolumeColorScales.echoTop
            case .quantity(let q): if let l = volumeLayers.dropFirst().first(where: { $0.quantity == q }) { return l.scale }
            }
        }
        if content.isPlanView, let grid = productGrids.last { return grid.scale }
        if let composite { return composite.scale }
        return layers.first?.scale ?? volumeLayers.first?.scale
    }

    /// The note under the colour bar: what the dimming or hatching of the product grid it shows means.
    public var legendNote: String? {
        content.isPlanView ? productGrids.last?.legendNote : nil
    }
}

/// Everything needed to draw one frame. A plain value: the app keeps one and mutates it in place.
public struct Scene {
    public var viewports: [Viewport]
    public var theme: Theme
    /// The shared 4D cursor, drawn as a crosshair in every viewport that can show it.
    public var cursor: SceneCursor?
    /// Rectangles (framebuffer pixels) between the viewports, filled with the divider colour.
    public var dividers: [CGRect]
    /// While dragging or animating, heavy volume views trade resolution for frame rate.
    public var motion: SceneMotion
    /// Map credit drawn in the first map view's lower-left corner (exported images; the window shows it in its
    /// status bar instead).
    public var credit: String?
    /// The viewport the credit goes in when it is a map view with a basemap: the one its leading note is about (a
    /// velocity view's dimming statement), so the note never sits on a view it does not describe. nil: the first map
    /// view.
    public var creditViewport: Int?

    public init(viewports: [Viewport] = [], theme: Theme = .dark, cursor: SceneCursor? = nil, dividers: [CGRect] = [],
                motion: SceneMotion = .idle) {
        self.viewports = viewports
        self.theme = theme
        self.cursor = cursor
        self.dividers = dividers
        self.motion = motion
    }
}

/// Colours of everything that is not data.
public struct Theme: Hashable, Sendable {
    public var background: RGBA8
    /// Radiated, nothing detected: flat neutral just off the background.
    public var undetect: RGBA8
    /// Not radiated: background with a subtle diagonal hatch.
    public var nodataHatch: RGBA8
    public var rings: RGBA8
    public var spokes: RGBA8
    public var ringLabel: RGBA8
    public var placeLabel: RGBA8
    public var placeDot: RGBA8
    public var textHalo: RGBA8
    public var titleBand: RGBA8
    public var titleText: RGBA8
    public var titleDetailText: RGBA8
    public var crosshair: RGBA8
    public var crosshairOutline: RGBA8
    /// A hover crosshair copied from another viewport (dimmer than a pinned one).
    public var hoverCrosshair: RGBA8
    public var divider: RGBA8
    public var focusRing: RGBA8
    public var placeholderBackground: RGBA8
    public var placeholderText: RGBA8
    public var messageText: RGBA8
    public var axisLines: RGBA8
    public var badgeFresh: RGBA8
    public var badgeRecent: RGBA8
    public var badgeOld: RGBA8
    public var badgeText: RGBA8
    public var localizer: RGBA8
    public var loupeBackground: RGBA8
    public var loupeGrid: RGBA8
    public var basemap: [BasemapLineKind: BasemapLineStyle]
    /// Range-folded gates (NEXRAD: an echo overlaid by a second-trip echo, value unknown): purple, as US
    /// displays draw them, distinct from every data colour and from undetect.
    public var rangeFolded = RGBA8(hex: 0x9c3fd6)
    /// Names of lakes, sea areas and rivers: the cartographic blue, lifted for the dark background, dimmer than place
    /// names so that they read as background.
    public var waterLabel = RGBA8(hex: 0x8fb8e0)

    public static let dark = Theme(
        background: RGBA8(hex: 0x15171b),
        undetect: RGBA8(hex: 0x262a30),
        nodataHatch: RGBA8(hex: 0x30343c),
        rings: RGBA8(hex: 0xffffff, alpha: 90),
        spokes: RGBA8(hex: 0xffffff, alpha: 60),
        ringLabel: RGBA8(hex: 0xd0d4dc),
        placeLabel: RGBA8(hex: 0xf2f2f2),
        placeDot: RGBA8(hex: 0xf2f2f2),
        textHalo: RGBA8(hex: 0x000000, alpha: 200),
        titleBand: RGBA8(hex: 0x0c0d10, alpha: 215),
        titleText: RGBA8(hex: 0xf4f4f4),
        titleDetailText: RGBA8(hex: 0xa8adb8),
        crosshair: RGBA8(hex: 0xffffff),
        crosshairOutline: RGBA8(hex: 0x000000, alpha: 200),
        hoverCrosshair: RGBA8(hex: 0xffe680),
        divider: RGBA8(hex: 0x050608),
        focusRing: RGBA8(hex: 0x6fa8ff, alpha: 150),
        placeholderBackground: RGBA8(hex: 0x1b1e24),
        placeholderText: RGBA8(hex: 0x9aa0ac),
        messageText: RGBA8(hex: 0xd8dce4),
        axisLines: RGBA8(hex: 0xffffff, alpha: 40),
        badgeFresh: RGBA8(hex: 0x2f7d4f),
        badgeRecent: RGBA8(hex: 0x8a6a1c),
        badgeOld: RGBA8(hex: 0x3a3e48),
        badgeText: RGBA8(hex: 0xf4f4f4),
        localizer: RGBA8(hex: 0x7fd4ff, alpha: 230),
        loupeBackground: RGBA8(hex: 0x0c0d10, alpha: 235),
        loupeGrid: RGBA8(hex: 0x000000, alpha: 255),
        basemap: [
            .coastline: BasemapLineStyle(color: RGBA8(hex: 0xc9ced8, alpha: 235), width: 1.0, casing: 0.75),
            .border: BasemapLineStyle(color: RGBA8(hex: 0xf0e6c8, alpha: 235), width: 1.3, casing: 0.75),
            .regionBorder: BasemapLineStyle(color: RGBA8(hex: 0xa0a4ae, alpha: 140), width: 0.6, casing: 0),
            .lake: BasemapLineStyle(color: RGBA8(hex: 0x8fb4d8, alpha: 190), width: 0.7, casing: 0.5),
            .river: BasemapLineStyle(color: RGBA8(hex: 0x7aa2cc, alpha: 150), width: 0.6, casing: 0),
        ])
}

/// Style of one kind of basemap line; widths in points.
public struct BasemapLineStyle: Hashable, Sendable {
    public var color: RGBA8
    public var width: Double
    /// Dark outline either side, for legibility over bright echoes.
    public var casing: Double
    public var casingColor: RGBA8

    public init(color: RGBA8, width: Double, casing: Double, casingColor: RGBA8 = RGBA8(hex: 0x000000, alpha: 150)) {
        self.color = color
        self.width = width
        self.casing = casing
        self.casingColor = casingColor
    }
}

/// An isotherm across a vertical section: heights (m MSL) at distances (m) along the section line, drawn as a line
/// with its label at the right end.
public struct SectionIsotherm: Hashable, Sendable {
    /// (distance along the section from its start, m; height, m MSL), in distance order.
    public var points: [SIMD2<Double>]
    public var color: RGBA8
    public var label: String

    public init(points: [SIMD2<Double>], color: RGBA8, label: String) {
        self.points = points
        self.color = color
        self.label = label
    }
}
