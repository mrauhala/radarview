import Foundation

/// Local wind retrieval by volume velocity processing (VVP; Waldteufel & Corbin 1979, J. Appl. Meteor. 18,
/// 532–542) over a circle anywhere in the radar's coverage, not only around the radar: layer by layer, the
/// wind at the circle's centre and, where the data allow, its divergence and deformation.
///
/// **Method.** Every gate of every PPI sweep (|elevation| ≤ `maximumElevation`; birdbath and terrain-following
/// scans excluded; of duplicated elevations one sweep per range, as `ElevationGroups` chooses) whose beam centre
/// lies above the circle is placed in plane coordinates around the radar, X = s sin φ, Y = s cos φ (s ground
/// distance on the 4/3 earth, φ azimuth), and in a height layer by its beam-centre height above MSL. With
/// x' = X − Xc, y' = Y − Yc relative to the centre and e the elevation, each layer's radial velocities are
/// fitted by least squares:
///
/// - *uniform* (2 unknowns): Vr = cos e · (u sin φ + v cos φ);
/// - *linear* (5 unknowns): u = u_c + u_x x' + u_y y', v = v_c + v_x x' + v_y y'. Because X cos φ = Y sin φ, a
///   single Doppler radar sees only the shearing deformation D = u_y + v_x, never the vorticity
///   ζ = v_x − u_y: ζ enters only as (ζ/2)(Yc sin φ − Xc cos φ), which is exactly a uniform wind of ζd/2 across
///   the beam (d = distance of the centre from the radar). Boccippio (1995, J. Atmos. Oceanic Technol. 12,
///   230–248) analyses which VVP parameters are identifiable and how badly the rest are conditioned. The basis
///   is therefore sin φ, cos φ, x' sin φ, (y' sin φ + x' cos φ)/2, y' cos φ (each × cos e), which
///   **assumes zero vorticity**: the cross-beam component of the centre wind is biased by ζd/2 (30 m/s for
///   ζ = 10⁻³ s⁻¹ at 60 km, 3 m/s for a synoptic 10⁻⁴ s⁻¹), the radial component is not. The uniform model
///   carries the same bias plus d/2 times the shearing deformation in the beam's frame. Reported:
///   divergence u_x + v_y, stretching deformation u_x − v_y, shearing deformation D (s⁻¹).
///
/// Outliers are rejected iteratively as in `VADProfiler`: gates with |residual| > max(`rejectionSigma` · RMS,
/// `minimumRejection`) are dropped and the fit repeated (`iterations` times at most; a dropped gate can return).
///
/// **Errors.** σ²·(AᵀA)⁻¹ with σ² the residual variance (N − p degrees of freedom), inflated by the number of
/// gates per independent sample: neighbouring gates are not independent (overlapping beams; real small-scale
/// motion in the residual), so the textbook errors would be far too small. All gates of one sweep inside one
/// `correlationLength` square (2 km) count as one sample (`Layer.independentSamples`). The errors stay
/// optimistic where the residual is organised motion the model lacks (convective cells, fronts).
///
/// **Honest failure.** A layer is listed in `Result.rejected` with its reason, not returned as a wind, when it has
/// fewer than `minimumGates` gates, when its gates span less than `minimumAzimuthSpan` of azimuth as seen from the
/// radar (the cross-beam wind is then unobservable), or when the standard error of the wind in its worst
/// direction (the major semi-axis of the error ellipse, normally across the beam; never less than the error of
/// u or of v) exceeds `maximumStandardError`. The linear model is tried first (`fitLinear`); its terms are reported
/// only when the fit is well conditioned (condition number of the column-scaled normal matrix ≤
/// `maximumCondition`), the standard error of the divergence is ≤ `maximumDivergenceError` (5 × 10⁻⁵ s⁻¹, a
/// quarter of a moderate mesoscale convergence of 2 × 10⁻⁴), a vertical motion of `verticalMotionAllowance`
/// (5 m/s, rain's fall speed) would not bias the divergence by more than that, and the wind's error stays within
/// `maximumStandardError`. Otherwise the layer is fitted with the uniform model and its notes say why the linear
/// terms are not given. A circle around the radar itself is the VAD case and works (full azimuth coverage, no
/// vorticity bias).
///
/// **Frame.** The fit is made in the radar's azimuthal-equidistant plane; the winds and deformations are then
/// rotated by the meridian convergence between the radar and the centre (`Result.meridianConvergence`, about 1°
/// at 60 km east or west of a radar at 60° N) into local east/north at the centre.
///
/// **Limitations.**
/// - Input must be dealiased (`VelocityDealiaser`). With `velocityQuantity` nil, sweeps whose velocity may be
///   aliased (`VelocityInput.Choice.dealiased` false) are skipped (`requireDealiased`) and `Result.notes` says so.
/// - Vertical motion and hydrometeor fall speed (w − V_t) are not modelled. `Layer.verticalMotionSensitivity`
///   gives the wind's change per 1 m/s of it: about tan e on the radial component (0.4 m/s for 5 m/s of rain at
///   5° elevation). Near the radar at high elevations it is large and dominates the divergence (then not given).
/// - The fit mixes all sweeps of the volume (several minutes) over the whole layer depth; at long range the beam
///   is wide and the layer is sampled by few elevations; birds and insects fly on their own.
public enum LocalVVP {
    public struct Options: Sendable, Hashable {
        /// Velocity quantity used on every sweep; nil = per sweep `VelocityInput.choose(sweep)?.quantity`.
        public var velocityQuantity: Quantity? = nil
        /// With `velocityQuantity` nil: skip sweeps whose chosen field may be aliased (low Nyquist velocity and no
        /// trusted `VRADDH`; `VelocityInput.Choice.dealiased` false).
        public var requireDealiased: Bool = true
        /// Height layers (m) from 0 up to `top` (m above MSL).
        public var layerThickness: Double = 500
        public var top: Double = 8_000
        /// Sweeps above this |elevation| (degrees) are not used; birdbath scans never are.
        public var maximumElevation: Double = 45
        /// Acceptance of a layer: gates, azimuth span as seen from the radar (degrees), and the largest standard
        /// error of the centre wind in any direction (m/s; bounds the errors of u and of v).
        public var minimumGates: Int = 40
        public var minimumAzimuthSpan: Double = 15
        public var maximumStandardError: Double = 2.5
        /// Try the linear model; its terms are given only when the next three limits hold.
        public var fitLinear: Bool = true
        /// Largest standard error of the divergence (s⁻¹), and the largest divergence bias tolerated from a
        /// uniform vertical motion of `verticalMotionAllowance` (m/s, |w − fall speed|; rain falls at 4–9 m/s).
        public var maximumDivergenceError: Double = 5e-5
        public var verticalMotionAllowance: Double = 5
        /// Largest condition number (1-norm) of the column-scaled normal matrix of the linear fit.
        public var maximumCondition: Double = 1e4
        /// Rejection of outliers.
        public var rejectionSigma: Double = 2.5
        public var minimumRejection: Double = 2
        public var iterations: Int = 3
        /// Side (m) of the squares within which one sweep's gates count as one independent sample for the
        /// standard errors; 0 = every gate independent (optimistic).
        public var correlationLength: Double = 2_000
        /// Optional echo mask: only gates where `maskQuantity` of the same sweep (same ray/bin grid) is
        /// ≥ `maskMinimum`, e.g. `DBZH` ≥ 10. Undetect fails the mask; a sweep without the quantity gives no gates.
        public var maskQuantity: Quantity? = nil
        public var maskMinimum: Double = 0
        public var beam: BeamGeometry = .standard

        public init() {}
    }

    public enum Model: String, Sendable, Hashable {
        case uniform, linear
    }

    public struct Layer: Sendable, Hashable {
        /// Layer bounds, m above MSL.
        public var bottom: Double
        public var top: Double
        /// Mean beam-centre height of the gates used, m above MSL.
        public var height: Double
        public var model: Model
        /// At the circle centre, local east/north.
        public var wind: WindVector
        /// m/s.
        public var standardErrorU: Double
        public var standardErrorV: Double
        /// Wind component along the radar's line of sight at the centre (+ away from the radar), and across it
        /// (clockwise positive, i.e. towards azimuth + 90°), m/s, with their standard errors. The cross-beam
        /// component carries the vorticity bias (see the type's documentation). For a centre at the radar they
        /// refer to azimuth 0.
        public var radial: Double
        public var crossBeam: Double
        public var standardErrorRadial: Double
        public var standardErrorCrossBeam: Double
        /// s⁻¹, linear model only (nil otherwise), with their standard errors.
        public var divergence: Double?
        public var stretchingDeformation: Double?
        public var shearingDeformation: Double?
        public var divergenceError: Double?
        public var stretchingError: Double?
        public var shearingError: Double?
        /// RMS of the accepted gates' residuals (m/s).
        public var rms: Double
        public var gates: Int
        public var rejectedGates: Int
        /// Independent samples behind the standard errors (see `Options.correlationLength`).
        public var independentSamples: Int
        /// Sweep indices that contributed.
        public var sweeps: [Int]
        /// Azimuth span of the gates as seen from the radar, degrees.
        public var azimuthSpan: Double
        /// Change of `wind` per 1 m/s of uniform upward motion of the scatterers (w − fall speed), which the model
        /// ignores: rain falling at 5 m/s shifts the wind by −5 × this.
        public var verticalMotionSensitivity: WindVector
        public var notes: [String]
    }

    public struct RejectedLayer: Sendable, Hashable {
        public var bottom: Double
        public var top: Double
        /// Gates with velocity in the layer and circle (before outlier rejection).
        public var gates: Int
        /// Degrees, of those gates as seen from the radar.
        public var azimuthSpan: Double
        public var reason: String
    }

    public struct Result: Sendable, Hashable {
        public var centre: LatLon
        /// m.
        public var radius: Double
        /// Ground distance (m) and azimuth (degrees) of the centre from the radar.
        public var groundRange: Double
        public var azimuth: Double
        /// Angle (degrees, clockwise) from the radar's grid north to true north at the centre: the rotation
        /// applied to winds fitted in the radar's plane.
        public var meridianConvergence: Double
        /// Accepted layers, bottom up.
        public var layers: [Layer]
        /// Every other layer from 0 to `Options.top`, bottom up, with the reason.
        public var rejected: [RejectedLayer]
        public var velocityQuantities: [Quantity]
        /// Volume-level remarks: skipped sweeps, missing echo-mask data.
        public var notes: [String]
    }

    /// Profile over the circle of `radius` metres around `centre`.
    public static func profile(volume: RadarVolume, centre: LatLon, radius: Double,
                               options: Options = Options()) -> Result {
        let origin = LatLon(volume.site)
        let (distance, bearing) = origin.distanceAndAzimuth(to: centre)
        let azimuth = distance >= 1 ? bearing : 0
        let convergence = distance >= 1
            ? angleDifference(centre.distanceAndAzimuth(to: origin).azimuth + 180, azimuth) : 0
        var result = Result(centre: centre, radius: radius, groundRange: distance, azimuth: azimuth,
                            meridianConvergence: convergence, layers: [], rejected: [], velocityQuantities: [],
                            notes: [])
        let thickness = max(10, options.layerThickness)
        let layerCount = options.top > 0 ? Int((options.top / thickness).rounded(.up)) : 0
        guard radius > 0, radius.isFinite, distance.isFinite, layerCount > 0 else {
            result.notes.append("nothing to fit: the radius must be positive and the top above 0 m")
            return result
        }

        // Sweeps and their velocity fields.
        var chosen = [Quantity?](repeating: nil, count: volume.sweeps.count)
        var skipped: [String] = []
        for (i, sweep) in volume.sweeps.enumerated() {
            let e = abs(sweep.elevation)
            guard e <= options.maximumElevation, e < ElevationGroups.maxElevation, sweep.rayCount > 0,
                  sweep.binCount > 0, sweep.rangeStep > 0 else { continue }
            if let q = options.velocityQuantity {
                if sweep.moments[q] != nil { chosen[i] = q }
            } else if let choice = VelocityInput.choose(sweep) {
                if options.requireDealiased && !choice.dealiased {
                    skipped.append(String(format: "%d (%.1f°)", i, sweep.elevation))
                } else {
                    chosen[i] = choice.quantity
                }
            }
        }
        if !skipped.isEmpty {
            result.notes.append("sweeps \(skipped.joined(separator: ", ")) skipped: their velocity may be aliased "
                                + "(low Nyquist velocity, no trusted dealiased field); dealias the volume first")
        }
        // Duplicated elevations: one sweep per range, as everywhere else (`ElevationGroups`).
        let marker = Quantity("LocalVVP.velocity")
        var filtered = volume
        for i in filtered.sweeps.indices {
            let moment = chosen[i].flatMap { volume.sweeps[i].moments[$0] }
            filtered.sweeps[i].moments = moment.map { [marker: $0] } ?? [:]
        }
        let groups = ElevationGroups(volume: filtered, quantity: marker)
        var plan: [Plan] = []
        for i in volume.sweeps.indices {
            guard let q = chosen[i], let active = groups.activeRange(sweepIndex: i) else { continue }
            plan.append(Plan(index: i, quantity: q, active: active))
            if !result.velocityQuantities.contains(q) { result.velocityQuantities.append(q) }
        }

        // Gates over the circle, per sweep in parallel.
        let a = azimuth * .pi / 180
        let circle = Circle(xc: distance * sin(a), yc: distance * cos(a), distance: distance, azimuth: azimuth,
                            radius: radius)
        let slots = ConcurrentSlots<SweepScan>(count: plan.count)
        parallelFor(plan.count) { k in
            slots.set(k, scan(volume: volume, plan: plan[k], circle: circle, thickness: thickness,
                              layers: layerCount, options: options))
        }
        var layerGates = [[Gate]](repeating: [], count: layerCount)
        var candidates = [Int](repeating: 0, count: layerCount)
        var masked = [Int](repeating: 0, count: layerCount)
        var lowest = Double.infinity, highest = -Double.infinity
        var maskMissing: [Int] = []
        for (k, s) in slots.optionalValues().enumerated() {
            guard let s else { continue }
            for l in 0..<layerCount {
                layerGates[l].append(contentsOf: s.gates[l])
                candidates[l] += s.candidates[l]
                masked[l] += s.masked[l]
            }
            lowest = min(lowest, s.lowest)
            highest = max(highest, s.highest)
            if s.maskMissing { maskMissing.append(plan[k].index) }
        }
        if let mq = options.maskQuantity, !maskMissing.isEmpty {
            result.notes.append("sweeps \(maskMissing.map(String.init).joined(separator: ", ")) have no \(mq.name) "
                                + "on their velocity grid: none of their gates passes the echo mask")
        }
        if plan.isEmpty {
            result.notes.append("no sweep with usable velocity data")
        }

        // Layer fits, in parallel.
        let context = Context(options: options, circle: circle, convergence: convergence, lowest: lowest,
                              highest: highest)
        let outcomes = ConcurrentSlots<Outcome>(count: layerCount)
        let gatesByLayer = layerGates, candidatesByLayer = candidates, maskedByLayer = masked
        parallelFor(layerCount) { l in
            let bottom = Double(l) * thickness, top = min(options.top, Double(l + 1) * thickness)
            outcomes.set(l, fitLayer(bottom: bottom, top: top, gates: gatesByLayer[l], candidates: candidatesByLayer[l],
                                     masked: maskedByLayer[l], context: context))
        }
        for outcome in outcomes.optionalValues() {
            switch outcome {
            case .layer(let layer)?: result.layers.append(layer)
            case .rejected(let rejected)?: result.rejected.append(rejected)
            case nil: break
            }
        }
        return result
    }

    // MARK: - Gathering gates

    struct Plan {
        let index: Int
        let quantity: Quantity
        /// Slant ranges in which the sweep represents its elevation group.
        let active: Range<Double>
    }

    struct Circle {
        /// Centre in the radar's plane (m), its distance (m) and azimuth (degrees) from the radar, radius (m).
        let xc: Double, yc: Double, distance: Double, azimuth: Double, radius: Double
    }

    struct Gate {
        var sinA: Double, cosA: Double
        var cosE: Double, sinE: Double
        /// Relative to the centre, m (radar plane).
        var x: Double, y: Double
        var value: Double
        /// Beam centre, m above MSL.
        var height: Double
        /// Azimuth in 0.1° cells, for the span.
        var azimuthCell: Int32
        var sweep: Int32
    }

    struct SweepScan {
        /// Per layer: gates with velocity (passing the mask), gates over the circle with or without data, and
        /// gates with velocity that failed the mask.
        var gates: [[Gate]]
        var candidates: [Int]
        var masked: [Int]
        /// Lowest and highest beam-centre heights over the circle (any layer), m above MSL.
        var lowest = Double.infinity
        var highest = -Double.infinity
        var maskMissing = false
    }

    /// The gates of one sweep whose beam centre lies above the circle, by layer. Only the rays and bins that can
    /// reach the circle are visited.
    static func scan(volume: RadarVolume, plan: Plan, circle: Circle, thickness: Double, layers: Int,
                     options: Options) -> SweepScan {
        var out = SweepScan(gates: [[Gate]](repeating: [], count: layers),
                            candidates: [Int](repeating: 0, count: layers),
                            masked: [Int](repeating: 0, count: layers))
        let sweep = volume.sweeps[plan.index]
        guard let moment = sweep.moments[plan.quantity] else { return out }
        let geometry = SweepGeometry(sweep)
        guard moment.plane.rays == geometry.rays, moment.plane.bins == geometry.bins else { return out }
        var mask: Moment? = nil
        if let mq = options.maskQuantity {
            if let m = sweep.moments[mq], m.plane.rays == geometry.rays, m.plane.bins == geometry.bins {
                mask = m
            } else {
                out.maskMissing = true
            }
        }
        let beam = options.beam
        let elevation = sweep.elevation
        let cosE = cos(elevation * .pi / 180), sinE = sin(elevation * .pi / 180)
        let radius = circle.radius, radius2 = radius * radius
        // Bins: slant ranges of the ground distances d − R … d + R, within the sweep's active interval.
        let sNear = max(0, circle.distance - radius), sFar = circle.distance + radius
        let rNear = beam.slantRange(groundDistance: sNear, elevation: elevation) ?? sweep.maxRange
        let rFar = beam.slantRange(groundDistance: sFar, elevation: elevation) ?? sweep.maxRange
        let rLow = max(rNear, plan.active.lowerBound), rHigh = min(rFar, plan.active.upperBound)
        guard rLow < rHigh else { return out }
        let firstBin = max(0, Int(((rLow - geometry.rangeStart) / geometry.rangeStep).rounded(.down)) - 1)
        let lastBin = min(geometry.bins - 1, Int(((rHigh - geometry.rangeStart) / geometry.rangeStep).rounded(.up)) + 1)
        guard firstBin <= lastBin else { return out }
        let count = lastBin - firstBin + 1
        var ground = [Double](repeating: 0, count: count), height = ground
        var layerOf = [Int](repeating: -1, count: count)
        for k in 0..<count {
            let r = geometry.rangeCenter(bin: firstBin + k)
            guard plan.active.contains(r) else { layerOf[k] = -2; continue }
            ground[k] = beam.groundDistance(range: r, elevation: elevation)
            height[k] = beam.heightAboveAntenna(range: r, elevation: elevation) + volume.site.height
            let h = height[k]
            if h >= 0 && h < options.top { layerOf[k] = min(layers - 1, Int(h / thickness)) }
        }
        // Rays: all when the radar is inside the circle, else those within asin(R/d) of the centre's azimuth.
        let halfAngle = circle.distance > radius
            ? asin(radius / circle.distance) * 180 / .pi + geometry.typicalRayWidth : 180
        let sweepIndex = Int32(plan.index)
        for ray in 0..<geometry.rays {
            let az = geometry.azimuthCenter[ray]
            guard angularDistance(az, circle.azimuth) <= halfAngle else { continue }
            let sinA = sin(az * .pi / 180), cosA = cos(az * .pi / 180)
            let cell = Int32(min(3599, max(0, Int(az * 10))))
            for k in 0..<count where layerOf[k] != -2 {
                let s = ground[k]
                let x = s * sinA - circle.xc, y = s * cosA - circle.yc
                guard x * x + y * y <= radius2 else { continue }
                out.lowest = min(out.lowest, height[k])
                out.highest = max(out.highest, height[k])
                let layer = layerOf[k]
                guard layer >= 0 else { continue }
                out.candidates[layer] += 1
                let bin = firstBin + k
                guard let v = moment.encoding.value(moment.plane[ray, bin]), v.isFinite else { continue }
                if options.maskQuantity != nil {
                    guard let mask, let m = mask.encoding.value(mask.plane[ray, bin]), m >= options.maskMinimum else {
                        out.masked[layer] += 1
                        continue
                    }
                }
                out.gates[layer].append(Gate(sinA: sinA, cosA: cosA, cosE: cosE, sinE: sinE, x: x, y: y, value: v,
                                             height: height[k], azimuthCell: cell, sweep: sweepIndex))
            }
        }
        return out
    }

    // MARK: - Layer fits

    struct Context {
        let options: Options
        let circle: Circle
        /// Degrees.
        let convergence: Double
        /// Lowest and highest beam-centre heights over the circle (±∞ when no sweep reaches it).
        let lowest: Double
        let highest: Double
    }

    enum Outcome {
        case layer(Layer)
        case rejected(RejectedLayer)
    }

    /// A least-squares solution on the accepted gates.
    struct Solution {
        var coefficients: [Double]
        /// (AᵀA)⁻¹, p × p row-major.
        var inverse: [Double]
        /// 1-norm condition number of the column-scaled normal matrix.
        var condition: Double
    }

    /// Statistics of a robust fit, in the local geographic frame. Rows of `values`, `errors` and `vertical`:
    /// u, v, radial, cross-beam, divergence, stretching, shearing (the last three for the linear model only).
    struct Evaluation {
        var gates: Int
        var rejected: Int
        var rms: Double
        var independent: Int
        var values: [Double]
        var errors: [Double]
        /// Major semi-axis of the (u, v) error ellipse, m/s.
        var worstError: Double
        var vertical: [Double]
        var condition: Double
        var span: Double
        var height: Double
        var sweeps: [Int]
        /// Mean position of the accepted gates relative to the centre, m.
        var centroid: (x: Double, y: Double)
    }

    static func fitLayer(bottom: Double, top: Double, gates: [Gate], candidates: Int, masked: Int,
                         context: Context) -> Outcome {
        let o = context.options
        func reject(_ reason: String, gates n: Int, span: Double) -> Outcome {
            .rejected(RejectedLayer(bottom: bottom, top: top, gates: n, azimuthSpan: span, reason: reason))
        }
        guard !gates.isEmpty else {
            return reject(emptyReason(bottom: bottom, top: top, candidates: candidates, masked: masked,
                                      context: context), gates: 0, span: 0)
        }
        let everyGate = [Bool](repeating: true, count: gates.count)
        let span = azimuthSpan(gates, keep: everyGate)
        var problems: [String] = []
        if span < o.minimumAzimuthSpan {
            problems.append(String(format: "the gates' azimuth span as seen from the radar is %.1f°, below %.0f°: "
                                   + "the wind across the beam is not observable", span, o.minimumAzimuthSpan))
        }
        if gates.count < o.minimumGates {
            problems.append("only \(gates.count) gates with velocity (minimum \(o.minimumGates))")
        }
        guard problems.isEmpty else { return reject(problems.joined(separator: "; "), gates: gates.count, span: span) }

        // Design matrix of the linear model (the uniform model uses its first two columns); the gradient columns
        // are scaled by the radius so that all coefficients are m/s.
        let radius = context.circle.radius
        var design = [Double](repeating: 0, count: gates.count * 5)
        var values = [Double](repeating: 0, count: gates.count)
        for (i, g) in gates.enumerated() {
            let x = g.x / radius, y = g.y / radius
            design[i * 5] = g.cosE * g.sinA
            design[i * 5 + 1] = g.cosE * g.cosA
            design[i * 5 + 2] = g.cosE * x * g.sinA
            design[i * 5 + 3] = g.cosE * (y * g.sinA + x * g.cosA) / 2
            design[i * 5 + 4] = g.cosE * y * g.cosA
            values[i] = g.value
        }

        var linearProblems: [String] = []
        if o.fitLinear {
            if case let (solution, keep)? = robustFit(design: design, p: 5, values: values, options: o) {
                let e = evaluate(solution, keep: keep, p: 5, design: design, values: values, gates: gates,
                                 context: context)
                if e.condition > o.maximumCondition {
                    linearProblems.append(String(format: "the linear fit is ill-conditioned (condition number %.0f, "
                                                 + "limit %.0f)", e.condition, o.maximumCondition))
                }
                if e.errors[4] > o.maximumDivergenceError {
                    linearProblems.append("the standard error of the divergence, \(rate(e.errors[4])), exceeds "
                                          + rate(o.maximumDivergenceError))
                }
                let verticalBias = abs(e.vertical[4]) * o.verticalMotionAllowance
                if verticalBias > o.maximumDivergenceError {
                    linearProblems.append(String(format: "a vertical motion or fall speed of %.0f m/s would bias the "
                                                 + "divergence by %@ (limit %@)", o.verticalMotionAllowance,
                                                 rate(verticalBias), rate(o.maximumDivergenceError)))
                }
                if e.worstError > o.maximumStandardError {
                    linearProblems.append(String(format: "with the linear terms the wind's standard error would be "
                                                 + "%.1f m/s (limit %.1f)", e.worstError, o.maximumStandardError))
                }
                if e.gates < o.minimumGates || e.span < o.minimumAzimuthSpan {
                    linearProblems.append("too few gates or too narrow a span left after outlier rejection")
                }
                if linearProblems.isEmpty {
                    return .layer(layer(e, model: .linear, bottom: bottom, top: top, context: context, why: []))
                }
            } else {
                linearProblems.append("the linear fit is singular")
            }
        }

        guard case let (solution, keep)? = robustFit(design: design, p: 2, values: values, options: o) else {
            return reject("the fit is singular", gates: gates.count, span: span)
        }
        let e = evaluate(solution, keep: keep, p: 2, design: design, values: values, gates: gates, context: context)
        problems = []
        if e.span < o.minimumAzimuthSpan {
            problems.append(String(format: "after outlier rejection the azimuth span is %.1f°, below %.0f°", e.span,
                                   o.minimumAzimuthSpan))
        }
        if e.gates < o.minimumGates {
            problems.append("only \(e.gates) gates left after outlier rejection (minimum \(o.minimumGates))")
        }
        if e.worstError > o.maximumStandardError {
            problems.append(String(format: "the wind's standard error is %.1f m/s in its worst direction (u %.1f, "
                                   + "v %.1f; across the beam %.1f), above %.1f m/s", e.worstError, e.errors[0],
                                   e.errors[1], e.errors[3], o.maximumStandardError))
        }
        guard problems.isEmpty else { return reject(problems.joined(separator: "; "), gates: gates.count, span: span) }
        return .layer(layer(e, model: .uniform, bottom: bottom, top: top, context: context, why: linearProblems))
    }

    /// Fit with iterative outlier rejection; the solution belongs to the returned acceptance mask.
    static func robustFit(design: [Double], p: Int, values: [Double], options: Options) -> (Solution, [Bool])? {
        var keep = [Bool](repeating: true, count: values.count)
        guard var solution = solve(design: design, p: p, values: values, keep: keep) else { return nil }
        for _ in 0..<max(1, options.iterations) {
            let residuals = residualsOf(solution.coefficients, design: design, p: p, values: values)
            var ss = 0.0, n = 0
            for i in residuals.indices where keep[i] {
                ss += residuals[i] * residuals[i]
                n += 1
            }
            let limit = max(options.rejectionSigma * (ss / Double(max(1, n))).squareRoot(), options.minimumRejection)
            var changed = false
            for i in residuals.indices {
                let accept = abs(residuals[i]) <= limit
                if accept != keep[i] { keep[i] = accept; changed = true }
            }
            if !changed { break }
            guard let next = solve(design: design, p: p, values: values, keep: keep) else { return nil }
            solution = next
        }
        return (solution, keep)
    }

    static func residualsOf(_ c: [Double], design: [Double], p: Int, values: [Double]) -> [Double] {
        var out = values
        for i in values.indices {
            var model = 0.0
            for j in 0..<p { model += design[i * 5 + j] * c[j] }
            out[i] -= model
        }
        return out
    }

    /// Least squares on the first `p` columns of the design matrix (row stride 5), accepted gates only.
    static func solve(design: [Double], p: Int, values: [Double], keep: [Bool]) -> Solution? {
        var ata = [Double](repeating: 0, count: p * p), atb = [Double](repeating: 0, count: p)
        var n = 0
        for i in values.indices where keep[i] {
            let base = i * 5
            for j in 0..<p {
                let aj = design[base + j]
                atb[j] += aj * values[i]
                for k in j..<p { ata[j * p + k] += aj * design[base + k] }
            }
            n += 1
        }
        guard n >= p + 2 else { return nil }
        // Column scaling (unit diagonal) for the condition number and a well-scaled inversion.
        var scale = [Double](repeating: 0, count: p)
        for j in 0..<p {
            guard ata[j * p + j] > 0 else { return nil }
            scale[j] = 1 / ata[j * p + j].squareRoot()
        }
        var scaled = [Double](repeating: 0, count: p * p)
        for j in 0..<p {
            for k in 0..<p {
                let v = j <= k ? ata[j * p + k] : ata[k * p + j]
                scaled[j * p + k] = v * scale[j] * scale[k]
            }
        }
        guard let scaledInverse = invert(scaled, p) else { return nil }
        let condition = norm1(scaled, p) * norm1(scaledInverse, p)
        var inverse = [Double](repeating: 0, count: p * p)
        for j in 0..<p {
            for k in 0..<p { inverse[j * p + k] = scaledInverse[j * p + k] * scale[j] * scale[k] }
        }
        let coefficients = (0..<p).map { j in (0..<p).reduce(0.0) { $0 + inverse[j * p + $1] * atb[$1] } }
        return Solution(coefficients: coefficients, inverse: inverse, condition: condition)
    }

    /// Gauss–Jordan inverse with partial pivoting; nil when (numerically) singular. `m` has a unit diagonal.
    static func invert(_ m: [Double], _ p: Int) -> [Double]? {
        var a = m
        var inv = [Double](repeating: 0, count: p * p)
        for j in 0..<p { inv[j * p + j] = 1 }
        for col in 0..<p {
            var pivot = col
            for r in (col + 1)..<p where abs(a[r * p + col]) > abs(a[pivot * p + col]) { pivot = r }
            guard abs(a[pivot * p + col]) > 1e-12 else { return nil }
            if pivot != col {
                for k in 0..<p {
                    a.swapAt(col * p + k, pivot * p + k)
                    inv.swapAt(col * p + k, pivot * p + k)
                }
            }
            let d = a[col * p + col]
            for k in 0..<p {
                a[col * p + k] /= d
                inv[col * p + k] /= d
            }
            for r in 0..<p where r != col {
                let f = a[r * p + col]
                if f == 0 { continue }
                for k in 0..<p {
                    a[r * p + k] -= f * a[col * p + k]
                    inv[r * p + k] -= f * inv[col * p + k]
                }
            }
        }
        return inv
    }

    static func norm1(_ m: [Double], _ p: Int) -> Double {
        var best = 0.0
        for k in 0..<p { best = max(best, (0..<p).reduce(0.0) { $0 + abs(m[$1 * p + k]) }) }
        return best
    }

    /// Values, standard errors and vertical-motion sensitivities of a solution, in the geographic frame.
    static func evaluate(_ solution: Solution, keep: [Bool], p: Int, design: [Double], values: [Double],
                         gates: [Gate], context: Context) -> Evaluation {
        let o = context.options
        let residuals = residualsOf(solution.coefficients, design: design, p: p, values: values)
        var ss = 0.0, n = 0, heightSum = 0.0, cx = 0.0, cy = 0.0
        var atSine = [Double](repeating: 0, count: p)
        var sweeps = Set<Int32>()
        var cells = Set<Int64>()
        let side = o.correlationLength
        for i in gates.indices where keep[i] {
            let g = gates[i]
            ss += residuals[i] * residuals[i]
            n += 1
            heightSum += g.height
            cx += g.x
            cy += g.y
            sweeps.insert(g.sweep)
            for j in 0..<p { atSine[j] += design[i * 5 + j] * g.sinE }
            if side > 0 {
                let ix = Int64(max(-32_000, min(32_000, (g.x / side).rounded(.down))))
                let iy = Int64(max(-32_000, min(32_000, (g.y / side).rounded(.down))))
                cells.insert(Int64(g.sweep) << 32 | (ix + 32_768) << 16 | (iy + 32_768))
            }
        }
        let independent = side > 0 ? cells.count : n
        // σ² with N − p degrees of freedom, times gates per independent sample.
        let variance = ss / Double(max(1, n - p)) * Double(n) / Double(max(1, independent))
        let c = solution.coefficients
        let inverse = solution.inverse
        let vertical = (0..<p).map { j in (0..<p).reduce(0.0) { $0 + inverse[j * p + $1] * atSine[$1] } }

        // Rows: u, v (geographic), radial, cross-beam, divergence, stretching, shearing.
        let radius = context.circle.radius
        let g = context.convergence * .pi / 180
        let az = context.circle.azimuth * .pi / 180
        let cg = cos(g), sg = sin(g), c2 = cos(2 * g), s2 = sin(2 * g)
        var rows: [[Double]] = [[cg, sg], [-sg, cg], [sin(az), cos(az)], [cos(az), -sin(az)]]
        if p == 5 {
            for k in 0..<4 { rows[k] += [0, 0, 0] }
            rows.append([0, 0, 1 / radius, 0, 1 / radius])
            rows.append([0, 0, c2 / radius, s2 / radius, -c2 / radius])
            rows.append([0, 0, -s2 / radius, c2 / radius, s2 / radius])
        }
        func dot(_ row: [Double], _ x: [Double]) -> Double { (0..<p).reduce(0.0) { $0 + row[$1] * x[$1] } }
        func covariance(_ a: [Double], _ b: [Double]) -> Double {
            var s = 0.0
            for j in 0..<p { for k in 0..<p { s += a[j] * b[k] * inverse[j * p + k] } }
            return s * variance
        }
        let derived = rows.map { dot($0, c) }
        let errors = rows.map { max(0, covariance($0, $0)).squareRoot() }
        let su = covariance(rows[0], rows[0]), sv = covariance(rows[1], rows[1]), suv = covariance(rows[0], rows[1])
        let worst = max(0, (su + sv) / 2 + (((su - sv) / 2) * ((su - sv) / 2) + suv * suv).squareRoot()).squareRoot()
        return Evaluation(gates: n, rejected: gates.count - n, rms: (ss / Double(max(1, n))).squareRoot(),
                          independent: independent, values: derived, errors: errors, worstError: worst,
                          vertical: rows.map { dot($0, vertical) }, condition: solution.condition,
                          span: azimuthSpan(gates, keep: keep), height: heightSum / Double(max(1, n)),
                          sweeps: sweeps.map { Int($0) }.sorted(),
                          centroid: (cx / Double(max(1, n)), cy / Double(max(1, n))))
    }

    static func layer(_ e: Evaluation, model: Model, bottom: Double, top: Double, context: Context,
                      why: [String]) -> Layer {
        let o = context.options
        let circle = context.circle
        var notes: [String] = []
        // Vorticity: ζd/2 across the beam for |ζ| = 10⁻³ s⁻¹.
        let bias = 1e-3 * circle.distance / 2
        let km = circle.distance / 1000
        if circle.distance < 1_000 {
            notes.append(model == .linear
                         ? "Linear model; centre at the radar: vorticity does not bias the wind."
                         : "Uniform wind assumed over the circle; centre at the radar: vorticity does not bias the wind.")
        } else if model == .linear {
            notes.append(String(format: "Linear model with zero vorticity assumed: a vorticity of ±1e-3 s⁻¹ would shift "
                                + "the cross-beam component by ±%.1f m/s (centre %.0f km from the radar); the radial "
                                + "component is unaffected.", bias, km))
        } else {
            notes.append(String(format: "Uniform wind assumed over the circle: a vorticity (or shearing deformation "
                                + "across the beam) of ±1e-3 s⁻¹ would shift the cross-beam component by ±%.1f m/s "
                                + "(centre %.0f km from the radar); the radial component is unaffected.", bias, km))
        }
        if !why.isEmpty {
            notes.append("Linear terms not given: " + why.joined(separator: "; ") + ".")
        }
        // Vertical motion (rain falling at the allowance).
        let w = o.verticalMotionAllowance
        let shiftRadial = -w * e.vertical[2], shiftCross = -w * e.vertical[3]
        if max(abs(shiftRadial), abs(shiftCross)) >= 0.1 {
            var text = String(format: "Vertical motion is not modelled: a fall speed of %.0f m/s (rain) would shift the "
                              + "radial component by %+.1f m/s and the cross-beam component by %+.1f m/s", w,
                              shiftRadial, shiftCross)
            if model == .linear { text += ", the divergence by " + rate(-w * e.vertical[4], signed: true) }
            notes.append(text + ".")
        }
        // Data concentrated off-centre.
        let offset = hypot(e.centroid.x, e.centroid.y)
        if offset > 0.5 * circle.radius {
            var towards = atan2(e.centroid.x, e.centroid.y) * 180 / .pi
            if towards < 0 { towards += 360 }
            notes.append(String(format: "The gates are concentrated %.0f km from the centre towards %.0f°: ", offset / 1000,
                                towards)
                         + (model == .linear ? "the centre wind is extrapolated with the fitted gradients."
                                             : "the wind describes that part of the circle."))
        }
        let linear = model == .linear
        return Layer(bottom: bottom, top: top, height: e.height, model: model,
                     wind: WindVector(u: e.values[0], v: e.values[1]),
                     standardErrorU: e.errors[0], standardErrorV: e.errors[1],
                     radial: e.values[2], crossBeam: e.values[3],
                     standardErrorRadial: e.errors[2], standardErrorCrossBeam: e.errors[3],
                     divergence: linear ? e.values[4] : nil, stretchingDeformation: linear ? e.values[5] : nil,
                     shearingDeformation: linear ? e.values[6] : nil,
                     divergenceError: linear ? e.errors[4] : nil, stretchingError: linear ? e.errors[5] : nil,
                     shearingError: linear ? e.errors[6] : nil,
                     rms: e.rms, gates: e.gates, rejectedGates: e.rejected, independentSamples: e.independent,
                     sweeps: e.sweeps, azimuthSpan: e.span,
                     verticalMotionSensitivity: WindVector(u: e.vertical[0], v: e.vertical[1]), notes: notes)
    }

    /// Why a layer has no gate with velocity.
    static func emptyReason(bottom: Double, top: Double, candidates: Int, masked: Int, context: Context) -> String {
        if candidates == 0 {
            guard context.lowest.isFinite else { return "no sweep with usable velocity data reaches the circle" }
            if top <= context.lowest {
                return String(format: "below the lowest beam over the circle (%.0f m MSL)", context.lowest)
            }
            if bottom >= context.highest {
                return String(format: "above the highest beam over the circle (%.0f m MSL)", context.highest)
            }
            return "no beam centre falls in this layer over the circle (between the sweeps)"
        }
        if masked > 0, let mq = context.options.maskQuantity {
            return "none of the \(candidates) gates over the circle has a velocity passing the echo mask "
                + "(\(masked) with velocity but \(mq.name) below \(context.options.maskMinimum))"
        }
        return "no echo: none of the \(candidates) gates over the circle has a valid velocity"
    }

    // MARK: - Helpers

    /// Smallest arc (degrees) containing the azimuths of the accepted gates (0.1° cells).
    static func azimuthSpan(_ gates: [Gate], keep: [Bool]) -> Double {
        var occupied = [Bool](repeating: false, count: 3600)
        var any = false
        for (i, g) in gates.enumerated() where keep[i] {
            occupied[Int(g.azimuthCell)] = true
            any = true
        }
        guard any else { return 0 }
        var largest = 0, run = 0
        for k in 0..<7200 {
            if occupied[k % 3600] {
                run = 0
            } else {
                run += 1
                largest = max(largest, run)
            }
        }
        return Double(3600 - min(largest, 3600)) / 10
    }

    static func angularDistance(_ a: Double, _ b: Double) -> Double {
        abs(angleDifference(a, b))
    }

    /// a − b wrapped to [−180, 180) degrees.
    static func angleDifference(_ a: Double, _ b: Double) -> Double {
        var d = (a - b + 180).truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        return d - 180
    }

    /// A rate in s⁻¹ for notes, e.g. "2.0e-05 s⁻¹".
    static func rate(_ x: Double, signed: Bool = false) -> String {
        String(format: signed ? "%+.1e s⁻¹" : "%.1e s⁻¹", x)
    }
}
