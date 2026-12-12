import Foundation
import RadarModel
import simd

/// What a viewport shows. `.ppi` is drawn by the built-in PPI path; the volume views (sections, CAPPI,
/// MAX, echo top, VIL, 3D) are drawn by a `ViewportContentEncoder` registered on the `Renderer` for their
/// kind, or by a labelled placeholder when none is registered. A hail map and a rotation track are product grids
/// (`Viewport.productGrids`) the app computes on the CPU; the renderer draws them over the map's background.
public enum ViewportContent: Hashable, Sendable {
    case ppi
    case verticalSection(VerticalSectionParameters)
    case cappi(CAPPIParameters)
    case max(MAXParameters)
    case echoTop(EchoTopParameters)
    case vil(VILParameters)
    case volume3D(Volume3DParameters)
    case hail(HailParameters)
    /// The largest LLSD azimuthal shear in a layer, accumulated over the loaded volumes of the shown radar up to the
    /// shown time (`RotationTrack` in RadarCore): a product grid, as a hail map.
    case rotationTrack(RotationTrackParameters)
    /// A chart of the shown volume's wind profile (`Viewport.chart`, drawn by the app): no map, no sweep.
    case hodograph

    public var kind: ViewportContentKind {
        switch self {
        case .ppi: .ppi
        case .verticalSection: .verticalSection
        case .cappi: .cappi
        case .max: .max
        case .echoTop: .echoTop
        case .vil: .vil
        case .volume3D: .volume3D
        case .hail: .hail
        case .rotationTrack: .rotationTrack
        case .hodograph: .hodograph
        }
    }

    /// Plan views are drawn on a map (camera, basemap, rings) and share the linked camera.
    public var isPlanView: Bool { kind.isPlanView }

    /// The sweep set a volume view samples (`.all` for a PPI).
    public var sweepSelection: SweepSelection {
        get {
            switch self {
            case .ppi, .volume3D, .hail, .rotationTrack, .hodograph: .all
            case .verticalSection(let p): p.selection
            case .cappi(let p): p.selection
            case .max(let p): p.selection
            case .echoTop(let p): p.selection
            case .vil(let p): p.selection
            }
        }
        set {
            switch self {
            case .ppi, .volume3D, .hail, .rotationTrack, .hodograph: break
            case .verticalSection(var p): p.selection = newValue; self = .verticalSection(p)
            case .cappi(var p): p.selection = newValue; self = .cappi(p)
            case .max(var p): p.selection = newValue; self = .max(p)
            case .echoTop(var p): p.selection = newValue; self = .echoTop(p)
            case .vil(var p): p.selection = newValue; self = .vil(p)
            }
        }
    }

    /// How a section or CAPPI samples between sweeps (nil for products without a choice).
    public var samplingMode: VolumeSamplingMode? {
        get {
            switch self {
            case .verticalSection(let p): p.mode
            case .cappi(let p): p.mode
            case .max(let p): p.sidePanels ? p.panelMode : nil
            default: nil
            }
        }
        set {
            guard let newValue else { return }
            switch self {
            case .verticalSection(var p): p.mode = newValue; self = .verticalSection(p)
            case .cappi(var p): p.mode = newValue; self = .cappi(p)
            case .max(var p): p.panelMode = newValue; self = .max(p)
            default: break
            }
        }
    }
}

public enum ViewportContentKind: String, Hashable, Sendable, CaseIterable {
    case ppi, verticalSection, cappi, max, echoTop, vil, volume3D, hail, rotationTrack, hodograph

    public var isPlanView: Bool {
        switch self {
        case .ppi, .cappi, .max, .echoTop, .vil, .hail, .rotationTrack: true
        case .verticalSection, .volume3D, .hodograph: false
        }
    }

    /// Content cut from the whole volume (drawn from `Viewport.volumeLayers`). A hail map and a rotation track are
    /// computed from whole volumes too, but on the CPU and drawn as product grids: no sweep set, no volume layer. A
    /// hodograph is a chart (`Viewport.chart`).
    public var isVolumeView: Bool { self != .ppi && self != .hail && self != .rotationTrack && self != .hodograph }

    /// Column products computed from reflectivity whatever the viewport's quantity.
    public var needsReflectivity: Bool { self == .echoTop || self == .vil || self == .hail }

    public var title: String {
        switch self {
        case .ppi: "PPI"
        case .verticalSection: "Vertical section"
        case .cappi: "CAPPI"
        case .max: "MAX"
        case .echoTop: "Echo top"
        case .vil: "VIL"
        case .volume3D: "3D"
        case .hail: "Hail map (POH, MESH)"
        case .rotationTrack: "Rotation track"
        case .hodograph: "Hodograph"
        }
    }
}

extension VolumeSamplingMode {
    public var title: String {
        switch self {
        case .beam: "beam"
        case .nearest: "nearest"
        case .interpolated: "interpolated"
        }
    }

    /// beam → interpolated → nearest → beam.
    public var next: VolumeSamplingMode {
        switch self {
        case .beam: .interpolated
        case .interpolated: .nearest
        case .nearest: .beam
        }
    }
}

extension VolumeOperator {
    public var title: String {
        switch self {
        case .max: "max"
        case .mean: "mean"
        case .min: "min"
        }
    }

    /// The operator as captions give it for `quantity`: the single-radar mean averages the values of the gates with
    /// echo (undetect left out) as they are — dB values in dB, not linear Z.
    public func title(for quantity: Quantity?) -> String {
        guard self == .mean else { return title }
        return quantity.map(VolumeOperator.isDecibel) ?? true ? "dB mean of echo gates" : "mean of echo gates"
    }

    /// Quantities measured in dB (their mean is a dB mean).
    public static func isDecibel(_ quantity: Quantity) -> Bool {
        switch QuantityFamily(quantity) {
        case .reflectivity, .differentialReflectivity, .signalToNoise, .linearDepolarisation, .clutterCorrection: true
        default: false
        }
    }
}

extension SweepSelection {
    /// "all sweeps", "low-PRF", "Doppler".
    public var title: String {
        switch self {
        case .all: "all sweeps"
        case .coarseGates: "low-PRF"
        case .fineGates: "Doppler"
        case .sweeps(let set): "\(set.count) sweeps"
        }
    }

    /// all → low-PRF (coarse gates) → Doppler (fine gates) → all.
    public var next: SweepSelection {
        switch self {
        case .all: .coarseGates
        case .coarseGates: .fineGates
        case .fineGates, .sweeps: .all
        }
    }
}

// MARK: Vertical section

/// A vertical cross-section along the great circle from `start` to `end`. The geometry (path distances,
/// projection of points onto the path) is `VolumeSection`'s; on screen the section is a `SectionView`
/// (`Viewport.sectionView(uiScale:)`), the one mapping both the renderer and the cursor use.
public struct VerticalSectionParameters: Hashable, Sendable {
    public var start: GeoPoint
    public var end: GeoPoint
    /// Height axis, metres above mean sea level.
    public var bottom: Double
    public var top: Double
    /// Fit `top` to the highest echo along the line (the app recomputes it when data or line change).
    public var autoHeight: Bool
    /// Half-width of a thick slab (metres either side of the line); 0 = a thin section.
    public var slabHalfWidth: Double
    public var slabOperator: VolumeOperator
    public var mode: VolumeSamplingMode
    public var beamCentreLines: Bool
    public var selection: SweepSelection

    public init(start: GeoPoint, end: GeoPoint, bottom: Double = 0, top: Double = 12_000, autoHeight: Bool = false,
                slabHalfWidth: Double = 0, slabOperator: VolumeOperator = .max, mode: VolumeSamplingMode = .beam,
                beamCentreLines: Bool = true, selection: SweepSelection = .all) {
        self.start = start
        self.end = end
        self.bottom = bottom
        self.top = top
        self.autoHeight = autoHeight
        self.slabHalfWidth = slabHalfWidth
        self.slabOperator = slabOperator
        self.mode = mode
        self.beamCentreLines = beamCentreLines
        self.selection = selection
    }

    /// The ground path; nil when the endpoints coincide.
    public var section: VolumeSection? { VolumeSection(path: [start, end]) }

    /// Great-circle length of the section line, metres.
    public var length: Double { section?.length ?? 0 }

    /// Initial bearing of the line (degrees) and its midpoint.
    public var bearing: Double { Sphere.distanceAndBearing(from: start, to: end).bearing }
    public var midpoint: GeoPoint { section?.point(atDistance: length / 2) ?? start }

    /// The point `distance` metres along the line from `start`.
    public func point(atDistance distance: Double) -> GeoPoint {
        section?.point(atDistance: distance) ?? start
    }

    /// Path distance of the nearest point on the line, and the signed offset (m, left of travel positive).
    public func locate(_ point: GeoPoint) -> (distance: Double, across: Double) {
        section?.locate(point) ?? (Sphere.distanceAndBearing(from: start, to: point).distance, 0)
    }

    /// The thick-slab settings for the renderer (nil when thin).
    public var slab: SectionSlab? {
        slabHalfWidth > 0 ? SectionSlab(halfWidth: slabHalfWidth, operator: slabOperator) : nil
    }

    /// The same line moved sideways by `distance` metres (positive to the right of travel).
    public func offset(by distance: Double) -> VerticalSectionParameters {
        guard let section else { return self }
        var copy = self
        copy.start = section.point(atDistance: 0, across: -distance)
        copy.end = section.point(atDistance: section.length, across: -distance)
        return copy
    }

    /// The line moved rigidly (a rotation of the sphere) so that `from` lands on `to`.
    public func translated(from: GeoPoint, to: GeoPoint) -> VerticalSectionParameters {
        let a = Sphere.unitVector(from), b = Sphere.unitVector(to)
        let axis = simd_cross(a, b)
        let sine = simd_length(axis)
        guard sine > 1e-15 else { return self }
        let angle = atan2(sine, simd_dot(a, b))
        var copy = self
        copy.start = Sphere.geoPoint(Self.rotate(Sphere.unitVector(start), about: axis / sine, by: angle))
        copy.end = Sphere.geoPoint(Self.rotate(Sphere.unitVector(end), about: axis / sine, by: angle))
        return copy
    }

    /// The line turned clockwise (seen from above) by `degrees` about its midpoint.
    public func rotated(by degrees: Double) -> VerticalSectionParameters {
        let axis = Sphere.unitVector(midpoint)
        let angle = -degrees * .pi / 180
        var copy = self
        copy.start = Sphere.geoPoint(Self.rotate(Sphere.unitVector(start), about: axis, by: angle))
        copy.end = Sphere.geoPoint(Self.rotate(Sphere.unitVector(end), about: axis, by: angle))
        return copy
    }

    /// The same settings along another line.
    public func with(start: GeoPoint, end: GeoPoint) -> VerticalSectionParameters {
        var copy = self
        copy.start = start
        copy.end = end
        return copy
    }

    private static func rotate(_ v: SIMD3<Double>, about k: SIMD3<Double>, by angle: Double) -> SIMD3<Double> {
        v * cos(angle) + simd_cross(k, v) * sin(angle) + k * simd_dot(k, v) * (1 - cos(angle))
    }

    /// A line of `length` metres centred on `centre` along `bearing` (degrees).
    public static func through(_ centre: GeoPoint, bearing: Double, length: Double) -> VerticalSectionParameters {
        VerticalSectionParameters(start: Sphere.destination(from: centre, bearing: bearing + 180, distance: length / 2),
                                  end: Sphere.destination(from: centre, bearing: bearing, distance: length / 2))
    }

    /// A west–east section of `length` metres centred on `centre`.
    public static func eastWest(through centre: GeoPoint, length: Double) -> VerticalSectionParameters {
        through(centre, bearing: 90, length: length)
    }

    /// A south–north section of `length` metres centred on `centre`.
    public static func southNorth(through centre: GeoPoint, length: Double) -> VerticalSectionParameters {
        through(centre, bearing: 0, length: length)
    }

    /// Pseudo-RHI: from the radar (or `startRange` out) along the radial at `azimuth` to `range` metres.
    public static func radial(site: RadarSite, azimuth: Double, range: Double, startRange: Double = 0) -> VerticalSectionParameters {
        let radar = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let start = startRange > 0 ? Sphere.destination(from: radar, bearing: azimuth, distance: startRange) : radar
        return VerticalSectionParameters(start: start, end: Sphere.destination(from: radar, bearing: azimuth, distance: range))
    }
}

// MARK: Plan products

/// Constant-altitude PPI.
public struct CAPPIParameters: Hashable, Sendable {
    /// Metres above mean sea level.
    public var height: Double
    /// Fill from the lowest / highest sweep where the beam does not reach the height (hatched when drawn).
    public var pseudo: Bool
    public var mode: VolumeSamplingMode
    public var selection: SweepSelection

    public init(height: Double = 2_000, pseudo: Bool = true, mode: VolumeSamplingMode = .interpolated,
                selection: SweepSelection = .all) {
        self.height = height
        self.pseudo = pseudo
        self.mode = mode
        self.selection = selection
    }

    /// The next CAPPI level up (`direction` > 0) or down: 100 m steps below 2 km, 250 m above, 0.2–20 km.
    public static func step(_ height: Double, direction: Int) -> Double {
        guard direction != 0 else { return height }
        let up = direction > 0
        let step = up ? (height < 2_000 - 1 ? 100.0 : 250.0) : (height <= 2_000 + 1 ? 100.0 : 250.0)
        let next = ((height + (up ? step : -step)) / step).rounded() * step
        return min(20_000, max(200, next))
    }
}

/// Column operator between two heights (generalised MAX), with north–south and east–west side panels.
public struct MAXParameters: Hashable, Sendable {
    public var bottom: Double
    public var top: Double
    public var `operator`: VolumeOperator
    public var sidePanels: Bool
    /// Sampling of the side panels.
    public var panelMode: VolumeSamplingMode
    public var selection: SweepSelection

    public init(bottom: Double = 0, top: Double = 12_000, operator op: VolumeOperator = .max, sidePanels: Bool = true,
                panelMode: VolumeSamplingMode = .beam, selection: SweepSelection = .all) {
        self.bottom = bottom
        self.top = top
        self.operator = op
        self.sidePanels = sidePanels
        self.panelMode = panelMode
        self.selection = selection
    }

    /// Layer presets of the View menu, metres.
    public static let layerPresets: [ClosedRange<Double>] = [0...12_000, 0...3_000, 3_000...8_000, 8_000...20_000]
}

/// Echo top: highest beam top with reflectivity ≥ `threshold`.
public struct EchoTopParameters: Hashable, Sendable {
    /// dBZ.
    public var threshold: Double
    public var output: EchoTopOutput
    public var selection: SweepSelection

    public init(threshold: Double = 18, output: EchoTopOutput = .height, selection: SweepSelection = .all) {
        self.threshold = threshold
        self.output = output
        self.selection = selection
    }
}

/// Vertically integrated liquid.
public struct VILParameters: Hashable, Sendable {
    /// Reflectivity cap, dBZ (hail contamination).
    public var cap: Double
    public var selection: SweepSelection

    public init(cap: Double = 56, selection: SweepSelection = .all) {
        self.cap = cap
        self.selection = selection
    }
}

/// A hail product of the column products, mapped on a 1 km ground grid.
public enum HailProduct: String, Hashable, Sendable, CaseIterable {
    /// Probability of hail, % (Waldvogel et al. 1979; Holleman 2001): needs a freezing level.
    case poh
    /// Maximum expected hail size, mm (Witt et al. 1998): needs the 0 and −20 °C heights.
    case mesh

    public var title: String {
        switch self {
        case .poh: "POH"
        case .mesh: "MESH"
        }
    }

    /// POH → MESH → nil (back to what the view showed).
    public var next: HailProduct? { self == .poh ? .mesh : nil }
}

/// A hail map: POH or MESH per 1 km column, dimmed where the beams leave the value open (its reliability < 0.5).
public struct HailParameters: Hashable, Sendable {
    public var product: HailProduct

    public init(product: HailProduct = .poh) {
        self.product = product
    }
}

/// A height layer of the rotation tracks, metres above the radar antenna (MRMS's two layers).
public enum RotationTrackLayer: String, Hashable, Sendable, CaseIterable {
    /// 0–2 km.
    case low
    /// 3–6 km.
    case mid

    /// Bottom and top, m above the antenna.
    public var bounds: (bottom: Double, top: Double) { self == .low ? (0, 2000) : (3000, 6000) }

    /// "0–2 km".
    public var title: String { self == .low ? "0–2 km" : "3–6 km" }

    /// low → mid → nil (back to what the view showed).
    public var next: RotationTrackLayer? { self == .low ? .mid : nil }
}

/// The sense of rotation a track shows: cyclonic (the largest, positive ASHR) or anticyclonic (the most negative).
public enum RotationSense: String, Hashable, Sendable, CaseIterable {
    case cyclonic
    case anticyclonic
}

/// A rotation track: the layer and the sense shown.
public struct RotationTrackParameters: Hashable, Sendable {
    public var layer: RotationTrackLayer
    public var sense: RotationSense

    public init(layer: RotationTrackLayer = .low, sense: RotationSense = .cyclonic) {
        self.layer = layer
        self.sense = sense
    }
}

/// The whole volume of one quantity, for content that cuts across sweeps (sections, CAPPI, MAX, 3D).
public struct VolumeLayer {
    public var volume: GPUVolume
    public var quantity: Quantity
    /// The colour scale drawn (for echo top and VIL the product's scale, not the quantity's).
    public var scale: ColorScale
    public var smoothing: Bool
    /// Volumes the 3D view should prepare next (the following time steps while a loop plays).
    public var upcoming: [GPUVolume]
    /// Low-confidence dimming, as the PPI's (`PPIDim`): where the view combines gates, the minimum confidence of
    /// the contributing gates decides.
    public var dim: PPIDim?

    public init(volume: GPUVolume, quantity: Quantity, scale: ColorScale, smoothing: Bool = false, upcoming: [GPUVolume] = [],
                dim: PPIDim? = nil) {
        self.volume = volume
        self.quantity = quantity
        self.scale = scale
        self.smoothing = smoothing
        self.upcoming = upcoming
        self.dim = dim
    }
}
