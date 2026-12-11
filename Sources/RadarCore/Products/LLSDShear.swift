import Foundation

/// Azimuthal shear and radial divergence by linear least-squares derivatives (LLSD; Smith & Elmore 2004,
/// "The use of radial velocity derivative to diagnose rotation and divergence", 11th Conf. on Aviation, Range
/// and Aerospace, AMS, P5.6; Miller et al. 2013, WAF 28, for the MRMS rotation tracks).
///
/// At every gate a plane `V = c + ∂V/∂s · Δs + ∂V/∂r · Δr` is fitted by least squares to the valid
/// velocities of a kernel of fixed physical size (default 2.5 km across the beam × 0.75 km along it). The
/// number of rays in the kernel adapts to range (≥ 3, ≤ 31), so the shear estimate does not change with
/// range just because the gates get wider. Δs and Δr are the exact offsets of each kernel gate projected onto
/// the centre gate's azimuthal and radial axes, in the sweep's (slant) surface.
///
/// - `ASHR` = ∂V/∂s, positive for cyclonic (counter-clockwise) rotation. For solid-body rotation with angular
///   velocity ω it equals ω (= vertical vorticity / 2); for a Rankine vortex it peaks at Vmax/Rcore in the core.
/// - `RSHR` = ∂V/∂r, positive where flow diverges along the beam. For isotropic horizontal divergence D it
///   equals D/2.
/// Both in m s⁻¹ km⁻¹ (= 10⁻³ s⁻¹), `DerivedEncoding.shear`.
///
/// **Input:** `VelocityInput.choose` by default (a trusted, i.e. really dealiased, `VRADDH`, else `VRADH`); on raw aliased data every fold line is a huge false
/// shear, so `Result.dealiased` reports which was used. Optional 3×3 median prefilter (on by default, as in
/// MRMS) and a reflectivity mask (gates below the threshold, undetect or nodata are left out; MRMS raised its
/// mask to 40 dBZ to suppress residual dealiasing errors — a US S-band value; off by default here).
///
/// **Dealiasing errors** (a gate or patch off by 2·NI·k turns into a line of false shear twice the kernel wide):
/// on dealiased input
/// - gates whose dealiasing confidence (`VCONF`, when the sweep carries it) is below `minimumConfidence` are
///   left out;
/// - `repairFoldErrors`: a gate more than 1.5·NI away from the median of its 5 × 5 neighbourhood (rays × bins)
///   and within NI/2 of a multiple of 2·NI from it is moved by that multiple (a local fold repair, as the region
///   dealiaser would with that neighbourhood as reference); NI from the sweep;
/// - `fit = .robust`: the plane is fitted by iteratively reweighted least squares (Tukey biweight, c = 4.685
///   robust σ from the MAD of the residuals, at least 0.5 m/s; 3 iterations), so a minority of wrong gates in
///   the kernel barely moves the derivatives (Huber 1981; Holland & Welsch 1977). About 3× the time.
///
/// **Output gates:** undetect/nodata velocity gates keep their sentinel; gates whose kernel has too few valid
/// samples (< `minimumValidFraction` of the kernel, or fewer than 2 rays / 2 bins with data) are nodata.
public enum LLSDShear {
    public enum Fit: String, Sendable, Hashable, Codable {
        /// Ordinary least squares (Smith & Elmore 2004; MRMS).
        case leastSquares
        /// Iteratively reweighted least squares with Tukey's biweight.
        case robust
    }

    public struct Options: Sendable, Hashable {
        /// Kernel extent across the beam (m).
        public var azimuthalLength: Double = 2500
        /// Kernel extent along the beam (m).
        public var radialLength: Double = 750
        /// Fewest rays in the kernel, and the most (near the radar the azimuthal length spans many rays).
        public var minimumRays: Int = 3
        public var maximumRays: Int = 31
        /// Fraction of kernel gates that must be valid.
        public var minimumValidFraction: Double = 0.5
        /// 3×3 median prefilter of the velocity (valid gates only).
        public var medianPrefilter: Bool = true
        /// Exclude gates whose reflectivity is below this (dBZ), undetect or nodata. Nil: no mask.
        public var reflectivityMask: Double? = nil
        public var reflectivityQuantity: Quantity = .dbzh
        /// Velocity quantity; nil = `VRADDH` when present, else `VRADH`.
        public var velocityQuantity: Quantity? = nil
        /// Leave out dealiased gates whose `VCONF` (0…100) is below this; nil = keep all. Only when the sweep
        /// carries `confidenceQuantity` and the input is dealiased.
        public var minimumConfidence: Double? = 50
        public var confidenceQuantity: Quantity = .dealiasingConfidence
        /// Local fold repair of dealiased input (see the type's documentation).
        public var repairFoldErrors: Bool = true
        public var fit: Fit = .leastSquares

        public init() {}

        /// The fine preset: a 1.0 km × 0.5 km kernel (still at least 3 rays and 3 gates) and no 3×3 median prefilter, for
        /// couplets of 1–2 km that the default smooths away. Noisier: a single bad gate that the confidence mask and the
        /// fold repair let through enters the fit unfiltered, and each fit has fewer gates. On 1° rays beyond about 24 km
        /// the kernel is 3 rays wide either way, so there it differs from the default only by the missing median.
        /// Rankine vortex of 0.75 km core radius (extremes 1.5 km apart) at 45 km, peak ASHR against Vmax/R:
        /// 0.5° rays, 250 m gates: 100 % (default 49 %); 1° rays, 250 m: 72 % (45 %); 1° rays, 500 m: 63 % (38 %).
        public static var fine: Options {
            var o = Options()
            o.azimuthalLength = 1000
            o.radialLength = 500
            o.medianPrefilter = false
            return o
        }
    }

    public struct Result: Sendable {
        /// `ASHR`, m s⁻¹ km⁻¹.
        public var azimuthalShear: Moment
        /// `RSHR`, m s⁻¹ km⁻¹.
        public var radialShear: Moment
        /// The velocity quantity used, and whether it is dealiased (`VRADDH`, or anything not raw `VRADH`).
        public var velocityQuantity: Quantity
        public var dealiased: Bool
        /// Rays in the kernel at each bin (range-adaptive).
        public var kernelRays: [Int]
        /// Bins in the kernel.
        public var kernelBins: Int
        /// Gates left out for low dealiasing confidence, and gates moved by the fold repair.
        public var lowConfidenceGates: Int = 0
        public var repairedGates: Int = 0
    }

    /// The kernel at `range` (m) on a sweep of `rayWidth`-degree rays and `rangeStep`-metre gates: rays and bins (odd),
    /// and the ground it covers across and along the beam (m). Beyond about 48 km (1° rays) the 3-ray minimum makes it
    /// wider than `azimuthalLength`; with 500 m gates the 3-bin minimum makes it 1.5 km long. A feature smaller than
    /// the kernel (a 1–2 gate couplet) reads as a fraction of its ΔV / separation, the 3×3 median removes most of it.
    public struct Kernel: Sendable, Hashable {
        public var rays: Int
        public var bins: Int
        public var across: Double
        public var along: Double
    }

    public static func kernel(range: Double, rayWidth: Double, rangeStep: Double, options: Options = Options()) -> Kernel {
        let halfBins = max(1, Int(((options.radialLength / max(rangeStep, 1) - 1) / 2).rounded()))
        let width = max(rayWidth, 1e-3) * .pi / 180
        let r = max(range, 1)
        let h = Int(((options.azimuthalLength / (r * width) - 1) / 2).rounded())
        let halfRays = min(max(h, options.minimumRays / 2, 1), max(1, (options.maximumRays - 1) / 2))
        return Kernel(rays: 2 * halfRays + 1, bins: 2 * halfBins + 1, across: Double(2 * halfRays + 1) * r * width,
                      along: Double(2 * halfBins + 1) * rangeStep)
    }

    public static func compute(sweep: Sweep, options: Options = Options()) throws -> Result {
        let q = options.velocityQuantity ?? VelocityInput.choose(sweep)?.quantity ?? .vradh
        guard let moment = sweep.moments[q] else { throw ProductError.missingQuantity(q, sweep: sweep.sourceIndex) }
        guard options.azimuthalLength > 0, options.radialLength > 0 else {
            throw ProductError.invalidParameter("LLSD kernel lengths must be positive")
        }
        let geometry = SweepGeometry(sweep)
        let rays = geometry.rays, bins = geometry.bins
        var velocity = moment.physicalValues()
        let dealiased = options.velocityQuantity == nil ? (VelocityInput.choose(sweep)?.dealiased ?? false) : q != .vradh
        let aliasedSource = dealiased && q != .vradh
        var lowConfidence = 0, repaired = 0
        if aliasedSource, let minimum = options.minimumConfidence,
           let c = sweep.moments[options.confidenceQuantity], c.plane.count == velocity.count {
            let confidence = c.physicalValues()
            let m = Float(minimum)
            for i in velocity.indices where !velocity[i].isNaN && confidence[i] < m {
                velocity[i] = .nan
                lowConfidence += 1
            }
        }
        if aliasedSource, options.repairFoldErrors, let ni = sweep.nyquistVelocity, ni > 0 {
            repaired = repairFolds(&velocity, geometry: geometry, nyquist: Float(ni))
        }

        if let threshold = options.reflectivityMask {
            guard let z = sweep.moments[options.reflectivityQuantity] else {
                throw ProductError.missingQuantity(options.reflectivityQuantity, sweep: sweep.sourceIndex)
            }
            let dbz = z.physicalValues()
            let t = Float(threshold)
            for i in 0..<velocity.count where !(dbz[i] >= t) { velocity[i] = .nan }
        }
        if options.medianPrefilter { velocity = median3x3(velocity, geometry: geometry) }

        // Kernel sizes.
        let halfBins = (kernel(range: 1, rayWidth: geometry.typicalRayWidth, rangeStep: geometry.rangeStep, options: options).bins - 1) / 2
        var halfRays = [Int](repeating: 1, count: bins)
        for b in 0..<bins {
            halfRays[b] = (kernel(range: geometry.rangeCenter(bin: b), rayWidth: geometry.typicalRayWidth, rangeStep: geometry.rangeStep,
                                  options: options).rays - 1) / 2
        }
        var cosA = [Double](repeating: 0, count: rays), sinA = cosA
        for i in 0..<rays {
            cosA[i] = cos(geometry.azimuthCenter[i] * .pi / 180)
            sinA[i] = sin(geometry.azimuthCenter[i] * .pi / 180)
        }
        var ranges = [Double](repeating: 0, count: bins)
        for b in 0..<bins { ranges[b] = geometry.rangeCenter(bin: b) / 1000 }   // km

        var azimuthal = [Float](repeating: .nan, count: rays * bins)
        var radial = [Float](repeating: .nan, count: rays * bins)
        let minimumFraction = options.minimumValidFraction
        azimuthal.withUnsafeMutableBufferPointer { az in
            radial.withUnsafeMutableBufferPointer { rd in
                velocity.withUnsafeBufferPointer { v in
                    parallelChunks(rays, minimumChunk: 4) { chunk in
                        var neighbour = [Int](repeating: -1, count: 2 * options.maximumRays + 3)
                        let robust = options.fit == .robust
                        var xs: [Double] = [], ys: [Double] = [], vs: [Double] = []
                        if robust {
                            let capacity = (2 * options.maximumRays + 3) * (2 * halfBins + 1)
                            xs.reserveCapacity(capacity); ys.reserveCapacity(capacity); vs.reserveCapacity(capacity)
                        }
                        for ray in chunk {
                            let c0 = cosA[ray], s0 = sinA[ray]
                            for bin in 0..<bins {
                                let centre = ray * bins + bin
                                if v[centre].isNaN { continue }
                                let hr = halfRays[bin]
                                var rowCount = 0
                                for d in -hr...hr {
                                    if let r = geometry.neighbourRay(ray, d) { neighbour[rowCount] = r; rowCount += 1 }
                                }
                                let b0 = max(0, bin - halfBins), b1 = min(bins - 1, bin + halfBins)
                                let kernelSize = (2 * hr + 1) * (2 * halfBins + 1)
                                let r0 = ranges[bin]
                                var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0
                                var sv = 0.0, sxv = 0.0, syv = 0.0
                                var rowsWithData = 0
                                var binMask: UInt64 = 0
                                if robust { xs.removeAll(keepingCapacity: true); ys.removeAll(keepingCapacity: true); vs.removeAll(keepingCapacity: true) }
                                for k in 0..<rowCount {
                                    let r = neighbour[k]
                                    // Offsets of ray r in the centre gate's frame.
                                    let cosD = cosA[r] * c0 + sinA[r] * s0
                                    let sinD = sinA[r] * c0 - cosA[r] * s0
                                    var any = false
                                    let base = r * bins
                                    for b in b0...b1 {
                                        let value = v[base + b]
                                        if value.isNaN { continue }
                                        let rr = ranges[b]
                                        let x = rr * sinD
                                        let y = rr * cosD - r0
                                        let w = Double(value)
                                        n += 1; sx += x; sy += y; sxx += x * x; sxy += x * y; syy += y * y
                                        sv += w; sxv += x * w; syv += y * w
                                        if robust { xs.append(x); ys.append(y); vs.append(w) }
                                        any = true
                                        binMask |= 1 << UInt64(min(63, b - b0))
                                    }
                                    if any { rowsWithData += 1 }
                                }
                                guard n >= minimumFraction * Double(kernelSize), n >= 4 else { continue }
                                // Solve the 3×3 normal equations for (c, a, b) in V = c + a x + b y.
                                let m00 = n, m01 = sx, m02 = sy, m11 = sxx, m12 = sxy, m22 = syy
                                let det = m00 * (m11 * m22 - m12 * m12) - m01 * (m01 * m22 - m12 * m02) + m02 * (m01 * m12 - m11 * m02)
                                if rowsWithData >= 2 && binMask.nonzeroBitCount >= 2 && abs(det) > 1e-12 {
                                    let detA = m00 * (sxv * m22 - m12 * syv) - sv * (m01 * m22 - m12 * m02) + m02 * (m01 * syv - sxv * m02)
                                    let detB = m00 * (m11 * syv - sxv * m12) - m01 * (m01 * syv - sxv * m02) + sv * (m01 * m12 - m11 * m02)
                                    var a = detA / det, b = detB / det
                                    if robust, let fit = robustPlane(xs, ys, vs, a: a, b: b) { (a, b) = fit }
                                    az[centre] = Float(a)
                                    rd[centre] = Float(b)
                                } else if rowsWithData >= 2 {
                                    // Only one bin: azimuthal derivative alone.
                                    let varX = sxx - sx * sx / n
                                    if varX > 1e-12 { az[centre] = Float((sxv - sx * sv / n) / varX) }
                                } else if binMask.nonzeroBitCount >= 2 {
                                    let varY = syy - sy * sy / n
                                    if varY > 1e-12 { rd[centre] = Float((syv - sy * sv / n) / varY) }
                                }
                            }
                        }
                    }
                }
            }
        }
        let kernelRays = halfRays.map { 2 * $0 + 1 }
        return Result(
            azimuthalShear: MomentEncoder.encode(azimuthal, rays: rays, bins: bins, quantity: .azimuthalShear,
                                                 encoding: DerivedEncoding.shear, sentinels: moment.plane),
            radialShear: MomentEncoder.encode(radial, rays: rays, bins: bins, quantity: .radialShear,
                                              encoding: DerivedEncoding.shear, sentinels: moment.plane),
            velocityQuantity: q,
            dealiased: dealiased, kernelRays: kernelRays, kernelBins: 2 * halfBins + 1,
            lowConfidenceGates: lowConfidence, repairedGates: repaired)
    }

    /// IRLS plane fit V = c + a x + b y with Tukey's biweight, starting from the least-squares slopes.
    static func robustPlane(_ x: [Double], _ y: [Double], _ v: [Double], a: Double, b: Double) -> (Double, Double)? {
        let n = v.count
        guard n >= 4 else { return nil }
        var a = a, b = b
        var residual = [Double](repeating: 0, count: n)
        var weight = [Double](repeating: 1, count: n)
        for _ in 0..<3 {
            // Intercept of the current slopes: weighted median would be ideal; the weighted mean of v − a x − b y.
            var sw = 0.0, swr = 0.0
            for i in 0..<n { sw += weight[i]; swr += weight[i] * (v[i] - a * x[i] - b * y[i]) }
            guard sw > 0 else { return nil }
            let c = swr / sw
            for i in 0..<n { residual[i] = v[i] - c - a * x[i] - b * y[i] }
            var magnitudes = residual.map { abs($0) }
            magnitudes.sort()
            let mad = n % 2 == 1 ? magnitudes[n / 2] : 0.5 * (magnitudes[n / 2 - 1] + magnitudes[n / 2])
            let scale = 4.685 * max(0.5, 1.4826 * mad)
            for i in 0..<n {
                let u = residual[i] / scale
                weight[i] = abs(u) < 1 ? (1 - u * u) * (1 - u * u) : 0
            }
            var m00 = 0.0, m01 = 0.0, m02 = 0.0, m11 = 0.0, m12 = 0.0, m22 = 0.0, r0 = 0.0, r1 = 0.0, r2 = 0.0
            for i in 0..<n where weight[i] > 0 {
                let w = weight[i]
                m00 += w; m01 += w * x[i]; m02 += w * y[i]
                m11 += w * x[i] * x[i]; m12 += w * x[i] * y[i]; m22 += w * y[i] * y[i]
                r0 += w * v[i]; r1 += w * x[i] * v[i]; r2 += w * y[i] * v[i]
            }
            let det = m00 * (m11 * m22 - m12 * m12) - m01 * (m01 * m22 - m12 * m02) + m02 * (m01 * m12 - m11 * m02)
            guard abs(det) > 1e-12 else { return (a, b) }
            a = (m00 * (r1 * m22 - m12 * r2) - r0 * (m01 * m22 - m12 * m02) + m02 * (m01 * r2 - r1 * m02)) / det
            b = (m00 * (m11 * r2 - r1 * m12) - m01 * (m01 * r2 - r1 * m02) + r0 * (m01 * m12 - m11 * m02)) / det
        }
        return (a, b)
    }

    /// Local fold repair: a gate more than 1.5·NI from the median of its 5 × 5 neighbourhood (≥ 8 valid values)
    /// and within NI/2 of a multiple of 2·NI from it is moved by that multiple. Returns the number of gates moved.
    static func repairFolds(_ velocity: inout [Float], geometry: SweepGeometry, nyquist: Float) -> Int {
        let rays = geometry.rays, bins = geometry.bins
        let input = velocity
        let interval = 2 * nyquist
        let moved = ConcurrentCounter()
        velocity.withUnsafeMutableBufferPointer { out in
            input.withUnsafeBufferPointer { v in
                parallelChunks(rays, minimumChunk: 8) { chunk in
                    var window = [Float](repeating: 0, count: 25)
                    var count = 0
                    for ray in chunk {
                        let rows = (-2...2).map { geometry.neighbourRay(ray, $0) }
                        for bin in 0..<bins {
                            let centre = ray * bins + bin
                            let x = v[centre]
                            if x.isNaN { continue }
                            var n = 0
                            for row in rows {
                                guard let row else { continue }
                                for b in max(0, bin - 2)...min(bins - 1, bin + 2) {
                                    let y = v[row * bins + b]
                                    if !y.isNaN { window[n] = y; n += 1 }
                                }
                            }
                            guard n >= 8 else { continue }
                            window[0..<n].sort()
                            let median = window[n / 2]
                            let d = x - median
                            // A fold error: off by about a multiple of 2·NI (within NI/2), and by more than 1.5·NI
                            // (real steps of that size within ~2 km are rare; a 2·NI step is the ambiguity itself).
                            let k = (d / interval).rounded()
                            guard abs(d) > 1.5 * nyquist, k != 0, abs(d - interval * k) < 0.5 * nyquist else { continue }
                            out[centre] = x - interval * k
                            count += 1
                        }
                    }
                    moved.add(count)
                }
            }
        }
        return moved.value
    }

    /// 3×3 median of valid values (NaN ignored); a gate without a value stays without one; fewer than 3 valid
    /// values in the window keep the original.
    static func median3x3(_ input: [Float], geometry: SweepGeometry) -> [Float] {
        let rays = geometry.rays, bins = geometry.bins
        var out = input
        out.withUnsafeMutableBufferPointer { o in
            input.withUnsafeBufferPointer { v in
                parallelChunks(rays, minimumChunk: 8) { chunk in
                    var window = [Float](repeating: 0, count: 9)
                    for ray in chunk {
                        let rows = [geometry.neighbourRay(ray, -1), ray, geometry.neighbourRay(ray, 1)]
                        for bin in 0..<bins {
                            let centre = ray * bins + bin
                            if v[centre].isNaN { continue }
                            var n = 0
                            for row in rows {
                                guard let row else { continue }
                                for b in max(0, bin - 1)...min(bins - 1, bin + 1) {
                                    let x = v[row * bins + b]
                                    if x.isNaN { continue }
                                    // Insertion sort as we go.
                                    var k = n
                                    while k > 0 && window[k - 1] > x { window[k] = window[k - 1]; k -= 1 }
                                    window[k] = x
                                    n += 1
                                }
                            }
                            if n >= 3 { o[centre] = n % 2 == 1 ? window[n / 2] : 0.5 * (window[n / 2 - 1] + window[n / 2]) }
                        }
                    }
                }
            }
        }
        return out
    }
}

/// A thread-safe running total for parallel chunks.
final class ConcurrentCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    func add(_ n: Int) { lock.lock(); total += n; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return total }
}
