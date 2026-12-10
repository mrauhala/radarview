import Foundation
import RadarModel

/// A point in the radar's frame: where it is relative to the antenna.
public struct VolumePolarPoint: Sendable, Hashable {
    /// Ground distance from the radar along the earth's surface (m).
    public var groundDistance: Double
    /// Height above the antenna (m).
    public var heightAboveAntenna: Double
    /// Slant range from the antenna (m).
    public var slantRange: Double
    /// Elevation angle of the point seen from the antenna (radians).
    public var elevation: Double
    /// Azimuth (degrees clockwise from north) and its pseudo-angle as the shaders compute it.
    public var azimuth: Double
    public var pseudoAngle: Float
}

/// The volume at one point.
public struct VolumeSample: Sendable, Hashable {
    public var state: VolumeSampleState
    /// Physical value (interpolated where applicable); nil unless `state == .value`.
    public var value: Double?
    /// File-order index of the sweep sampled: the nearest one, or the lower one when interpolating.
    public var sweepIndex: Int?
    /// The upper sweep when two were interpolated.
    public var upperSweepIndex: Int?
    /// Weight of the upper sweep (0 when only one sweep was used).
    public var weight: Double
    /// Table entries behind `sweepIndex` / `upperSweepIndex` (−1 when none), as the shaders report them.
    public var entry: Int
    public var upperEntry: Int
    /// With low-confidence dimming (`VolumeSamplerReference.dim`): the confidence the value rests on, the minimum
    /// over the gates that carry weight in it (`GateConfidence`), and whether it is dimmed (a contributing gate is
    /// below the threshold). nil / false without dimming, without a value or without the companion quantity.
    public var confidence: Double? = nil
    public var lowConfidence = false

    public static let outside = VolumeSample(state: .outside, value: nil, sweepIndex: nil, upperSweepIndex: nil,
                                             weight: 0, entry: -1, upperEntry: -1)
}

/// Confidence of a value made from several gates (the volume views' rule, shaders and CPU reference alike):
/// interpolation, layers, slabs, filtering and means rest on every gate that carries weight, so the value is as
/// reliable as the least reliable of them; a maximum or minimum shows one gate, and only that gate counts.
/// A low-confidence gate therefore never turns into a clean-looking value by being mixed with better ones.
public enum GateConfidence {
    /// The confidence of a value made from gates with these confidences and weights: the minimum over the gates
    /// with weight > 0 that have one (nil when none has).
    public static func combined(_ gates: [(confidence: Double?, weight: Double)]) -> Double? {
        gates.filter { $0.weight > 0 }.compactMap(\.confidence).min()
    }

    /// Two gates interpolated with weight `w` on the second.
    public static func interpolated(_ a: Double?, _ b: Double?, weight w: Double) -> Double? {
        combined([(a, 1 - w), (b, w)])
    }
}

/// One sweep's gate in a vertical column (plan products iterate these).
public struct VolumeColumnGate: Sendable, Hashable {
    public var entry: Int
    public var sweepIndex: Int
    /// Beam-centre slant range of the gate above the ground point (m).
    public var slantRange: Double
    public var state: VolumeSampleState
    public var value: Double?
    /// Heights above the antenna (m) of the beam's bottom edge, centre and top edge at this ground distance.
    public var bottom: Double
    public var centre: Double
    public var top: Double
    /// With dimming: the companion's value at this gate and whether it is below the threshold.
    public var confidence: Double? = nil
    public var lowConfidence = false
}

/// Exact CPU reference of the GPU volume sampler (double precision), and the probe's volume readout.
///
/// Implements the same rules as `Shaders/VolumeSampling.h`:
/// - (s, h) → (r, θ) in closed form under the effective-earth model (`point(...)`).
/// - The band of r lists the sweeps covering r, one per elevation group (see `VolumeSweepTable`).
/// - θ below the lowest listed beam's bottom edge → `.belowBeams`; above the highest's top edge → `.aboveBeams`.
/// - `beam`: nearest sweep in θ if |θ − e| ≤ b, else `.gap`. `nearest`: nearest sweep in θ.
///   `interpolated`: linear in θ between the bracketing sweeps on physical values; with undetect on one side,
///   reflectivity-like fields use the undetect floor, others fall back to the nearer sweep; nodata and azimuth
///   gaps always fall back to the nearer sweep (never inventing echo). Non-interpolable quantities use nearest.
/// - Gates: bin = ⌊(r − r₀) / Δr⌋ (spherical shells), ray from the sweep's azimuth LUT by pseudo-angle.
public struct VolumeSamplerReference: Sendable {
    public let table: VolumeSweepTable
    public let volume: RadarVolume
    /// Azimuth LUT per table entry.
    public let luts: [AzimuthLUT]
    /// Low-confidence dimming (as `VolumeSampler`): samples report `confidence` and `lowConfidence`.
    public let dim: PPIDim?

    /// - Parameter luts: per-sweep LUTs in file order (e.g. from `GPUVolume`); built from the sweeps when nil.
    public init(volume: RadarVolume, table: VolumeSweepTable, luts: [AzimuthLUT]? = nil, dim: PPIDim? = nil) {
        self.volume = volume
        self.table = table
        self.dim = dim
        self.luts = table.entries.map { entry in
            if let luts, luts.indices.contains(entry.sweepIndex) { return luts[entry.sweepIndex] }
            let sweep = volume.sweeps[entry.sweepIndex]
            return AzimuthLUT(azimuthStart: sweep.azimuthStart, azimuthStop: sweep.azimuthStop)
        }
    }

    public init(volume: RadarVolume, quantity: Quantity, selection: SweepSelection = .all, beamWidth: Double? = nil,
                rules: VolumeSamplingRules? = nil, dim: PPIDim? = nil) {
        self.init(volume: volume, table: VolumeSweepTable(volume: volume, quantity: quantity, selection: selection,
                                                          beamWidth: beamWidth, rules: rules), dim: dim)
    }

    // MARK: Geometry

    /// The point at ground distance `s` (m) and `azimuth` (degrees) from the radar, `h` metres above the antenna.
    public func point(groundDistance s: Double, azimuth: Double, heightAboveAntenna h: Double) -> VolumePolarPoint {
        let R = table.geometry.effectiveRadius
        let phi = s / R
        let dx = (R + h) * sin(phi)
        let halfSin = sin(phi / 2)
        let dy = h * cos(phi) - 2 * R * halfSin * halfSin
        return VolumePolarPoint(groundDistance: s, heightAboveAntenna: h, slantRange: (dx * dx + dy * dy).squareRoot(),
                                elevation: atan2(dy, dx), azimuth: azimuth,
                                pseudoAngle: Float(AzimuthLUT.pseudoAngle(azimuth: azimuth)))
    }

    /// The point above `location` at `altitude` metres above mean sea level.
    public func point(at location: GeoPoint, altitude: Double) -> VolumePolarPoint {
        let polar = PolarSampler.polar(of: location, from: volume.site)
        return point(groundDistance: polar.groundRange, azimuth: polar.azimuth,
                     heightAboveAntenna: altitude - table.antennaHeight)
    }

    /// Height above the antenna (m) of the ray at elevation `alpha` (radians) at ground distance `s`.
    public func rayHeight(elevation alpha: Double, groundDistance s: Double) -> Double {
        let R = table.geometry.effectiveRadius
        let phi = s / R
        let den = cos(phi + alpha)
        guard den > 1e-9 else { return .infinity }
        return R * (cos(alpha) / den - 1)
    }

    /// Beam-centre slant range of `entry` at ground distance `s`; nil where the beam never gets there.
    public func beamCentreRange(entry k: Int, groundDistance s: Double) -> Double? {
        table.geometry.slantRange(groundDistance: s, elevation: table.entries[k].elevation)
    }

    // MARK: Gates

    /// The gate of table entry `k` at slant range `r` in the direction of pseudo-angle `p`.
    public func gate(entry k: Int, slantRange r: Double, pseudoAngle p: Float)
        -> (state: VolumeSampleState, value: Double?, ray: Int?, bin: Int?, code: UInt16?) {
        let e = table.entries[k]
        let binPosition = (r - e.rangeStart) / e.rangeStep
        guard binPosition >= 0, binPosition < Double(e.binCount) else { return (.outside, nil, nil, nil, nil) }
        let bin = Int(binPosition)
        guard let ray = luts[k].ray(atPseudoAngle: p), ray < e.rayCount else { return (.noRay, nil, nil, bin, nil) }
        guard let moment = volume.sweeps[e.sweepIndex].moments[table.quantity],
              ray < moment.plane.rays, bin < moment.plane.bins else { return (.nodata, nil, ray, bin, nil) }
        let code = moment.plane[ray, bin]
        switch code {
        case MomentEncoding.undetectCode: return (.undetect, nil, ray, bin, code)
        case MomentEncoding.nodataCode: return (.nodata, nil, ray, bin, code)
        case _ where code == table.rangeFoldedCode: return (.rangeFolded, nil, ray, bin, code)
        default: return (.value, Double(code) * e.gain + e.offset, ray, bin, code)
        }
    }

    /// The companion (confidence) gate of entry `k` at (`ray`, `bin`): its value and whether it is below the
    /// threshold (compared as codes, as the shaders do). nil without dimming, without the companion quantity on
    /// that sweep (or with another gate layout), or where the companion has no value.
    public func confidence(entry k: Int, ray: Int, bin: Int) -> (value: Double, low: Bool)? {
        guard let dim else { return nil }
        let sweep = volume.sweeps[table.entries[k].sweepIndex]
        guard let companion = sweep.moments[dim.quantity], let own = sweep.moments[table.quantity],
              companion.plane.rays == own.plane.rays, companion.plane.bins == own.plane.bins,
              ray < companion.plane.rays, bin < companion.plane.bins,
              let below = dim.belowCode(companion.encoding) else { return nil }
        let code = companion.plane[ray, bin]
        guard code != MomentEncoding.undetectCode, code != MomentEncoding.nodataCode else { return nil }
        return (Double(code) * companion.encoding.gain + companion.encoding.offset, UInt32(code) < below)
    }

    /// The confidence of a value gate (nil for any other state).
    func confidence(_ g: (state: VolumeSampleState, value: Double?, ray: Int?, bin: Int?, code: UInt16?), entry k: Int)
        -> (value: Double, low: Bool)? {
        guard g.state == .value, let ray = g.ray, let bin = g.bin else { return nil }
        return confidence(entry: k, ray: ray, bin: bin)
    }

    // MARK: Sampling

    /// Entries bracketing the point's elevation in its band: (largest with e ≤ θ, next one up), and the band.
    public func bracket(_ p: VolumePolarPoint) -> (low: Int?, high: Int?, band: VolumeSweepTable.Band) {
        let band = table.bands[table.bandIndex(slantRange: p.slantRange)]
        let theta = p.elevation
        var lo = -1, hi = band.entries.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if radians(table.entries[band.entries[mid]].elevation) <= theta { lo = mid } else { hi = mid - 1 }
        }
        let low = lo >= 0 ? band.entries[lo] : nil
        let high = lo + 1 < band.entries.count ? band.entries[lo + 1] : nil
        return (low, high, band)
    }

    public func sample(_ p: VolumePolarPoint, mode: VolumeSamplingMode) -> VolumeSample {
        let (low, high, band) = bracket(p)
        guard let lowest = band.entries.first, let highest = band.entries.last else { return .outside }
        let b = table.halfBeamWidth
        let theta = p.elevation
        if theta < radians(table.entries[lowest].elevation) - b { return state(.belowBeams) }
        if theta > radians(table.entries[highest].elevation) + b { return state(.aboveBeams) }

        let near: Int
        var w = 0.0
        if let low, let high {
            let eL = radians(table.entries[low].elevation), eH = radians(table.entries[high].elevation)
            w = (theta - eL) / (eH - eL)
            near = theta - eL <= eH - theta ? low : high
        } else {
            near = low ?? high!
        }

        switch mode {
        case .beam:
            if abs(theta - radians(table.entries[near].elevation)) > b {
                var s = state(.gap)
                s.entry = near
                s.sweepIndex = table.entries[near].sweepIndex
                return s
            }
            return single(near, p)
        case .nearest:
            return single(near, p)
        case .interpolated:
            guard table.rules.interpolable, let low, let high else { return single(near, p) }
            let gL = gate(entry: low, slantRange: p.slantRange, pseudoAngle: p.pseudoAngle)
            let gH = gate(entry: high, slantRange: p.slantRange, pseudoAngle: p.pseudoAngle)
            let floor = table.rules.undetectFloor
            func usable(_ s: VolumeSampleState) -> Bool { s == .value || (floor != nil && s == .undetect) }
            if usable(gL.state), usable(gH.state) {
                var s = VolumeSample(state: .value, value: nil, sweepIndex: table.entries[low].sweepIndex,
                                     upperSweepIndex: table.entries[high].sweepIndex, weight: w, entry: low,
                                     upperEntry: high)
                if gL.state == .undetect, gH.state == .undetect {
                    s.state = .undetect
                } else {
                    let vL = gL.value ?? floor!, vH = gH.value ?? floor!
                    s.value = vL + (vH - vL) * w
                    // Every gate with weight counts (an undetect gate on the floor has no confidence).
                    let cL = w < 1 ? confidence(gL, entry: low) : nil, cH = w > 0 ? confidence(gH, entry: high) : nil
                    s.confidence = GateConfidence.interpolated(cL?.value, cH?.value, weight: w)
                    s.lowConfidence = (cL?.low ?? false) || (cH?.low ?? false)
                }
                return s
            }
            return single(near, p)
        }
    }

    /// The volume above `location` at `altitude` metres above mean sea level.
    public func sample(at location: GeoPoint, altitude: Double, mode: VolumeSamplingMode) -> VolumeSample {
        sample(point(at: location, altitude: altitude), mode: mode)
    }

    private func single(_ k: Int, _ p: VolumePolarPoint) -> VolumeSample {
        let g = gate(entry: k, slantRange: p.slantRange, pseudoAngle: p.pseudoAngle)
        var s = VolumeSample(state: g.state, value: g.value, sweepIndex: table.entries[k].sweepIndex,
                             upperSweepIndex: nil, weight: 0, entry: k, upperEntry: -1)
        if let c = confidence(g, entry: k) {
            s.confidence = c.value
            s.lowConfidence = c.low
        }
        return s
    }

    private func state(_ s: VolumeSampleState) -> VolumeSample {
        var sample = VolumeSample.outside
        sample.state = s
        return sample
    }

    /// CAPPI sample at `p`; with `pseudoFill`, points outside the vertical coverage take the column's gate
    /// nearest in height (the lowest sweep below the coverage or beyond it, the highest above it), flagged pseudo.
    public func cappi(_ p: VolumePolarPoint, mode: VolumeSamplingMode, pseudoFill: Bool) -> (sample: VolumeSample, pseudo: Bool) {
        let s = sample(p, mode: mode)
        guard pseudoFill, [.belowBeams, .aboveBeams, .outside].contains(s.state) else { return (s, false) }
        let gates = column(groundDistance: p.groundDistance, azimuth: p.azimuth)
        guard let g = s.state == .aboveBeams ? gates.last : gates.first else { return (s, false) }
        var filled = VolumeSample(state: g.state, value: g.value, sweepIndex: g.sweepIndex, upperSweepIndex: nil, weight: 0,
                                  entry: g.entry, upperEntry: -1)
        filled.confidence = g.confidence
        filled.lowConfidence = g.lowConfidence
        return (filled, true)
    }

    // MARK: Columns

    /// One gate per elevation group above the ground point (the group's first sweep whose beam centre covers
    /// this ground distance), ascending in elevation.
    public func column(groundDistance s: Double, azimuth: Double) -> [VolumeColumnGate] {
        let p = Float(AzimuthLUT.pseudoAngle(azimuth: azimuth))
        let b = table.halfBeamWidth
        var result: [VolumeColumnGate] = []
        for group in table.groups {
            for k in group.first..<(group.first + group.size) {
                let e = table.entries[k]
                guard let r = beamCentreRange(entry: k, groundDistance: s), e.covers(slantRange: r) else { continue }
                let g = gate(entry: k, slantRange: r, pseudoAngle: p)
                let elevation = radians(e.elevation)
                let c = confidence(g, entry: k)
                result.append(VolumeColumnGate(entry: k, sweepIndex: e.sweepIndex, slantRange: r, state: g.state,
                                               value: g.value,
                                               bottom: rayHeight(elevation: elevation - b, groundDistance: s),
                                               centre: rayHeight(elevation: elevation, groundDistance: s),
                                               top: rayHeight(elevation: elevation + b, groundDistance: s),
                                               confidence: c?.value, lowConfidence: c?.low ?? false))
                break
            }
        }
        return result
    }

    /// Combined value of the gates whose half-power beam intersects the layer [bottom, top] (m MSL) above the
    /// ground point (generalised MAX). State `.belowBeams` / `.aboveBeams` when beams exist but none reach the layer.
    public func layer(groundDistance s: Double, azimuth: Double, bottom: Double, top: Double,
                      operator op: VolumeOperator) -> VolumeSample {
        let h0 = bottom - table.antennaHeight, h1 = top - table.antennaHeight
        var accumulator = Accumulator(op: op)
        for g in column(groundDistance: s, azimuth: azimuth) {
            if g.bottom > h1 {
                accumulator.add(state: .belowBeams, value: nil, entry: g.entry)
            } else if g.top < h0 {
                accumulator.add(state: .aboveBeams, value: nil, entry: g.entry)
            } else {
                accumulator.add(state: g.state, value: g.value, entry: g.entry, confidence: g.confidence, low: g.lowConfidence)
            }
        }
        return accumulator.result(table: table)
    }

    /// Echo top: highest beam top (m MSL) of a gate with value ≥ `threshold`, and the distance (m) from that
    /// sweep's beam centre to the next sweep up (nil when no sweep is above: the top is open).
    /// Tops above this altitude (m MSL) are not weather; the gate is skipped (shader: `kEchoTopCeiling`).
    public static let echoTopCeiling = 20_000.0

    /// Minimum extent of an echo-top gate: a neighbour along the ray (±1 gate) also reaches the threshold, so a
    /// single-gate point target never sets a top (shader: `echoTopSupported`).
    public func echoTopSupported(entry k: Int, slantRange r: Double, pseudoAngle p: Float, threshold: Double) -> Bool {
        let step = table.entries[k].rangeStep
        for neighbour in [r - step, r + step] {
            let g = gate(entry: k, slantRange: neighbour, pseudoAngle: p)
            if g.state == .value, let v = g.value, v >= threshold { return true }
        }
        return false
    }

    /// Echo-top guards: a gate counts only with a neighbour along the ray at or above the threshold
    /// (`echoTopSupported`) and a beam top at most `echoTopCeiling`; otherwise the search continues downward.
    public func echoTop(groundDistance s: Double, azimuth: Double, threshold: Double)
        -> (state: VolumeSampleState, top: Double?, uncertainty: Double?, entry: Int?) {
        let gates = column(groundDistance: s, azimuth: azimuth)
        guard !gates.isEmpty else { return (.outside, nil, nil, nil) }
        let p = Float(AzimuthLUT.pseudoAngle(azimuth: azimuth))
        var measured = false
        var above: VolumeColumnGate?
        for g in gates.reversed() {
            if g.state == .value, let v = g.value, v >= threshold,
               echoTopSupported(entry: g.entry, slantRange: g.slantRange, pseudoAngle: p, threshold: threshold),
               g.top + table.antennaHeight <= Self.echoTopCeiling {
                return (.value, g.top + table.antennaHeight, above.map { $0.centre - g.centre }, g.entry)
            }
            if g.state == .value || g.state == .undetect { measured = true }
            above = g
        }
        return (measured ? .undetect : .nodata, nil, nil, nil)
    }

    /// Vertically integrated liquid (kg/m²), Greene & Clark (1972): Σ 3.44·10⁻⁶ ((Zᵢ + Zᵢ₊₁)/2)^(4/7) Δh over
    /// consecutive gates of the column (beam-centre heights), Z in mm⁶/m³ from dBZ capped at `cap`.
    /// Undetect counts as Z = 0; nodata and azimuth gaps break the integration.
    public func vil(groundDistance s: Double, azimuth: Double, cap: Double = 56) -> (state: VolumeSampleState, value: Double?) {
        let gates = column(groundDistance: s, azimuth: azimuth)
        guard !gates.isEmpty else { return (.outside, nil) }
        var total = 0.0
        var previous: (z: Double, h: Double)?
        var anyValue = false, anyMeasured = false
        for g in gates {
            var z: Double?
            if g.state == .value, let v = g.value {
                z = pow(10, min(v, cap) / 10)
                anyValue = true
                anyMeasured = true
            } else if g.state == .undetect {
                z = 0
                anyMeasured = true
            }
            if let z, let p = previous {
                let mean = (p.z + z) / 2
                if mean > 0 { total += 3.44e-6 * pow(mean, 4.0 / 7.0) * (g.centre - p.h) }
            }
            previous = z.map { ($0, g.centre) }
        }
        if anyValue { return (.value, total) }
        return (anyMeasured ? .undetect : .nodata, nil)
    }

    // MARK: MAX side panels

    /// What a MAX side panel shows at the table cell holding (`along`, `altitude`): the operator over the projection
    /// axis at the cell centre, sampled like the GPU table, with the box coordinates of the extreme (the cell
    /// centre's for the mean or without a value) and the cell centre's altitude.
    public func panelReadout(_ axis: MaxPanelAxis, box: MaxProjectionBox, options: MaxPanelOptions, along: Double,
                             altitude: Double) -> (sample: VolumeSample, east: Double, north: Double, altitude: Double) {
        let o = options.resolved(for: box)
        let cellsAlong = o.cellsAlong, cellsHeight = o.cellsHeight, steps = o.steps ?? 64
        let (halfU, halfV) = axis == .eastWest ? (box.halfWidth, box.halfHeight) : (box.halfHeight, box.halfWidth)
        let span = box.altitudeRange.upperBound - box.altitudeRange.lowerBound
        let i = max(0, min(cellsAlong - 1, Int(((along + halfU) / (2 * halfU) * Double(cellsAlong)).rounded(.down))))
        let j = max(0, min(cellsHeight - 1, Int(((altitude - box.altitudeRange.lowerBound) / span * Double(cellsHeight)).rounded(.down))))
        let u = halfU * ((2 * Double(i) + 1) / Double(cellsAlong) - 1)
        let h = box.altitudeRange.lowerBound + span * (Double(j) + 0.5) / Double(cellsHeight)
        var accumulator = Accumulator(op: o.operator)
        var extreme = 0.0
        for k in 0..<steps {
            let v = halfV * ((2 * Double(k) + 1) / Double(steps) - 1)
            let point = axis == .eastWest ? box.point(east: u, north: v) : box.point(east: v, north: u)
            let polar = PolarSampler.polar(of: point, from: volume.site)
            guard polar.groundRange <= table.maxGroundReach else { continue }
            let sample = sample(self.point(groundDistance: polar.groundRange, azimuth: polar.azimuth,
                                           heightAboveAntenna: h - table.antennaHeight), mode: o.mode)
            let before = accumulator.entry, value = accumulator.value
            accumulator.add(sample)
            if accumulator.count > 0, accumulator.entry != before || accumulator.value != value { extreme = v }
        }
        let result = accumulator.result(table: table)
        let across = result.state == .value && o.operator != .mean ? extreme : 0
        return (result, axis == .eastWest ? u : across, axis == .eastWest ? across : u, h)
    }

    // MARK: Margins (for tests and tolerance-aware comparisons)

    /// Distances from the point to the sampler's decision boundaries, in metres: elevation boundaries (beam
    /// edges, sweep elevations, midpoints between sweeps) measured across the beam (r·Δθ), and range
    /// boundaries (band limits and bin edges of the bracketing sweeps).
    public func margins(_ p: VolumePolarPoint) -> (elevation: Double, range: Double) {
        let (low, high, band) = bracket(p)
        let b = table.halfBeamWidth
        var angle = Double.infinity
        var range = Double.infinity
        for k in band.entries {
            let e = radians(table.entries[k].elevation)
            for boundary in [e - b, e, e + b] { angle = min(angle, abs(p.elevation - boundary)) }
        }
        if let low, let high {
            let mid = (radians(table.entries[low].elevation) + radians(table.entries[high].elevation)) / 2
            angle = min(angle, abs(p.elevation - mid))
        }
        range = min(abs(p.slantRange - band.from), abs(band.to - p.slantRange))
        for k in [low, high].compactMap({ $0 }) {
            let e = table.entries[k]
            let position = (p.slantRange - e.rangeStart) / e.rangeStep
            range = min(range, abs(position - position.rounded()) * e.rangeStep)
        }
        return (angle * max(p.slantRange, 1), range)
    }
}

/// Combines samples like the shaders' `VolumeAccumulator`. Confidence: a maximum or minimum is the extreme's
/// (only that gate is shown); a mean is the minimum over every value in it (`GateConfidence`).
struct Accumulator {
    let op: VolumeOperator
    var value = 0.0
    var sum = 0.0
    var count = 0
    var state = VolumeSampleState.outside
    var entry = -1
    var confidence: Double?
    var low = false
    var leastConfidence: Double?
    var anyLow = false

    init(op: VolumeOperator) { self.op = op }

    mutating func add(_ s: VolumeSample) {
        add(state: s.state, value: s.value, entry: s.entry, confidence: s.confidence, low: s.lowConfidence)
    }

    static func priority(_ s: VolumeSampleState) -> Int {
        switch s {
        case .undetect: 6
        case .nodata, .rangeFolded: 5
        case .noRay: 4
        case .gap: 3
        case .belowBeams: 2
        case .aboveBeams: 1
        case .outside, .value: 0
        }
    }

    mutating func add(state s: VolumeSampleState, value v: Double?, entry k: Int, confidence c: Double? = nil, low: Bool = false) {
        if s == .value, let v {
            if count == 0 || (op == .min ? v < value : v > value) {
                value = v
                entry = k
                confidence = c
                self.low = low
            }
            leastConfidence = GateConfidence.combined([(leastConfidence, 1), (c, 1)])
            anyLow = anyLow || low
            sum += v
            count += 1
        } else if Self.priority(s) > Self.priority(state) {
            state = s == .rangeFolded ? .nodata : s   // layers leave range-folded gates out, like nodata
        }
    }

    func result(table: VolumeSweepTable) -> VolumeSample {
        guard count > 0 else {
            var s = VolumeSample.outside
            s.state = state
            return s
        }
        var s = VolumeSample(state: .value, value: op == .mean ? sum / Double(count) : value,
                             sweepIndex: table.entries[entry].sweepIndex, upperSweepIndex: nil, weight: 0,
                             entry: entry, upperEntry: -1)
        s.confidence = op == .mean ? leastConfidence : confidence
        s.lowConfidence = op == .mean ? anyLow : low
        return s
    }
}

@inline(__always) func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
