import Foundation
import RadarModel

/// Reflectivity gates that are not weather and must not stand as a maximum: ships, masts and sea clutter in a
/// single gate or two. Two rules, each from the gate values of the cases it was checked on; neither touches gates
/// below `floor` (20 dBZ: they cannot stand as a cell's maximum or reach the first-echo threshold of 30 dBZ).
///
/// - **Short gate over long gate.** A gate of a short-gate sweep (< 400 m, FMI's 125 m dual-PRF scans) more than
///   `shortGateExcess` dB above the long-gate sweeps (≥ 400 m) at the same place: those in the same beam (within
///   0.25° of elevation), else the nearest below and above (both within 1°, both scanned there). Their largest value
///   in the gate there and its neighbours (±1 ray, ±1 bin: the beams differ and the scans are not simultaneous). A 500 m
///   gate averages the power of the four 125 m gates it covers, so weather in one of them exceeds it by at most 6 dB
///   (all the power in that gate); 12 dB leaves 6 dB for the beams and the time between the scans. FMI scans the
///   125 m sweep about 4 minutes after the 500 m ones, so on the leading edge of a fast storm weather can exceed them
///   too: the text names the time apart, and only the gates above the maximum that stands are ever passed over (in
///   the Ahti hail storm of 2021 the top cells' maxima moved by 1 dB or less). Utö, 18 July 2017
///   10:00Z: 65.5 dBZ on the 0.4° 125 m sweep over 46.5 dBZ on 0.5° 500 m (19 dB; 43.4 in the gate itself, spectrum
///   width 0.07 m/s: a ship on the lane to Turku); 09:30Z: 44 over 27 dBZ (17 dB).
/// - **Point target.** A spot of one or two gates (no other gate within ±1 ray and ±2 bins comes within
///   `spotMargin` dB of it) whose ZDR is above `zdrAbove` dB or RHOHV below `rhohvBelow` on the same sweep. Rain
///   at 50–60 dBZ has ZDR below about 4 dB and RHOHV above 0.95; hail lowers both ZDR and RHOHV, but a hail core
///   spans many gates within 10 dB of its peak, so it is never a spot. Needs ZDR or RHOHV on the gate's sweep.
public struct PointTargetFilter: Sendable {
    public static let shortGateExcess = 12.0
    public static let spotMargin = 10.0
    public static let zdrAbove = 6.0
    public static let rhohvBelow = 0.9
    public static let floor = 20.0
    /// Gate lengths: short below, long at or above (m).
    public static let longGate = 400.0

    /// The rule, for results.
    public static let rule = "Point targets (ships, masts, clutter; ≥ 20 dBZ) are left out of maxima: a gate of a short-gate sweep (< 400 m) "
        + "more than 12 dB above the 500 m sweeps at the same place (same beam, else the ones above and below within 1°; ±1 gate; "
        + "averaging 4 gates allows at most 6 dB; scanned minutes apart, so check a fast storm's edge), or a spot of 1–2 gates "
        + "(none other within 10 dB in ±1 ray, ±2 bins) with ZDR > 6 dB or RHOHV < 0.9."

    public enum Reason: Sendable, Hashable {
        /// More than `shortGateExcess` dB above the long-gate sweeps at `referenceElevations` at the same place (their
        /// largest value there; nil: no echo there).
        /// `secondsApart`: between the scans (the largest, nil: not known).
        case shortGate(referenceElevations: [Double], referenceGate: Double, referenceValue: Double?, secondsApart: Double?)
        /// A spot of `gates` gates with ZDR / RHOHV that are not weather.
        case pointTarget(gates: Int, zdr: Double?, rhohv: Double?)
    }

    struct Reference {
        let sweepIndex: Int
        let elevation: Double
        let geometry: SweepGeometry
        let moment: Moment
    }

    public let quantity: Quantity
    public let beam: BeamGeometry
    let volume: RadarVolume
    let references: [Reference]
    /// Per short-gate sweep: the references in its beam (`sameBeam`), else the nearest below and above within 1°.
    let referencesBySweep: [Int: (sameBeam: Bool, indices: [Int])]

    public init(volume: RadarVolume, quantity: Quantity = .dbzh, beam: BeamGeometry = .standard) {
        self.volume = volume
        self.quantity = quantity
        self.beam = beam
        let hasShort = volume.sweeps.contains { $0.elevation < 88 && $0.rangeStep < Self.longGate && $0.moments[quantity] != nil }
        let references: [Reference] = hasShort ? volume.sweeps.indices.compactMap { s in
            let sweep = volume.sweeps[s]
            guard sweep.elevation < 88, sweep.rangeStep >= Self.longGate, !sweep.isTerrainFollowing,
                  let moment = sweep.moments[quantity] else { return nil }
            return Reference(sweepIndex: s, elevation: sweep.elevation, geometry: SweepGeometry(sweep), moment: moment)
        } : []
        var bySweep: [Int: (sameBeam: Bool, indices: [Int])] = [:]
        for (s, sweep) in volume.sweeps.enumerated() where sweep.rangeStep < Self.longGate && !references.isEmpty {
            let e = sweep.elevation
            let same = references.indices.filter { abs(references[$0].elevation - e) <= 0.25 }
            if !same.isEmpty { bySweep[s] = (true, same); continue }
            let below = references.indices.filter { references[$0].elevation < e && e - references[$0].elevation <= 1.0 }
                .max { references[$0].elevation < references[$1].elevation }
            let above = references.indices.filter { references[$0].elevation > e && references[$0].elevation - e <= 1.0 }
                .min { references[$0].elevation < references[$1].elevation }
            if let below, let above { bySweep[s] = (false, [below, above]) }
        }
        self.references = references
        referencesBySweep = bySweep
    }

    /// Why gate (`sweepIndex`, `ray`, `bin`) with `value` is not weather; nil when it may be. `geometry` is the
    /// sweep's (`SweepGeometry(volume.sweeps[sweepIndex])`).
    public func reason(sweepIndex: Int, geometry: SweepGeometry, ray: Int, bin: Int, value: Double) -> Reason? {
        guard value >= Self.floor else { return nil }
        let sweep = volume.sweeps[sweepIndex]
        guard let moment = sweep.moments[quantity] else { return nil }
        if sweep.rangeStep < Self.longGate,
           let shortGate = shortGate(sweepIndex: sweepIndex, sweep: sweep, geometry: geometry, ray: ray, bin: bin, value: value) {
            return shortGate
        }
        return pointTarget(sweep: sweep, moment: moment, geometry: geometry, ray: ray, bin: bin, value: value)
    }

    func shortGate(sweepIndex: Int, sweep: Sweep, geometry: SweepGeometry, ray: Int, bin: Int, value: Double) -> Reason? {
        guard let set = referencesBySweep[sweepIndex] else { return nil }
        let ground = beam.groundDistance(range: geometry.rangeCenter(bin: bin), elevation: sweep.elevation)
        let azimuth = geometry.azimuthCenter[ray]
        var largest: Double?, used: [Double] = [], gate = 0.0, apart: Double?
        for k in set.indices {
            let reference = references[k]
            let g = reference.geometry
            var measured = false
            if let r = beam.slantRange(groundDistance: ground, elevation: reference.elevation), let b = g.bin(slantRange: r),
               let j = g.ray(azimuth: azimuth) {
                for dr in -1...1 {
                    guard let rr = g.neighbourRay(j, dr), rr < reference.moment.plane.rays else { continue }
                    for bb in max(0, b - 1)...min(reference.moment.plane.bins - 1, b + 1) {
                        let code = reference.moment.plane[rr, bb]
                        if code == MomentEncoding.nodataCode || reference.moment.encoding.isRangeFolded(code) { continue }
                        measured = true
                        if let v = reference.moment.encoding.value(code) { largest = max(largest ?? v, v) }
                    }
                }
            }
            if measured {
                used.append(reference.elevation)
                gate = max(gate, g.rangeStep)
                if let a = sweep.startTime, let b = volume.sweeps[reference.sweepIndex].startTime {
                    apart = max(apart ?? 0, abs(a.timeIntervalSince(b)))
                }
            } else if !set.sameBeam {
                return nil   // above and below both needed
            }
        }
        guard !used.isEmpty, value - (largest ?? -.infinity) > Self.shortGateExcess else { return nil }
        return .shortGate(referenceElevations: used, referenceGate: gate, referenceValue: largest, secondsApart: apart)
    }

    func pointTarget(sweep: Sweep, moment: Moment, geometry: SweepGeometry, ray: Int, bin: Int, value: Double) -> Reason? {
        func at(_ q: Quantity) -> Double? {
            guard let m = sweep.moments[q], ray < m.plane.rays, bin < m.plane.bins else { return nil }
            return m.encoding.value(m.plane[ray, bin])
        }
        let zdr = at(.zdr), rhohv = at(.rhohv)
        guard (zdr ?? 0) > Self.zdrAbove || (rhohv ?? 1) < Self.rhohvBelow else { return nil }
        var gates = 1
        for dr in -1...1 {
            guard let rr = geometry.neighbourRay(ray, dr), rr < moment.plane.rays else { continue }
            for bb in max(0, bin - 2)...min(moment.plane.bins - 1, bin + 2) where !(rr == ray && bb == bin) {
                if let v = moment.encoding.value(moment.plane[rr, bb]), v >= value - Self.spotMargin {
                    gates += 1
                    if gates > 2 { return nil }
                }
            }
        }
        return .pointTarget(gates: gates, zdr: zdr, rhohv: rhohv)
    }

    /// "0.4° 125 m point target of 65.5 dBZ left out (22 dB above 0.5° 500 m)".
    public static func describe(_ reason: Reason, elevation: Double, gateLength: Double, value: Double) -> String {
        let head = String(format: "%@° %.0f m point target of %.1f dBZ left out", Self.degrees(elevation), gateLength, value)
        switch reason {
        case let .shortGate(elevations, gate, reference, apart):
            let sweeps = elevations.map { Self.degrees($0) + "°" }.joined(separator: " and ") + String(format: " %.0f m", gate)
                + (apart.map { $0 >= 60 ? String(format: ", %.0f min apart", $0 / 60) : "" } ?? "")
            return head + (reference.map { String(format: " (%.0f dB above %@)", value - $0, sweeps) } ?? " (no echo on \(sweeps))")
        case let .pointTarget(gates, zdr, rhohv):
            var parts = ["\(gates) gate\(gates == 1 ? "" : "s")"]
            if let zdr { parts.append(String(format: "ZDR %.1f dB", zdr)) }
            if let rhohv { parts.append(String(format: "RHOHV %.2f", rhohv)) }
            return head + " (" + parts.joined(separator: ", ") + ")"
        }
    }

    static func degrees(_ e: Double) -> String {
        e == e.rounded() ? String(format: "%.0f", e) : String(format: "%.1f", e)
    }
}

extension StormCell {
    /// The rule `core` follows, for results.
    public static let coreRule = "core: where the highest sweep whose maximum is within 10 dB of the cell's (point targets left out) "
        + "has its maximum: the tallest strong echo"

    /// The cell's core: the maximum of the highest sweep whose maximum is within `within` dB of the cell's (the
    /// tallest strong echo; a section through it shows the column). Nil without per-sweep maxima.
    public func core(within: Double = 10) -> SweepMaximum? {
        sweepMaxima.filter { $0.value >= maxReflectivity - within }
            .max { ($0.location.height, $0.value) < ($1.location.height, $1.value) }
    }
}
