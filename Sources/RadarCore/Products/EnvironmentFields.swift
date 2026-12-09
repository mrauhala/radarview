import Foundation

// Environmental fields over a radar's area (phase 1b): the height of one isotherm on a small lat/lon grid, from a
// model box (`AtmosphericBox.isothermHeights`), for sloping isotherms in sections and the freezing level at a cell.

/// Height (m MSL) of one isotherm over an area, on the model's latitude/longitude grid (`[latitude][longitude]`).
/// NaN where the column has no such crossing (colder at the ground, or never that cold).
public struct IsothermSurface: Sendable, Hashable, Codable {
    /// °C.
    public var temperature: Double
    /// Ascending.
    public var latitudes: [Double]
    /// Ascending (a surface is taken as not crossing the antimeridian).
    public var longitudes: [Double]
    public var heights: [Float]

    public init(temperature: Double, latitudes: [Double], longitudes: [Double], heights: [Float]) {
        self.temperature = temperature
        self.latitudes = latitudes
        self.longitudes = longitudes
        self.heights = heights
    }

    /// The isotherm of `box` (`AtmosphericBox.isothermHeights`), its axes made ascending; nil when the box has no
    /// grid or no crossing at all.
    public init?(box: AtmosphericBox, temperature: Double) {
        guard box.isConsistent, box.rows >= 2, box.columns >= 2 else { return nil }
        var heights = box.isothermHeights(temperature)
        var latitudes = box.latitudes, longitudes = box.longitudes
        let rows = box.rows, columns = box.columns
        if latitudes.first ?? 0 > latitudes.last ?? 0 {
            latitudes.reverse()
            var flipped = heights
            for r in 0..<rows { for c in 0..<columns { flipped[r * columns + c] = heights[(rows - 1 - r) * columns + c] } }
            heights = flipped
        }
        if longitudes.first ?? 0 > longitudes.last ?? 0 {
            longitudes.reverse()
            var flipped = heights
            for r in 0..<rows { for c in 0..<columns { flipped[r * columns + c] = heights[r * columns + (columns - 1 - c)] } }
            heights = flipped
        }
        guard heights.contains(where: { $0.isFinite }) else { return nil }
        self.init(temperature: temperature, latitudes: latitudes, longitudes: longitudes, heights: heights)
    }

    public var rows: Int { latitudes.count }
    public var columns: Int { longitudes.count }

    /// Bilinear height at `point` (m MSL) from the finite corners (weights renormalised over them); nil outside the
    /// grid or where no corner has a crossing.
    public func height(at point: LatLon) -> Double? {
        guard rows >= 2, columns >= 2, heights.count == rows * columns,
              let (r, fy) = Self.locate(latitudes, point.latitude), let (c, fx) = Self.locate(longitudes, point.longitude) else { return nil }
        var sum = 0.0, weight = 0.0
        for (dr, dc, w) in [(0, 0, (1 - fy) * (1 - fx)), (0, 1, (1 - fy) * fx), (1, 0, fy * (1 - fx)), (1, 1, fy * fx)] where w > 0 {
            let h = heights[(r + dr) * columns + c + dc]
            guard h.isFinite else { continue }
            sum += Double(h) * w
            weight += w
        }
        return weight > 0.25 ? sum / weight : nil
    }

    /// Lowest and highest finite height inside the grid (the slope across the area), m MSL.
    public var range: ClosedRange<Double>? {
        let finite = heights.filter(\.isFinite)
        guard let lo = finite.min(), let hi = finite.max() else { return nil }
        return Double(lo)...Double(hi)
    }

    /// Where the surface is lowest and highest (grid points), m MSL.
    /// Only grid points within `radius` metres of `centre` when given (the radar's reach).
    public func extremes(around centre: LatLon? = nil, radius: Double = .infinity)
        -> (low: (point: LatLon, height: Double), high: (point: LatLon, height: Double))? {
        var lo: (Int, Float)?, hi: (Int, Float)?
        for (i, h) in heights.enumerated() where h.isFinite {
            if let centre {
                let p = LatLon(latitude: latitudes[i / columns], longitude: longitudes[i % columns])
                guard centre.distanceAndAzimuth(to: p).distance <= radius else { continue }
            }
            if lo == nil || h < lo!.1 { lo = (i, h) }
            if hi == nil || h > hi!.1 { hi = (i, h) }
        }
        guard let lo, let hi else { return nil }
        func point(_ i: Int) -> LatLon { LatLon(latitude: latitudes[i / columns], longitude: longitudes[i % columns]) }
        return ((point(lo.0), Double(lo.1)), (point(hi.0), Double(hi.1)))
    }

    /// This surface and `other` (same grid) mixed linearly: `fraction` 0 is this one, 1 the other (time
    /// interpolation between two model steps). Nil when the grids differ.
    public func mixed(with other: IsothermSurface, fraction: Double) -> IsothermSurface? {
        guard other.latitudes == latitudes, other.longitudes == longitudes, other.heights.count == heights.count else { return nil }
        let f = Float(max(0, min(1, fraction)))
        var out = self
        for i in heights.indices {
            let a = heights[i], b = other.heights[i]
            out.heights[i] = a.isFinite && b.isFinite ? a + f * (b - a) : (f < 0.5 ? a : b)
        }
        return out
    }

    /// Index of the cell holding `x` along an ascending axis, and the fraction inside it.
    private static func locate(_ axis: [Double], _ x: Double) -> (Int, Double)? {
        guard axis.count >= 2, let first = axis.first, let last = axis.last, x.isFinite, x >= first, x <= last else { return nil }
        var lo = 0, hi = axis.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if axis[mid] <= x { lo = mid } else { hi = mid }
        }
        let span = axis[lo + 1] - axis[lo]
        return (lo, span > 0 ? (x - axis[lo]) / span : 0)
    }
}

/// The isotherms the radar products use (0, −10 and −20 °C) at one time: flat from the profile at the radar, and
/// sloping over the area when the provider's grid was fetched.
public struct IsothermSet: Sendable, Hashable, Codable {
    /// The isotherms shown and offered: 0 °C (freezing level, POH), −10 °C and −20 °C (charge separation, hail
    /// growth zone; MESH-style products use them).
    public static let temperatures: [Double] = [0, -10, -20]

    /// Height at the radar per temperature (m MSL; the lowest warm-to-cold crossing), from the profile.
    public var flat: [Double: Double]
    /// Sloping surfaces per temperature, when a grid was fetched.
    public var surfaces: [Double: IsothermSurface]

    public init(flat: [Double: Double] = [:], surfaces: [Double: IsothermSurface] = [:]) {
        self.flat = flat
        self.surfaces = surfaces
    }

    /// The flat heights of `profile` (lowest warm-to-cold crossing of each temperature).
    public init(profile: AtmosphericProfile, box: AtmosphericBox? = nil) {
        var flat: [Double: Double] = [:]
        let column = profile.thermodynamicColumn
        for t in Self.temperatures {
            if let h = IsothermCrossings.find(t, in: column).lowest { flat[t] = h }
        }
        var surfaces: [Double: IsothermSurface] = [:]
        if let box {
            for t in Self.temperatures { surfaces[t] = IsothermSurface(box: box, temperature: t) }
        }
        self.init(flat: flat, surfaces: surfaces)
    }

    /// The height of `temperature` at `point`: the sloping surface there, else the flat value.
    public func height(_ temperature: Double, at point: LatLon?) -> Double? {
        if let point, let h = surfaces[temperature]?.height(at: point) { return h }
        return flat[temperature]
    }

    /// Time interpolation between two sets (fraction 0: `a`).
    public static func mix(_ a: IsothermSet, _ b: IsothermSet, fraction: Double) -> IsothermSet {
        var out = IsothermSet()
        let f = max(0, min(1, fraction))
        for t in Set(a.flat.keys).union(b.flat.keys) {
            switch (a.flat[t], b.flat[t]) {
            case let (x?, y?): out.flat[t] = x + f * (y - x)
            case let (x?, nil): if f < 0.5 { out.flat[t] = x }
            case let (nil, y?): if f >= 0.5 { out.flat[t] = y }
            default: break
            }
        }
        for t in Set(a.surfaces.keys).union(b.surfaces.keys) {
            if let x = a.surfaces[t], let y = b.surfaces[t], let m = x.mixed(with: y, fraction: f) {
                out.surfaces[t] = m
            } else {
                out.surfaces[t] = f < 0.5 ? a.surfaces[t] ?? b.surfaces[t] : b.surfaces[t] ?? a.surfaces[t]
            }
        }
        return out
    }
}
