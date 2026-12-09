import Foundation
import RadarCore
import Testing

/// Synthetic sweeps and volumes for the product tests, and the convective-case fixture paths.
enum Synthetic {
    static let site = RadarSite(id: "test", name: "Test", latitude: 61.9, longitude: 25.0, height: 100)
    static let time = utc(2021, 6, 22, 14, 0)

    /// Value of a gate: nil = nodata, −∞ = undetect.
    typealias Field = (_ azimuth: Double, _ range: Double, _ elevation: Double) -> Double?

    /// Encodes `field` on a uniform sweep (ray i centred at i + 0.5 times the ray width).
    static func moment(_ quantity: Quantity, rays: Int, bins: Int, rangeStart: Double = 0, rangeStep: Double,
                       elevation: Double, encoding: MomentEncoding = DerivedEncoding.velocity,
                       field: Field) -> Moment {
        var values = [Float](repeating: MomentEncoder.nodata, count: rays * bins)
        for ray in 0..<rays {
            let azimuth = (Double(ray) + 0.5) * 360 / Double(rays)
            for bin in 0..<bins {
                let r = rangeStart + (Double(bin) + 0.5) * rangeStep
                guard let v = field(azimuth, r, elevation) else { continue }
                values[ray * bins + bin] = v == -.infinity ? MomentEncoder.undetect : Float(v)
            }
        }
        return MomentEncoder.encode(values, rays: rays, bins: bins, quantity: quantity, encoding: encoding)
    }

    static func sweep(elevation: Double, rays: Int = 360, bins: Int, rangeStep: Double, rangeStart: Double = 0,
                      nyquist: Double? = nil, highPRF: Double? = nil, lowPRF: Double? = nil,
                      startTime: Date? = nil, endTime: Date? = nil, firstRayIndex: Int = 0,
                      moments: [Quantity: Moment] = [:]) -> Sweep {
        let width = 360 / Float(rays)
        return Sweep(sourceIndex: 1, elevation: elevation, rayCount: rays, binCount: bins, rangeStart: rangeStart,
                     rangeStep: rangeStep, azimuthStart: (0..<rays).map { Float($0) * width },
                     azimuthStop: (0..<rays).map { Float($0 + 1) * width }, hasMeasuredAzimuths: true,
                     firstRayIndex: firstRayIndex, startTime: startTime, endTime: endTime,
                     nyquistVelocity: nyquist, highPRF: highPRF, lowPRF: lowPRF, moments: moments)
    }

    static func volume(_ sweeps: [Sweep], site: RadarSite = Synthetic.site, time: Date = Synthetic.time,
                       wavelength: Double = 5.3, beamWidth: Double = 1.0) -> RadarVolume {
        var numbered = sweeps
        for i in numbered.indices { numbered[i].sourceIndex = i + 1 }
        return RadarVolume(site: site, nominalTime: time, sweeps: numbered, wavelength: wavelength,
                           beamWidthH: beamWidth, beamWidthV: beamWidth)
    }

    /// Folds `v` into [−ni, ni).
    static func fold(_ v: Double, nyquist ni: Double) -> Double {
        var x = (v + ni).truncatingRemainder(dividingBy: 2 * ni)
        if x < 0 { x += 2 * ni }
        return x - ni
    }

    /// Plane coordinates (m, x east, y north) of a gate centre, 4/3-earth ground distance.
    static func xy(_ azimuth: Double, _ range: Double, _ elevation: Double) -> (x: Double, y: Double) {
        let s = BeamGeometry.standard.groundDistance(range: range, elevation: elevation)
        return (s * sin(azimuth * .pi / 180), s * cos(azimuth * .pi / 180))
    }

    static func height(_ range: Double, _ elevation: Double) -> Double {
        BeamGeometry.standard.heightAboveAntenna(range: range, elevation: elevation) + site.height
    }

    /// Radial velocity of a horizontal wind field `wind(x, y, h)` at a gate.
    static func radial(_ wind: @escaping (Double, Double, Double) -> WindVector) -> Field {
        { azimuth, range, elevation in
            let p = xy(azimuth, range, elevation)
            return wind(p.x, p.y, height(range, elevation)).radialComponent(azimuth: azimuth, elevation: elevation)
        }
    }

    /// Rankine vortex centred at (cx, cy) with core radius `radius`, peak tangential speed `vmax`
    /// (positive = cyclonic, counter-clockwise) on a uniform background.
    static func rankine(cx: Double, cy: Double, radius: Double, vmax: Double,
                        background: WindVector = WindVector(u: 0, v: 0)) -> (Double, Double, Double) -> WindVector {
        { x, y, _ in
            let dx = x - cx, dy = y - cy
            let d = (dx * dx + dy * dy).squareRoot()
            guard d > 1e-6 else { return background }
            let vt = d <= radius ? vmax * d / radius : vmax * radius / d
            return WindVector(u: background.u - vt * dy / d, v: background.v + vt * dx / d)
        }
    }

    /// Deterministic pseudo-random numbers in [0, 1).
    struct Random {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func normal() -> Double {
            let u = max(next(), 1e-12), v = next()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    /// Fraction of gates where `moment` is within `tolerance` of `truth` (gates with a value in both).
    static func agreement(_ moment: Moment, truth: Field, elevation: Double, rangeStart: Double = 0,
                          rangeStep: Double, tolerance: Double) -> (fraction: Double, count: Int) {
        let rays = moment.plane.rays, bins = moment.plane.bins
        var n = 0, ok = 0
        for ray in 0..<rays {
            let azimuth = (Double(ray) + 0.5) * 360 / Double(rays)
            for bin in 0..<bins {
                guard let v = moment.encoding.value(moment.plane[ray, bin]),
                      let t = truth(azimuth, rangeStart + (Double(bin) + 0.5) * rangeStep, elevation),
                      t.isFinite else { continue }
                n += 1
                if abs(v - t) <= tolerance { ok += 1 }
            }
        }
        return (n > 0 ? Double(ok) / Double(n) : 0, n)
    }
}

/// Real convective cases (not committed): `Fixtures/fmi-convective`, `fmi-supercell-2009`, `fmi-ahti-2021`.
enum ProductFixtures {
    static func url(_ directory: String, _ name: String) -> URL {
        Fixtures.root.appendingPathComponent(directory).appendingPathComponent(name)
    }
    static func exists(_ directory: String, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(directory, name).path)
    }
    static let fivih = Fixtures.fmi("202612081810_fivih_PVOL.h5")
    static let hasFivih = FileManager.default.fileExists(atPath: fivih.path)
    static let paula = url("fmi-convective", "202106221400_fiuta_PVOL.h5")
    static let hasPaula = exists("fmi-convective", "202106221400_fiuta_PVOL.h5")
    static let ahti = url("fmi-ahti-2021", "202106211140_fiuta_PVOL.h5")
    static let hasAhti = exists("fmi-ahti-2021", "202106211140_fiuta_PVOL.h5")
    static let hasSupercell = exists("fmi-supercell-2009", "200906281500_fikuo_PVOL.h5")
    static func all(_ directory: String) -> [URL] {
        let d = Fixtures.root.appendingPathComponent(directory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
        return names.filter { $0.hasSuffix(".h5") }.sorted().map { d.appendingPathComponent($0) }
    }
    static let missing: Comment = "Convective-case fixtures not found under Fixtures/"
    #if DEBUG
    static let release = false
    #else
    static let release = true
    #endif
}

/// Median wall time of `body` over `runs` (after one warm-up), printed in the benchmark format.
@discardableResult
func productBenchmark<T>(_ label: String, runs: Int = 7, _ body: () throws -> T) rethrows -> T {
    var result = try body()
    var times: [Double] = []
    for _ in 0..<runs {
        let start = ContinuousClock.now
        result = try body()
        let e = ContinuousClock.now - start
        times.append(Double(e.components.attoseconds) / 1e15 + Double(e.components.seconds) * 1e3)
    }
    times.sort()
    #if DEBUG
    let configuration = "debug"
    #else
    let configuration = "release"
    #endif
    print(String(format: "[benchmark %@] %@: min %.2f ms, median %.2f ms (%d runs)", configuration, label, times[0],
                 times[times.count / 2], runs))
    return result
}
