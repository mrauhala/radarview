import Foundation

// Turning indexed radials into the model: cuts → sweeps, range grids, planes.

extension NEXRADReader {
    struct Input {
        var buffer: ByteBuffer
        var name: String
    }

    /// Speed of light, m/s (unambiguous range → PRF).
    static let speedOfLight = 299_792_458.0
    /// Nominal antenna beam widths, degrees.
    static let wsr88dBeamWidth = 0.95
    static let tdwrBeamWidth = 0.55
    /// TDWR wavelength, cm (5.60–5.65 GHz).
    static let tdwrWavelength = 5.33

    /// Nominal angles of the coverage patterns flown before the archive carried Message 5 (legacy Message 1
    /// volumes), WSR-88D Operations documentation. Measured cut angles snap to these within 0.2°.
    static let legacyAngles: [Int: [Double]] = [
        11: [0.5, 1.45, 2.4, 3.35, 4.3, 5.25, 6.2, 7.5, 8.7, 10.0, 12.0, 14.0, 16.7, 19.5],
        12: [0.5, 0.9, 1.3, 1.8, 2.4, 3.1, 4.0, 5.1, 6.4, 8.0, 10.0, 12.5, 15.6, 19.5],
        21: [0.5, 1.45, 2.4, 3.35, 4.3, 6.0, 9.9, 14.6, 19.5],
        121: [0.5, 1.45, 2.4, 3.35, 4.3, 6.0, 9.9, 14.6, 19.5],
        31: [0.5, 1.5, 2.5, 3.5, 4.5],
        32: [0.5, 1.5, 2.5, 3.5, 4.5],
    ]

    // MARK: Pipeline

    static func decode(_ inputs: [Input], quantities: Set<Quantity>?, options: Options,
                       siteHint: String?, timeHint: Date?) throws -> RadarVolume {
        let label = inputs.count == 1 ? inputs[0].name : "\(inputs.count) chunks"

        // 1. Containers (gzip is inflated here).
        var containers: [ArchiveIIContainer] = []
        var firstError: (any Error)?
        for input in inputs {
            do {
                containers.append(try ArchiveIIContainer.parse(input.buffer, name: input.name))
            } catch {
                firstError = firstError ?? error
            }
        }
        guard !containers.isEmpty else { throw firstError ?? NEXRADError.notArchiveII(label) }

        // 2. One job per bzip2 record or uncompressed message stream, in file (chunk) order.
        enum Job { case bzip2(Int, Range<Int>), plain(Int, Range<Int>) }
        var jobList: [Job] = []
        for (index, container) in containers.enumerated() {
            for range in container.records { jobList.append(.bzip2(index, range)) }
            if let range = container.plainMessages { jobList.append(.plain(index, range)) }
        }
        let jobs = jobList
        let sources = containers.map(\.buffer)

        // 3. Decompress and index in parallel.
        let slots = Slots<IndexedRecord>(count: jobs.count)
        parallelFor(jobs.count) { j in
            switch jobs[j] {
            case let .bzip2(c, range):
                let source = sources[c]
                switch BZip2.decompress(UnsafeRawPointer(source.base + range.lowerBound), count: range.count) {
                case .complete(let output):
                    slots.set(j, ArchiveIIMessages.index(output, range: 0..<output.count, record: j))
                case .truncated(let output):
                    var record = ArchiveIIMessages.index(output, range: 0..<output.count, record: j)
                    record.truncated = true
                    slots.set(j, record)
                case .corrupt:
                    slots.set(j, IndexedRecord(buffer: nil, corrupt: true))
                }
            case let .plain(c, range):
                slots.set(j, ArchiveIIMessages.index(sources[c], range: range, record: j))
            }
        }
        let records = (0..<jobs.count).map { slots.get($0) ?? IndexedRecord(buffer: nil, corrupt: true) }

        // 4. Volume-level facts.
        let header = containers.lazy.compactMap(\.header).first
        let pattern = records.lazy.compactMap(\.pattern).first
        let constants = records.lazy.compactMap(\.constants).first
        var radials: [RadialRef] = []
        radials.reserveCapacity(records.reduce(0) { $0 + $1.radials.count })
        for record in records { radials += record.radials }
        guard !radials.isEmpty else { throw NEXRADError.noRadials(label) }
        let legacyVCP = radials.lazy.map(\.legacyVCP).first { $0 > 0 }
        let legacyAngles = pattern == nil ? legacyVCP.flatMap { Self.legacyAngles[$0] } : nil

        let icao = validICAO(header?.icao) ?? validICAO(siteHint) ?? validICAO(constants?.icao) ?? ""
        let known = NEXRADSiteLocations.table[icao]
        let isTDWR = known?.isTDWR ?? (constants.map { $0.vcp == 80 || $0.vcp == 90 } ?? false)

        // 5. Cuts and their sweeps.
        let cuts = splitCuts(radials)
        var plans: [SweepPlan] = []
        var dropped = 0
        for cut in cuts {
            let complete = cut.first.map { radials[$0].startsElevation } == true
                && cut.contains { radials[$0].endsElevation }
            if !complete, !options.keepIncompleteSweeps {
                dropped += 1
                continue
            }
            plans += makePlans(cut: cut, radials: radials, records: records, pattern: pattern,
                               legacyVCP: legacyVCP, legacyAngles: legacyAngles, complete: complete,
                               firstSourceIndex: plans.count + 1)
        }
        guard !plans.isEmpty else { throw NEXRADError.noRadials(dropped > 0 ? "\(label): no complete sweep" : label) }

        // 6. Planes, in parallel per (sweep, moment).
        struct FillJob { var plan: Int; var name: MomentName; var quantity: Quantity }
        var taskList: [FillJob] = []
        for (index, plan) in plans.enumerated() {
            for name in plan.names {
                let quantity = Self.quantity(forMoment: name.text)
                if let quantities, !quantities.contains(quantity) { continue }
                taskList.append(FillJob(plan: index, name: name, quantity: quantity))
            }
        }
        let tasks = taskList
        let frozenPlans = plans
        let momentSlots = Slots<Moment>(count: tasks.count)
        parallelFor(tasks.count) { t in
            let task = tasks[t]
            if let moment = fill(frozenPlans[task.plan], name: task.name, quantity: task.quantity, records: records) {
                momentSlots.set(t, moment)
            }
        }
        var sweeps = plans.map(\.sweep)
        for (t, task) in tasks.enumerated() {
            if let moment = momentSlots.get(t) { sweeps[task.plan].moments[task.quantity] = moment }
        }

        // 7. The radar and the volume.
        var site: RadarSite
        if let constants {
            let height = isTDWR || constants.feedhornHeight == constants.siteHeight
                ? constants.siteHeight : constants.siteHeight + constants.feedhornHeight
            site = RadarSite(id: icao.lowercased(), name: known?.name ?? icao, latitude: constants.latitude,
                             longitude: constants.longitude, height: height)
        } else if let known {
            site = RadarSite(id: icao.lowercased(), name: known.name, latitude: known.latitude,
                             longitude: known.longitude, height: known.height)
        } else {
            throw NEXRADError.unknownLocation(icao.isEmpty ? label : "\(label) (\(icao))")
        }
        if site.name.isEmpty { site.name = icao }

        let firstTime = radials.map(\.time).min() ?? 0
        // The file name's time (what listings show) first; the header's can be a few seconds later.
        let nominal = timeHint ?? header?.time ?? Date(timeIntervalSince1970: Double(firstTime) / 1000)

        // Wavelength from the Doppler cuts: Va = λ·PRF/4 and PRF = c/(2·Rmax), so λ = 8·Va·Rmax/c.
        let estimates = plans.compactMap { plan -> Double? in
            guard let va = plan.sweep.nyquistVelocity, let prf = plan.sweep.highPRF, va > 0, prf > 0 else { return nil }
            return 4 * va / prf * 100
        }.sorted()
        var wavelength: Double?
        if !estimates.isEmpty {
            let median = estimates[estimates.count / 2]
            if median > 3, median < 12 { wavelength = (median * 100).rounded() / 100 }
        }
        var wavelengthSource = wavelength == nil ? nil : "derived: 8 × Nyquist × unambiguous range / c"
        if wavelength == nil, isTDWR {
            // TDWR files carry no Nyquist velocity; the band (5.60–5.65 GHz) fixes the wavelength closely.
            wavelength = tdwrWavelength
            wavelengthSource = "nominal TDWR C band"
        }

        var attributes: [String: String] = [:]
        attributes["ICAO"] = icao
        attributes["radarType"] = isTDWR ? "TDWR" : "WSR-88D"
        if let header { attributes["archiveFormat"] = header.tapeID }
        attributes["messageFormat"] = radials.contains { !$0.isLegacy } ? "31" : "1"
        if let vcp = constants?.vcp ?? pattern?.number ?? legacyVCP { attributes["vcp"] = String(vcp) }
        if let pattern { attributes["vcpCuts"] = String(pattern.cuts.count) }
        if let constants { attributes["buildVersion"] = "\(constants.versionMajor).\(constants.versionMinor)" }
        if let wavelengthSource { attributes["wavelengthSource"] = wavelengthSource }
        if !radials.contains(where: { $0.status == 4 }) { attributes["endOfVolume"] = "missing" }
        attributes["beamWidthSource"] = "nominal"
        let corrupt = records.filter(\.corrupt).count
        if corrupt > 0 { attributes["corruptRecords"] = String(corrupt) }
        let skipped = records.reduce(0) { $0 + $1.skippedRadials }
        if skipped > 0 { attributes["skippedRadials"] = String(skipped) }
        if containers.contains(where: \.truncated) || records.contains(where: \.truncated) { attributes["truncated"] = "true" }
        if dropped > 0 { attributes["droppedIncompleteSweeps"] = String(dropped) }

        let beam = isTDWR ? tdwrBeamWidth : wsr88dBeamWidth
        return RadarVolume(site: site, nominalTime: nominal, sweeps: sweeps, wavelength: wavelength,
                           beamWidthH: beam, beamWidthV: beam,
                           conventions: "NEXRAD Level II" + (header.map { " " + $0.tapeID } ?? ""),
                           sourceDescription: "NEXRAD Level II \(icao)", attributes: attributes)
    }

    static func validICAO(_ text: String?) -> String? {
        guard let text = text?.uppercased(), text.utf8.count == 4,
              text.utf8.allSatisfy({ (0x41...0x5a).contains($0) || (0x30...0x39).contains($0) }),
              text.utf8.contains(where: { (0x41...0x5a).contains($0) }) else { return nil }
        return text
    }

    // MARK: Cuts

    /// Radial indices grouped by cut, in scan order: a new cut starts when the elevation number changes, at a
    /// start-of-elevation radial, or after an end-of-elevation radial.
    static func splitCuts(_ radials: [RadialRef]) -> [[Int]] {
        var cuts: [[Int]] = []
        var current: [Int] = []
        var ended = false
        for (index, radial) in radials.enumerated() {
            if let last = current.last,
               radial.elevationNumber != radials[last].elevationNumber || radial.startsElevation || ended {
                cuts.append(current)
                current = []
            }
            current.append(index)
            ended = radial.endsElevation
        }
        if !current.isEmpty { cuts.append(current) }
        return cuts
    }

    // MARK: Sweep plans

    /// One output sweep: metadata, its rays in azimuth order, its range grid and the moments on it.
    struct SweepPlan: Sendable {
        var sweep: Sweep
        var rays: [RadialRef]
        var names: [MomentName]
        /// Range to the centre of grid gate 0 is `gridFirst + skip × spacing`.
        var gridFirst: Double
        var spacing: Double
        var skip: Int
    }

    private struct MomentExtent {
        var name: MomentName
        var spacing: Double
        var first: Double
        var end: Double
        var count = 0
    }

    static func makePlans(cut: [Int], radials: [RadialRef], records: [IndexedRecord], pattern: CoveragePattern?,
                          legacyVCP: Int?, legacyAngles: [Double]?,
                          complete: Bool, firstSourceIndex: Int) -> [SweepPlan] {
        // Rays in azimuth order (ties: scan order).
        let order = cut.sorted { a, b in
            let ra = radials[a], rb = radials[b]
            return ra.azimuth != rb.azimuth ? ra.azimuth < rb.azimuth : a < b
        }
        let rays = order.map { radials[$0] }
        guard let firstScanned = cut.first, !rays.isEmpty else { return [] }

        // Each moment's spacing (from its first radial) and range extent over the radials that share it.
        var extents: [MomentExtent] = []
        for radial in rays {
            guard let moments = records[radial.record].momentsOf(radial) else { continue }
            for m in moments {
                let end = m.firstGate + Double(m.gates) * m.spacing
                if let i = extents.firstIndex(where: { $0.name == m.name }) {
                    guard extents[i].spacing == m.spacing else { continue }
                    extents[i].first = min(extents[i].first, m.firstGate)
                    extents[i].end = max(extents[i].end, end)
                    extents[i].count += 1
                } else {
                    extents.append(MomentExtent(name: m.name, spacing: m.spacing, first: m.firstGate, end: end, count: 1))
                }
            }
        }
        // Moments in their file order (REF first); groups of one spacing and whole-gate offsets.
        var groups: [[MomentExtent]] = []
        for extent in extents {
            if let g = groups.firstIndex(where: { group in
                group[0].spacing == extent.spacing && isWholeGates(extent.first - group[0].first, extent.spacing)
            }) {
                groups[g].append(extent)
            } else {
                groups.append([extent])
            }
        }
        if groups.isEmpty { groups = [[]] }   // a cut without moments still lists its geometry-less sweep

        let sample = rays[0]
        let elevationNumber = sample.elevationNumber
        let patternCut = pattern.flatMap { p in p.cuts.indices.contains(elevationNumber - 1) ? p.cuts[elevationNumber - 1] : nil }
        let measured = rays.map { Double($0.elevation) }.sorted()
        let medianElevation = measured[measured.count / 2]
        var elevation = (medianElevation * 100).rounded() / 100
        var elevationSource = "measured median"
        if let patternCut, abs(patternCut.elevation - medianElevation) <= 1 {
            elevation = patternCut.elevation
            elevationSource = "VCP"
        } else if let nearest = legacyAngles?.min(by: { abs($0 - medianElevation) < abs($1 - medianElevation) }),
                  abs(nearest - medianElevation) <= 0.2 {
            elevation = nearest
            elevationSource = "VCP \(legacyVCP ?? 0) nominal"
        }

        var spacing = Float(0)
        let spacings = rays.map(\.azimuthSpacing).filter { $0 > 0 }
        if let common = mostCommon(spacings) {
            spacing = common
        } else {
            spacing = rays.count > 400 ? 0.5 : 1.0
        }
        let half = Double(spacing) / 2
        let azimuthStart = rays.map { ODIMMetadata.normalisedAzimuth(Double($0.azimuth) - half) }
        let azimuthStop = rays.map { ODIMMetadata.normalisedAzimuth(Double($0.azimuth) + half) }
        let firstRay = order.firstIndex(of: firstScanned) ?? 0
        let times = rays.map(\.time)
        let start = times.min().map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let end = times.max().map { Date(timeIntervalSince1970: Double($0) / 1000) }

        let nyquists = rays.map(\.nyquist).filter { $0 > 0 }
        let nyquist = mostCommon(nyquists).map { Double($0) }
        let ranges = rays.map(\.unambiguousRange).filter { $0 > 0 }
        let prf = mostCommon(ranges).map { speedOfLight / (2 * Double($0)) }

        var attributes: [String: String] = [:]
        attributes["elevationNumber"] = String(elevationNumber)
        attributes["scan_index"] = String(elevationNumber)
        attributes["measuredElevation"] = String(format: "%.2f…%.2f", measured.first ?? 0, measured.last ?? 0)
        attributes["azimuthResolution"] = spacing == 0.5 ? "0.5" : "1"
        if let lo = nyquists.min(), let hi = nyquists.max(), hi - lo > 0.01 {
            attributes["nyquistRange"] = String(format: "%.2f…%.2f", lo, hi)
        }
        if let range = mostCommon(ranges) { attributes["unambiguousRange"] = String(format: "%.1f km", Double(range) / 1000) }
        attributes["elevationSource"] = elevationSource
        var task = pattern.map { "VCP \($0.number) cut \(elevationNumber)/\($0.cuts.count)" }
            ?? legacyVCP.map { "VCP \($0) cut \(elevationNumber)" } ?? "cut \(elevationNumber)"
        if let patternCut {
            attributes["waveform"] = patternCut.waveformName
            task += " " + patternCut.waveformName
            if let supplemental = patternCut.supplementalDescription {
                attributes["supplemental"] = supplemental
                task += ", " + supplemental
            }
        }
        attributes["task"] = task
        if !complete { attributes["incomplete"] = "true" }

        var plans: [SweepPlan] = []
        for (g, group) in groups.enumerated() {
            var sweepAttributes = attributes
            // The Level II moments of this sweep, also when `quantities` leaves them out (cheap scans).
            sweepAttributes["levelIIMoments"] = group.map(\.name.text).joined(separator: ",")
            if groups.count > 1 { sweepAttributes["rangeGrid"] = "\(g + 1) of \(groups.count)" }
            let step = group.first?.spacing ?? 250
            let gridFirst = group.map(\.first).min() ?? 0
            let gridEnd = group.map(\.end).max() ?? gridFirst + step
            // Drop gates whose near edge lies behind the antenna.
            let nearEdge = gridFirst - step / 2
            let skip = nearEdge < -0.5 ? Int((-nearEdge / step - 1e-6).rounded(.up)) : 0
            let bins = max(1, Int(((gridEnd - gridFirst) / step).rounded()) - skip)
            let sweep = Sweep(sourceIndex: firstSourceIndex + plans.count, elevation: elevation, rayCount: rays.count,
                              binCount: bins, rangeStart: nearEdge + Double(skip) * step, rangeStep: step,
                              azimuthStart: azimuthStart, azimuthStop: azimuthStop, hasMeasuredAzimuths: true,
                              firstRayIndex: firstRay, startTime: start, endTime: end, nyquistVelocity: nyquist,
                              highPRF: prf, lowPRF: prf, pulseWidth: pattern?.pulseWidth, attributes: sweepAttributes)
            plans.append(SweepPlan(sweep: sweep, rays: rays, names: group.map(\.name), gridFirst: gridFirst,
                                   spacing: step, skip: skip))
        }
        return plans
    }

    static func isWholeGates(_ distance: Double, _ spacing: Double) -> Bool {
        let gates = distance / spacing
        return abs(gates - gates.rounded()) < 0.01
    }

    static func mostCommon<T: Hashable>(_ values: [T]) -> T? {
        guard !values.isEmpty else { return nil }
        var counts: [T: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        return counts.max { a, b in a.value < b.value }?.key
    }

    // MARK: Planes

    /// Fills one moment of one sweep: nodata everywhere, then each ray's gates at their place on the grid.
    /// Radials whose spacing, scaling or word size differ from the sweep's first radial with this moment are
    /// left nodata (never seen in real data).
    static func fill(_ plan: SweepPlan, name: MomentName, quantity: Quantity, records: [IndexedRecord]) -> Moment? {
        var reference: MomentRef?
        for radial in plan.rays {
            if let m = records[radial.record].moment(name, of: radial), m.spacing == plan.spacing {
                reference = m
                break
            }
        }
        guard let reference else { return nil }
        let bins = plan.sweep.binCount
        // CFP codes below the offset (code 8 = 0 dB with the archive's scale 1, offset 8) are filter states
        // (none, point filter, dual-pol-only filter), not powers: undetect. Every other moment: 0 below threshold, 1 range folded.
        let flagLimit: UInt16 = name == .cfp
            ? UInt16(clamping: Int(max(0, min(255, Double(reference.offset).rounded(.up))))) : 0
        let plane = PlaneBuffer(rays: plan.rays.count, bins: bins) { out in
            guard let base = out.baseAddress else { return }
            base.update(repeating: MomentEncoding.nodataCode, count: out.count)
            for (ray, radial) in plan.rays.enumerated() {
                guard let buffer = records[radial.record].buffer,
                      let m = records[radial.record].moment(name, of: radial),
                      m.spacing == reference.spacing, m.scale == reference.scale, m.offset == reference.offset,
                      m.wordSize == reference.wordSize else { continue }
                let position = (m.firstGate - plan.gridFirst) / plan.spacing
                guard abs(position - position.rounded()) < 0.01 else { continue }
                let shift = Int(position.rounded()) - plan.skip
                let lo = max(0, -shift), hi = min(m.gates, bins - shift)
                guard lo < hi, buffer.bytes.has(m.dataOffset, m.gates * m.wordSize / 8) else { continue }
                let row = base + ray * bins + shift
                if m.wordSize == 8 {
                    let source = UnsafeRawPointer(buffer.base + m.dataOffset).assumingMemoryBound(to: UInt8.self)
                    if flagLimit > 0 {
                        for g in lo..<hi { let c = UInt16(source[g]); row[g] = c < flagLimit ? 0 : c }
                    } else {
                        for g in lo..<hi { row[g] = UInt16(source[g]) }
                    }
                } else {
                    let source = UnsafeRawPointer(buffer.base + m.dataOffset)
                    for g in lo..<hi {
                        let code = UInt16(bigEndian: source.loadUnaligned(fromByteOffset: 2 * g, as: UInt16.self))
                        row[g] = code < flagLimit ? 0 : (code == MomentEncoding.nodataCode ? MomentEncoding.nodataCode - 1 : code)
                    }
                }
            }
        }
        let scale = Double(reference.scale), offset = Double(reference.offset)
        let encoding = MomentEncoding(gain: 1 / scale, offset: -offset / scale,
                                      rangeFoldedCode: name == .cfp ? nil : MomentEncoding.nexradRangeFoldedCode)
        let source = SourceEncoding(dataType: reference.wordSize == 8 ? "uint8" : "uint16", gain: 1 / scale,
                                    offset: -offset / scale, nodata: .nan, undetect: 0)
        return Moment(quantity: quantity, sourceName: name.text, encoding: encoding, sourceEncoding: source, plane: plane)
    }
}

extension IndexedRecord {
    /// The moments of `radial` (which must come from this record).
    func momentsOf(_ radial: RadialRef) -> ArraySlice<MomentRef>? {
        guard radial.momentStart >= 0, radial.momentStart + radial.momentCount <= moments.count else { return nil }
        return moments[radial.momentStart..<(radial.momentStart + radial.momentCount)]
    }

    func moment(_ name: MomentName, of radial: RadialRef) -> MomentRef? {
        momentsOf(radial)?.first { $0.name == name }
    }
}

/// Write-once result slots for parallel loops: each index is written by exactly one iteration.
final class Slots<T>: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<T?>
    let count: Int

    init(count: Int) {
        self.count = count
        storage = .allocate(capacity: max(1, count))
        storage.initialize(repeating: nil, count: max(1, count))
    }

    deinit {
        storage.deinitialize(count: max(1, count))
        storage.deallocate()
    }

    func set(_ index: Int, _ value: T) {
        guard index >= 0, index < count else { return }
        storage[index] = value
    }

    func get(_ index: Int) -> T? {
        guard index >= 0, index < count else { return nil }
        return storage[index]
    }
}
