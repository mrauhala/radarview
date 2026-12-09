import Foundation

/// What the ODIM reader does with fill rays (see `ODIMFillRays`).
public enum FillRayHandling: Sendable, Hashable {
    /// Repair (the default): drop fill rays, or blank their saturated moments where rays cannot be dropped.
    case repair
    /// Keep the file's samples as they are (tests of downstream fill-ray handling, raw inspection).
    case keep
}

/// Fill rays: rays a signal processor wrote only to pad a sweep to its declared ray count. They carry no
/// measurement.
///
/// **Where.** FMI's 2009 Kuopio files (`Fixtures/fmi-supercell-2009`): the 125 m dual-PRF sweeps (NI 35.91 m/s,
/// 0.3° and 2.0°) hold 166–179 fill rays among their 360 in 8 of the 61 volumes (12:40, 13:55, 14:25, 14:55,
/// 15:25, 15:40, 16:25, 17:10), and 1–3 turn up in 500 m sweeps (NI 7.58 m/s) of 14 more volumes — 34 sweeps,
/// 529 rays. A fill ray repeats the start and stop azimuth (`how/startazA`, `stopazA`) of the ray before it (528
/// of 529; the other one overlaps its neighbour); TH, DBZH and WRADH hold their nodata code (raw 255) on every
/// gate; VRADH holds raw 255 on every gate too — but VRADH declares `what/nodata = what/undetect = 0`, so 255 is
/// a valid code and decodes as +NI (+35.91 m/s) along the whole ray.
///
/// **Rule** (per sweep, after decoding, with `FillRayHandling.repair`):
///  1. A *suspect* moment is an integer moment whose declared nodata equals its undetect (the file has no code
///     for "no data" other than "nothing detected"). A suspect ray holds the type's top code (raw 255 for
///     uint8) on every gate.
///  2. A suspect ray is a *fill ray* when the sweep has a reflectivity moment (TH, DBZH, TV, DBZV) and every one
///     present is nodata or undetect on every gate of that ray: a whole ray exactly at +NI where no echo power
///     was measured is not a measurement.
///  3. Fill rays are **dropped** when the sweep has measured azimuths: kept, they would sit between real rays at
///     a duplicated azimuth — the renderer's azimuth lookup would give each one half of its twin's sector (a
///     hole in every moment, reflectivity included) and the products, which take consecutive rows as azimuthal
///     neighbours (`SweepGeometry`), would see an empty row between real rays and a sweep that is no longer
///     ordered in azimuth (no wrap-around at north). `firstRayIndex`, per-ray azimuths and elevations follow;
///     the sweep's `rayCount` becomes the number of real rays (≈ 182–194 of 360 in the 125 m sweeps). With
///     synthesised (uniform) azimuths a fill ray owns a sector, so it stays and only its saturated suspect
///     moments become nodata.
///
/// The decision depends on the suspect and reflectivity moments only, so a read restricted to some quantities
/// gives the same rays (it loads TH/DBZH/TV/DBZV for the check without returning them).
/// `Sweep.attributes["fill_rays"]` records what was done, e.g. "168 of 360 dropped: VRADH at the raw top code
/// with nodata = undetect, TH, DBZH empty". Every other fixture (FMI 2021/2026, SMHI, DMI, DWD, ORD) decodes
/// bit-identically with and without the rule. `ODIMReader.readMetadata` still reports the declared ray count.
enum ODIMFillRays {
    /// Reflectivity moments that vouch for a ray being empty.
    static let references: [Quantity] = [.th, .dbzh, Quantity("TV"), Quantity("DBZV")]

    struct Finding: Equatable {
        /// Fill rays, ascending.
        var rays: [Int]
        /// Suspect moments saturated on at least one fill ray.
        var moments: [Quantity]
        /// Reflectivity moments that vouched.
        var references: [Quantity]
    }

    /// Canonical code of `moment`'s top raw code when it is a suspect moment (integer, nodata == undetect).
    static func suspectTopCode(_ moment: Moment) -> UInt16? {
        let source = moment.sourceEncoding
        guard source.nodata.isFinite, source.nodata == source.undetect else { return nil }
        let top: Double
        switch source.dataType {
        case "uint8": top = 255
        case "int8": top = 127
        case "uint16": top = 65535
        case "int16": top = 32767
        default: return nil
        }
        guard top != source.nodata, moment.encoding.gain != 0 else { return nil }
        let physical = top * source.gain + source.offset
        let code = ((physical - moment.encoding.offset) / moment.encoding.gain).rounded()
        guard code >= 1, code <= 65534 else { return nil }
        return UInt16(code)
    }

    @inline(__always)
    static func ray(_ plane: PlaneBuffer, _ ray: Int, allEqual code: UInt16) -> Bool {
        let base = plane.baseAddress.assumingMemoryBound(to: UInt16.self) + ray * plane.bins
        for b in 0..<plane.bins where base[b] != code { return false }
        return true
    }

    @inline(__always)
    static func rayIsEmpty(_ plane: PlaneBuffer, _ ray: Int) -> Bool {
        let base = plane.baseAddress.assumingMemoryBound(to: UInt16.self) + ray * plane.bins
        for b in 0..<plane.bins where base[b] != MomentEncoding.undetectCode && base[b] != MomentEncoding.nodataCode {
            return false
        }
        return true
    }

    /// Fill rays of `sweep` (moments as decoded, plus `auxiliary` reference moments not kept in the sweep).
    static func find(in sweep: Sweep, auxiliary: [Quantity: Moment] = [:]) -> Finding? {
        let rays = sweep.rayCount
        var suspects: [(quantity: Quantity, moment: Moment, code: UInt16)] = []
        for (q, m) in sweep.moments where m.plane.rays == rays {
            if let code = suspectTopCode(m) { suspects.append((q, m, code)) }
        }
        guard !suspects.isEmpty else { return nil }
        suspects.sort { $0.quantity.name < $1.quantity.name }
        let suspectNames = Set(suspects.map(\.quantity))
        var refs: [(Quantity, Moment)] = []
        for q in references where !suspectNames.contains(q) {
            if let m = sweep.moments[q] ?? auxiliary[q], m.plane.rays == rays { refs.append((q, m)) }
        }
        guard !refs.isEmpty else { return nil }

        var fill: [Int] = []
        var saturated = Set<Quantity>()
        for r in 0..<rays {
            let full = suspects.filter { ray($0.moment.plane, r, allEqual: $0.code) }
            guard !full.isEmpty, refs.allSatisfy({ rayIsEmpty($0.1.plane, r) }) else { continue }
            fill.append(r)
            saturated.formUnion(full.map(\.quantity))
        }
        guard !fill.isEmpty else { return nil }
        return Finding(rays: fill, moments: saturated.sorted { $0.name < $1.name }, references: refs.map(\.0))
    }

    /// Repairs `sweep` in place; `auxiliary` reference moments help the check only.
    static func repair(_ sweep: inout Sweep, auxiliary: [Quantity: Moment] = [:]) {
        guard let finding = find(in: sweep, auxiliary: auxiliary) else { return }
        let rays = sweep.rayCount
        let what = "\(finding.moments.map(\.name).joined(separator: ", ")) at the raw top code with nodata = undetect, "
            + "\(finding.references.map(\.name).joined(separator: ", ")) empty"

        guard sweep.hasMeasuredAzimuths, finding.rays.count < rays else {
            // Uniform azimuths: the ray owns its sector. Blank the saturated suspect moments only.
            for (q, m) in sweep.moments {
                guard let code = suspectTopCode(m), m.plane.rays == rays else { continue }
                let plane = m.plane
                let rows = finding.rays.filter { ray(plane, $0, allEqual: code) }
                guard !rows.isEmpty else { continue }
                sweep.moments[q]?.plane = PlaneBuffer(rays: plane.rays, bins: plane.bins) { out in
                    guard let base = out.baseAddress, let source = plane.samples.baseAddress else { return }
                    base.update(from: source, count: plane.count)
                    for r in rows { (base + r * plane.bins).update(repeating: MomentEncoding.nodataCode, count: plane.bins) }
                }
            }
            sweep.attributes["fill_rays"] = "\(finding.rays.count) of \(rays) set to nodata: \(what)"
            return
        }

        let dropped = Set(finding.rays)
        let kept = (0..<rays).filter { !dropped.contains($0) }
        for (q, m) in sweep.moments where m.plane.rays == rays {
            let plane = m.plane
            sweep.moments[q]?.plane = PlaneBuffer(rays: kept.count, bins: plane.bins) { out in
                guard let base = out.baseAddress, let source = plane.samples.baseAddress else { return }
                for (k, r) in kept.enumerated() {
                    (base + k * plane.bins).update(from: source + r * plane.bins, count: plane.bins)
                }
            }
        }
        func pick(_ values: [Float]) -> [Float] { values.count == rays ? kept.map { values[$0] } : values }
        sweep.azimuthStart = pick(sweep.azimuthStart)
        sweep.azimuthStop = pick(sweep.azimuthStop)
        sweep.rayElevationStart = sweep.rayElevationStart.map(pick)
        sweep.rayElevationStop = sweep.rayElevationStop.map(pick)
        // The first ray radiated, or the next one kept.
        sweep.firstRayIndex = kept.firstIndex { $0 >= sweep.firstRayIndex } ?? 0
        sweep.rayCount = kept.count
        sweep.attributes["fill_rays"] = "\(finding.rays.count) of \(rays) dropped: \(what)"
    }
}
