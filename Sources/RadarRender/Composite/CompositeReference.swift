import Foundation
import RadarModel

/// Exact CPU mirror of the GPU composite (double precision): the same per-radar products (each radar's own
/// `VolumeSamplerReference`), the same combination rules (Shaders/CompositeSampling.h), with every radar's
/// contribution kept — the probe's provenance (which radar decided, beam heights, weights, time offsets).
public struct CompositeReference: Sendable {
    public struct Radar: Sendable {
        public var reference: VolumeSamplerReference
        public var weight: Double
        public var index: Int
        public var label: String
        public var timeOffset: TimeInterval

        public init(reference: VolumeSamplerReference, weight: Double = 1, index: Int, label: String, timeOffset: TimeInterval = 0) {
            self.reference = reference
            self.weight = weight
            self.index = index
            self.label = label
            self.timeOffset = timeOffset
        }
    }

    /// One radar at the point.
    public struct Contribution: Sendable, Hashable {
        public var index: Int
        public var label: String
        public var sample: VolumeSample
        public var pseudo: Bool
        /// Echo top: uncertainty (km), −1 when open.
        public var aux: Double
        /// Ground distance from the radar (m).
        public var distance: Double
        /// Beam-centre altitude (m MSL) of the radar's lowest sweep reaching the column.
        public var lowestBeam: Double?
        /// Distance (m) of the contributing beam centre from the reference height.
        public var dh: Double
        /// Weight in the weighted mean (0 for other methods or when not measuring).
        public var weight: Double
        public var timeOffset: TimeInterval

        public var measures: Bool { sample.state == .value || sample.state == .undetect }
    }

    public struct Result: Sendable {
        /// What is shown (the diagnostic applied): state and value.
        public var state: VolumeSampleState
        public var value: Double?
        public var pseudo: Bool
        public var aux: Double
        /// Session index of the deciding radar (mean: the heaviest); nil when none measures.
        public var source: Int?
        public var measured: Int
        public var covered: Int
        /// Lowest beam-centre altitude over the column among the radars reaching it (m MSL).
        public var lowestBeam: Double?
        /// Every radar reaching the point (in member order).
        public var contributions: [Contribution]

        /// As a `VolumeSample` (picker, probes).
        public var sample: VolumeSample {
            var s = VolumeSample.outside
            s.state = state
            s.value = value
            return s
        }
    }

    public let radars: [Radar]
    /// The resolved method.
    public let method: CompositeMethod
    public let diagnostic: CompositeDiagnostic
    public let weighting: CompositeWeighting

    public init(radars: [Radar], method: CompositeMethod, diagnostic: CompositeDiagnostic = .value,
                weighting: CompositeWeighting = CompositeWeighting()) {
        self.radars = radars
        self.method = radars.first.map { method.resolved(for: $0.reference.table.quantity) } ?? method
        self.diagnostic = diagnostic
        self.weighting = weighting
    }

    var linearZ: Bool { radars.first.map { CompositeSampler.averagesLinearZ($0.reference.table.quantity) } ?? false }

    // MARK: Products

    /// A plan product of the composite at a ground point (`mode` applies to CAPPI).
    public func plan(_ product: PlanProduct, at point: GeoPoint) -> Result {
        var contributions: [Contribution] = []
        for radar in radars {
            let ref = radar.reference
            let polar = PolarSampler.polar(of: point, from: ref.volume.site)
            let s = polar.groundRange, az = polar.azimuth
            guard Float(s) <= Float(ref.table.maxGroundReach) else { continue }
            var sample = VolumeSample.outside
            var pseudo = false
            var aux = 0.0
            var dh = 0.0
            let column = ref.column(groundDistance: s, azimuth: az)
            switch product {
            case .cappi(let altitude, let mode, let fill):
                let h = altitude - ref.table.antennaHeight
                (sample, pseudo) = ref.cappi(ref.point(groundDistance: s, azimuth: az, heightAboveAntenna: h), mode: mode, pseudoFill: fill)
                if let k = Self.nearestEntry(sample) { dh = abs(centre(ref, k, s) - h) }
            case .lowest:
                if let g = column.first {
                    sample = VolumeSample(state: g.state, value: g.value, sweepIndex: g.sweepIndex, upperSweepIndex: nil, weight: 0,
                                          entry: g.entry, upperEntry: -1)
                    dh = max(g.centre, 0)
                }
            case .layer(let bottom, let top, let op):
                sample = ref.layer(groundDistance: s, azimuth: az, bottom: bottom, top: top, operator: op)
            case .echoTop(let threshold, let output):
                let e = ref.echoTop(groundDistance: s, azimuth: az, threshold: threshold)
                sample.state = e.state
                sample.entry = e.entry ?? -1
                if e.state == .value, let top = e.top {
                    aux = e.uncertainty.map { $0 / 1000 } ?? -1
                    pseudo = e.uncertainty == nil
                    sample.value = output == .uncertainty ? max(aux, 0) : top / 1000
                }
            case .vil(let cap):
                let v = ref.vil(groundDistance: s, azimuth: az, cap: cap)
                sample.state = v.state
                sample.value = v.value
            }
            contributions.append(Contribution(index: radar.index, label: radar.label, sample: sample, pseudo: pseudo, aux: aux,
                                              distance: s, lowestBeam: column.first.map { $0.centre + ref.table.antennaHeight },
                                              dh: dh, weight: 0, timeOffset: radar.timeOffset))
        }
        // Reflectivity of point products averages linear Z; column products (echo top, VIL) their values.
        let pointProduct: Bool
        switch product {
        case .cappi, .lowest, .layer: pointProduct = true
        case .echoTop, .vil: pointProduct = false
        }
        return combine(contributions, linear: pointProduct && linearZ)
    }

    /// The composite at a point in space (sections, 3D).
    public func point(at location: GeoPoint, altitude: Double, mode: VolumeSamplingMode) -> Result {
        var contributions: [Contribution] = []
        for radar in radars {
            let ref = radar.reference
            let polar = PolarSampler.polar(of: location, from: ref.volume.site)
            let s = polar.groundRange
            guard Float(s) <= Float(ref.table.maxGroundReach) else { continue }
            let h = altitude - ref.table.antennaHeight
            let sample = ref.sample(ref.point(groundDistance: s, azimuth: polar.azimuth, heightAboveAntenna: h), mode: mode)
            let dh = Self.nearestEntry(sample).map { abs(centre(ref, $0, s) - h) } ?? 0
            let lowest = ref.column(groundDistance: s, azimuth: polar.azimuth).first.map { $0.centre + ref.table.antennaHeight }
            contributions.append(Contribution(index: radar.index, label: radar.label, sample: sample, pseudo: false, aux: 0,
                                              distance: s, lowestBeam: lowest, dh: dh, weight: 0, timeOffset: radar.timeOffset))
        }
        return combine(contributions, linear: linearZ)
    }

    private func centre(_ ref: VolumeSamplerReference, _ k: Int, _ s: Double) -> Double {
        ref.rayHeight(elevation: radians(ref.table.entries[k].elevation), groundDistance: s)
    }

    static func nearestEntry(_ s: VolumeSample) -> Int? {
        let k = s.upperEntry >= 0 && s.weight > 0.5 ? s.upperEntry : s.entry
        return k >= 0 ? k : nil
    }

    static func priority(_ s: VolumeSampleState) -> Int {
        switch s {
        case .undetect: 6
        case .nodata, .rangeFolded: 5
        case .noRay: 4
        case .gap: 3
        case .belowBeams: 2
        case .aboveBeams: 1
        default: 0
        }
    }

    /// The combination rules of `compositeAdd` / `compositeFinish`.
    func combine(_ input: [Contribution], linear: Bool) -> Result {
        var contributions = input
        var result = Result(state: .outside, value: nil, pseudo: false, aux: 0, source: nil, measured: 0, covered: contributions.count,
                            lowestBeam: contributions.compactMap(\.lowestBeam).min(), contributions: [])
        var fallback = VolumeSampleState.outside
        var best: Int?
        var bestClass = 0
        var bestKey = 0.0
        var sumW = 0.0, sumWV = 0.0, values = 0
        var undetectWeighted = false
        for (i, c) in contributions.enumerated() {
            let cls = c.sample.state == .value ? 2 : (c.sample.state == .undetect ? 1 : 0)
            guard cls > 0 else {
                if Self.priority(c.sample.state) > Self.priority(fallback) { fallback = c.sample.state }
                continue
            }
            result.measured += 1
            let v = c.sample.value ?? 0
            let key: Double
            let better: Bool
            switch method {
            case .max:
                key = cls == 2 ? v : -1e30
                better = cls > bestClass || (cls == bestClass && key > bestKey)
            case .nearest:
                key = -c.distance
                better = bestClass == 0 || key > bestKey
            case .lowestBeam:
                key = -(c.lowestBeam ?? 1e9)
                better = bestClass == 0 || key > bestKey
            case .mean:
                let x = c.distance / max(1, weighting.rangeScale), y = c.dh / max(1, weighting.heightScale)
                let w = max(1e-6, radars.first { $0.index == c.index }?.weight ?? 1) / (1 + x * x) * exp(-min(y * y, 40))
                contributions[i].weight = w
                if linear {
                    sumW += w
                    sumWV += w * pow(10, (cls == 2 ? v : weighting.undetectValue) / 10)
                    if cls == 1 { undetectWeighted = true }
                } else if cls == 2 {
                    sumW += w
                    sumWV += w * v
                }
                if cls == 2 { values += 1 }
                key = w
                better = bestClass == 0 || key > bestKey
            }
            if better {
                best = i
                bestClass = cls
                bestKey = key
            }
        }
        result.contributions = contributions
        result.source = result.measured > 0 ? best.map { contributions[$0].index } : nil
        guard result.covered > 0 else { return result }
        switch diagnostic {
        case .coverage:
            result.state = .value
            result.value = Double(result.measured)
            return result
        case .beamHeight:
            if let h = result.lowestBeam {
                result.state = .value
                result.value = h / 1000
            } else {
                result.state = fallback
            }
            return result
        case .difference(let a, let b):
            let ca = contributions.last { $0.index == a }, cb = contributions.last { $0.index == b }
            guard let ca, let cb, ca.measures, cb.measures else {
                result.state = .outside
                return result
            }
            if ca.sample.state == .undetect && cb.sample.state == .undetect {
                result.state = .undetect
            } else {
                result.state = .value
                result.value = (ca.sample.value ?? weighting.undetectValue) - (cb.sample.value ?? weighting.undetectValue)
            }
            return result
        case .value, .source:
            break
        }
        guard let best, result.measured > 0 else {
            result.state = fallback
            return result
        }
        if diagnostic == .source {
            result.state = .value
            result.value = Double(contributions[best].index)
            return result
        }
        let b = contributions[best]
        result.pseudo = b.pseudo
        result.aux = b.aux
        if method != .mean {
            result.state = b.sample.state
            result.value = b.sample.value
            return result
        }
        if values == 0 {
            result.state = .undetect
        } else if linear {
            result.state = .value
            result.value = 10 * log10(sumWV / sumW)
            _ = undetectWeighted
        } else {
            result.state = .value
            result.value = sumWV / sumW
        }
        return result
    }
}
