import Foundation
import RadarCore
import RadarModel

/// The adaptive colour range of a derived velocity (VRADDH, SRV): the 99th percentile of |V| over the sweep's gates
/// with echo, rounded up to a tidy step, at least ±8 m/s, at most ±100 m/s.
///
/// The field's maximum (what `DerivedEncoding.velocityLimit` records, so that nothing is clipped) is the wrong
/// measure for colours: one bad gate stretches the scale (fikan 2026-08-16 13:30 0.3°: ±56 m/s from a few
/// unresolved gates while the convergence line lives at 3–8 m/s), and the ±32 floor hid weak flow altogether. A
/// percentile over echo gates (reflectivity ≥ 12 dBZ where the sweep has one; clear-air and noise gates left out)
/// follows the bulk of the storm's flow instead, so the same rule gives ±16 on slow summer convection and ±40…±64 on
/// a bow echo or a tornadic supercell. Gates beyond the range keep the scale's extend colours, so they stay visible
/// as "faster than the scale".
enum VelocityRange {
    static let percentile = 0.99
    /// Reflectivity of the gates counted (dBZ).
    static let echoThreshold = 12.0
    /// Dealiasing confidence (VCONF, %) of the derived gates counted.
    static let minimumConfidence = 50.0
    static let floor = 8.0
    static let cap = 100.0
    /// Fewer gates than this (with echo, else valid at all): no estimate (the encoding's range is used).
    static let minimumGates = 300
    /// The ranges the scale snaps to (m/s): round numbers whose colour-bar ticks read well.
    static let steps: [Double] = [8, 10, 12, 16, 20, 24, 32, 40, 48, 56, 64, 80, 100]

    /// `magnitude` rounded up to the next step, within `floor`…`cap`.
    static func tidy(_ magnitude: Double) -> Double {
        guard magnitude.isFinite else { return cap }
        return steps.first { $0 >= magnitude - 1e-9 } ?? cap
    }

    /// The `q` quantile of the magnitudes counted in `histogram` (bin i holds |V| in [i·width, (i+1)·width)); the
    /// upper edge of the bin where the cumulative count reaches q. Nil when empty.
    static func quantile(_ histogram: [Int], binWidth: Double, q: Double) -> Double? {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return nil }
        let target = Int((q * Double(total)).rounded(.up))
        var cumulative = 0
        for (i, n) in histogram.enumerated() {
            cumulative += n
            if cumulative >= max(1, target) { return Double(i + 1) * binWidth }
        }
        return Double(histogram.count) * binWidth
    }

    /// The tidy range of `values` (m/s, any sign): the q quantile of |v| rounded up; nil below `minimumGates`.
    static func limit(of values: [Double], q: Double = percentile) -> Double? {
        var histogram = [Int](repeating: 0, count: Int(cap / binWidth) + 1)
        var n = 0
        for v in values where v.isFinite {
            histogram[min(histogram.count - 1, Int(abs(v) / binWidth))] += 1
            n += 1
        }
        guard n >= minimumGates, let m = quantile(histogram, binWidth: binWidth, q: q) else { return nil }
        return tidy(m)
    }

    static let binWidth = 0.1

    /// The reflectivity quantities that mark echo, in order of preference.
    static let echoQuantities = ["DBZH", "DBZHC", "TH", "DBZ"].map { Quantity($0) }

    /// The robust limit of `quantity` on `sweep` (nil: too few gates, or the quantity is missing).
    static func limit(of quantity: Quantity, sweep: Sweep, q: Double = percentile) -> Double? {
        guard let moment = sweep.moments[quantity] else { return nil }
        let plane = moment.plane
        let encoding = moment.encoding
        // The echo mask: a reflectivity of the same gates (every moment of an ODIM dataset shares them).
        let echo = echoQuantities.lazy.compactMap { sweep.moments[$0] }
            .first { $0.plane.rays == plane.rays && $0.plane.bins == plane.bins }
        // Codes of the echo threshold and above (codes increase with value: gain > 0).
        let echoCode: UInt16? = echo.flatMap { e in
            guard e.encoding.gain > 0 else { return nil }
            let c = ((echoThreshold - e.encoding.offset) / e.encoding.gain).rounded(.up)
            return UInt16(max(1, min(65534, c)))
        }
        // Dealiased gates the dealiaser could not vouch for (VCONF below its "unresolved" mark) are left out: a patch
        // unfolded the wrong way is exactly the outlier that stretched the old scale.
        let confidence = sweep.moments[.dealiasingConfidence].flatMap { c -> (UnsafeBufferPointer<UInt16>, UInt16)? in
            guard moment.sourceEncoding.dataType == "derived", c.plane.rays == plane.rays, c.plane.bins == plane.bins,
                  c.encoding.gain > 0 else { return nil }
            let code = ((minimumConfidence - c.encoding.offset) / c.encoding.gain).rounded(.up)
            return (c.plane.samples, UInt16(max(1, min(65534, code))))
        }
        var withEcho = [Int](repeating: 0, count: Int(cap / binWidth) + 1)
        var all = withEcho
        var echoCount = 0, allCount = 0
        let samples = plane.samples
        let echoSamples = echo?.plane.samples
        let echoEncoding = echo?.encoding
        let last = withEcho.count - 1
        for i in 0..<samples.count {
            guard let v = encoding.value(samples[i]) else { continue }
            if let (codes, minimum) = confidence {
                let c = codes[i]
                if c < minimum || c == MomentEncoding.nodataCode { continue }
            }
            let bin = min(last, Int(abs(v) / binWidth))
            all[bin] += 1
            allCount += 1
            if let echoSamples, let echoCode, let echoEncoding {
                let z = echoSamples[i]
                if z >= echoCode, z != MomentEncoding.nodataCode, !echoEncoding.isRangeFolded(z) {
                    withEcho[bin] += 1
                    echoCount += 1
                }
            }
        }
        // Too little echo (clear air, a quiet day): every valid gate.
        let useEcho = echoCount >= minimumGates
        guard (useEcho ? echoCount : allCount) >= minimumGates,
              let m = quantile(useEcho ? withEcho : all, binWidth: binWidth, q: q) else { return nil }
        return tidy(m)
    }

    // MARK: Loops

    /// One range for the frames of a loop, from their own limits: the robust maximum — the 90th percentile by
    /// nearest rank, which is the largest for up to 9 frames and leaves out the top one or two of 10–20 (one frame
    /// stretched by unresolved gates does not set the loop's scale). Nil without frames.
    static func loopLimit(_ limits: [Double]) -> Double? {
        let sorted = limits.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let rank = Int((0.9 * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }

    // MARK: Cache

    /// One result per plane (a volume's planes never change; the analysis replaces a volume with new planes).
    private struct Entry {
        weak var plane: PlaneBuffer?
        var limit: Double?
    }

    private struct Key: Hashable {
        var plane: ObjectIdentifier
        var quantity: Quantity
    }

    private static var cache: [Key: Entry] = [:]

    /// `limit(of:sweep:)`, computed once per plane (a 360 × 2000 sweep takes about a millisecond).
    static func cachedLimit(of quantity: Quantity, sweep: Sweep) -> Double? {
        guard let plane = sweep.moments[quantity]?.plane else { return nil }
        let key = Key(plane: ObjectIdentifier(plane), quantity: quantity)
        if let entry = cache[key], entry.plane === plane { return entry.limit }
        let value = limit(of: quantity, sweep: sweep)
        if cache.count > 2048 { cache = cache.filter { $0.value.plane != nil } }
        cache[key] = Entry(plane: plane, limit: value)
        return value
    }
}
