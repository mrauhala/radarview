import Foundation

// The shared data model. This file is the contract between the reader (RadarCore),
// the data sources (RadarData) and the renderer (RadarRender). Change it only with care.

/// An ODIM quantity name in canonical form (e.g. "DBZH", "VRADH").
/// Provider aliases ("VRAD", "WRAD", ...) are resolved by `Quantity.init(odimName:)`.
public struct Quantity: Hashable, Sendable, Codable, CustomStringConvertible {
    public let name: String
    public init(_ canonicalName: String) { self.name = canonicalName }
    public var description: String { name }

    public static let dbzh = Quantity("DBZH")
    public static let th = Quantity("TH")
    public static let vradh = Quantity("VRADH")
    public static let wradh = Quantity("WRADH")
    public static let zdr = Quantity("ZDR")
    public static let rhohv = Quantity("RHOHV")
    public static let kdp = Quantity("KDP")
    public static let phidp = Quantity("PHIDP")
    public static let hclass = Quantity("HCLASS")
    public static let snr = Quantity("SNR")
    public static let sqih = Quantity("SQIH")
    public static let ldr = Quantity("LDR")
}

/// Canonical sample encoding used everywhere after loading.
///
/// Every moment is stored as `UInt16` codes:
///   - `0`      = undetect (radiated, nothing detected)
///   - `65535`  = nodata   (not radiated / outside coverage)
///   - `rangeFoldedCode`, only where a source has that state (NEXRAD Level II: code `1`) = range folded
///   - every other code in `1...65534`: physical value = `Double(code) * gain + offset`
public struct MomentEncoding: Sendable, Hashable, Codable {
    public static let undetectCode: UInt16 = 0
    public static let nodataCode: UInt16 = 65535
    /// The range-folded code NEXRAD Level II moments use (their own raw code 1, kept as is).
    public static let nexradRangeFoldedCode: UInt16 = 1

    public var gain: Double
    public var offset: Double
    /// A third sentinel, set only for sources that have the state (NEXRAD Level II); nil everywhere else.
    /// "Range folded": the gate was radiated and an echo came back, but it overlays a second-trip echo, so
    /// its value is unknown (US displays draw it purple). Never `undetectCode` or `nodataCode`; no valid
    /// sample uses it. Readers that do not know it see a value at the bottom of the scale; `value(_:)`
    /// already returns nil for it.
    public var rangeFoldedCode: UInt16?

    public init(gain: Double, offset: Double, rangeFoldedCode: UInt16? = nil) {
        self.gain = gain
        self.offset = offset
        self.rangeFoldedCode = rangeFoldedCode
    }

    /// The physical value, or nil for undetect, nodata and range folded.
    @inlinable public func value(_ code: UInt16) -> Double? {
        (code == Self.undetectCode || code == Self.nodataCode || code == rangeFoldedCode)
            ? nil : Double(code) * gain + offset
    }

    /// True when `code` is this moment's range-folded code.
    @inlinable public func isRangeFolded(_ code: UInt16) -> Bool {
        rangeFoldedCode == code && code != Self.undetectCode && code != Self.nodataCode
    }
}

/// How the samples were stored in the source file, kept for the gate inspector.
public struct SourceEncoding: Sendable, Hashable, Codable {
    public var dataType: String      // "uint8", "uint16", "int16", "float64", ...
    public var gain: Double
    public var offset: Double
    public var nodata: Double
    public var undetect: Double
    public init(dataType: String, gain: Double, offset: Double, nodata: Double, undetect: Double) {
        self.dataType = dataType; self.gain = gain; self.offset = offset
        self.nodata = nodata; self.undetect = undetect
    }
}

/// An immutable, page-aligned block of `UInt16` codes, `rays × bins`, row-major (ray index first).
/// Page alignment lets Metal wrap it without a copy (`makeBuffer(bytesNoCopy:)`).
public final class PlaneBuffer: @unchecked Sendable {
    public let rays: Int
    public let bins: Int
    /// Base address; `allocatedByteCount` bytes, of which `rays * bins * 2` are samples.
    public let baseAddress: UnsafeMutableRawPointer
    public let allocatedByteCount: Int

    /// Allocates a zero-filled buffer and lets `fill` write the samples once.
    public init(rays: Int, bins: Int, fill: (UnsafeMutableBufferPointer<UInt16>) throws -> Void) rethrows {
        precondition(rays > 0 && bins > 0)
        self.rays = rays
        self.bins = bins
        let pageSize = Int(getpagesize())
        let needed = rays * bins * MemoryLayout<UInt16>.stride
        allocatedByteCount = (needed + pageSize - 1) / pageSize * pageSize
        var pointer: UnsafeMutableRawPointer?
        let status = posix_memalign(&pointer, pageSize, allocatedByteCount)
        precondition(status == 0 && pointer != nil, "PlaneBuffer allocation failed")
        baseAddress = pointer!
        baseAddress.initializeMemory(as: UInt8.self, repeating: 0, count: allocatedByteCount)
        try fill(UnsafeMutableBufferPointer(start: baseAddress.assumingMemoryBound(to: UInt16.self),
                                            count: rays * bins))
    }

    deinit { free(baseAddress) }

    public var count: Int { rays * bins }

    public var samples: UnsafeBufferPointer<UInt16> {
        UnsafeBufferPointer(start: baseAddress.assumingMemoryBound(to: UInt16.self), count: count)
    }

    @inlinable public subscript(ray: Int, bin: Int) -> UInt16 {
        baseAddress.assumingMemoryBound(to: UInt16.self)[ray * bins + bin]
    }
}

/// One quantity of one sweep.
public struct Moment: Sendable {
    public var quantity: Quantity
    /// The quantity name exactly as written in the file (before alias resolution).
    public var sourceName: String
    public var encoding: MomentEncoding
    public var sourceEncoding: SourceEncoding
    public var plane: PlaneBuffer

    public init(quantity: Quantity, sourceName: String, encoding: MomentEncoding,
                sourceEncoding: SourceEncoding, plane: PlaneBuffer) {
        self.quantity = quantity; self.sourceName = sourceName
        self.encoding = encoding; self.sourceEncoding = sourceEncoding; self.plane = plane
    }
}

public struct RadarSite: Sendable, Hashable, Codable {
    /// ODIM node id, lowercase, e.g. "fivih", "dkbor". Empty if unknown.
    public var id: String
    public var name: String
    public var latitude: Double      // degrees
    public var longitude: Double     // degrees
    public var height: Double        // antenna height above mean sea level, metres
    public init(id: String, name: String, latitude: Double, longitude: Double, height: Double) {
        self.id = id; self.name = name; self.latitude = latitude; self.longitude = longitude; self.height = height
    }
}

/// One antenna revolution at (nominally) constant elevation.
public struct Sweep: Sendable {
    /// Index of the `datasetN` group in the source file (1-based), i.e. file order.
    public var sourceIndex: Int
    public var elevation: Double             // degrees
    public var rayCount: Int
    public var binCount: Int
    public var rangeStart: Double            // metres to the near edge of the first bin
    public var rangeStep: Double             // metres per bin
    /// Start and stop azimuth of every ray, degrees clockwise from north, `rayCount` entries each.
    /// Always present: synthesised as uniform rays when the file has no per-ray angles.
    public var azimuthStart: [Float]
    public var azimuthStop: [Float]
    /// True when the azimuths came from the file rather than being synthesised.
    public var hasMeasuredAzimuths: Bool
    /// Index of the first ray radiated (ODIM `a1gate`).
    public var firstRayIndex: Int
    public var startTime: Date?
    public var endTime: Date?
    public var nyquistVelocity: Double?      // m/s
    public var highPRF: Double?              // Hz
    public var lowPRF: Double?               // Hz
    public var pulseWidth: Double?           // microseconds
    /// Free-form sweep attributes worth showing (task name, scan_optimized, ...).
    public var attributes: [String: String]
    public var moments: [Quantity: Moment]
    /// Measured antenna elevation at the start and end of every ray, degrees, `rayCount` entries each
    /// (ODIM `how/startelA` / `how/stopelA`); nil when the file does not give them. `elevation` is the
    /// declared (nominal) angle: for a terrain-following scan such as DWD's precipitation scan it is only a
    /// placeholder, and these arrays are the real geometry (see `isTerrainFollowing`).
    public var rayElevationStart: [Float]?
    public var rayElevationStop: [Float]?

    public init(sourceIndex: Int, elevation: Double, rayCount: Int, binCount: Int,
                rangeStart: Double, rangeStep: Double,
                azimuthStart: [Float], azimuthStop: [Float], hasMeasuredAzimuths: Bool,
                firstRayIndex: Int = 0, startTime: Date? = nil, endTime: Date? = nil,
                nyquistVelocity: Double? = nil, highPRF: Double? = nil, lowPRF: Double? = nil,
                pulseWidth: Double? = nil, attributes: [String: String] = [:],
                moments: [Quantity: Moment] = [:],
                rayElevationStart: [Float]? = nil, rayElevationStop: [Float]? = nil) {
        self.sourceIndex = sourceIndex; self.elevation = elevation
        self.rayCount = rayCount; self.binCount = binCount
        self.rangeStart = rangeStart; self.rangeStep = rangeStep
        self.azimuthStart = azimuthStart; self.azimuthStop = azimuthStop
        self.hasMeasuredAzimuths = hasMeasuredAzimuths
        self.firstRayIndex = firstRayIndex; self.startTime = startTime; self.endTime = endTime
        self.nyquistVelocity = nyquistVelocity; self.highPRF = highPRF; self.lowPRF = lowPRF
        self.pulseWidth = pulseWidth; self.attributes = attributes; self.moments = moments
        self.rayElevationStart = rayElevationStart; self.rayElevationStop = rayElevationStop
    }

    /// Slant range of the far edge of the last bin, metres.
    public var maxRange: Double { rangeStart + Double(binCount) * rangeStep }

    /// Elevation at the centre of ray `ray`, degrees: the mean of its measured start and stop elevation, or
    /// the declared `elevation` when the file has no per-ray angles.
    @inlinable public func rayElevation(_ ray: Int) -> Double {
        guard let start = rayElevationStart, start.indices.contains(ray) else { return elevation }
        guard let stop = rayElevationStop, stop.indices.contains(ray) else { return Double(start[ray]) }
        return (Double(start[ray]) + Double(stop[ray])) / 2
    }

    /// Mean measured elevation over all rays, degrees; the declared `elevation` without per-ray angles.
    public var meanElevation: Double {
        guard let start = rayElevationStart, !start.isEmpty else { return elevation }
        var sum = 0.0
        for ray in start.indices { sum += rayElevation(ray) }
        return sum / Double(start.count)
    }

    /// Spread (max − min) of the measured per-ray elevations, degrees; 0 without per-ray angles.
    public var elevationSpread: Double {
        guard let start = rayElevationStart, !start.isEmpty else { return 0 }
        var lo = Double.infinity, hi = -Double.infinity
        for ray in start.indices {
            let e = rayElevation(ray)
            lo = min(lo, e); hi = max(hi, e)
        }
        return hi - lo
    }

    /// Spread above which a sweep is treated as terrain-following rather than constant-elevation. Antenna
    /// jitter in a normal PPI stays well below 0.1°; DWD's precipitation scan spans about 1.3°.
    public static let terrainFollowingSpread = 0.3

    /// True when the elevation changes with azimuth (DWD's precipitation scan): `elevation` is then a
    /// placeholder and the beam geometry must use `rayElevation(_:)` per ray.
    public var isTerrainFollowing: Bool { elevationSpread > Sweep.terrainFollowingSpread }
}

/// A polar volume (or a single scan) from one radar.
public struct RadarVolume: Sendable {
    public var site: RadarSite
    /// Nominal time of the volume (ODIM root `what/date` + `what/time`).
    public var nominalTime: Date
    /// Sweeps in file order. Not sorted by elevation; elevations may repeat.
    public var sweeps: [Sweep]
    public var wavelength: Double?           // centimetres
    public var beamWidthH: Double?           // degrees
    public var beamWidthV: Double?           // degrees
    public var conventions: String           // e.g. "ODIM_H5/V2_3"
    public var sourceDescription: String     // ODIM `what/source` string
    /// Root attributes worth showing (system, software, ...).
    public var attributes: [String: String]

    public init(site: RadarSite, nominalTime: Date, sweeps: [Sweep],
                wavelength: Double? = nil, beamWidthH: Double? = nil, beamWidthV: Double? = nil,
                conventions: String = "", sourceDescription: String = "", attributes: [String: String] = [:]) {
        self.site = site; self.nominalTime = nominalTime; self.sweeps = sweeps
        self.wavelength = wavelength; self.beamWidthH = beamWidthH; self.beamWidthV = beamWidthV
        self.conventions = conventions; self.sourceDescription = sourceDescription; self.attributes = attributes
    }

    /// All quantities present in at least one sweep.
    public var quantities: Set<Quantity> {
        sweeps.reduce(into: Set<Quantity>()) { $0.formUnion($1.moments.keys) }
    }

    /// Indices into `sweeps` of those carrying `quantity`, ordered by elevation then file order.
    public func sweepIndices(with quantity: Quantity) -> [Int] {
        sweeps.indices
            .filter { sweeps[$0].moments[quantity] != nil }
            .sorted { (sweeps[$0].elevation, $0) < (sweeps[$1].elevation, $1) }
    }
}
