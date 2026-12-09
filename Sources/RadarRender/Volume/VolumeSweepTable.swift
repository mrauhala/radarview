import Foundation
import RadarModel

/// How a point between, inside or outside the sweeps' beams is sampled.
public enum VolumeSamplingMode: Int32, Sendable, Hashable, CaseIterable {
    /// Honest: the value of the nearest sweep only where the point lies inside that sweep's half-power beam
    /// (|θ − e| ≤ beamwidth/2); between beams the state is `.gap`.
    case beam = 0
    /// The nearest sweep in elevation, limited to the lowest beam's bottom edge and the highest beam's top edge.
    case nearest = 1
    /// Linear in elevation angle between the bracketing sweeps, on physical values with sentinel-aware
    /// weights; never for velocity-like, cyclic or categorical quantities (they fall back to nearest).
    /// No extrapolation beyond the outermost beams' edges.
    case interpolated = 2
}

/// What a volume sample found. Raw values match the shaders' `VolumeStateCode`.
public enum VolumeSampleState: Int32, Sendable, Hashable, CaseIterable {
    /// No sweep of the selection reaches this slant range.
    case outside = 0
    case value = 1
    case undetect = 2
    case nodata = 3
    /// Azimuth gap: no ray covers the point's direction.
    case noRay = 4
    /// Between two beams (`beam` mode).
    case gap = 5
    /// Below the lowest beam's bottom edge.
    case belowBeams = 6
    /// Above the highest beam's top edge: cone of silence near the radar, overshooting far away.
    case aboveBeams = 7
    /// The moment's range-folded code (NEXRAD): an echo overlaid by a second-trip echo, value unknown.
    case rangeFolded = 8

    /// Outside the vertical coverage of the sweeps (but possibly inside the radar's reach).
    public var isOutsideCoverage: Bool { self == .outside || self == .belowBeams || self == .aboveBeams }
}

/// Combining several samples (thick slabs, layers, projections).
public enum VolumeOperator: Int32, Sendable, Hashable, CaseIterable {
    case max = 1
    /// Mean of the physical values of the samples that have one (dB values are averaged as they are).
    case mean = 2
    /// Minimum (e.g. column-minimum RHOHV).
    case min = 3
}

/// Which sweeps of a volume take part.
///
/// FMI scans a long-range low-PRF set (500 m gates) and a Doppler set (250 m gates) and repeats 0.7° in
/// both. `coarseGates` / `fineGates` pick one set by gate spacing; with a single gate spacing in the volume
/// both mean `all`.
public enum SweepSelection: Hashable, Sendable {
    /// Every sweep carrying the quantity; repeated elevations are resolved per point (see `VolumeSweepTable`).
    case all
    /// The sweeps with the coarsest gate spacing ("low-PRF set" for FMI).
    case coarseGates
    /// The sweeps with finer gates than the coarsest ("Doppler set" for FMI).
    case fineGates
    /// Explicit file-order sweep indices.
    case sweeps(Set<Int>)
}

/// Interpolation rules for a quantity.
public struct VolumeSamplingRules: Sendable, Hashable {
    /// Values may be interpolated between sweeps (false for velocity, PHIDP and categorical fields).
    public var interpolable: Bool
    /// Undetect counts as this physical value when interpolating (reflectivity-like fields); nil: undetect is
    /// a sentinel like nodata.
    public var undetectFloor: Double?

    public init(interpolable: Bool, undetectFloor: Double?) {
        self.interpolable = interpolable
        self.undetectFloor = undetectFloor
    }

    /// Defaults: reflectivity interpolates with undetect = −32 dBZ; velocity, PHIDP (cyclic) and
    /// hydrometeor classes never interpolate; everything else interpolates with undetect as a sentinel.
    public static func defaults(for quantity: Quantity) -> VolumeSamplingRules {
        switch QuantityFamily(quantity) {
        case .velocity, .hydroClass, .differentialPhase, .foldNumber:
            VolumeSamplingRules(interpolable: false, undetectFloor: nil)
        case .reflectivity:
            VolumeSamplingRules(interpolable: true, undetectFloor: -32)
        default:
            VolumeSamplingRules(interpolable: true, undetectFloor: nil)
        }
    }
}

/// The sweeps of one (volume, quantity, selection), organised for sampling. Shared by the GPU sampler and the
/// CPU reference so both apply identical rules.
///
/// **Order.** Sweeps are sorted by elevation. Sweeps whose elevations differ by at most
/// `elevationTolerance` form an *elevation group* (FMI's two 0.7° scans, ORD's two 0.3° scans); inside a group
/// the finest gates come first (then the longer range, then file order).
///
/// **Duplicate-elevation rule.** For a point at slant range r, each group is represented by its first sweep
/// that covers r (range start ≤ r < max range), i.e. the finest-gated sweep that reaches the point. So FMI's
/// 0.7° comes from the 250 m Doppler scan out to 187 km and from the 500 m low-PRF scan beyond. This is
/// precomputed as *range bands*: between consecutive range limits of the sweeps, the covering sweeps (one
/// per group) are fixed.
///
/// Sweeps at |elevation| ≥ 80° (vertically pointing "birdbath" scans) and terrain-following sweeps
/// (`Sweep.isTerrainFollowing`: the elevation varies with azimuth, so one cone does not describe them) are
/// excluded, as in RadarCore's `ElevationGroups`. At most `capacity` sweeps are used (the lowest).
public struct VolumeSweepTable: Sendable {
    public struct Entry: Sendable, Hashable {
        /// Index into `RadarVolume.sweeps` (file order).
        public var sweepIndex: Int
        /// Degrees.
        public var elevation: Double
        public var rangeStart: Double
        public var rangeStep: Double
        public var binCount: Int
        public var rayCount: Int
        public var gain: Double
        public var offset: Double
        /// Elevation group, ascending; and the group's first entry and size in `entries`.
        public var group: Int
        public var groupFirst: Int
        public var groupSize: Int

        public var maxRange: Double { rangeStart + Double(binCount) * rangeStep }
        public func covers(slantRange r: Double) -> Bool { r >= rangeStart && r < maxRange }
    }

    /// Slant ranges [from, to) covered by a fixed set of sweeps.
    public struct Band: Sendable, Hashable {
        public var from: Double
        public var to: Double
        /// Entry indices, one per elevation group, ascending in elevation.
        public var entries: [Int]
    }

    public static let elevationTolerance = 0.05

    /// The members of one elevation group in preference order, the rule of the products' `ElevationGroups`
    /// (so a CAPPI and the column products take a point from the same sweep): finest gates first, then the
    /// longer range; in a group holding a NEXRAD supplemental cut (`attributes["supplemental"]`: SAILS/MRLE
    /// repeats of a base tilt, newer looks with the same geometry) the newest wins ties (start time, else the
    /// later file position); otherwise file order.
    static func preferenceOrder(_ members: [Int], sweeps: [Sweep]) -> [Int] {
        let newestFirst = members.contains { sweeps[$0].attributes["supplemental"] != nil }
        return members.sorted { a, b in
            let sa = sweeps[a], sb = sweeps[b]
            if sa.rangeStep != sb.rangeStep { return sa.rangeStep < sb.rangeStep }
            if sa.maxRange != sb.maxRange { return sa.maxRange > sb.maxRange }
            if newestFirst {
                if let ta = sa.startTime, let tb = sb.startTime, ta != tb { return ta > tb }
                return a > b
            }
            return a < b
        }
    }
    public static let maxElevation = 80.0
    public static let capacity = VolumeTableLayout.maxSweeps
    /// Upper limit of the last band (no sweep reaches it).
    static let farRange = 1.0e12

    public let quantity: Quantity
    public let entries: [Entry]
    public let bands: [Band]
    public let groupCount: Int
    /// Full half-power beam width (degrees).
    public let beamWidth: Double
    /// Antenna height above mean sea level (m).
    public let antennaHeight: Double
    public let rules: VolumeSamplingRules
    public let geometry: BeamGeometry
    /// Sweeps carrying the quantity that are not used (selection, elevation ≥ 80°, terrain-following, capacity,
    /// not uploaded).
    public let excludedSweeps: [Int]
    /// Ground distance (m) beyond which no point can be sampled.
    public let maxGroundReach: Double
    /// Narrowest ray width of any entry (radians), for adaptive slab sampling.
    public let narrowestRay: Double
    /// The moment's range-folded code (NEXRAD Level II), nil where it has no such state. One per table: every
    /// moment of a quantity in one volume shares its encoding's sentinels.
    public let rangeFoldedCode: UInt16?

    /// - Parameters:
    ///   - available: sweeps that may be used (e.g. those with an uploaded plane); nil = all.
    ///   - beamWidth: full beam width (degrees); nil = the volume's vertical (else horizontal) width, else 1°.
    public init(volume: RadarVolume, quantity: Quantity, selection: SweepSelection = .all, beamWidth: Double? = nil,
                rules: VolumeSamplingRules? = nil, geometry: BeamGeometry = .standard, available: Set<Int>? = nil) {
        self.quantity = quantity
        self.geometry = geometry
        self.rules = rules ?? .defaults(for: quantity)
        self.beamWidth = beamWidth ?? volume.beamWidthV ?? volume.beamWidthH ?? 1.0
        antennaHeight = volume.site.height

        let carrying = volume.sweeps.indices.filter { volume.sweeps[$0].moments[quantity] != nil }
        var candidates = carrying.filter { index in
            let sweep = volume.sweeps[index]
            return abs(sweep.elevation) < Self.maxElevation && !sweep.isTerrainFollowing && sweep.rangeStep > 0
                && sweep.binCount > 0 && sweep.rayCount > 0 && (available?.contains(index) ?? true)
        }
        candidates = Self.select(candidates, selection: selection, sweeps: volume.sweeps)
        candidates.sort { (volume.sweeps[$0].elevation, $0) < (volume.sweeps[$1].elevation, $1) }
        if candidates.count > Self.capacity { candidates = Array(candidates.prefix(Self.capacity)) }
        excludedSweeps = carrying.filter { !candidates.contains($0) }

        // Elevation groups (chained within the tolerance), finest gates first inside a group.
        var groups: [[Int]] = []
        for index in candidates {
            if let last = groups.last?.last,
               volume.sweeps[index].elevation - volume.sweeps[last].elevation <= Self.elevationTolerance {
                groups[groups.count - 1].append(index)
            } else {
                groups.append([index])
            }
        }
        var entries: [Entry] = []
        for (g, members) in groups.enumerated() {
            let ordered = Self.preferenceOrder(members, sweeps: volume.sweeps)
            let first = entries.count
            for index in ordered {
                let sweep = volume.sweeps[index]
                let encoding = sweep.moments[quantity]?.encoding ?? MomentEncoding(gain: 1, offset: 0)
                entries.append(Entry(sweepIndex: index, elevation: sweep.elevation, rangeStart: sweep.rangeStart,
                                     rangeStep: sweep.rangeStep, binCount: sweep.binCount, rayCount: sweep.rayCount,
                                     gain: encoding.gain, offset: encoding.offset, group: g, groupFirst: first,
                                     groupSize: ordered.count))
            }
        }
        self.entries = entries
        groupCount = groups.count

        // Range bands.
        var limits = Set<Double>([0])
        for e in entries {
            limits.insert(max(0, e.rangeStart))
            limits.insert(e.maxRange)
        }
        let sortedLimits = limits.sorted()
        var bands: [Band] = []
        for (i, from) in sortedLimits.enumerated() {
            let to = i + 1 < sortedLimits.count ? sortedLimits[i + 1] : Self.farRange
            var members: [Int] = []
            var k = 0
            while k < entries.count {
                let size = entries[k].groupSize
                if let chosen = (k..<(k + size)).first(where: { entries[$0].rangeStart <= from && entries[$0].maxRange >= to }) {
                    members.append(chosen)
                }
                k += size
            }
            bands.append(Band(from: from, to: to, entries: members))
        }
        self.bands = bands

        rangeFoldedCode = entries.lazy.compactMap { volume.sweeps[$0.sweepIndex].moments[quantity]?.encoding.rangeFoldedCode }.first
        maxGroundReach = (entries.map(\.maxRange).max() ?? 0) * 1.01
        narrowestRay = entries.map { 2 * Double.pi / Double($0.rayCount) }.min() ?? 2 * .pi / 360
    }

    static func select(_ indices: [Int], selection: SweepSelection, sweeps: [Sweep]) -> [Int] {
        func sameStep(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 1e-6 * max(abs(a), abs(b)) }
        let coarsest = indices.map { sweeps[$0].rangeStep }.max() ?? 0
        let hasFiner = indices.contains { !sameStep(sweeps[$0].rangeStep, coarsest) }
        switch selection {
        case .all:
            return indices
        case .coarseGates:
            return hasFiner ? indices.filter { sameStep(sweeps[$0].rangeStep, coarsest) } : indices
        case .fineGates:
            return hasFiner ? indices.filter { !sameStep(sweeps[$0].rangeStep, coarsest) } : indices
        case .sweeps(let chosen):
            return indices.filter { chosen.contains($0) }
        }
    }

    /// Index of the band containing slant range r (the last band starting at or before r).
    public func bandIndex(slantRange r: Double) -> Int {
        var lo = 0, hi = bands.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if bands[mid].from <= r { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Half beam width in radians.
    public var halfBeamWidth: Double { beamWidth / 2 * .pi / 180 }

    /// Entries of the elevation groups in ascending order: (first entry, size).
    public var groups: [(first: Int, size: Int)] {
        var result: [(Int, Int)] = []
        var k = 0
        while k < entries.count {
            result.append((k, entries[k].groupSize))
            k += entries[k].groupSize
        }
        return result
    }
}
