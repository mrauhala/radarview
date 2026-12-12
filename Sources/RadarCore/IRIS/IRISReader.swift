import Foundation

/// Reader for Vaisala IRIS (Sigmet) RAW product files: one task's sweeps per file, as IRIS writes them since
/// the 1990s. Fills the same `RadarVolume` as `ODIMReader` and `NEXRADReader`.
///
/// **Inputs.** A RAW product file (`product_hdr` and `ingest_header` records, then the compressed rays; see
/// `IRISLayout` and `IRISSweep`), one or several sweeps, 1-byte and 2-byte data types, with or without
/// extended ray headers. Recognised by content (structure ids 27 and 26 in the first 14 bytes), whatever the
/// file is called. A hybrid task (several tasks scanned in turn, one file each, such as a long-range task
/// followed by Doppler tasks) is one volume: read its files together with `readMerged`.
///
/// **Mapping to the model** (see `IRISDataType` for the quantities and their scaling):
/// - One `Sweep` per sweep of the file; merged files are ordered by sweep start time (`VolumeMerger`), so a
///   hybrid task's sweeps come in scan order. Tasks of one volume that differ in range, gate length or PRF keep
///   their own geometry and Nyquist velocity per sweep; two sweeps at the same elevation (a long-range scan and
///   a Doppler scan) stay two sweeps, as interleaved scans of ODIM volumes do.
/// - Rays keep the file's order (IRIS stores a full PPI by azimuth slot); start and stop azimuths are those
///   measured, stored clockwise (an anticlockwise antenna's start and stop are swapped); rays not recorded get
///   their slot's nominal azimuths and are nodata. `firstRayIndex` is the ray scanned first (earliest time).
///   Per-ray elevations come from the ray headers; `elevation` is the sweep's fixed angle rounded to 0.01°.
/// - Range: `rangeStart` is `task_range_info`'s range of the first bin, taken as its near edge (the guide does
///   not say whether it is the near edge or the centre; ODIM conversions of IRIS files give the same `rstart`),
///   `rangeStep` the output bin spacing; `binCount` the bins of the rays.
/// - Nyquist velocity λ·PRF/4, times N for dual PRF N:N+1 (2:3, 3:4, 4:5): the extended interval the stored
///   velocities fold at (checked on 16-bit velocities of single- and dual-PRF tasks). `highPRF` is the stored
///   PRF, `lowPRF` = PRF·N/(N+1); pulse width in µs.
/// - Times: `startTime` is the sweep start of its `ingest_data_header`, `endTime` that plus the latest ray time;
///   ray times come from the ray headers (whole seconds) or the extended header (milliseconds). Times not flagged UTC are the radar's recorded standard time and are
///   shifted by its recorded offset from UTC. Nominal time: the file name's `<YYYYMMDDHHMM>_` stamp when it has
///   one, else the volume start of the ingest header.
/// - Site: position and antenna height from the ingest configuration; id = the site name in lower case
///   letters and digits ("site name ABC" → "sitenameabc"), name = the site name.
///
/// **RHI** files (scan mode RHI) are refused: `IRISError.rhiScan`, "RHI scan: not supported".
///
/// **Damaged input.** Every offset and run length is checked against the file. A sweep whose rays do not all
/// end inside its records (a file cut short, a corrupt run length) is left out and counted
/// (`attributes["droppedIncompleteSweeps"]`); a file shorter than its declared size says `truncated` and the
/// missing bytes. A file with no complete sweep throws.
///
/// **Speed.** Files are read and split in parallel, sweeps indexed in parallel (one pass over the control
/// words), then every (sweep, moment) plane is filled in parallel: 2-byte runs are copied as they are, 1-byte
/// runs through a 256-entry table.
public enum IRISReader {
    /// Largest file accepted (a RAW product of one task is 0.1–20 MB).
    static let sizeLimit = 1 << 30

    // MARK: Detection

    /// True when the file starts like an IRIS product file (`product_hdr`, then `product_configuration`).
    /// Reads 14 bytes.
    public static func isIRIS(url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var prefix = [UInt8](repeating: 0, count: 14)
        let n = prefix.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 14) }
        guard n == 14 else { return false }
        return prefix.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return IRISHeader.looksLikeIRIS(LittleEndianBytes(base: base, count: 14))
        }
    }

    /// True when `data` starts like an IRIS product file (see `isIRIS(url:)`).
    public static func isIRIS(data: Data) -> Bool {
        data.prefix(14).withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 14 else { return false }
            return IRISHeader.looksLikeIRIS(LittleEndianBytes(base: base, count: raw.count))
        }
    }

    // MARK: Reading

    /// Reads one RAW product file. `quantities == nil` loads every supported quantity.
    public static func read(url: URL, quantities: Set<Quantity>? = nil) throws -> RadarVolume {
        let file = try load([url], quantities: quantities)[0].get()
        return file
    }

    /// Reads one RAW product file held in memory (copied). `name` is for messages and the time stamp.
    public static func read(data: Data, quantities: Set<Quantity>? = nil, name: String = "<in-memory IRIS RAW>") throws -> RadarVolume {
        let buffer: ByteBuffer
        do { buffer = try ByteBuffer.copy(of: data) } catch { throw IRISError.tooLarge(name) }
        return try decode([(buffer, name)], quantities: quantities)[0].get()
    }

    /// Reads several files of one radar (the tasks of a hybrid task, or any mix of sweeps) and merges them into
    /// one volume with `VolumeMerger`, sweeps in scan order. `nominalTime`, when given, becomes the volume's
    /// time; otherwise the files' common `<YYYYMMDDHHMM>_` stamp, else the earliest volume start floored to the
    /// minute. A file that cannot be read (an RHI file among PPI files, a file with no complete sweep) is reported
    /// in `MergedVolume.issues` and left out; throws only when no file can be read. Files that are not IRIS are
    /// read with `ODIMReader.read(url:)` and merged too.
    public static func readMerged(urls: [URL], quantities: Set<Quantity>? = nil, nominalTime: Date? = nil) throws -> MergedVolume {
        guard !urls.isEmpty else { throw IRISError.noSweeps("no files to merge") }
        let isIRISFile = urls.map { isIRIS(url: $0) }
        let irisURLs = zip(urls, isIRISFile).filter(\.1).map(\.0)
        var results: [URL: Result<RadarVolume, any Error>] = [:]
        for (url, result) in zip(irisURLs, try load(irisURLs, quantities: quantities)) { results[url] = result }
        var inputs: [VolumeMerger.Input] = []
        var issues: [MergeIssue] = []
        var firstError: (any Error)?
        for (url, iris) in zip(urls, isIRISFile) {
            do {
                let volume = try iris ? (results[url] ?? .failure(IRISError.noSweeps(url.lastPathComponent))).get()
                    : ODIMReader.read(url: url, quantities: quantities)
                inputs.append(VolumeMerger.Input(name: url.lastPathComponent, volume: volume))
            } catch {
                firstError = firstError ?? error
                issues.append(.unreadable(file: url.lastPathComponent, reason: String(describing: error)))
            }
        }
        guard !inputs.isEmpty else { throw firstError ?? IRISError.noSweeps("no readable files") }
        let stamps = Set(urls.map { fileNameTime($0.lastPathComponent) })
        let stamp = stamps.count == 1 ? stamps.first ?? nil : nil
        var merged = try VolumeMerger.merge(inputs, nominalTime: nominalTime ?? stamp)
        merged.issues = issues + merged.issues
        let tasks = inputs.compactMap { $0.volume.attributes["task"] }
        if tasks.count > 1 { merged.volume.attributes["tasks"] = tasks.joined(separator: ",") }
        return merged
    }

    /// Metadata only: sweeps without moments, and the quantities each sweep holds.
    public static func readMetadata(url: URL) throws -> (volume: RadarVolume, quantitiesBySweep: [[Quantity]]) {
        let volume = try read(url: url, quantities: [])
        let bySweep = volume.sweeps.map { sweep in
            (sweep.attributes[availableAttribute] ?? "").split(separator: ",").map { Quantity(String($0)) }
        }
        return (volume, bySweep)
    }

    /// `Sweep.attributes` key: the canonical quantities the sweep holds, comma separated (also when
    /// `quantities` left some out).
    public static let availableAttribute = "irisQuantities"

    /// `<YYYYMMDDHHMM>_…` → the stamp as a UTC date; nil for other names.
    static func fileNameTime(_ name: String) -> Date? {
        let bytes = Array(name.utf8.prefix(13))
        guard bytes.count == 13, bytes[12] == 0x5f, bytes[0..<12].allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        func number(_ range: Range<Int>) -> Int { bytes[range].reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        let time = IRISTime(seconds: number(8..<10) * 3600 + number(10..<12) * 60, millisecondsWord: IRISTime.utcFlag,
                            year: number(0..<4), month: number(4..<6), day: number(6..<8))
        guard number(8..<10) < 24, number(10..<12) < 60 else { return nil }
        return time.date(minutesWest: 0)
    }

    // MARK: Pipeline

    /// One file after reading, splitting and indexing.
    struct IndexedFile: Sendable {
        var name: String
        var header: IRISHeader
        var sweeps: [IRISSweep]
        var problems: [String]
        var byteCount: Int
    }

    /// Reads `urls` from disk in parallel and decodes them; one result per URL, in order.
    static func load(_ urls: [URL], quantities: Set<Quantity>?) throws -> [Result<RadarVolume, any Error>] {
        let slots = Slots<Result<ByteBuffer, any Error>>(count: urls.count)
        parallelFor(urls.count) { i in
            slots.set(i, Result {
                do {
                    return try ByteBuffer.read(contentsOf: urls[i], limit: sizeLimit)
                } catch NEXRADError.tooLarge {
                    throw IRISError.tooLarge(urls[i].lastPathComponent)
                } catch {
                    throw IRISError.cannotOpen(urls[i].path)
                }
            })
        }
        var buffers: [(ByteBuffer, String)] = []
        var results = [Result<RadarVolume, any Error>?](repeating: nil, count: urls.count)
        var positions: [Int] = []
        for i in urls.indices {
            switch slots.get(i) ?? .failure(IRISError.cannotOpen(urls[i].path)) {
            case .success(let buffer):
                buffers.append((buffer, urls[i].lastPathComponent))
                positions.append(i)
            case .failure(let error):
                results[i] = .failure(error)
            }
        }
        for (position, result) in zip(positions, decode(buffers, quantities: quantities)) { results[position] = result }
        return results.map { $0 ?? .failure(IRISError.noSweeps("unread")) }
    }

    /// Decodes files held in memory: split and index in parallel, then all planes of all files in parallel.
    static func decode(_ inputs: [(ByteBuffer, String)], quantities: Set<Quantity>?) -> [Result<RadarVolume, any Error>] {
        // 1. Headers and sweeps, one file per iteration.
        let fileSlots = Slots<Result<IndexedFile, any Error>>(count: inputs.count)
        parallelFor(inputs.count) { i in
            fileSlots.set(i, Result { try Self.split(inputs[i].0, name: inputs[i].1) })
        }
        var files = (0..<inputs.count).map { fileSlots.get($0) ?? .failure(IRISError.noSweeps(inputs[$0].1)) }

        // 2. Index every sweep of every file in parallel.
        var sweepRefs: [(file: Int, sweep: Int)] = []
        for (f, result) in files.enumerated() {
            if case .success(let file) = result { sweepRefs += file.sweeps.indices.map { (f, $0) } }
        }
        let refs = sweepRefs
        let frozen = files
        let indexed = Slots<IRISSweep>(count: refs.count)
        parallelFor(refs.count) { j in
            guard case .success(let file) = frozen[refs[j].file] else { return }
            var sweep = file.sweeps[refs[j].sweep]
            sweep.index()
            indexed.set(j, sweep)
        }
        for (j, ref) in refs.enumerated() {
            if case .success(var file) = files[ref.file], let sweep = indexed.get(j) {
                file.sweeps[ref.sweep] = sweep
                files[ref.file] = .success(file)
            }
        }

        // 3. Plans: geometry per sweep, the moments to fill.
        var plans: [Result<FilePlan, any Error>] = files.map { result in Result { try Self.plan(result.get(), quantities: quantities) } }

        // 4. Planes, in parallel per (file, sweep, moment).
        struct Job { var file: Int; var sweep: Int; var moment: Int }
        var jobList: [Job] = []
        for (f, result) in plans.enumerated() {
            guard case .success(let plan) = result else { continue }
            for (s, sweep) in plan.sweeps.enumerated() {
                jobList += sweep.moments.indices.map { Job(file: f, sweep: s, moment: $0) }
            }
        }
        let jobs = jobList
        let frozenPlans = plans
        let frozenFiles = files
        let planes = Slots<PlaneBuffer>(count: jobs.count)
        parallelFor(jobs.count) { j in
            let job = jobs[j]
            guard case .success(let plan) = frozenPlans[job.file], case .success(let file) = frozenFiles[job.file] else { return }
            let sweepPlan = plan.sweeps[job.sweep]
            let moment = sweepPlan.moments[job.moment]
            let source = file.sweeps[sweepPlan.sourceSweep]
            let plane = PlaneBuffer(rays: sweepPlan.sweep.rayCount, bins: sweepPlan.sweep.binCount) { out in
                guard let base = out.baseAddress else { return }
                base.update(repeating: MomentEncoding.nodataCode, count: out.count)
                source.fill(type: moment.typeIndex, table: moment.conversion.table, plane: base, bins: sweepPlan.sweep.binCount)
            }
            planes.set(j, plane)
        }
        for (j, job) in jobs.enumerated() {
            guard case .success(var plan) = plans[job.file], let plane = planes.get(j) else { continue }
            let m = plan.sweeps[job.sweep].moments[job.moment]
            plan.sweeps[job.sweep].sweep.moments[m.type.quantity] =
                Moment(quantity: m.type.quantity, sourceName: m.type.mnemonic, encoding: m.conversion.encoding,
                       sourceEncoding: m.conversion.source, plane: plane)
            plans[job.file] = .success(plan)
        }

        // 5. Volumes.
        return zip(files, plans).map { file, plan in Result { try Self.makeVolume(file.get(), plan: plan.get()) } }
    }

    /// Parses the headers and splits the data records. Throws for anything that is not a readable PPI RAW file.
    static func split(_ buffer: ByteBuffer, name: String) throws -> IndexedFile {
        let bytes = LittleEndianBytes(base: UnsafeRawPointer(buffer.base), count: buffer.count)
        let header = try IRISHeader.parse(bytes, name: name)
        if header.scanMode == IRISLayout.ScanMode.rhi.rawValue { throw IRISError.rhiScan(name) }
        let (sweeps, problems) = IRISSweep.split(bytes)
        return IndexedFile(name: name, header: header, sweeps: sweeps, problems: problems, byteCount: buffer.count)
    }

    // MARK: Plans

    struct MomentPlan: Sendable {
        var typeIndex: Int
        var type: IRISDataType
        var conversion: IRISDataType.Conversion
    }

    struct SweepPlan: Sendable {
        var sourceSweep: Int
        var sweep: Sweep
        var moments: [MomentPlan]
    }

    struct FilePlan: Sendable {
        var sweeps: [SweepPlan]
        var dropped: Int
        var problems: [String]
    }

    static func plan(_ file: IndexedFile, quantities: Set<Quantity>?) throws -> FilePlan {
        let header = file.header
        guard header.outputStepCentimetres > 0, header.outputStepCentimetres < 10_000_000 else {
            throw IRISError.malformed("\(file.name): bin spacing \(header.outputStepCentimetres) cm")
        }
        var problems = file.problems
        var plans: [SweepPlan] = []
        var dropped = 0
        for (index, source) in file.sweeps.enumerated() {
            guard source.complete else {
                dropped += 1
                problems.append("sweep \(source.number): " + (source.cutShort ? "cut short by the end of the file" : "rays run past its records"))
                continue
            }
            do {
                if let plan = try sweepPlan(source, index: index, file: file, quantities: quantities, sourceIndex: plans.count + 1) {
                    plans.append(plan)
                } else {
                    dropped += 1
                    problems.append("sweep \(source.number): no rays")
                }
            } catch let error as IRISError {
                if case .rhiScan = error { throw error }
                dropped += 1
                problems.append("sweep \(source.number): \(error)")
            }
        }
        return FilePlan(sweeps: plans, dropped: dropped, problems: problems)
    }

    static func sweepPlan(_ s: IRISSweep, index: Int, file: IndexedFile, quantities: Set<Quantity>?,
                          sourceIndex: Int) throws -> SweepPlan? {
        let header = file.header
        guard s.rays > 0, let first = s.headers.first else { return nil }

        // Bins: the bin count most rays give (a corrupt ray header cannot widen the plane), else the task's.
        var counts: [Int32: Int] = [:]
        for (slot, bins) in s.rayBins.enumerated() where bins > 0 && s.headers[slot % s.types].dataType != IRISDataType.extendedHeader {
            counts[bins, default: 0] += 1
        }
        let common = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        let bins = common.map(Int.init) ?? header.outputBins
        guard bins >= 1, bins <= IRISSweep.maxBins else { throw IRISError.malformed("\(bins) bins") }
        guard s.rays * bins <= RawDataset.maxSamples else { throw IRISError.tooLarge("\(s.rays) rays × \(bins) bins") }

        // Azimuths: measured, clockwise; rays without a header get their slot's.
        let per360 = first.raysPer360 > 0 ? first.raysPer360 : (header.raysPer360 > 0 ? header.raysPer360 : s.rays)
        let slot = 360 / Double(max(1, per360))
        var azimuthStart = [Float](repeating: 0, count: s.rays)
        var azimuthStop = [Float](repeating: 0, count: s.rays)
        var elevationStart = [Float](repeating: 0, count: s.rays)
        var elevationStop = [Float](repeating: 0, count: s.rays)
        var anticlockwise = 0, measured = 0
        // The fixed angle to 0.01° (a BIN2 step is 0.0055°: a configured 0.5° is stored as 0.4999°).
        var fixed = ((first.fixedAngle > 180 ? first.fixedAngle - 360 : first.fixedAngle) * 100).rounded() / 100
        var measuredElevations: [Double] = []
        for r in 0..<s.rays where s.hasGeometry[r] {
            measured += 1
            measuredElevations.append((Double(s.elevationStart[r]) + Double(s.elevationStop[r])) / 2)
            if wrap360(Double(s.azimuthStop[r]) - Double(s.azimuthStart[r])) > 180 { anticlockwise += 1 }
        }
        guard measured > 0 else { return nil }
        measuredElevations.sort()
        let medianElevation = measuredElevations[measuredElevations.count / 2]
        // A scan whose elevation sweeps through tens of degrees is a range-height scan whatever its mode says.
        if let lo = measuredElevations.first, let hi = measuredElevations.last, hi - lo > 20,
           header.scanMode != IRISLayout.ScanMode.ppiSector.rawValue, header.scanMode != IRISLayout.ScanMode.ppiContinuous.rawValue {
            throw IRISError.rhiScan(file.name)
        }
        if !(fixed >= -10 && fixed <= 91) { fixed = (medianElevation * 100).rounded() / 100 }
        guard fixed >= -10, fixed <= 91 else { throw IRISError.malformed("elevation \(fixed)°") }

        for r in 0..<s.rays {
            if s.hasGeometry[r] {
                var a = s.azimuthStart[r], b = s.azimuthStop[r]
                if wrap360(Double(b) - Double(a)) > 180 { swap(&a, &b) }
                azimuthStart[r] = a
                azimuthStop[r] = b
                elevationStart[r] = s.elevationStart[r]
                elevationStop[r] = s.elevationStop[r]
            } else {
                let centre = Double(first.firstRayIndex + r) * slot
                azimuthStart[r] = ODIMMetadata.normalisedAzimuth(centre - slot / 2)
                azimuthStop[r] = ODIMMetadata.normalisedAzimuth(centre + slot / 2)
                elevationStart[r] = Float(fixed)
                elevationStop[r] = Float(fixed)
            }
        }

        // Times and the first ray scanned: the earliest; among rays of the same (whole-second) time, the one
        // whose predecessor in scan direction is later.
        let sweepStart = first.sweepStart.date(minutesWest: header.recordedMinutesWest)
        let times = s.time
        let known = (0..<s.rays).filter { !times[$0].isNaN }
        var firstRay = 0
        var startTime: Date?, endTime: Date?
        if let minTime = known.map({ times[$0] }).min(), let maxTime = known.map({ times[$0] }).max() {
            let step = anticlockwise * 2 > measured ? 1 : -1
            let earliest = known.filter { times[$0] == minTime }
            firstRay = earliest.first { r in
                let previous = ((r + step) % s.rays + s.rays) % s.rays
                return times[previous].isNaN || times[previous] != minTime
            } ?? earliest[0]
            startTime = sweepStart
            endTime = sweepStart.map { $0.addingTimeInterval(maxTime) }
        } else {
            startTime = sweepStart
        }

        // Moments: supported types, the 2-byte variant when both sizes of one quantity are present.
        var chosen: [Quantity: MomentPlan] = [:]
        var order: [Quantity] = []
        var unsupported: [String] = []
        var available: [Quantity] = []
        var mnemonics: [String] = []
        let nyquist = header.nyquistVelocity
        let wavelength = header.wavelength > 0 ? header.wavelength : nil
        for (t, h) in s.headers.enumerated() {
            mnemonics.append(IRISDataType.name(h.dataType))
            guard h.dataType != IRISDataType.extendedHeader else { continue }
            guard let type = IRISDataType.table[h.dataType], h.bitsPerBin == type.bits else {
                unsupported.append(IRISDataType.name(h.dataType) + (IRISDataType.table[h.dataType] != nil ? " (\(h.bitsPerBin) bits)" : ""))
                continue
            }
            guard let conversion = type.conversion(nyquist: nyquist, wavelength: wavelength) else {
                unsupported.append(type.mnemonic + " (no " + (type.scale.needsNyquist ? "Nyquist velocity" : "wavelength") + ")")
                continue
            }
            if !available.contains(type.quantity) { available.append(type.quantity) }
            if let quantities, !quantities.contains(type.quantity) { continue }
            let plan = MomentPlan(typeIndex: t, type: type, conversion: conversion)
            if let existing = chosen[type.quantity] {
                if existing.type.bits < type.bits { chosen[type.quantity] = plan }
            } else {
                chosen[type.quantity] = plan
                order.append(type.quantity)
            }
        }

        var attributes: [String: String] = [:]
        attributes["task"] = header.task
        attributes["irisSweep"] = String(s.number)
        attributes["irisDataTypes"] = mnemonics.joined(separator: ",")
        attributes[availableAttribute] = available.map(\.name).joined(separator: ",")
        if !unsupported.isEmpty { attributes["unsupportedIRISTypes"] = unsupported.joined(separator: ",") }
        if let lo = measuredElevations.first, let hi = measuredElevations.last {
            attributes["measuredElevation"] = String(format: "%.2f…%.2f", lo, hi)
        }
        if let n = header.prfRatioLow, n > 1 { attributes["prfRatio"] = "\(n):\(n + 1)" }
        if header.samples > 0 { attributes["samples"] = String(header.samples) }
        if measured < s.rays { attributes["missingRays"] = String(s.rays - measured) }
        if s.malformedRays > 0 { attributes["malformedRays"] = String(s.malformedRays) }
        if anticlockwise * 2 > measured { attributes["rotation"] = "anticlockwise" }

        func positive(_ v: Double?) -> Double? { v.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        let sweep = Sweep(sourceIndex: sourceIndex, elevation: fixed, rayCount: s.rays, binCount: bins,
                          rangeStart: max(0, Double(header.firstBinCentimetres) / 100),
                          rangeStep: Double(header.outputStepCentimetres) / 100,
                          azimuthStart: azimuthStart, azimuthStop: azimuthStop, hasMeasuredAzimuths: true,
                          firstRayIndex: firstRay, startTime: startTime, endTime: endTime, nyquistVelocity: positive(nyquist),
                          highPRF: header.prf > 0 ? Double(header.prf) : nil, lowPRF: positive(header.lowPRF),
                          pulseWidth: positive(Double(header.pulseWidth) / 100), attributes: attributes,
                          rayElevationStart: elevationStart, rayElevationStop: elevationStop)
        return SweepPlan(sourceSweep: index, sweep: sweep, moments: order.compactMap { chosen[$0] })
    }

    static func wrap360(_ a: Double) -> Double {
        let r = a.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    // MARK: Volume

    static func makeVolume(_ file: IndexedFile, plan: FilePlan) throws -> RadarVolume {
        let header = file.header
        guard !plan.sweeps.isEmpty else {
            let why = plan.problems.first.map { ": \($0)" } ?? (file.sweeps.isEmpty ? ": no data records" : "")
            throw IRISError.noSweeps(file.name + why)
        }
        guard header.latitude.isFinite, abs(header.latitude) <= 90 else {
            throw IRISError.malformed("\(file.name): latitude \(header.latitude)")
        }
        let rawName = [header.siteName, header.productSiteName, header.hardwareName].first { !$0.isEmpty } ?? ""
        let id = String(rawName.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
            .map(Character.init))
        let site = RadarSite(id: id, name: displayName(rawName), latitude: header.latitude,
                             longitude: header.longitude, height: header.antennaHeight)

        let sweeps = plan.sweeps.map(\.sweep)
        let nominal = fileNameTime(file.name) ?? header.volumeStart.date(minutesWest: header.recordedMinutesWest)
            ?? sweeps.compactMap(\.startTime).min()
        guard let nominal else { throw IRISError.malformed("\(file.name): no valid time") }

        func plausible(_ v: Double, _ range: ClosedRange<Double>) -> Double? { range.contains(v) ? v : nil }
        var attributes: [String: String] = [:]
        attributes["software"] = header.irisVersion.isEmpty ? "IRIS" : "IRIS \(header.irisVersion)"
        attributes["task"] = header.task
        if header.hybridTaskCount > 1 { attributes["hybridTasks"] = String(header.hybridTaskCount) }
        attributes["taskNumber"] = "\(header.taskMajor).\(header.taskMinor)"
        attributes["scanMode"] = header.scanMode == IRISLayout.ScanMode.ppiSector.rawValue ? "PPI sector"
            : header.scanMode == IRISLayout.ScanMode.ppiContinuous.rawValue ? "PPI" : "mode \(header.scanMode)"
        switch header.polarization {
        case 0: attributes["poltype"] = "single"
        case 2: attributes["poltype"] = "switched-dual"
        case 3: attributes["poltype"] = "simultaneous-dual"
        default: break
        }
        if !header.hardwareName.isEmpty { attributes["irisHardware"] = header.hardwareName }
        if header.declaredSize > file.byteCount {
            attributes["truncated"] = "true"
            attributes["missingBytes"] = String(header.declaredSize - file.byteCount)
        }
        if plan.dropped > 0 { attributes["droppedIncompleteSweeps"] = String(plan.dropped) }
        let found = file.sweeps.count
        if header.sweepCount > found { attributes["missingSweeps"] = String(header.sweepCount - found) }
        if !plan.problems.isEmpty { attributes["readProblems"] = plan.problems.joined(separator: "; ") }

        return RadarVolume(site: site, nominalTime: nominal, sweeps: sweeps,
                           wavelength: plausible(header.wavelength, 0.5...30),
                           beamWidthH: plausible(header.beamWidthH, 0.05...10),
                           beamWidthV: plausible(header.beamWidthV, 0.05...10) ?? plausible(header.beamWidthH, 0.05...10),
                           conventions: "IRIS RAW", sourceDescription: "IRIS RAW " + rawName, attributes: attributes)
    }

    /// `volume` with the site id a radar source gave it, when it is an IRIS volume. An IRIS file names its radar by
    /// the site name typed into IRIS (`ingest_configuration` site name, → `site.id` in lower case), not by a network
    /// id, so the same radar read from another format (ODIM `NOD:`) would count as a second radar. A source that
    /// lists IRIS files knows the id it uses for the radar; the volume takes it (the IRIS id is kept in
    /// `attributes["irisSiteID"]`, the name stays). Volumes of other formats carry their own id and are returned
    /// unchanged, as is every volume when `siteID` is empty.
    public static func adoptingSiteID(_ siteID: String, for volume: RadarVolume) -> RadarVolume {
        guard !siteID.isEmpty, volume.conventions == "IRIS RAW", volume.site.id != siteID else { return volume }
        var adopted = volume
        adopted.attributes["irisSiteID"] = volume.site.id
        adopted.site.id = siteID
        return adopted
    }

    /// "SITE NAME" → "Site Name"; mixed case is kept.
    static func displayName(_ raw: String) -> String {
        guard raw == raw.uppercased() else { return raw }
        return raw.lowercased().split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

extension IRISDataType.Scale {
    var needsNyquist: Bool {
        switch self {
        case .velocity8, .width8: true
        default: false
        }
    }
}
