import Foundation
import RadarModel
import simd

/// What the pointer hits in the 3D view.
public struct Volume3DPick: Sendable, Hashable {
    /// East, north, altitude (true metres).
    public var position: SIMD3<Double>
    /// The exact sample there (CPU reference), nil on the ground.
    public var sample: VolumeSample?
    /// False when the ray met nothing visible and stopped on the ground.
    public var isVolumeHit: Bool
}

/// CPU reference ray march with the exact sampler and the same transfer function, clipping and sample lattice
/// as the GPU: the first point where the accumulated opacity reaches one half (DVR), the first isosurface
/// crossing, or the projected extreme (MIP). Falls back to the ground inside the region.
public enum Volume3DPicker {
    public static func pick(geometry g: Volume3DGeometry, pixel: SIMD2<Double>, parameters p: Volume3DParameters,
                            sampler: VolumeSampler, scale: ColorScale, clipPlane: ClipPlane3D?,
                            mask: VolumeSampler? = nil) -> Volume3DPick? {
        let reference = sampler.reference
        let maskField = mask.map { m in { (q: SIMD3<Double>) in sample(q, reference: m.reference, mode: p.sampling) } }
        return pick(geometry: g, pixel: pixel, parameters: p, quantity: sampler.quantity,
                    floor: reference.table.rules.undetectFloor, scale: scale, clipPlane: clipPlane,
                    field: { q in sample(q, reference: reference, mode: p.sampling) }, mask: maskField)
    }

    /// The same march over any field given in the view's true space (east, north from the view's site, altitude MSL):
    /// composites pass their CPU reference.
    public static func pick(geometry g: Volume3DGeometry, pixel: SIMD2<Double>, parameters p: Volume3DParameters,
                            quantity: Quantity, floor: Double?, scale: ColorScale, clipPlane: ClipPlane3D?,
                            field: (SIMD3<Double>) -> VolumeSample,
                            mask: ((SIMD3<Double>) -> VolumeSample)? = nil) -> Volume3DPick? {
        let (o, d) = g.ray(atPixel: pixel)
        let region = g.region
        var low = region.minimum, high = region.maximum
        if let f = p.floor { low.z = max(low.z, f) }
        if let c = p.ceiling { high.z = min(high.z, c) }
        let preset = p.transferPreset(for: quantity)

        if var interval = g.boxInterval(origin: o, direction: d, minimum: g.world(low), maximum: g.world(high)) {
            var cut = false
            if let plane = clipPlane {
                let nw = SIMD3(plane.normal.x, plane.normal.y, plane.normal.z / g.exaggeration)
                let n = nw / simd_length(nw)
                let offset = -simd_dot(n, g.world(plane.point))
                let dn = simd_dot(n, d), on = simd_dot(n, o) + offset
                if abs(dn) < 1e-12 {
                    if on < 0 { interval = 1...0.5 }
                } else {
                    let tp = -on / dn
                    if dn > 0 {
                        if tp > interval.lowerBound { interval = tp...max(tp, interval.upperBound); cut = true }
                    } else {
                        interval = interval.lowerBound...max(interval.lowerBound, min(interval.upperBound, tp))
                    }
                }
            }
            if interval.upperBound > interval.lowerBound,
               let hit = march(o: o, d: d, interval: interval, cut: cut, geometry: g, parameters: p, preset: preset,
                               quantity: quantity, floor: floor, field: field, scale: scale,
                               mask: preset.echoMask.flatMap { t in mask.map { ($0, t) } }) {
                return hit
            }
        }
        if let ground = Volume3DGeometry.groundHit(origin: o, direction: d) {
            let q = g.trueSpace(ground)
            if q.x >= region.minimum.x, q.x <= region.maximum.x, q.y >= region.minimum.y, q.y <= region.maximum.y {
                return Volume3DPick(position: SIMD3(q.x, q.y, 0), sample: nil, isVolumeHit: false)
            }
        }
        return nil
    }

    static func sample(_ q: SIMD3<Double>, reference: VolumeSamplerReference, mode: VolumeSamplingMode) -> VolumeSample {
        let s = (q.x * q.x + q.y * q.y).squareRoot()
        guard s <= reference.table.maxGroundReach else { return .outside }
        var azimuth = atan2(q.x, q.y) * 180 / .pi
        if azimuth < 0 { azimuth += 360 }
        let point = reference.point(groundDistance: s, azimuth: azimuth, heightAboveAntenna: q.z - reference.table.antennaHeight)
        return reference.sample(point, mode: mode)
    }

    private static func march(o: SIMD3<Double>, d: SIMD3<Double>, interval: ClosedRange<Double>, cut: Bool, geometry g: Volume3DGeometry,
                              parameters p: Volume3DParameters, preset: TransferPreset, quantity: Quantity, floor: Double?,
                              field: (SIMD3<Double>) -> VolumeSample,
                              scale: ColorScale, mask: ((SIMD3<Double>) -> VolumeSample, Double)?) -> Volume3DPick? {
        let dims = p.quality.dimensions
        let size = g.world(g.region.maximum) - g.world(g.region.minimum)
        let dv = d * SIMD3(Double(dims.x), Double(dims.y), Double(dims.z)) / size
        let dt = 1 / simd_length(dv)
        let trueStep = simd_length(SIMD3(d.x, d.y, d.z / g.exaggeration)) * dt
        let exponent = trueStep / Volume3DRenderer.referenceLength(g.region)
        let lookup = OpacityLookup(table: preset.opacityTable(scale: scale, shift: p.opacityShift, gain: p.opacityGain), scale: scale)
        let floorValue = BrickCoding.coding(for: quantity, floor: floor).lo
        func at(_ t: Double) -> (SIMD3<Double>, VolumeSample) {
            let q = g.trueSpace(o + d * t)
            var s = field(q)
            // Outside the reflectivity mask the field counts as absent.
            if let (m, threshold) = mask, s.value != nil, (m(q).value ?? -.infinity) < threshold {
                s.value = nil
                s.state = .undetect
            }
            return (q, s)
        }
        func hit(_ t: Double) -> Volume3DPick {
            let (q, s) = at(t)
            return Volume3DPick(position: q, sample: s, isVolumeHit: true)
        }
        if cut, p.mode != .mip, let v = at(interval.lowerBound + 1e-3 * dt).1.value, scale.color(for: v).a > 0 {
            return hit(interval.lowerBound)
        }
        let steps = min(4096, Int((interval.upperBound - interval.lowerBound) / dt) + 1)
        let start = interval.lowerBound + 0.5 * dt
        switch p.mode {
        case .dvr:
            var alpha = 0.0
            for k in 0..<steps {
                let t = start + Double(k) * dt
                guard let v = at(t).1.value else { continue }
                let a = min(0.999, lookup.opacity(v))
                guard a > 0 else { continue }
                alpha += (1 - alpha) * (1 - pow(1 - a, exponent))
                if alpha >= 0.5 { return hit(t) }
            }
        case .mip:
            let minimum = QuantityFamily(quantity) == .correlation
            var best: (t: Double, v: Double)?
            for k in 0..<steps {
                let t = start + Double(k) * dt
                guard let v = at(t).1.value else { continue }
                if best == nil || (minimum ? v < best!.v : v > best!.v) { best = (t, v) }
            }
            if let best, lookup.opacity(best.v) > 0 { return hit(best.t) }
        case .isosurface:
            // Surfaces composite like the GPU's: the hit is where the accumulated opacity reaches one half.
            let all = preset.windowedLevels(shift: p.opacityShift, gain: p.opacityGain)
            func field(_ t: Double) -> Double { at(t).1.value ?? floorValue }
            var previous = field(start)
            var alpha = 0.0
            for k in 1..<max(2, steps) {
                let t = start + Double(k) * dt
                let f = field(t)
                let crossed = all.filter { (previous < $0.value) != (f < $0.value) }
                for level in (f > previous ? crossed : crossed.reversed()) {
                    var a = t - dt, b = t, fa = previous
                    for _ in 0..<6 {
                        let m = (a + b) / 2, fm = field(m)
                        if (fa < level.value) == (fm < level.value) { a = m; fa = fm } else { b = m }
                    }
                    alpha += (1 - alpha) * level.opacity
                    if alpha >= 0.5 { return hit((a + b) / 2) }
                }
                previous = f
            }
        }
        return nil
    }
}

extension Volume3DGeometry {
    /// A vertical clip plane through the first section ground track among `localizers`, keeping the half away
    /// from the eye (so the cut faces the camera).
    public func sectionClipPlane(_ localizers: [Localizer], site: GeoPoint) -> ClipPlane3D? {
        for l in localizers {
            guard case .groundTrack(let points) = l.trace, let first = points.first, let last = points.last else { continue }
            let a = Self.local(first, site: site), b = Self.local(last, site: site)
            let d = b - a
            guard simd_length(d) > 1 else { continue }
            var n = SIMD3(-d.y, d.x, 0) / simd_length(d)
            let p = SIMD3(a.x, a.y, 0)
            if simd_dot(trueSpace(eye) - p, n) > 0 { n = -n }
            return ClipPlane3D(point: p, normal: n)
        }
        return nil
    }
}
