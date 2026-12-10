import Foundation
import RadarModel
@testable import RadarCore

/// Test support for the dealiasing measurements (`DealiasMetrics`, `RADARVIEW_DEALIAS_PREVREF`, variants
/// `motion=xcorr` and `fgecho`); not in RadarCore, because neither use of it improved the dealiasing on the fixtures.
/// The mean motion of the echo between two volumes of one radar: the shift that best overlays the previous lowest
/// reflectivity sweep on the current one (cross-correlation on a 1 km grid around the radar; one vector for the
/// whole echo, as TREC with a single box).
enum EchoMotion {
    struct Estimate: Sendable, Hashable {
        /// Echo motion, m/s.
        var motion: WindVector
        /// Correlation of the two fields at that shift, and at no shift.
        var correlation: Double
        var correlationAtRest: Double
        /// Grid cells (1 km²) with echo in both fields at that shift.
        var cells: Int
    }

    struct Options: Sendable, Hashable {
        /// Fastest motion searched (m/s).
        var maximumSpeed: Double = 40
        /// Echo threshold (dBZ); stronger echo is capped at `cap` so that a few cores do not decide alone.
        var threshold: Double = 15
        var cap: Double = 55
        /// Ground ranges used (m): near range is mostly clutter, which does not move.
        var minimumRange: Double = 15_000
        var maximumRange: Double = 150_000
        /// Grid cell (m).
        var cell: Double = 1000
        /// Least correlation and echo cells for an estimate.
        var minimumCorrelation: Double = 0.5
        var minimumCells: Int = 300
        /// Seconds between the volumes.
        var maximumAge: Double = 900
        init() {}
    }

    /// The echo motion from `previous` to `current` (the lowest sweep with DBZH, or TH, within 0.3° in both), or nil
    /// when there is too little echo, the volumes are too far apart, or no shift correlates well.
    static func estimate(previous: RadarVolume, current: RadarVolume, options: Options = Options(),
                                beam: BeamGeometry = .standard) -> Estimate? {
        let age = current.nominalTime.timeIntervalSince(previous.nominalTime)
        guard age > 0, age <= options.maximumAge else { return nil }
        func lowest(_ volume: RadarVolume) -> (Sweep, Moment)? {
            volume.sweeps.filter { $0.elevation > -1 }.sorted { $0.elevation < $1.elevation }.lazy.compactMap { s in
                (s.moments[.dbzh] ?? s.moments[Quantity("TH")]).map { (s, $0) }
            }.first
        }
        guard let (ps, pm) = lowest(previous), let (cs, cm) = lowest(current), abs(ps.elevation - cs.elevation) <= 0.3
        else { return nil }
        let half = Int((options.maximumRange / options.cell).rounded(.up))
        let n = 2 * half + 1
        func grid(_ sweep: Sweep, _ moment: Moment) -> [Float] {
            let geometry = SweepGeometry(sweep)
            let values = moment.physicalValues()
            var out = [Float](repeating: .nan, count: n * n)
            for j in 0..<n {
                let y = Double(j - half) * options.cell
                for i in 0..<n {
                    let x = Double(i - half) * options.cell
                    let ground = (x * x + y * y).squareRoot()
                    guard ground >= options.minimumRange, ground <= options.maximumRange else { continue }
                    var az = atan2(x, y) * 180 / .pi
                    if az < 0 { az += 360 }
                    guard let r = beam.slantRange(groundDistance: ground, elevation: sweep.elevation),
                          let b = geometry.bin(slantRange: r), let ray = geometry.ray(azimuth: az) else { continue }
                    let v = values[ray * geometry.bins + b]
                    // No echo (undetect or nodata inside the scanned range) counts as 0.
                    out[j * n + i] = v.isNaN || Double(v) < options.threshold ? 0 : Float(min(Double(v), options.cap) - options.threshold + 1)
                }
            }
            return out
        }
        let a = grid(ps, pm), b = grid(cs, cm)
        let reach = Int((options.maximumSpeed * age / options.cell).rounded(.up))
        // Correlation of a(x) with b(x + shift), over cells both cover where either has echo.
        func correlation(_ dx: Int, _ dy: Int) -> (Double, Int) {
            var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
            var count = 0, both = 0
            for j in max(0, -dy)..<min(n, n - dy) {
                for i in max(0, -dx)..<min(n, n - dx) {
                    let p = a[j * n + i], q = b[(j + dy) * n + i + dx]
                    if p.isNaN || q.isNaN || (p == 0 && q == 0) { continue }
                    let x = Double(p), y = Double(q)
                    sa += x; sb += y; saa += x * x; sbb += y * y; sab += x * y
                    count += 1
                    if p > 0 && q > 0 { both += 1 }
                }
            }
            guard count > 10 else { return (-1, 0) }
            let c = Double(count)
            let va = saa - sa * sa / c, vb = sbb - sb * sb / c
            guard va > 0, vb > 0 else { return (-1, 0) }
            return ((sab - sa * sb / c) / (va * vb).squareRoot(), both)
        }
        // Coarse search every 2 cells, then every cell around the best.
        var best = (dx: 0, dy: 0, c: -2.0, cells: 0)
        for dy in stride(from: -reach, through: reach, by: 2) {
            for dx in stride(from: -reach, through: reach, by: 2) where dx * dx + dy * dy <= reach * reach {
                let (c, cells) = correlation(dx, dy)
                if c > best.c { best = (dx, dy, c, cells) }
            }
        }
        var table: [Int: Double] = [:]
        let coarse = best
        for dy in (coarse.dy - 2)...(coarse.dy + 2) {
            for dx in (coarse.dx - 2)...(coarse.dx + 2) {
                let (c, cells) = correlation(dx, dy)
                table[dy * 10_000 + dx] = c
                if c > best.c { best = (dx, dy, c, cells) }
            }
        }
        guard best.c >= options.minimumCorrelation, best.cells >= options.minimumCells else { return nil }
        // Sub-cell peak: a parabola through the best and its neighbours on each axis.
        func value(_ dx: Int, _ dy: Int) -> Double { table[dy * 10_000 + dx] ?? correlation(dx, dy).0 }
        func vertex(_ minus: Double, _ centre: Double, _ plus: Double) -> Double {
            let d = minus - 2 * centre + plus
            return d < 0 ? max(-0.5, min(0.5, 0.5 * (minus - plus) / d)) : 0
        }
        let fx = vertex(value(best.dx - 1, best.dy), best.c, value(best.dx + 1, best.dy))
        let fy = vertex(value(best.dx, best.dy - 1), best.c, value(best.dx, best.dy + 1))
        let motion = WindVector(u: (Double(best.dx) + fx) * options.cell / age, v: (Double(best.dy) + fy) * options.cell / age)
        return Estimate(motion: motion, correlation: best.c, correlationAtRest: correlation(0, 0).0, cells: best.cells)
    }
}
