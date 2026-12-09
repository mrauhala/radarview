import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// The CPU reference against closed-form expectations (no GPU).
@Suite struct VolumeReferenceTests {
    static let geometry = BeamGeometry.standard

    @Test func closedFormPointGeometry() {
        let volume = VolumeSynthetic.volume(field: { _ in 10 })
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        // Points on known beams: (r, θ) → (s, h) with BeamGeometry, back through the closed form.
        for (r, e) in [(1_000.0, 25.0), (50_000, 0.3), (150_000, 4.0), (249_000, 0.0), (30_000, 60.0), (100_000, -0.5)] {
            let s = Self.geometry.groundDistance(range: r, elevation: e)
            let h = Self.geometry.heightAboveAntenna(range: r, elevation: e)
            let p = reference.point(groundDistance: s, azimuth: 10, heightAboveAntenna: h)
            #expect(abs(p.slantRange - r) < 1e-6 * r, "r \(r) e \(e): \(p.slantRange)")
            #expect(abs(p.elevation - e * .pi / 180) < 1e-10, "r \(r) e \(e): \(p.elevation * 180 / .pi)")
            #expect(abs(reference.rayHeight(elevation: e * .pi / 180, groundDistance: s) - h) < 1e-6)
        }
    }

    /// In beam mode each sweep is its true band: at a given ground distance its bottom and top are where the
    /// rays at e ∓ b/2 pass (BeamGeometry), its centre on the e ray.
    @Test func beamBandsFollowBeamGeometry() {
        let volume = VolumeSynthetic.volume(field: { _ in 10 })
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        let b = 0.5
        for s in [20_000.0, 60_000, 120_000, 170_000] {
            for entry in [0, 3, 6, 9] {
                let e = reference.table.entries[entry]
                guard let rc = Self.geometry.slantRange(groundDistance: s, elevation: e.elevation), e.covers(slantRange: rc) else { continue }
                let centre = Self.geometry.heightAboveAntenna(range: rc, elevation: e.elevation)
                let bottom = Self.geometry.heightAboveAntenna(range: Self.geometry.slantRange(groundDistance: s, elevation: e.elevation - b)!,
                                                              elevation: e.elevation - b)
                let top = Self.geometry.heightAboveAntenna(range: Self.geometry.slantRange(groundDistance: s, elevation: e.elevation + b)!,
                                                           elevation: e.elevation + b)
                // Scan heights in 1 m steps around the expected band and find where the sweep is sampled.
                var lo = Double.infinity, hi = -Double.infinity
                var h = bottom - 400
                while h <= top + 400 {
                    let sample = reference.sample(reference.point(groundDistance: s, azimuth: 33.3, heightAboveAntenna: h), mode: .beam)
                    if sample.entry == entry, sample.state == .value { lo = min(lo, h); hi = max(hi, h) }
                    h += 1
                }
                // Overlapping neighbours take over at the midpoint; otherwise the band runs edge to edge.
                let neighbours = reference.table.bands[reference.table.bandIndex(slantRange: rc)].entries
                    .map { reference.table.entries[$0].elevation }.filter { $0 != e.elevation }
                let overlapBelow = neighbours.contains { $0 < e.elevation && $0 > e.elevation - 2 * b }
                let overlapAbove = neighbours.contains { $0 > e.elevation && $0 < e.elevation + 2 * b }
                if !overlapBelow { #expect(abs(lo - bottom) <= 1.5, "s \(s) entry \(entry): bottom \(lo) vs \(bottom)") }
                if !overlapAbove { #expect(abs(hi - top) <= 1.5, "s \(s) entry \(entry): top \(hi) vs \(top)") }
                #expect(lo < centre && centre < hi)
                // Thickness ≈ beam diameter / cos(elevation) at this range.
                if !overlapBelow, !overlapAbove {
                    let expected = Self.geometry.beamDiameter(range: rc, beamWidth: 1) / cos(e.elevation * .pi / 180)
                    #expect(abs((hi - lo) - expected) < 0.02 * expected + 3, "thickness \(hi - lo) vs \(expected)")
                }
            }
        }
    }

    @Test func coverageStates() {
        let volume = VolumeSynthetic.volume(field: { _ in 10 })
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        // Directly above the radar: cone of silence.
        #expect(reference.sample(reference.point(groundDistance: 100, azimuth: 0, heightAboveAntenna: 5_000), mode: .interpolated).state == .aboveBeams)
        // Far and low: below the lowest beam (0.3° − 0.5° = −0.2°: the bottom edge is below the antenna).
        #expect(reference.sample(reference.point(groundDistance: 200_000, azimuth: 0, heightAboveAntenna: -1_500), mode: .nearest).state == .belowBeams)
        // Above the 25° beam's top edge (25.5°) at 20 km: above.
        let s = 20_000.0
        let topEdge = reference.rayHeight(elevation: 25.5 * .pi / 180, groundDistance: s)
        #expect(reference.sample(reference.point(groundDistance: s, azimuth: 0, heightAboveAntenna: topEdge + 20), mode: .nearest).state == .aboveBeams)
        #expect(reference.sample(reference.point(groundDistance: s, azimuth: 0, heightAboveAntenna: topEdge - 20), mode: .nearest).state == .value)
        // Between 11° and 16° at 15 km (5° apart, 1° beams): a gap in beam mode, a value otherwise.
        let mid = reference.rayHeight(elevation: 13.5 * .pi / 180, groundDistance: 15_000)
        let p = reference.point(groundDistance: 15_000, azimuth: 0, heightAboveAntenna: mid)
        #expect(reference.sample(p, mode: .beam).state == .gap)
        #expect(reference.sample(p, mode: .nearest).state == .value)
        #expect(reference.sample(p, mode: .interpolated).state == .value)
        // Beyond every sweep's range.
        #expect(reference.sample(reference.point(groundDistance: 260_000, azimuth: 0, heightAboveAntenna: 3_000), mode: .beam).state == .outside)
        // Cone of silence at 8 km above the 8° low-PRF top edge but where 11° still reaches: inside the 11° beam.
        let h11 = reference.rayHeight(elevation: 11 * .pi / 180, groundDistance: 50_000)
        #expect(reference.sample(reference.point(groundDistance: 50_000, azimuth: 0, heightAboveAntenna: h11), mode: .beam).sweepIndex == 10)
        // At 100 km the 11°, 16°, 25° sweeps (≤ 84 km) are gone: above 8°'s top edge is outside coverage.
        let h8 = reference.rayHeight(elevation: 8.6 * .pi / 180, groundDistance: 100_000)
        #expect(reference.sample(reference.point(groundDistance: 100_000, azimuth: 0, heightAboveAntenna: h8), mode: .nearest).state == .aboveBeams)
    }

    /// A field depending only on height: the interpolated CAPPI is flat, i.e. equals f(altitude) everywhere
    /// inside the vertical coverage (up to the interpolation's curvature error and gate quantisation).
    @Test func heightOnlyFieldInterpolatesFlat() {
        let f: (Double) -> Double = { 40 - 4 * $0 / 1000 }
        let volume = VolumeSynthetic.volume(field: { f($0.height) })
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        var checked = 0
        var worst = 0.0
        for altitude in [1_000.0, 2_000, 4_000, 7_000] {
            for s in stride(from: 5_000.0, through: 240_000, by: 3_500) {
                for azimuth in [0.5, 97.3, 211.7] {
                    let sample = reference.sample(at: Sphere.destination(from: VolumeSynthetic.sitePoint, bearing: azimuth, distance: s),
                                                  altitude: altitude, mode: .interpolated)
                    // Between two sweeps (inside the outer half-beams the outer sweep's value stands, no extrapolation).
                    guard sample.state == .value, sample.upperSweepIndex != nil, let v = sample.value else { continue }
                    worst = max(worst, abs(v - f(altitude - 181)))
                    checked += 1
                }
            }
        }
        #expect(checked > 300)
        #expect(worst < 0.5, "worst deviation \(worst) dB")
    }

    @Test func perSweepGainAndOffset() throws {
        // Different encodings per sweep (as DMI VRAD): physical values must come out the same.
        let encodings: [MomentEncoding] = [MomentEncoding(gain: 0.5, offset: -32), MomentEncoding(gain: 0.01, offset: -327.68),
                                           MomentEncoding(gain: 0.1, offset: -100)]
        let field: VolumeSynthetic.Field = { 20 + $0.height / 1000 }
        let volume = VolumeSynthetic.volume(encoding: { encodings[$0 % 3] }, field: field)
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        for entry in reference.table.entries {
            let r = 30_100.0   // inside a gate of both spacings
            let p = reference.point(groundDistance: Self.geometry.groundDistance(range: r, elevation: entry.elevation), azimuth: 120.5,
                                    heightAboveAntenna: Self.geometry.heightAboveAntenna(range: r, elevation: entry.elevation))
            let sample = reference.sample(p, mode: .beam)
            // The sweep sampled (the duplicate 0.7° resolves to the finer one), at its gate centre.
            let sampled = try #require(sample.sweepIndex)
            #expect(volume.sweeps[sampled].elevation == entry.elevation)
            let step = volume.sweeps[sampled].rangeStep
            let centre = ((r / step).rounded(.down) + 0.5) * step
            let expected = 20 + Self.geometry.heightAboveAntenna(range: centre, elevation: entry.elevation) / 1000
            #expect(abs((sample.value ?? .nan) - expected) <= encodings[sampled % 3].gain / 2 + 1e-6,
                    "sweep \(sampled): \(String(describing: sample.value)) vs \(expected)")
        }
    }

    /// Two sweeps (0.5°, 1.5°), values set per sweep; points at fractions w of the way up between them.
    static func pair(_ quantity: Quantity, lower: Double?, upper: Double?) -> VolumeSamplerReference {
        let layouts = [VolumeSynthetic.Layout(elevation: 0.5, rangeStep: 500, bins: 200),
                       VolumeSynthetic.Layout(elevation: 2.5, rangeStep: 500, bins: 200)]
        let volume = VolumeSynthetic.volume(layouts, quantity: quantity, field: { $0.sweep == 0 ? lower : upper })
        return VolumeSamplerReference(volume: volume, quantity: quantity)
    }

    static func between(_ reference: VolumeSamplerReference, w: Double) -> VolumePolarPoint {
        let theta = (0.5 + 2 * w) * .pi / 180
        let r = 50_250.0
        let R = geometry.effectiveRadius
        let h = (r * r + R * R + 2 * r * R * sin(theta)).squareRoot() - R
        let s = R * asin(r * cos(theta) / (R + h))
        return reference.point(groundDistance: s, azimuth: 77.7, heightAboveAntenna: h)
    }

    @Test func sentinelsInInterpolation() {
        // Reflectivity: undetect is the floor (−32 dBZ) → fades; both undetect → undetect.
        let z = Self.pair(.dbzh, lower: 30, upper: nil)
        let half = z.sample(Self.between(z, w: 0.5), mode: .interpolated)
        #expect(half.state == .value && abs(half.value! - (-1)) < 0.02)
        #expect(half.sweepIndex == 0 && half.upperSweepIndex == 1 && abs(half.weight - 0.5) < 1e-9)
        let quarter = z.sample(Self.between(z, w: 0.25), mode: .interpolated)
        #expect(abs(quarter.value! - (30 + (-32 - 30) * 0.25)) < 0.02)
        let none = Self.pair(.dbzh, lower: nil, upper: nil)
        #expect(none.sample(Self.between(none, w: 0.4), mode: .interpolated).state == .undetect)
        // Nodata never becomes echo or a floor: the nearer sweep decides.
        let nodata = Self.pair(.dbzh, lower: 30, upper: .nan)
        #expect(nodata.sample(Self.between(nodata, w: 0.3), mode: .interpolated).value == 30)
        #expect(nodata.sample(Self.between(nodata, w: 0.7), mode: .interpolated).state == .nodata)
        // ZDR: undetect is a sentinel, not a floor.
        let zdr = Self.pair(.zdr, lower: 2, upper: nil)
        let low = zdr.sample(Self.between(zdr, w: 0.3), mode: .interpolated)
        #expect(low.state == .value && abs(low.value! - 2) < 0.01 && low.upperSweepIndex == nil)
        #expect(zdr.sample(Self.between(zdr, w: 0.7), mode: .interpolated).state == .undetect)
        // Both values: linear.
        let both = Self.pair(.zdr, lower: 2, upper: 4)
        #expect(abs(both.sample(Self.between(both, w: 0.3), mode: .interpolated).value! - 2.6) < 0.01)
        // Beyond the outer beams' edges: no extrapolation.
        let below = both.point(groundDistance: 50_000, azimuth: 77.7, heightAboveAntenna: -200)
        #expect(both.sample(below, mode: .interpolated).state == .belowBeams)
    }

    @Test func velocityIsNeverInterpolated() {
        let v = Self.pair(.vradh, lower: 10, upper: -10)
        var seen = Set<Double>()
        for w in stride(from: 0.0, through: 1.0, by: 0.05) {
            let sample = v.sample(Self.between(v, w: w), mode: .interpolated)
            #expect(sample.upperSweepIndex == nil)
            if let value = sample.value { seen.insert((value * 100).rounded() / 100) }
        }
        #expect(seen == [10, -10])
        // Hydrometeor classes and PHIDP likewise.
        let classes = Self.pair(.hclass, lower: 3, upper: 6)
        #expect([3.0, 6.0].contains { abs(classes.sample(Self.between(classes, w: 0.45), mode: .interpolated).value! - $0) < 0.01 })
        let phase = Self.pair(.phidp, lower: 10, upper: 350)
        #expect(abs(phase.sample(Self.between(phase, w: 0.45), mode: .interpolated).value! - 10) < 0.01)
    }

    @Test func columnProducts() {
        // Reflectivity 45 dBZ below 3 km above the antenna, undetect above.
        let volume = VolumeSynthetic.volume(field: { $0.height < 3_000 ? 45 : nil })
        let reference = VolumeSamplerReference(volume: volume, quantity: .dbzh)
        let s = 30_000.0, azimuth = 10.5
        let column = reference.column(groundDistance: s, azimuth: azimuth)
        #expect(column.count == 12)   // one gate per elevation group
        #expect(column.map(\.centre) == column.map(\.centre).sorted())
        let top = reference.echoTop(groundDistance: s, azimuth: azimuth, threshold: 20)
        let highestEcho = column.last { $0.value != nil }!
        let next = column.first { $0.centre > highestEcho.centre }!
        #expect(top.state == .value)
        #expect(abs(top.top! - (highestEcho.top + 181)) < 1e-6)
        #expect(abs(top.uncertainty! - (next.centre - highestEcho.centre)) < 1e-6)
        #expect(highestEcho.centre < 3_000 && next.centre >= 3_000)
        // VIL: Greene & Clark over the gates by hand.
        var expected = 0.0
        for (a, b) in zip(column, column.dropFirst()) {
            let za = a.value.map { pow(10, min($0, 56) / 10) } ?? 0, zb = b.value.map { pow(10, min($0, 56) / 10) } ?? 0
            if (za + zb) > 0 { expected += 3.44e-6 * pow((za + zb) / 2, 4.0 / 7.0) * (b.centre - a.centre) }
        }
        let vil = reference.vil(groundDistance: s, azimuth: azimuth)
        #expect(vil.state == .value && abs(vil.value! - expected) < 1e-9 && expected > 1)
        // Layer max of a layer above the echo: undetect.
        #expect(reference.layer(groundDistance: s, azimuth: azimuth, bottom: 6_000, top: 9_000, operator: .max).state == .undetect)
        #expect(reference.layer(groundDistance: s, azimuth: azimuth, bottom: 0, top: 2_000, operator: .max).value.map { abs($0 - 45) < 0.01 } == true)
        // Open top: echo in the highest sweep.
        let tall = VolumeSamplerReference(volume: VolumeSynthetic.volume(field: { _ in 30 }), quantity: .dbzh)
        let open = tall.echoTop(groundDistance: s, azimuth: azimuth, threshold: 20)
        #expect(open.state == .value && open.uncertainty == nil)
    }
}
