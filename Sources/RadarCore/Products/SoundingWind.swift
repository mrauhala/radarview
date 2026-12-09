import Foundation

/// Wind diagnostics on a profile's wind column (heights above ground): layer-mean wind, bulk shear, Bunkers
/// supercell motion and storm-relative helicity.
///
/// The wind between two levels is linear in height (u and v separately), which for pressure-level data is the
/// same as linear in ln p (see `AtmosphericProfile`). Layer integrals are exact for that piecewise-linear
/// hodograph: the levels inside the layer plus its interpolated ends. A layer that starts below the lowest wind
/// starts at the lowest wind instead, and the result says so through its true base height; one that ends above the
/// highest wind is not computed.
public enum SoundingWind {
    /// A layer result on heights above ground.
    public struct Layer: Sendable, Hashable, Codable {
        /// m AGL actually used (may be above the requested base when the lowest wind is higher).
        public var bottom: Double
        /// m AGL.
        public var top: Double
    }

    /// The vector difference wind(top) − wind(base) over a layer.
    public struct BulkShear: Sendable, Hashable, Codable, CustomStringConvertible {
        public var vector: WindVector
        public var layer: Layer
        public var speed: Double { vector.speed }

        public var description: String {
            String(format: "%.1f m/s over %.0f–%.0f m AGL", speed, layer.bottom, layer.top)
        }
    }

    /// Bunkers right- and left-moving supercell motion.
    public struct StormMotion: Sendable, Hashable, Codable {
        public enum Method: String, Sendable, Hashable, Codable {
            /// Bunkers et al. (2000): 0–6 km non-pressure-weighted mean wind; shear from the 0–0.5 km mean to the
            /// 5.5–6 km mean; 7.5 m/s deviation.
            case bunkers2000 = "Bunkers et al. (2000), 0–6 km"
            /// Bunkers et al. (2014) effective layer: mean wind from the effective inflow base to 65 % of the
            /// most-unstable equilibrium-level height; shear over the same layer (as SHARPpy implements it);
            /// 7.5 m/s deviation.
            case effectiveLayer = "Bunkers et al. (2014), effective layer"
        }

        public var right: WindVector
        public var left: WindVector
        public var meanWind: WindVector
        /// The shear vector the deviation is perpendicular to.
        public var shear: WindVector
        /// Layer of the mean wind, m AGL.
        public var layer: Layer
        public var method: Method
    }

    /// Bunkers' empirical deviation from the mean wind, m/s.
    public static let bunkersDeviation = 7.5

    /// Wind at `h` m AGL (linear in height), or nil outside the column.
    public static func wind(at h: Double, in column: [(heightAGL: Double, wind: WindVector)]) -> WindVector? {
        guard let first = column.first, let last = column.last, h >= first.heightAGL - 1e-9, h <= last.heightAGL + 1e-9
        else { return nil }
        if column.count == 1 { return first.wind }
        var lo = 0, hi = column.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if column[mid].heightAGL <= h { lo = mid } else { hi = mid }
        }
        let a = column[lo], b = column[hi]
        let f = b.heightAGL > a.heightAGL ? min(1, max(0, (h - a.heightAGL) / (b.heightAGL - a.heightAGL))) : 0
        return WindVector(u: a.wind.u + f * (b.wind.u - a.wind.u), v: a.wind.v + f * (b.wind.v - a.wind.v))
    }

    /// The breakpoints of the hodograph between `bottom` and `top` m AGL (both ends interpolated), or nil when the
    /// column does not reach `top`. `bottom` is raised to the lowest wind when below it.
    static func segment(_ column: [(heightAGL: Double, wind: WindVector)], from bottom: Double, to top: Double)
        -> [(heightAGL: Double, wind: WindVector)]? {
        guard let first = column.first, top > bottom else { return nil }
        let b = max(bottom, first.heightAGL)
        guard top > b, let wb = wind(at: b, in: column), let wt = wind(at: top, in: column) else { return nil }
        var points = [(heightAGL: b, wind: wb)]
        points += column.filter { $0.heightAGL > b + 1e-9 && $0.heightAGL < top - 1e-9 }
        points.append((top, wt))
        return points
    }

    /// Thickness-weighted (non-pressure-weighted) mean wind over `bottom`…`top` m AGL: ∫ V dz / Δz, exact for the
    /// piecewise-linear hodograph.
    public static func meanWind(_ column: [(heightAGL: Double, wind: WindVector)], from bottom: Double, to top: Double)
        -> (wind: WindVector, layer: Layer)? {
        guard let points = segment(column, from: bottom, to: top), let b = points.first?.heightAGL else { return nil }
        var su = 0.0, sv = 0.0
        for k in 0..<(points.count - 1) {
            let a = points[k], c = points[k + 1]
            let dz = c.heightAGL - a.heightAGL
            su += dz * (a.wind.u + c.wind.u) / 2
            sv += dz * (a.wind.v + c.wind.v) / 2
        }
        let depth = top - b
        return (WindVector(u: su / depth, v: sv / depth), Layer(bottom: b, top: top))
    }

    /// Bulk shear: wind(top) − wind(bottom), with the bottom raised to the lowest wind when below it.
    public static func bulkShear(_ column: [(heightAGL: Double, wind: WindVector)], from bottom: Double = 0, to top: Double)
        -> BulkShear? {
        guard let points = segment(column, from: bottom, to: top), let base = points.first, let end = points.last else { return nil }
        return BulkShear(vector: WindVector(u: end.wind.u - base.wind.u, v: end.wind.v - base.wind.v),
                         layer: Layer(bottom: base.heightAGL, top: end.heightAGL))
    }

    /// Bunkers et al. (2000, Wea. Forecasting 15, 61–79) internal-dynamics motion: V_mean(0–6 km) ± D (ŝ × k̂),
    /// ŝ the unit shear from the 0–0.5 km mean wind to the 5.5–6 km mean wind, D = 7.5 m/s; the right mover lies to
    /// the right of the shear vector.
    public static func bunkers(_ column: [(heightAGL: Double, wind: WindVector)]) -> StormMotion? {
        guard let mean = meanWind(column, from: 0, to: 6000), let low = meanWind(column, from: 0, to: 500),
              let high = meanWind(column, from: 5500, to: 6000) else { return nil }
        let shear = WindVector(u: high.wind.u - low.wind.u, v: high.wind.v - low.wind.v)
        return motion(mean: mean.wind, shear: shear, layer: mean.layer, method: .bunkers2000)
    }

    /// Bunkers et al. (2014, J. Operational Meteor. 2, 115–129) effective-layer motion: mean wind from the effective
    /// inflow base to 65 % of the way to the most-unstable EL (both m AGL), shear over the same layer, D = 7.5 m/s.
    /// Nil when the layer is shallower than 1 km or outside the column.
    public static func bunkersEffective(_ column: [(heightAGL: Double, wind: WindVector)], inflowBase: Double,
                                        equilibriumLevel: Double) -> StormMotion? {
        let top = inflowBase + 0.65 * (equilibriumLevel - inflowBase)
        guard top - inflowBase >= 1000, let mean = meanWind(column, from: inflowBase, to: top),
              let shear = bulkShear(column, from: inflowBase, to: top) else { return nil }
        return motion(mean: mean.wind, shear: shear.vector, layer: mean.layer, method: .effectiveLayer)
    }

    static func motion(mean: WindVector, shear: WindVector, layer: Layer, method: StormMotion.Method) -> StormMotion? {
        let s = shear.speed
        guard s > 1e-6 else { return nil }
        let du = bunkersDeviation * shear.v / s, dv = -bunkersDeviation * shear.u / s
        return StormMotion(right: WindVector(u: mean.u + du, v: mean.v + dv), left: WindVector(u: mean.u - du, v: mean.v - dv),
                           meanWind: mean, shear: shear, layer: layer, method: method)
    }

    /// Storm-relative helicity (m²/s²) over `bottom`…`top` m AGL for storm motion `c`:
    /// −∫ k̂ · (V − c) × ∂V/∂z dz = Σ (u₂ − c_u)(v₁ − c_v) − (u₁ − c_u)(v₂ − c_v) over the hodograph segments.
    /// Positive for a clockwise-turning hodograph relative to a right mover.
    public static func helicity(_ column: [(heightAGL: Double, wind: WindVector)], motion c: WindVector,
                                from bottom: Double = 0, to top: Double) -> (value: Double, layer: Layer)? {
        guard let points = segment(column, from: bottom, to: top), let b = points.first?.heightAGL else { return nil }
        var total = 0.0
        for k in 0..<(points.count - 1) {
            let a = points[k].wind, n = points[k + 1].wind
            total += (n.u - c.u) * (a.v - c.v) - (a.u - c.u) * (n.v - c.v)
        }
        return (total, Layer(bottom: b, top: top))
    }
}
