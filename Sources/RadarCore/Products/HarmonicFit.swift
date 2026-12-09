import Foundation

/// Least-squares fit of `V(az) = a0 + a1 cos az + b1 sin az [+ a2 cos 2az + b2 sin 2az]` (the VAD model,
/// Browning & Wexler 1968). Accumulate samples, then `solve()`.
struct HarmonicFit {
    let harmonics: Int          // 1 or 2
    var n = 0
    // Normal equations (upper triangle used), size 3 or 5.
    var ata = [Double](repeating: 0, count: 25)
    var atb = [Double](repeating: 0, count: 5)
    var sumSquares = 0.0
    /// Occupied 10° sectors (36 bits).
    var sectors: UInt64 = 0

    init(harmonics: Int = 1) {
        self.harmonics = harmonics
    }

    var size: Int { harmonics == 2 ? 5 : 3 }

    @inline(__always) static func basis(_ c: Double, _ s: Double, harmonics: Int) -> (Double, Double, Double, Double, Double) {
        harmonics == 2 ? (1, c, s, c * c - s * s, 2 * s * c) : (1, c, s, 0, 0)
    }

    /// Adds a sample at azimuth with precomputed cos/sin, azimuth in degrees for the sector coverage.
    @inline(__always) mutating func add(cos c: Double, sin s: Double, azimuth: Double, value: Double) {
        let b = Self.basis(c, s, harmonics: harmonics)
        @inline(__always) func component(_ i: Int) -> Double {
            switch i {
            case 0: b.0
            case 1: b.1
            case 2: b.2
            case 3: b.3
            default: b.4
            }
        }
        let m = size
        for i in 0..<m {
            let vi = component(i)
            atb[i] += vi * value
            for j in i..<m { ata[i * 5 + j] += vi * component(j) }
        }
        sumSquares += value * value
        n += 1
        let sector = min(35, max(0, Int(azimuth / 10)))
        sectors |= (1 << UInt64(sector))
    }

    /// Number of occupied 10° sectors.
    var coveredSectors: Int { sectors.nonzeroBitCount }

    /// Largest run of empty 10° sectors, degrees (cyclic).
    var largestGap: Double {
        if sectors == 0 { return 360 }
        var best = 0, run = 0
        for k in 0..<72 {
            if sectors & (1 << UInt64(k % 36)) == 0 { run += 1; best = max(best, run) } else { run = 0 }
        }
        return Double(min(best, 36)) * 10
    }

    /// Coefficients [a0, a1, b1, (a2, b2)] or nil when singular / too few samples.
    func solve() -> [Double]? {
        let m = size
        guard n >= m + 2 else { return nil }
        var a = [Double](repeating: 0, count: m * (m + 1))
        for i in 0..<m {
            for j in 0..<m { a[i * (m + 1) + j] = i <= j ? ata[i * 5 + j] : ata[j * 5 + i] }
            a[i * (m + 1) + m] = atb[i]
        }
        // Gaussian elimination with partial pivoting.
        for col in 0..<m {
            var pivot = col
            for r in (col + 1)..<m where abs(a[r * (m + 1) + col]) > abs(a[pivot * (m + 1) + col]) { pivot = r }
            if abs(a[pivot * (m + 1) + col]) < 1e-9 * Double(n) { return nil }
            if pivot != col {
                for k in 0...m { a.swapAt(col * (m + 1) + k, pivot * (m + 1) + k) }
            }
            let p = a[col * (m + 1) + col]
            for r in 0..<m where r != col {
                let f = a[r * (m + 1) + col] / p
                if f == 0 { continue }
                for k in col...m { a[r * (m + 1) + k] -= f * a[col * (m + 1) + k] }
            }
        }
        return (0..<m).map { a[$0 * (m + 1) + m] / a[$0 * (m + 1) + $0] }
    }

    /// Model value at an azimuth (cos/sin given).
    @inline(__always) static func evaluate(_ coefficients: [Double], cos c: Double, sin s: Double) -> Double {
        var v = coefficients[0] + coefficients[1] * c + coefficients[2] * s
        if coefficients.count >= 5 { v += coefficients[3] * (c * c - s * s) + coefficients[4] * (2 * s * c) }
        return v
    }
}
