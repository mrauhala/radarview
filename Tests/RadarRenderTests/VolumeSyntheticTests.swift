import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// Synthetic volumes for the volume-sampling tests: FMI-like scan strategies with analytic fields defined
/// at the gate centres.
enum VolumeSynthetic {
    static let site = RadarSite(id: "test", name: "Test radar", latitude: 60.55, longitude: 24.5, height: 181)
    static let geometry = BeamGeometry.standard

    /// A sweep layout: elevation (deg), range step (m), bins.
    struct Layout {
        var elevation: Double
        var rangeStep: Double
        var bins: Int
        var nyquist: Double? = nil
    }

    /// FMI's strategy in file order: a 500 m low-PRF set and a 250 m Doppler set, 0.7° in both.
    static let fmi: [Layout] = [
        Layout(elevation: 0.3, rangeStep: 500, bins: 500, nyquist: 7.6),
        Layout(elevation: 0.7, rangeStep: 500, bins: 500, nyquist: 7.6),
        Layout(elevation: 1.5, rangeStep: 500, bins: 500, nyquist: 7.6),
        Layout(elevation: 3, rangeStep: 500, bins: 500, nyquist: 7.6),
        Layout(elevation: 5, rangeStep: 500, bins: 367, nyquist: 7.6),
        Layout(elevation: 8, rangeStep: 500, bins: 230, nyquist: 7.6),
        Layout(elevation: 0.7, rangeStep: 250, bins: 748, nyquist: 32),
        Layout(elevation: 2, rangeStep: 250, bins: 596, nyquist: 40),
        Layout(elevation: 4, rangeStep: 250, bins: 596, nyquist: 40),
        Layout(elevation: 6.5, rangeStep: 250, bins: 565, nyquist: 40),
        Layout(elevation: 11, rangeStep: 250, bins: 335, nyquist: 40),
        Layout(elevation: 16, rangeStep: 250, bins: 232, nyquist: 40),
        Layout(elevation: 25, rangeStep: 250, bins: 151, nyquist: 40),
    ]

    /// Where a gate centre is: ground distance, azimuth, east, north (m), height above the antenna (m).
    struct GateCentre {
        var sweep: Int
        var ray: Int
        var bin: Int
        var elevation: Double
        var slantRange: Double
        var groundDistance: Double
        var azimuth: Double
        var height: Double
        var east: Double { groundDistance * sin(azimuth * .pi / 180) }
        var north: Double { groundDistance * cos(azimuth * .pi / 180) }
    }

    /// A field: physical value (or nil = undetect, .nan = nodata) at a gate centre.
    typealias Field = (GateCentre) -> Double?

    /// Builds a volume of `quantity` from `layouts` (file order) and `field`. Rays are uniform, `rays` per sweep.
    /// `gain`/`offset` may differ per sweep (index → encoding).
    static func volume(_ layouts: [Layout] = fmi, rays: Int = 360, quantity: Quantity = .dbzh,
                       encoding: (Int) -> MomentEncoding = { _ in MomentEncoding(gain: 0.01, offset: -327.68) },
                       extra: [Quantity: (Int) -> MomentEncoding] = [:], beamWidth: Double = 1,
                       site: RadarSite = VolumeSynthetic.site, field: Field) -> RadarVolume {
        var sweeps: [Sweep] = []
        for (index, layout) in layouts.enumerated() {
            let az = Synthetic.uniformAzimuths(rays: rays)
            func plane(_ enc: MomentEncoding) -> PlaneBuffer {
                Synthetic.plane(rays: rays, bins: layout.bins) { ray, bin in
                    let r = (Double(bin) + 0.5) * layout.rangeStep
                    let gate = GateCentre(sweep: index, ray: ray, bin: bin, elevation: layout.elevation, slantRange: r,
                                          groundDistance: geometry.groundDistance(range: r, elevation: layout.elevation),
                                          azimuth: (Double(ray) + 0.5) * 360 / Double(rays),
                                          height: geometry.heightAboveAntenna(range: r, elevation: layout.elevation))
                    return code(field(gate), encoding: enc)
                }
            }
            var moments: [Quantity: Moment] = [:]
            let enc = encoding(index)
            moments[quantity] = Synthetic.moment(quantity, plane: plane(enc), gain: enc.gain, offset: enc.offset)
            for (q, e) in extra {
                let enc = e(index)
                moments[q] = Synthetic.moment(q, plane: plane(enc), gain: enc.gain, offset: enc.offset)
            }
            var sweep = Sweep(sourceIndex: index + 1, elevation: layout.elevation, rayCount: rays, binCount: layout.bins,
                              rangeStart: 0, rangeStep: layout.rangeStep, azimuthStart: az.start, azimuthStop: az.stop,
                              hasMeasuredAzimuths: true, nyquistVelocity: layout.nyquist, moments: moments)
            sweep.startTime = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 20)
            sweeps.append(sweep)
        }
        return RadarVolume(site: site, nominalTime: Date(timeIntervalSince1970: 1_800_000_000), sweeps: sweeps,
                           beamWidthH: beamWidth, beamWidthV: beamWidth)
    }

    static func code(_ value: Double?, encoding: MomentEncoding) -> UInt16 {
        guard let value else { return MomentEncoding.undetectCode }
        if value.isNaN { return MomentEncoding.nodataCode }
        let c = ((value - encoding.offset) / encoding.gain).rounded()
        return UInt16(max(1, min(65534, c)))
    }

    /// 720 × 2000 worst case: 13 sweeps at FMI's elevations, 125 m gates.
    static let worstCase: [Layout] = fmi.map { Layout(elevation: $0.elevation, rangeStep: 125, bins: 2000) }

    static let context: RenderContext? = try? RenderContext()

    static func gpu(_ volume: RadarVolume) throws -> GPUVolume {
        let context = try #require(context)
        return try GPUVolume.upload(volume, context: context)
    }

    static func sampler(_ volume: GPUVolume, quantity: Quantity = .dbzh, selection: SweepSelection = .all,
                        rules: VolumeSamplingRules? = nil) throws -> VolumeSampler {
        let device = try #require(context).device
        let sampler = VolumeSampler(volume: volume, quantity: quantity, selection: selection, rules: rules, device: device)
        return try #require(sampler)
    }

    static func renderer() throws -> VolumeRenderer {
        let context = try #require(context)
        return try VolumeRenderer(context: context)
    }

    static var sitePoint: GeoPoint { GeoPoint(latitude: site.latitude, longitude: site.longitude) }

    /// Nearest ray-boundary distance (m) of a direction at ground distance s (uniform rays).
    static func rayEdgeDistance(azimuth: Double, groundDistance s: Double, rays: Int = 360) -> Double {
        let w = 360 / Double(rays)
        let f = azimuth / w
        return abs(f - f.rounded()) * w * .pi / 180 * s
    }
}

/// GPU vs CPU comparison bookkeeping.
struct VolumeComparison: CustomStringConvertible {
    var checked = 0
    var skipped = 0
    var mismatches: [String] = []
    var states: [VolumeSampleState: Int] = [:]
    var worstValue = 0.0

    mutating func compare(gpu: SIMD4<Float>, cpu: VolumeSample, tolerance: Double, label: @autoclosure () -> String) {
        checked += 1
        states[cpu.state, default: 0] += 1
        let gpuState = Int32(gpu.y.rounded())
        var ok = gpuState == cpu.state.rawValue
        if ok, cpu.state == .value, let v = cpu.value {
            let d = abs(Double(gpu.x) - v)
            worstValue = max(worstValue, d)
            ok = d <= tolerance
        }
        if ok, cpu.entry >= 0 || cpu.state == .value {
            let code = Int(gpu.z.rounded())
            ok = code == cpu.entry + 64 * (cpu.upperEntry + 1)
        }
        if !ok {
            if mismatches.count < 12 {
                mismatches.append("\(label()) gpu \(gpu) cpu \(cpu.state) \(cpu.value.map { String($0) } ?? "-") e\(cpu.entry)/\(cpu.upperEntry) w\(cpu.weight)")
            } else {
                mismatches.append("")
            }
        }
    }

    var description: String {
        "checked \(checked), skipped \(skipped), mismatches \(mismatches.count), worst value Δ \(worstValue), states \(states.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key):\($0.value)" }) \(mismatches.prefix(6))"
    }
}

@Suite struct VolumeSyntheticTests {
    @Test func gateCentreGeometryMatchesBeamGeometry() {
        let volume = VolumeSynthetic.volume(field: { $0.height / 1000 })
        let moment = volume.sweeps[3].moments[.dbzh]!
        // Sweep 3 (3°), bin 200: centre at 100.25 km slant range.
        let h = BeamGeometry.standard.heightAboveAntenna(range: 100_250, elevation: 3)
        let v = moment.encoding.value(moment.plane[10, 200])!
        #expect(abs(v - h / 1000) < 0.01)
    }
}
