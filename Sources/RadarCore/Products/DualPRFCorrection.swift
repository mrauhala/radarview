import Foundation

/// Dual-PRF velocity error correction (Holleman & Beekhuis 2003, J. Atmos. Oceanic Technol. 20, 443–453;
/// also Joe & May 2003).
///
/// With staggered dual-PRF unfolding, rays alternate between a high and a low PRF, each with its own Nyquist
/// velocity `Vh = λ·PRFh/4` and `Vl = λ·PRFl/4`; the combination extends the Nyquist interval to
/// `Vext = Vh·Vl/(Vh − Vl)`. When noise or shear makes the unfolding pick the wrong fold of one PRF, a gate is
/// off by an even multiple of that PRF's Nyquist velocity (±2Vh or ±2Vl, occasionally ±4…). Such errors are
/// isolated, cluster near strong shear, and look exactly like a gate-to-gate couplet.
///
/// **Method.** For each valid gate, a reference velocity is the circular mean (period 2·Vext, so it is immune
/// to folding at ±Vext) of the valid gates in a window around it (default 3 rays × 5 bins, centre excluded),
/// trimmed once by dropping neighbours more than Vl from the first estimate. A gate deviating from the
/// reference by more than `outlierThreshold` is replaced by `V + k·2·Vx` (k = ±1, ±2; x = h or l), wrapped
/// into ±Vext, choosing the candidate closest to the reference, provided it lands within `acceptResidual` of
/// it. Two passes (Jacobi style: each pass reads the previous pass's output).
///
/// **Which rays are high-PRF** is learned from the data: decisive corrections vote for (ray parity, PRF); when
/// the votes agree (≥ 75 %, ≥ 20 votes) only the matching step is tried on each ray, otherwise both. This
/// assumes the PRF alternates ray by ray (true for Vaisala/FMI and SMHI); with an odd ray count the parity of
/// the ray straddling `a1gate` is ambiguous and the votes simply fail to agree.
///
/// **Degraded mode.** When the PRFs cannot be determined (`DualPRFParameters.from` returns nil while the
/// caller still asks for correction with `nyquistOnly`), gates deviating from the reference by more than
/// `outlierThreshold` are *removed* (set to no value) rather than corrected.
///
/// Undetect and nodata gates are never touched and never used as neighbours.
public enum DualPRFCorrection {
    public struct Parameters: Sendable, Hashable {
        /// Extended (combined) Nyquist velocity, m/s; the sweep's `how/NI`.
        public var extendedNyquist: Double
        /// High- and low-PRF Nyquist velocities, m/s.
        public var highNyquist: Double
        public var lowNyquist: Double

        public init(extendedNyquist: Double, highNyquist: Double, lowNyquist: Double) {
            self.extendedNyquist = extendedNyquist
            self.highNyquist = highNyquist
            self.lowNyquist = lowNyquist
        }

        /// Derives the PRF Nyquist velocities of a sweep.
        ///
        /// - Both PRFs known and different: `Vh = Vext·(PRFh − PRFl)/PRFl`, `Vl = Vext·(PRFh − PRFl)/PRFh`
        ///   (no wavelength needed).
        /// - Only the high PRF and the wavelength known (DMI writes one `prf` and the NI of the pair):
        ///   `Vh = λ·PRFh/4`; if `Vext/Vh` is an integer N ≥ 2 (±0.1) the pair is N+1:N and `Vl = Vext/(N+1)`.
        /// - Otherwise (single PRF, or not enough metadata): nil.
        ///
        /// - Parameter wavelength: centimetres (`RadarVolume.wavelength`).
        public static func from(sweep: Sweep, wavelength: Double?) -> Parameters? {
            guard let ni = sweep.nyquistVelocity, ni > 0 else { return nil }
            if let hi = sweep.highPRF, let lo = sweep.lowPRF, hi > 0, lo > 0, abs(hi - lo) > 1e-3 * max(hi, lo) {
                let h = max(hi, lo), l = min(hi, lo)
                return Parameters(extendedNyquist: ni, highNyquist: ni * (h - l) / l, lowNyquist: ni * (h - l) / h)
            }
            let prf = sweep.highPRF ?? sweep.lowPRF
            if let prf, let wavelength, wavelength > 0 {
                let vh = wavelength / 100 * prf / 4
                let n = ni / vh
                if n >= 1.9, abs(n - n.rounded()) < 0.1 {
                    let ratio = n.rounded()
                    return Parameters(extendedNyquist: ni, highNyquist: ni / ratio, lowNyquist: ni / (ratio + 1))
                }
            }
            return nil
        }
    }

    public struct Options: Sendable, Hashable {
        /// Half-width of the reference window in rays and in bins (window = (2·rays+1) × (2·bins+1)).
        public var windowRays: Int = 1
        public var windowBins: Int = 2
        /// Minimum valid neighbours for a reference.
        public var minimumNeighbours: Int = 4
        /// Deviation from the reference (m/s) above which a gate is an outlier; nil = the low-PRF Nyquist
        /// velocity Vl (half the smallest possible error step). Degraded mode default: 0.5·NI.
        public var outlierThreshold: Double? = nil
        /// A candidate correction is accepted only within this distance of the reference (m/s); nil = 0.6·Vl.
        public var acceptResidual: Double? = nil
        /// Passes over the sweep.
        public var passes: Int = 2

        public init() {}
    }

    public struct Result: Sendable {
        /// Corrected physical values (`rays × bins`), NaN where there is no value.
        public var values: [Float]
        /// Per gate: 0 untouched, 1 corrected, 2 removed (degraded mode only).
        public var flags: [UInt8]
        public var correctedGates: Int
        public var removedGates: Int
        public var validGates: Int
        /// Parity of the high-PRF rays learned from the data (0 = even rows), nil when undecided.
        public var highPRFRayParity: Int?
        /// Parameters used; nil in degraded mode.
        public var parameters: Parameters?
    }

    /// Corrects the velocity values of one sweep (physical values, NaN = no value).
    ///
    /// - Parameters:
    ///   - parameters: from `Parameters.from(sweep:wavelength:)`; nil runs the degraded outlier removal with
    ///     `nyquist` (the sweep's NI).
    public static func correct(values input: [Float], geometry: SweepGeometry, parameters: Parameters?,
                               nyquist: Double, options: Options = Options()) -> Result {
        let rays = geometry.rays, bins = geometry.bins
        precondition(input.count == rays * bins)
        var current = input
        var flags = [UInt8](repeating: 0, count: input.count)
        let validGates = input.reduce(0) { $1.isNaN ? $0 : $0 + 1 }
        let vext = Float(parameters?.extendedNyquist ?? nyquist)
        guard vext > 0, rays > 2, bins > 2 else {
            return Result(values: input, flags: flags, correctedGates: 0, removedGates: 0, validGates: validGates,
                          highPRFRayParity: nil, parameters: parameters)
        }
        let vh = Float(parameters?.highNyquist ?? 0)
        let vl = Float(parameters?.lowNyquist ?? 0)
        let threshold = Float(options.outlierThreshold ?? (parameters != nil ? Double(vl) : 0.5 * nyquist))
        let accept = Float(options.acceptResidual ?? (parameters != nil ? 0.6 * Double(vl) : 0))
        let trim = parameters != nil ? vl : Float(0.5 * nyquist)
        let phaseScale = Float.pi / vext

        // Ray families: +1 = high PRF, -1 = low PRF, 0 = unknown.
        var parity: Int? = nil
        for pass in 0..<max(1, options.passes) {
            let source = current
            var cosines = [Float](repeating: 0, count: source.count)
            var sines = [Float](repeating: 0, count: source.count)
            for i in 0..<source.count where !source[i].isNaN {
                cosines[i] = cos(source[i] * phaseScale)
                sines[i] = sin(source[i] * phaseScale)
            }
            // Votes: [parity][family] with family 0 = high, 1 = low.
            var votes = [[Int]](repeating: [0, 0], count: 2)
            let voteLock = NSLock()
            let learnParity = parameters != nil && parity == nil
            let knownParity = parity
            current.withUnsafeMutableBufferPointer { out in
                flags.withUnsafeMutableBufferPointer { flagOut in
                    source.withUnsafeBufferPointer { v in
                        cosines.withUnsafeBufferPointer { cs in
                            sines.withUnsafeBufferPointer { sn in
                                parallelChunks(rays, minimumChunk: 4) { chunk in
                                    var localVotes = [[Int]](repeating: [0, 0], count: 2)
                                    for ray in chunk {
                                        var neighbourRows: [Int] = []
                                        neighbourRows.reserveCapacity(2 * options.windowRays + 1)
                                        for d in -options.windowRays...options.windowRays {
                                            if let r = geometry.neighbourRay(ray, d) { neighbourRows.append(r) }
                                        }
                                        let rayFamily: Int   // 1 high, -1 low, 0 unknown
                                        if let knownParity { rayFamily = (ray % 2 == knownParity) ? 1 : -1 } else { rayFamily = 0 }
                                        for bin in 0..<bins {
                                            let index = ray * bins + bin
                                            let x = v[index]
                                            if x.isNaN { continue }
                                            let b0 = max(0, bin - options.windowBins), b1 = min(bins - 1, bin + options.windowBins)
                                            // First circular mean.
                                            var sc: Float = 0, ss: Float = 0, n = 0
                                            for r in neighbourRows {
                                                let base = r * bins
                                                for b in b0...b1 {
                                                    let j = base + b
                                                    if j == index || v[j].isNaN { continue }
                                                    sc += cs[j]; ss += sn[j]; n += 1
                                                }
                                            }
                                            if n < options.minimumNeighbours { continue }
                                            var reference = atan2(ss, sc) / phaseScale
                                            // Trimmed mean.
                                            sc = 0; ss = 0
                                            var m = 0
                                            for r in neighbourRows {
                                                let base = r * bins
                                                for b in b0...b1 {
                                                    let j = base + b
                                                    if j == index || v[j].isNaN { continue }
                                                    if abs(wrapSymmetric(v[j] - reference, half: vext)) > trim { continue }
                                                    sc += cs[j]; ss += sn[j]; m += 1
                                                }
                                            }
                                            if m >= max(2, options.minimumNeighbours / 2) {
                                                reference = atan2(ss, sc) / phaseScale
                                            }
                                            let deviation = wrapSymmetric(x - reference, half: vext)
                                            if abs(deviation) <= threshold { continue }
                                            guard parameters != nil else {
                                                out[index] = .nan
                                                flagOut[index] = 2
                                                continue
                                            }
                                            // Candidates.
                                            var bestHigh = (residual: Float.infinity, k: 0)
                                            var bestLow = (residual: Float.infinity, k: 0)
                                            for k in [-2, -1, 1, 2] {
                                                let rh = abs(wrapSymmetric(deviation + Float(k) * 2 * vh, half: vext))
                                                if rh < bestHigh.residual { bestHigh = (rh, k) }
                                                let rl = abs(wrapSymmetric(deviation + Float(k) * 2 * vl, half: vext))
                                                if rl < bestLow.residual { bestLow = (rl, k) }
                                            }
                                            if learnParity {
                                                if bestHigh.residual < accept && bestHigh.residual < 0.4 * bestLow.residual {
                                                    localVotes[ray % 2][0] += 1
                                                } else if bestLow.residual < accept && bestLow.residual < 0.4 * bestHigh.residual {
                                                    localVotes[ray % 2][1] += 1
                                                }
                                            }
                                            var chosen: (residual: Float, step: Float)
                                            switch rayFamily {
                                            case 1: chosen = (bestHigh.residual, Float(bestHigh.k) * 2 * vh)
                                            case -1: chosen = (bestLow.residual, Float(bestLow.k) * 2 * vl)
                                            default:
                                                chosen = bestHigh.residual <= bestLow.residual
                                                    ? (bestHigh.residual, Float(bestHigh.k) * 2 * vh)
                                                    : (bestLow.residual, Float(bestLow.k) * 2 * vl)
                                            }
                                            if chosen.residual <= accept && chosen.residual < 0.5 * abs(deviation) {
                                                out[index] = wrapSymmetric(x + chosen.step, half: vext)
                                                flagOut[index] = 1
                                            }
                                        }
                                    }
                                    if learnParity {
                                        voteLock.withLock {
                                            for p in 0..<2 { for f in 0..<2 { votes[p][f] += localVotes[p][f] } }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if learnParity {
                let evenHigh = votes[0][0] + votes[1][1]   // even rays high, odd rays low
                let oddHigh = votes[1][0] + votes[0][1]
                let total = evenHigh + oddHigh
                if total >= 20 {
                    if Double(evenHigh) >= 0.75 * Double(total) { parity = 0 }
                    else if Double(oddHigh) >= 0.75 * Double(total) { parity = 1 }
                }
                // Redo the first pass with the family restriction once it is known.
                if parity != nil && pass == 0 {
                    current = input
                    flags = [UInt8](repeating: 0, count: input.count)
                    let rerun = correctPass(input: input, geometry: geometry, vext: vext, vh: vh, vl: vl,
                                            threshold: threshold, accept: accept, trim: trim, parity: parity ?? 0,
                                            options: options)
                    current = rerun.values
                    flags = rerun.flags
                }
            }
        }
        // Flags must reflect the final difference to the input (a gate corrected and corrected back is untouched).
        var corrected = 0, removed = 0
        for i in 0..<input.count {
            if flags[i] == 2 { removed += 1; continue }
            if !input[i].isNaN && !current[i].isNaN && abs(current[i] - input[i]) > 1e-4 {
                flags[i] = 1
                corrected += 1
            } else if flags[i] == 1 {
                flags[i] = 0
            }
        }
        return Result(values: current, flags: flags, correctedGates: corrected, removedGates: removed,
                      validGates: validGates, highPRFRayParity: parity, parameters: parameters)
    }

    /// One pass with a known ray parity (used to redo the first pass once the parity is learned).
    private static func correctPass(input: [Float], geometry: SweepGeometry, vext: Float, vh: Float, vl: Float,
                                    threshold: Float, accept: Float, trim: Float, parity: Int,
                                    options: Options) -> (values: [Float], flags: [UInt8]) {
        let rays = geometry.rays, bins = geometry.bins
        let phaseScale = Float.pi / vext
        var out = input
        var flags = [UInt8](repeating: 0, count: input.count)
        var cosines = [Float](repeating: 0, count: input.count)
        var sines = [Float](repeating: 0, count: input.count)
        for i in 0..<input.count where !input[i].isNaN {
            cosines[i] = cos(input[i] * phaseScale)
            sines[i] = sin(input[i] * phaseScale)
        }
        out.withUnsafeMutableBufferPointer { o in
            flags.withUnsafeMutableBufferPointer { f in
                input.withUnsafeBufferPointer { v in
                    cosines.withUnsafeBufferPointer { cs in
                        sines.withUnsafeBufferPointer { sn in
                            parallelChunks(rays, minimumChunk: 4) { chunk in
                                for ray in chunk {
                                    var rows: [Int] = []
                                    for d in -options.windowRays...options.windowRays {
                                        if let r = geometry.neighbourRay(ray, d) { rows.append(r) }
                                    }
                                    let step = ray % 2 == parity ? 2 * vh : 2 * vl
                                    for bin in 0..<bins {
                                        let index = ray * bins + bin
                                        let x = v[index]
                                        if x.isNaN { continue }
                                        let b0 = max(0, bin - options.windowBins), b1 = min(bins - 1, bin + options.windowBins)
                                        var sc: Float = 0, ss: Float = 0, n = 0
                                        for r in rows {
                                            for b in b0...b1 {
                                                let j = r * bins + b
                                                if j == index || v[j].isNaN { continue }
                                                sc += cs[j]; ss += sn[j]; n += 1
                                            }
                                        }
                                        if n < options.minimumNeighbours { continue }
                                        var reference = atan2(ss, sc) / phaseScale
                                        sc = 0; ss = 0
                                        var m = 0
                                        for r in rows {
                                            for b in b0...b1 {
                                                let j = r * bins + b
                                                if j == index || v[j].isNaN { continue }
                                                if abs(wrapSymmetric(v[j] - reference, half: vext)) > trim { continue }
                                                sc += cs[j]; ss += sn[j]; m += 1
                                            }
                                        }
                                        if m >= max(2, options.minimumNeighbours / 2) { reference = atan2(ss, sc) / phaseScale }
                                        let deviation = wrapSymmetric(x - reference, half: vext)
                                        if abs(deviation) <= threshold { continue }
                                        var best = (residual: Float.infinity, k: 0)
                                        for k in [-2, -1, 1, 2] {
                                            let r = abs(wrapSymmetric(deviation + Float(k) * step, half: vext))
                                            if r < best.residual { best = (r, k) }
                                        }
                                        if best.residual <= accept && best.residual < 0.5 * abs(deviation) {
                                            o[index] = wrapSymmetric(x + Float(best.k) * step, half: vext)
                                            f[index] = 1
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return (out, flags)
    }
}
