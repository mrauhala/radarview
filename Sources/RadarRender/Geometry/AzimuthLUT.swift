import Foundation

/// Maps an azimuth to the ray that covers it, built from each ray's measured start/stop azimuth.
///
/// The lookup is indexed by a *pseudo-angle* `p` ∈ [0, 4) instead of the azimuth itself: per quadrant
/// `p = q + sin β / (sin β + cos β)`, a monotonic function of the azimuth that the shader gets from the
/// radar-relative (east, north) offset with one division, no `atan2`. The circle is divided into
/// `cellCount` equal cells of `p` (0.06°–0.13° of azimuth). Each cell stores the ray in force at the cell's
/// start, the pseudo-angle of the (first) ray boundary inside the cell, and the ray after it, so the
/// lookup is one fetch and one comparison and ray edges are exact (not quantised to the cell size).
///
/// Ray extents: where one ray's stop and the next ray's start nearly coincide the boundary is placed midway
/// between them. "Nearly" is up to half a ray width or three quarters of the typical ray spacing, whichever is
/// larger: staggered-PRF scans (FMI) measure rays 0.7–0.95° wide on a 1° grid with ~0.3° antenna travel
/// between them, which is not missing data. A larger gap is a real gap (sector scan, missing rays): no ray
/// covers it and it renders as nodata.
public struct AzimuthLUT: Sendable, Hashable {
    public static let cellCount = 3600
    public static let cellsPerUnit: Float = 900
    /// Stored for "no ray here".
    public static let noRay: Float = -1
    /// Split value meaning "no boundary inside this cell".
    static let noSplit: Float = 1000

    /// Per cell: (ray before split, ray after split, split pseudo-angle, 0).
    public private(set) var cells: [SIMD4<Float>]
    /// Per ray: (centre azimuth in degrees, next ray clockwise or −1 across a gap, previous ray or −1, half-width).
    public private(set) var rays: [SIMD4<Float>]

    /// Median distance between consecutive sorted ray centres (degrees), ignoring the wrap.
    static func typicalSpacing(_ sortedCentres: [Double]) -> Double {
        guard sortedCentres.count > 1 else { return 0 }
        var steps = zip(sortedCentres.dropFirst(), sortedCentres).map { $0 - $1 }
        steps.sort()
        return steps[steps.count / 2]
    }

    // MARK: Pseudo-angle

    /// Pseudo-angle of an (east, north) direction. Mirrors the shader.
    @inlinable public static func pseudoAngle(east x: Double, north y: Double) -> Double {
        let ax = abs(x), ay = abs(y)
        guard ax + ay > 0 else { return 0 }
        if x >= 0 { return y >= 0 ? x / (x + y) : 1 + ay / (x + ay) }
        return y < 0 ? 2 + ax / (ax + ay) : 3 + y / (ax + y)
    }

    /// Pseudo-angle of an azimuth in degrees (clockwise from north).
    public static func pseudoAngle(azimuth: Double) -> Double {
        let a = wrap360(azimuth) * .pi / 180
        let p = pseudoAngle(east: sin(a), north: cos(a))
        return p >= 4 ? 0 : p
    }

    /// Azimuth (degrees) of a pseudo-angle.
    public static func azimuth(pseudoAngle p: Double) -> Double {
        let q = floor(max(0, min(3.999_999_999, p)))
        let f = p - q                       // = s / (s + c) with s = sin β, c = cos β
        let beta = atan2(f, 1 - f)          // tan β = f / (1 − f)
        return q * 90 + beta * 180 / .pi
    }

    // MARK: Construction

    public init(azimuthStart: [Float], azimuthStop: [Float]) {
        let count = min(azimuthStart.count, azimuthStop.count)
        guard count > 0 else {
            cells = Array(repeating: SIMD4(Self.noRay, Self.noRay, Self.noSplit, 0), count: Self.cellCount)
            rays = []
            return
        }
        let nominalWidth = 360 / Double(count)

        struct Ray { var index: Int; var centre: Double; var width: Double }
        var list: [Ray] = (0..<count).map { k in
            let start = Double(azimuthStart[k]), stop = Double(azimuthStop[k])
            var width = AzimuthLUT.wrap360(stop - start)
            // Missing or implausible extents fall back to the nominal ray width.
            if !(width > 1e-6) || width > 20 * nominalWidth || !width.isFinite { width = nominalWidth }
            let centre = start.isFinite ? AzimuthLUT.wrap360(start + width / 2) : nominalWidth * (Double(k) + 0.5)
            return Ray(index: k, centre: centre, width: width)
        }
        list.sort { ($0.centre, $0.index) < ($1.centre, $1.index) }

        // Interval ends per sorted ray, in unwrapped degrees.
        let n = list.count
        let spacing = Self.typicalSpacing(list.map(\.centre))
        var lo = [Double](repeating: 0, count: n)
        var hi = [Double](repeating: 0, count: n)
        var adjacentNext = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let a = list[i], b = list[(i + 1) % n]
            let aStop = a.centre + a.width / 2
            var bStart = b.centre - b.width / 2
            if i == n - 1 { bStart += 360 }
            let gap = bStart - aStop
            let tolerance = max(0.5 * min(a.width, b.width), 0.75 * spacing)
            if n > 1, gap <= tolerance {
                // Contiguous: boundary midway between stop and next start, kept between the centres.
                let bCentre = b.centre + (i == n - 1 ? 360 : 0)
                let boundary = min(max((aStop + bStart) / 2, a.centre), bCentre)
                hi[i] = boundary
                lo[(i + 1) % n] = boundary
                adjacentNext[i] = true
            } else {
                hi[i] = aStop
                lo[(i + 1) % n] = bStart
            }
        }

        // Boundary events around the circle, in pseudo-angle: at `at`, ray `ray` (or none) takes over.
        struct Event { var at: Double; var ray: Float }
        var events: [Event] = []
        events.reserveCapacity(2 * n)
        for i in 0..<n {
            events.append(Event(at: Self.pseudoAngle(azimuth: lo[i]), ray: Float(list[i].index)))
            if !adjacentNext[i] {
                events.append(Event(at: Self.pseudoAngle(azimuth: hi[i]), ray: Self.noRay))
            }
        }
        events.sort { $0.at < $1.at }

        // Ray in force at p = 0: the last event of the circle.
        var current = events.last?.ray ?? Self.noRay
        var cells = [SIMD4<Float>](repeating: .zero, count: Self.cellCount)
        var e = 0
        let cellWidth = 1 / Double(Self.cellsPerUnit)
        for c in 0..<Self.cellCount {
            let cellStart = Double(c) * cellWidth, cellEnd = cellStart + cellWidth
            while e < events.count, events[e].at <= cellStart {
                current = events[e].ray
                e += 1
            }
            let before = current
            var split = Self.noSplit
            // Apply every event inside the cell; the first one defines the split.
            while e < events.count, events[e].at < cellEnd {
                if split == Self.noSplit { split = Float(events[e].at) }
                current = events[e].ray
                e += 1
            }
            cells[c] = SIMD4(before, split == Self.noSplit ? before : current, split, 0)
        }
        self.cells = cells

        var rays = [SIMD4<Float>](repeating: SIMD4(0, -1, -1, 0), count: count)
        for i in 0..<n {
            let ray = list[i]
            let next = n > 1 && adjacentNext[i] ? Float(list[(i + 1) % n].index) : -1
            let prev = n > 1 && adjacentNext[(i + n - 1) % n] ? Float(list[(i + n - 1) % n].index) : -1
            rays[ray.index] = SIMD4(Float(ray.centre), next, prev, Float(ray.width / 2))
        }
        self.rays = rays
    }

    // MARK: Lookup

    /// The ray covering pseudo-angle `p`, or nil in a gap. Mirrors the shader exactly.
    public func ray(atPseudoAngle p: Float) -> Int? {
        let cell = cells[min(Self.cellCount - 1, max(0, Int(p * Self.cellsPerUnit)))]
        let ray = p < cell.z ? cell.x : cell.y
        return ray < 0 ? nil : Int(ray)
    }

    /// The ray covering `azimuth` (degrees), or nil in a gap.
    public func ray(atAzimuth azimuth: Double) -> Int? {
        ray(atPseudoAngle: Float(Self.pseudoAngle(azimuth: azimuth)))
    }

    /// Every azimuth (degrees, sorted) where the covering ray changes: splits inside cells and changes
    /// exactly at cell edges. Used by tests to stay away from edges.
    public var boundaries: [Double] {
        var result: [Double] = []
        for c in 0..<Self.cellCount {
            let previous = cells[(c + Self.cellCount - 1) % Self.cellCount]
            if previous.y != cells[c].x { result.append(Self.azimuth(pseudoAngle: Double(c) / Double(Self.cellsPerUnit))) }
            if cells[c].z != Self.noSplit { result.append(Self.azimuth(pseudoAngle: Double(cells[c].z))) }
        }
        return result.sorted()
    }

    static func wrap360(_ a: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }
}
