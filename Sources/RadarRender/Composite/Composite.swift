import Foundation
import RadarModel
import simd

// Multi-radar composites. A composite is drawn natively: each pixel (plan views, sections) or voxel (3D
// bricks) samples every radar's own volume through its sweep table — exactly as that radar's single view
// would — and combines the samples. See Shaders/CompositeSampling.h for the rules and CompositeReference for
// the CPU mirror (probe readouts with provenance, tests).

/// How several radars' samples at one point combine.
public enum CompositeMethod: Int32, Sendable, Hashable, CaseIterable, Codable {
    /// The largest value (undetect only when no radar has a value).
    case max = 0
    /// The measuring radar nearest the point (ground distance).
    case nearest = 1
    /// The measuring radar whose lowest sweep is lowest above the point's column (m MSL).
    case lowestBeam = 2
    /// Weighted mean, w = weight / (1 + (s/L)²) · exp(−(Δh/H)²); reflectivity in linear Z.
    case mean = 3

    public var title: String {
        switch self {
        case .max: "max"
        case .nearest: "nearest radar"
        case .lowestBeam: "lowest beam"
        case .mean: "linear-Z mean across radars"
        }
    }

    /// The method as the title strip and probe give it for `quantity`: a mean says what it averages —
    /// reflectivity of point products in linear Z, column products (echo top, VIL) and other quantities as values.
    public func title(for quantity: Quantity, pointProduct: Bool = true) -> String {
        guard self == .mean else { return title }
        return pointProduct && CompositeSampler.averagesLinearZ(quantity) ? "linear-Z mean across radars" : "mean across radars"
    }

    /// Short form for the title strip.
    public var shortTitle: String {
        switch self {
        case .max: "max"
        case .nearest: "nearest"
        case .lowestBeam: "lowest beam"
        case .mean: "mean"
        }
    }

    /// The method actually used for `quantity`: radial velocity (and other radar-relative or categorical fields)
    /// is never averaged or maximised across radars — max and mean become nearest radar.
    public func resolved(for quantity: Quantity) -> CompositeMethod {
        guard self == .max || self == .mean else { return self }
        switch QuantityFamily(quantity) {
        case .velocity, .differentialPhase, .hydroClass, .foldNumber, .signalQuality, .signalToNoise: return .nearest
        default: return self
        }
    }

    /// The next method (cycling key).
    public var next: CompositeMethod { CompositeMethod(rawValue: (rawValue + 1) % 4) ?? .max }
}

/// What a composite view shows.
public enum CompositeDiagnostic: Hashable, Sendable, Codable {
    /// The combined value.
    case value
    /// Which radar decided each point (mean: the heaviest), coloured per radar.
    case source
    /// Beam-centre altitude (km MSL) of the lowest sweep reaching the column, the lowest over all radars.
    case beamHeight
    /// How many radars measure the point (value or undetect).
    case coverage
    /// A − B (session radar indices) where both measure; undetect counts at the weighting's undetect value.
    case difference(Int, Int)

    var code: Int32 {
        switch self {
        case .value: 0
        case .source: 1
        case .beamHeight: 2
        case .coverage: 3
        case .difference: 4
        }
    }

    public var title: String {
        switch self {
        case .value: "value"
        case .source: "source radar"
        case .beamHeight: "lowest beam height"
        case .coverage: "radars measuring"
        case .difference: "difference"
        }
    }
}

/// Weights of the weighted mean.
public struct CompositeWeighting: Hashable, Sendable, Codable {
    /// Range scale L (m): a radar's weight halves at L from it.
    public var rangeScale: Double
    /// Height scale H (m): the weight falls as exp(−(Δh/H)²) with the contributing beam centre's distance from
    /// the product's height (CAPPI: the altitude; lowest sweep: the ground; sections and 3D: the point).
    public var heightScale: Double
    /// Value of undetect in linear-Z means and in differences (dBZ).
    public var undetectValue: Double

    public init(rangeScale: Double = 100_000, heightScale: Double = 1_000, undetectValue: Double = -30) {
        self.rangeScale = rangeScale
        self.heightScale = heightScale
        self.undetectValue = undetectValue
    }
}

/// One radar of a composite.
public struct CompositeMember: Sendable {
    public var volume: GPUVolume
    public var quantity: Quantity
    /// Relative weight of the weighted mean (> 0).
    public var weight: Double
    /// Index of the radar in the session (stable colours of the source diagnostic, difference pairs).
    public var index: Int
    /// The radar's id, for labels.
    public var label: String
    /// This volume's time minus the composite's nominal time (s).
    public var timeOffset: TimeInterval

    public init(volume: GPUVolume, quantity: Quantity, weight: Double = 1, index: Int, label: String, timeOffset: TimeInterval = 0) {
        self.volume = volume
        self.quantity = quantity
        self.weight = weight
        self.index = index
        self.label = label
        self.timeOffset = timeOffset
    }
}

/// A viewport's composite: the radars, how they combine, what is shown. With a composite, a viewport's content
/// is drawn from all members: a PPI as the lowest-sweep composite, CAPPI / MAX / echo top / VIL of the
/// composite, a vertical section through it, a 3D brick of it.
public struct CompositeLayer: Sendable {
    public var members: [CompositeMember]
    public var method: CompositeMethod
    public var diagnostic: CompositeDiagnostic
    public var weighting: CompositeWeighting
    /// Colours of what is shown: the quantity's scale, or the diagnostic's (`CompositeScales`).
    public var scale: ColorScale
    /// Centre of the session frame (sections, 3D bricks: azimuthal-equidistant around it).
    public var centre: GeoPoint
    /// Low-confidence dimming of every member (`PPIDim`): the deciding radar's gate (max, nearest, lowest), or any
    /// averaged gate (mean). Diagnostics are not dimmed.
    public var dim: PPIDim?

    public init(members: [CompositeMember], method: CompositeMethod = .max, diagnostic: CompositeDiagnostic = .value,
                weighting: CompositeWeighting = CompositeWeighting(), scale: ColorScale, centre: GeoPoint, dim: PPIDim? = nil) {
        self.members = members
        self.method = method
        self.diagnostic = diagnostic
        self.weighting = weighting
        self.scale = scale
        self.centre = centre
        self.dim = dim
    }

    /// Radars a composite can hold.
    public static let maxMembers = 16

    /// The quantity (the first member's).
    public var quantity: Quantity? { members.first?.quantity }

    /// The method used for this composite's quantity.
    public var resolvedMethod: CompositeMethod { quantity.map { method.resolved(for: $0) } ?? method }

    /// The centre of a set of sites: the mean of their unit vectors.
    public static func centre(of sites: [GeoPoint]) -> GeoPoint {
        guard !sites.isEmpty else { return GeoPoint(latitude: 0, longitude: 0) }
        let sum = sites.reduce(SIMD3<Double>.zero) { $0 + Sphere.unitVector($1) }
        return Sphere.geoPoint(sum)
    }
}

/// Colour scales of the composite diagnostics.
public enum CompositeScales {
    /// Distinct colours per session radar index (cycled beyond ten).
    static let radarColours: [RGBA8] = [
        RGBA8(hex: 0x4e9fe5), RGBA8(hex: 0xf0a43a), RGBA8(hex: 0x5fc46b), RGBA8(hex: 0xe5577a), RGBA8(hex: 0xb07fe0),
        RGBA8(hex: 0x3fc9c0), RGBA8(hex: 0xe8d94a), RGBA8(hex: 0xa5784e), RGBA8(hex: 0xf08fd0), RGBA8(hex: 0x9aa7b5),
        // Beyond ten radars (a national mosaic): darker and paler variants, still distinct from their neighbours.
        RGBA8(hex: 0x1f5fa8), RGBA8(hex: 0xb5651d), RGBA8(hex: 0x2e8b3d), RGBA8(hex: 0x9e2a4f), RGBA8(hex: 0x6a4bb0),
        RGBA8(hex: 0xd6f08a),
    ]

    public static func radarColour(_ index: Int) -> RGBA8 { radarColours[((index % radarColours.count) + radarColours.count) % radarColours.count] }

    /// Which radar: one category per session radar, labelled with its id.
    public static func source(labels: [String]) -> ColorScale {
        let n = max(2, labels.count)
        let categories = (0..<n).map { i in
            ColorCategory(value: i, label: i < labels.count ? labels[i] : "\(i)", color: radarColour(i))
        }
        return ColorScale(name: "Source radar", lutKey: "composite.source.\(n)", lut: categories.map(\.color),
                          interpolation: .stepped, range: -0.5...(Double(n) - 0.5), below: RGBA8(hex: 0x3a3f47),
                          above: RGBA8(hex: 0xffffff), units: "", isCategorical: true, allowsSmoothing: false,
                          categories: categories, ticks: [])
    }

    /// Lowest beam-centre altitude (km MSL).
    public static let beamHeight = ColorScale(
        name: "Crameri batlow, lowest beam altitude", lutKey: "composite.beamHeight.batlow",
        lut: PublishedColorMaps.batlow.resampled(ColorScale.continuousLUTCount), interpolation: .continuous, range: 0...6,
        below: RGBA8(hex: 0x011959), above: RGBA8(hex: 0xffffff), units: "km", allowsSmoothing: false,
        ticks: [0, 1, 2, 3, 4, 5, 6])

    /// Radars measuring a point, 0…n.
    public static func coverage(radars: Int) -> ColorScale {
        let n = max(2, radars)
        let colours: [RGBA8] = [RGBA8(hex: 0x4a4f58), RGBA8(hex: 0x2f6db5), RGBA8(hex: 0x3fae73), RGBA8(hex: 0xe0c341),
                                RGBA8(hex: 0xe8813a), RGBA8(hex: 0xd9473f), RGBA8(hex: 0xb34fc0), RGBA8(hex: 0xe58fd6),
                                RGBA8(hex: 0xf3c4ea), RGBA8(hex: 0xf2f2f2)]
        let categories = (0...n).map { i in
            ColorCategory(value: i, label: "\(i)", color: colours[min(i, colours.count - 1)])
        }
        return ColorScale(name: "Radars measuring", lutKey: "composite.coverage.\(n)", lut: categories.map(\.color),
                          interpolation: .stepped, range: -0.5...(Double(n) + 0.5), below: colours[0],
                          above: RGBA8(hex: 0xffffff), units: "", isCategorical: true, allowsSmoothing: false,
                          categories: categories, ticks: [])
    }

    /// A − B (dB), diverging.
    public static let difference = ColorScale(
        name: "Crameri vik, difference A − B", lutKey: "composite.difference.vik",
        lut: PublishedColorMaps.vik.resampled(ColorScale.continuousLUTCount), interpolation: .continuous, range: -20...20,
        below: RGBA8(hex: 0x001261), above: RGBA8(hex: 0x590008), units: "dB", allowsSmoothing: false,
        ticks: [-20, -10, 0, 10, 20])

    /// The scale a composite shows for a diagnostic (`value` → the quantity's own `valueScale`).
    public static func scale(for diagnostic: CompositeDiagnostic, valueScale: ColorScale, labels: [String]) -> ColorScale {
        switch diagnostic {
        case .value: valueScale
        case .source: source(labels: labels)
        case .beamHeight: beamHeight
        case .coverage: coverage(radars: labels.count)
        case .difference: difference
        }
    }
}

extension CompositeLayer {
    /// The members' joint coverage as a 3D region in the session frame (azimuthal-equidistant around `centre`):
    /// the square holding every radar's reach, 0–16 km.
    public func coverage(reach: (CompositeMember) -> Double) -> VolumeRegion {
        var low = SIMD2<Double>(repeating: .infinity), high = SIMD2<Double>(repeating: -.infinity)
        for m in members {
            let site = m.volume.volume.site
            let p = Volume3DGeometry.local(GeoPoint(latitude: site.latitude, longitude: site.longitude), site: centre)
            let r = reach(m)
            low = simd_min(low, p - r)
            high = simd_max(high, p + r)
        }
        guard low.x.isFinite else { return .coverage(reach: 250_000) }
        let mid = (low + high) / 2
        return VolumeRegion(centre: mid, halfSize: max(high.x - low.x, high.y - low.y) / 2, bottom: 0, top: 16_000)
    }

    /// Ground reach (m) of a member's volume for its quantity: the farthest beam-centre ground distance.
    public static func reach(of member: CompositeMember) -> Double {
        let geometry = BeamGeometry.standard
        let sweeps = member.volume.volume.sweeps.filter { $0.moments[member.quantity] != nil }
        return (sweeps.isEmpty ? member.volume.volume.sweeps : sweeps)
            .map { geometry.groundDistance(range: $0.maxRange, elevation: $0.elevation) }.max() ?? 250_000
    }

    /// Where each member's radar is in the session frame (m) with its antenna altitude and id.
    public var radarPositions: [(position: SIMD2<Double>, antenna: Double, label: String)] {
        members.map { m in
            let site = m.volume.volume.site
            return (Volume3DGeometry.local(GeoPoint(latitude: site.latitude, longitude: site.longitude), site: centre), site.height,
                    m.label)
        }
    }
}
