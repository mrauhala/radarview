import Foundation
import RadarModel

/// What is at a gate, as the renderer classifies it.
public enum GateState: Int32, Sendable, Hashable {
    /// Not part of the sweep (inside the first bin, beyond the last bin, or the beam never gets there).
    case outside = 0
    case value = 1
    case undetect = 2
    case nodata = 3
    /// An azimuth gap with no ray (treated as nodata on screen).
    case noRay = 4
    /// Range folded (NEXRAD): radiated and echo returned, but overlaid by a second-trip echo; value unknown.
    case rangeFolded = 5
}

/// One quantity at a gate.
public struct GateValue: Sendable, Hashable {
    public var quantity: Quantity
    public var sourceName: String
    public var code: UInt16
    /// Physical value, nil for undetect / nodata.
    public var value: Double?
    public var state: GateState
}

/// Everything the probe shows about the gate under a geographic point. All heights above mean sea level.
public struct GateSample: Sendable {
    public var point: GeoPoint
    public var sweepIndex: Int
    public var state: GateState
    public var ray: Int?
    public var bin: Int?
    /// Measured azimuth of the point from the radar (degrees clockwise from north).
    public var azimuth: Double
    public var groundRange: Double
    public var slantRange: Double?
    public var beamCentreHeight: Double?
    public var beamBottomHeight: Double?
    public var beamTopHeight: Double?
    /// Elevation (degrees) the heights were computed with: the sweep's, or on a terrain-following sweep the
    /// measured elevation of the ray over the point.
    public var beamElevation: Double?
    /// The sweep is terrain-following (`Sweep.isTerrainFollowing`): its elevation varies with azimuth.
    public var terrainFollowing = false
    /// Centre azimuth of the ray that covers the point.
    public var rayAzimuth: Double?
    public var values: [GateValue]
}

/// CPU reference of the PPI fragment shader: the same mapping from a geographic point to ray and bin.
/// The shader works in fp32 with a radar-relative frame; this uses double precision throughout.
public enum PolarSampler {
    /// Ground distance (m) and azimuth (degrees) from the radar to `point`.
    public static func polar(of point: GeoPoint, from site: RadarSite) -> (groundRange: Double, azimuth: Double) {
        let r = Sphere.distanceAndBearing(from: GeoPoint(latitude: site.latitude, longitude: site.longitude), to: point)
        return (r.distance, r.bearing)
    }

    /// Ray and bin for a ground range and azimuth on `sweep`, and the state of the lookup.
    public static func locate(groundRange s: Double, azimuth: Double, sweep: Sweep, lut: AzimuthLUT,
                              geometry: BeamGeometry = .standard)
        -> (state: GateState, ray: Int?, bin: Int?, binPosition: Double?, slantRange: Double?) {
        guard let r = geometry.slantRange(groundDistance: s, elevation: sweep.elevation), r >= 0 else {
            return (.outside, nil, nil, nil, nil)
        }
        let binPosition = (r - sweep.rangeStart) / sweep.rangeStep
        guard binPosition >= 0, binPosition < Double(sweep.binCount) else {
            return (.outside, nil, nil, binPosition, r)
        }
        let bin = Int(binPosition)
        guard let ray = lut.ray(atAzimuth: azimuth), ray < sweep.rayCount else {
            return (.noRay, nil, bin, binPosition, r)
        }
        return (.value, ray, bin, binPosition, r)
    }

    /// Classifies a stored code (`encoding` tells range-folded codes apart, where the moment has that state).
    public static func state(of code: UInt16, encoding: MomentEncoding? = nil) -> GateState {
        switch code {
        case MomentEncoding.undetectCode: .undetect
        case MomentEncoding.nodataCode: .nodata
        default: encoding?.isRangeFolded(code) == true ? .rangeFolded : .value
        }
    }

    /// Full probe: every quantity of the sweep at the gate under `point`, ordered by `quantityOrder`.
    public static func sample(volume: RadarVolume, sweepIndex: Int, lut: AzimuthLUT, at point: GeoPoint,
                              primary: Quantity? = nil, beamWidth: Double? = nil,
                              geometry: BeamGeometry = .standard) -> GateSample? {
        guard volume.sweeps.indices.contains(sweepIndex) else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        let polar = polar(of: point, from: volume.site)
        let located = locate(groundRange: polar.groundRange, azimuth: polar.azimuth, sweep: sweep, lut: lut,
                             geometry: geometry)
        var sample = GateSample(point: point, sweepIndex: sweepIndex, state: located.state, ray: located.ray,
                                bin: located.bin, azimuth: polar.azimuth, groundRange: polar.groundRange,
                                slantRange: located.slantRange, values: [])
        if let r = located.slantRange {
            let antenna = volume.site.height
            // A terrain-following sweep's declared elevation is a placeholder: heights from the ray's own elevation.
            let rayAtPoint = located.ray ?? lut.ray(atAzimuth: polar.azimuth)
            sample.terrainFollowing = sweep.isTerrainFollowing
            let elevation = rayAtPoint.map { sample.terrainFollowing ? sweep.rayElevation($0) : sweep.elevation } ?? sweep.elevation
            sample.beamElevation = elevation
            sample.beamCentreHeight = antenna + geometry.heightAboveAntenna(range: r, elevation: elevation)
            let halfWidth = (beamWidth ?? volume.beamWidthV ?? volume.beamWidthH ?? 1.0) / 2
            sample.beamBottomHeight = antenna + geometry.heightAboveAntenna(range: r, elevation: elevation - halfWidth)
            sample.beamTopHeight = antenna + geometry.heightAboveAntenna(range: r, elevation: elevation + halfWidth)
        }
        if let ray = located.ray, lut.rays.indices.contains(ray) {
            sample.rayAzimuth = Double(lut.rays[ray].x)
        }
        guard let ray = located.ray, let bin = located.bin else { return sample }
        for quantity in orderedQuantities(Array(sweep.moments.keys), primary: primary) {
            guard let moment = sweep.moments[quantity],
                  ray < moment.plane.rays, bin < moment.plane.bins else { continue }
            let code = moment.plane[ray, bin]
            sample.values.append(GateValue(quantity: quantity, sourceName: moment.sourceName, code: code,
                                           value: moment.encoding.value(code), state: state(of: code, encoding: moment.encoding)))
        }
        if let primary, let v = sample.values.first(where: { $0.quantity == primary }) {
            sample.state = v.state
        }
        return sample
    }

    /// Conventional display order: reflectivity first, then velocity, width, dual-pol, quality, others.
    public static func orderedQuantities(_ quantities: [Quantity], primary: Quantity? = nil) -> [Quantity] {
        let preferred = ["DBZH", "DBZHC", "TH", "DBZV", "TV", "VRADH", "VRADDH", "VRADV", "WRADH", "WRADV",
                         "ZDR", "ZDRC", "RHOHV", "KDP", "PHIDP", "HCLASS", "SNR", "SNRH", "SNRV", "SQIH", "SQIV", "LDR"]
        func rank(_ q: Quantity) -> Int { preferred.firstIndex(of: q.name) ?? preferred.count }
        return quantities.sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }
}
