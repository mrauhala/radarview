import CHDF5
import Foundation

/// Reader for ODIM_H5 polar volumes (`PVOL`) and single scans (`SCAN`).
///
/// The file is walked once under the global HDF5 lock: every attribute group needed for metadata is
/// read, and for each wanted moment the raw stored chunk bytes are collected with `H5Dread_chunk2`
/// (chunked datasets whose pipeline is deflate alone or empty) or, for anything else, read through
/// libhdf5 (`H5Dread`). Each moment is handed to a concurrent queue as soon as its bytes are in, so
/// inflation (libdeflate) and conversion to the canonical `UInt16` encoding run in parallel with the
/// rest of the walk and never hold the lock.
///
/// Sweeps keep file order (numeric order of N in `datasetN`), with `Sweep.sourceIndex = N`.
/// Moments within a sweep are taken in numeric `dataN` order; if two map to the same canonical
/// quantity, the first is kept. Quality groups and non-numeric datasets are ignored.
///
/// All entry points are synchronous and thread-safe; call them off the main thread.
public enum ODIMReader {

    /// Reads a polar volume or single scan. `quantities == nil` loads every quantity.
    /// NEXRAD Level II and IRIS RAW files (recognised by their first bytes) are handed to `NEXRADReader` and
    /// `IRISReader`. `fillRays`: padding rays are repaired by default (`ODIMFillRays`).
    public static func read(url: URL, quantities: Set<Quantity>? = nil,
                            fillRays: FillRayHandling = .repair) throws -> RadarVolume {
        if NEXRADReader.isLevelII(url: url) { return try NEXRADReader.read(url: url, quantities: quantities) }
        if IRISReader.isIRIS(url: url) { return try IRISReader.read(url: url, quantities: quantities) }
        return try load(name: url.path, quantities: quantities, fillRays: fillRays) { try H5File.open(path: url.path) }
    }

    /// Reads a polar volume or single scan from an in-memory HDF5 file image (not copied).
    /// NEXRAD Level II and IRIS RAW data are handed to `NEXRADReader` and `IRISReader`.
    public static func read(data: Data, quantities: Set<Quantity>? = nil,
                            fillRays: FillRayHandling = .repair) throws -> RadarVolume {
        if NEXRADReader.isLevelII(data: data) { return try NEXRADReader.read(data: data, quantities: quantities) }
        if IRISReader.isIRIS(data: data) { return try IRISReader.read(data: data, quantities: quantities) }
        let name = "<in-memory image>"
        return try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, bytes.count > 0 else { throw ODIMError.cannotOpen(name) }
            var image = rv_file_image(bytes: UnsafeMutableRawPointer(mutating: base), size: bytes.count)
            return try withUnsafeMutablePointer(to: &image) { pointer in
                try load(name: name, quantities: quantities, fillRays: fillRays) {
                    try H5File.open(image: pointer, name: "memory-image")
                }
            }
        }
    }

    /// Metadata only: sweeps with empty `moments`, plus which quantities each sweep has. IRIS RAW files are
    /// handed to `IRISReader`.
    public static func readMetadata(url: URL) throws -> (volume: RadarVolume, quantitiesBySweep: [[Quantity]]) {
        if IRISReader.isIRIS(url: url) { return try IRISReader.readMetadata(url: url) }
        let record = try HDF5.withLock {
            let file = try H5File.open(path: url.path)
            return try ODIMWalker.walk(file.id, name: url.path, mode: .metadata, decoder: nil)
        }
        return try assemble(record, decoder: nil)
    }

    /// Reads several files of one radar (one sweep or one quantity per file, or a mix) and merges them into one
    /// volume with `VolumeMerger`: moments of the same physical sweep are combined into one `Sweep`, distinct
    /// sweeps are ordered by start time. `nominalTime`, when given (e.g. the listing's volume time), becomes
    /// the volume's nominal time; otherwise the earliest root time floored to the minute.
    ///
    /// Files are walked one after another under the HDF5 lock (libhdf5 is not thread-safe) while every
    /// moment already collected is inflated and converted in parallel outside it. A file that cannot be read
    /// is reported in `MergedVolume.issues` and skipped; the call throws only if no file can be read.
    /// When any file is IRIS RAW, `IRISReader.readMerged` reads the set (the tasks of a hybrid task).
    public static func readMerged(urls: [URL], quantities: Set<Quantity>? = nil,
                                  nominalTime: Date? = nil, fillRays: FillRayHandling = .repair) throws -> MergedVolume {
        guard !urls.isEmpty else { throw ODIMError.noSweeps("no files to merge") }
        if urls.contains(where: IRISReader.isIRIS(url:)) {
            return try IRISReader.readMerged(urls: urls, quantities: quantities, nominalTime: nominalTime)
        }
        let decoder = ConcurrentDecoder()
        var records: [Result<FileRecord, any Error>] = []
        records.reserveCapacity(urls.count)
        for url in urls {
            records.append(Result {
                try HDF5.withLock {
                    let file = try H5File.open(path: url.path)
                    return try ODIMWalker.walk(file.id, name: url.path, mode: .load(quantities, fillRays: fillRays),
                                               decoder: decoder)
                }
            })
        }
        decoder.wait()

        var inputs: [VolumeMerger.Input] = []
        var issues: [MergeIssue] = []
        var firstError: (any Error)?
        for (url, record) in zip(urls, records) {
            do {
                let volume = try assemble(record.get(), decoder: decoder, fillRays: fillRays).volume
                inputs.append(VolumeMerger.Input(name: url.lastPathComponent, volume: volume))
            } catch {
                firstError = firstError ?? error
                issues.append(.unreadable(file: url.lastPathComponent, reason: String(describing: error)))
            }
        }
        guard !inputs.isEmpty else { throw firstError ?? ODIMError.noSweeps("no readable files") }
        var merged = try VolumeMerger.merge(inputs, nominalTime: nominalTime)
        merged.issues = issues + merged.issues
        return merged
    }

    private static func load(name: String, quantities: Set<Quantity>?, fillRays: FillRayHandling,
                             open: () throws -> H5Handle) throws -> RadarVolume {
        let decoder = ConcurrentDecoder()
        let record: FileRecord
        do {
            record = try HDF5.withLock {
                let file = try open()
                return try ODIMWalker.walk(file.id, name: name, mode: .load(quantities, fillRays: fillRays),
                                           decoder: decoder)
            }
        } catch {
            decoder.wait()
            throw error
        }
        decoder.wait()
        return try assemble(record, decoder: decoder, fillRays: fillRays).volume
    }

    // MARK: Assembly (outside the lock)

    /// `Sweep.attributes` key listing the moments of a sweep that could not be decoded and were left out, with why:
    /// "VRADH (corrupt data at /dataset1/data2/data: …)".
    public static let undecodableAttribute = "undecodable"

    static func assemble(_ record: FileRecord, decoder: ConcurrentDecoder?, fillRays: FillRayHandling = .repair) throws
        -> (volume: RadarVolume, quantitiesBySweep: [[Quantity]]) {
        guard !record.sweeps.isEmpty else { throw ODIMError.noSweeps(record.name) }

        var sweeps: [Sweep] = []
        var quantitiesBySweep: [[Quantity]] = []
        sweeps.reserveCapacity(record.sweeps.count)
        var decoded = 0
        var firstFailure: (any Error)?

        for sweepRecord in record.sweeps {
            var sweep = try makeSweep(sweepRecord, root: record)
            quantitiesBySweep.append(sweepRecord.data.map(\.quantity))
            if let decoder {
                var auxiliary: [Quantity: Moment] = [:]
                var undecodable: [String] = []
                for data in sweepRecord.data {
                    // A moment whose dimensions disagree with the sweep geometry is skipped.
                    guard let ticket = data.decodeTicket, let dimensions = data.dimensions,
                          dimensions.rays == sweep.rayCount, dimensions.bins == sweep.binCount else { continue }
                    // One damaged dataset (a corrupt or cut-short chunk) costs that moment, not the file: the
                    // problem is recorded on the sweep (`undecodableAttribute`) for the data-quality notes.
                    do {
                        let moment = try decoder.moment(ticket)
                        if data.auxiliary {
                            auxiliary[data.quantity] = moment
                        } else {
                            sweep.moments[data.quantity] = moment
                            decoded += 1
                        }
                    } catch {
                        firstFailure = firstFailure ?? error
                        undecodable.append("\(data.quantity.name) (\(error))")
                    }
                }
                if !undecodable.isEmpty { sweep.attributes[Self.undecodableAttribute] = undecodable.joined(separator: "; ") }
                if fillRays == .repair { ODIMFillRays.repair(&sweep, auxiliary: auxiliary) }
            }
            sweeps.append(sweep)
        }
        // Nothing decoded at all: the file is unreadable, and says why.
        if decoded == 0, let firstFailure { throw firstFailure }

        let volume = try makeVolume(record, sweeps: sweeps)
        return (volume, quantitiesBySweep)
    }

    private static func makeVolume(_ record: FileRecord, sweeps: [Sweep]) throws -> RadarVolume {
        let sourceString = record.what.string("source") ?? ""
        let fields = ODIMMetadata.sourceFields(sourceString)
        let id = ODIMMetadata.siteID(fields)

        guard let latitude = record.where_.number("lat") else { throw ODIMError.missingAttribute(path: "/where/lat") }
        guard let longitude = record.where_.number("lon") else { throw ODIMError.missingAttribute(path: "/where/lon") }
        guard latitude.isFinite, abs(latitude) <= 90 else {
            throw ODIMError.invalidAttribute(path: "/where/lat", reason: "\(latitude)")
        }
        guard longitude.isFinite, longitude >= -180, longitude <= 360 else {
            throw ODIMError.invalidAttribute(path: "/where/lon", reason: "\(longitude)")
        }
        let height = record.where_.number("height").flatMap { $0.isFinite ? $0 : nil } ?? 0
        let name = fields["PLC"] ?? SiteNames.name(node: id, wmo: fields["WMO"]) ?? id
        let site = RadarSite(id: id, name: name, latitude: latitude,
                             longitude: longitude > 180 ? longitude - 360 : longitude, height: height)

        let nominal = ODIMMetadata.date(record.what.string("date"), record.what.string("time"))
            ?? sweeps.compactMap(\.startTime).min()
        guard let nominal else { throw ODIMError.missingAttribute(path: "/what/date") }

        // Root how first, then the first sweep's how (NO writes wavelength per sweep).
        let how = [record.how] + (record.sweeps.first.map { [$0.how] } ?? [])
        func positive(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        let wavelength = positive(how.number("wavelength"))
        let beamWidth = positive(how.number("beamwidth"))
        let beamWidthH = positive(how.number("beamwH")) ?? beamWidth
        let beamWidthV = positive(how.number("beamwV")) ?? beamWidth ?? beamWidthH

        var attributes: [String: String] = [:]
        for key in ["object", "version"] { attributes[key] = record.what.string(key) }
        for key in ["system", "software", "sw_version", "simulated", "poltype", "task"] {
            attributes[key] = record.how.string(key)
        }
        for key in ["WMO", "RAD", "WIGOS", "PLC", "CTY", "ORG"] { attributes[key] = fields[key] }

        return RadarVolume(site: site, nominalTime: nominal, sweeps: sweeps, wavelength: wavelength,
                           beamWidthH: beamWidthH, beamWidthV: beamWidthV,
                           conventions: record.rootAttributes.string("Conventions") ?? "",
                           sourceDescription: sourceString, attributes: attributes)
    }

    private static func makeSweep(_ record: SweepRecord, root: FileRecord) throws -> Sweep {
        let path = record.path
        let where_ = [record.where_, root.where_]   // SCAN files may keep geometry at the root
        let how = [record.how, root.how]

        guard let elevation = where_.number("elangle") else { throw ODIMError.missingAttribute(path: path + "/where/elangle") }
        guard elevation.isFinite, elevation >= -10, elevation <= 91 else {
            throw ODIMError.invalidAttribute(path: path + "/where/elangle", reason: "\(elevation)")
        }

        func count(_ name: String, fallback: Int?) throws -> Int {
            if let value = where_.number(name) {
                guard value.isFinite, value >= 1, value <= Double(RawDataset.maxDimension), value == value.rounded() else {
                    throw ODIMError.invalidAttribute(path: path + "/where/" + name, reason: "\(value)")
                }
                return Int(value)
            }
            guard let fallback else { throw ODIMError.missingAttribute(path: path + "/where/" + name) }
            return fallback
        }
        let rays = try count("nrays", fallback: record.dataDimensions?.rays)
        let bins = try count("nbins", fallback: record.dataDimensions?.bins)

        guard let rangeStep = where_.number("rscale") else { throw ODIMError.missingAttribute(path: path + "/where/rscale") }
        guard rangeStep.isFinite, rangeStep > 0, rangeStep < 100_000 else {
            throw ODIMError.invalidAttribute(path: path + "/where/rscale", reason: "\(rangeStep)")
        }
        let rangeStart = ODIMMetadata.rangeStartMetres(where_.number("rstart"))

        var firstRay = 0
        if let a1gate = where_.number("a1gate"), a1gate.isFinite, a1gate >= 0, a1gate < Double(rays) {
            firstRay = Int(a1gate)
        }

        let startTime = ODIMMetadata.date(record.what.string("startdate"), record.what.string("starttime"))
        let endTime = ODIMMetadata.date(record.what.string("enddate"), record.what.string("endtime"))

        func positive(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        let nyquist = positive(how.number("NI"))
        var highPRF = positive(how.number("highprf"))
        var lowPRF = positive(how.number("lowprf"))
        if highPRF == nil || lowPRF == nil, let prf = how.numbers("prf")?.filter({ $0.isFinite && $0 > 0 }), !prf.isEmpty {
            // DMI: root how/prf (single PRF, prffac = 1). DWD: how/prf per ray.
            let factor = how.number("prffac") ?? 1
            if prf.count > 1 {
                highPRF = highPRF ?? prf.max()
                lowPRF = lowPRF ?? prf.min()
            } else if factor == 1 {
                highPRF = highPRF ?? prf[0]
                lowPRF = lowPRF ?? prf[0]
            } else {
                highPRF = highPRF ?? prf[0]
            }
        }
        let pulseWidth = ODIMMetadata.pulseWidthMicroseconds(how.number("pulsewidth"))

        let azimuths = ODIMMetadata.azimuths(rays: rays, how: how)
        let elevations = ODIMMetadata.rayElevations(rays: rays, how: how)

        var attributes: [String: String] = [:]
        for key in ["product", "prodpar"] {
            if let value = record.what.string(key), !value.isEmpty { attributes[key] = value }
        }
        for key in ODIMWalker.sweepAttributeKeys {
            if let value = record.how.string(key), !value.isEmpty { attributes[key] = value }
        }

        return Sweep(sourceIndex: record.index, elevation: elevation, rayCount: rays, binCount: bins,
                     rangeStart: rangeStart, rangeStep: rangeStep,
                     azimuthStart: azimuths.start, azimuthStop: azimuths.stop,
                     hasMeasuredAzimuths: azimuths.measured, firstRayIndex: firstRay,
                     startTime: startTime, endTime: endTime, nyquistVelocity: nyquist,
                     highPRF: highPRF, lowPRF: lowPRF, pulseWidth: pulseWidth, attributes: attributes,
                     rayElevationStart: elevations?.start, rayElevationStop: elevations?.stop)
    }
}

// MARK: - File walk (under the lock)

struct DataRecord: Sendable {
    var index: Int
    var path: String
    var sourceName: String
    var quantity: Quantity
    /// Dataset dimensions, known when the moment was loaded.
    var dimensions: (rays: Int, bins: Int)?
    /// Ticket of the moment in the `ConcurrentDecoder`, when loaded.
    var decodeTicket: Int?
    /// Loaded only for the fill-ray check (`ODIMFillRays`), not part of the volume.
    var auxiliary = false
}

struct SweepRecord: Sendable {
    var index: Int
    var path: String
    var what: AttributeSet
    var where_: AttributeSet
    var how: AttributeSet
    var data: [DataRecord]
    /// Dimensions of the first moment dataset, used when `where/nrays` or `where/nbins` is missing.
    var dataDimensions: (rays: Int, bins: Int)?
}

struct FileRecord: Sendable {
    var name: String
    var rootAttributes: AttributeSet
    var what: AttributeSet
    var where_: AttributeSet
    var how: AttributeSet
    var sweeps: [SweepRecord]
}

enum ODIMWalker {
    enum Mode {
        case metadata
        /// Load `quantities` (nil: all). With `.repair` and a restricted set, the fill-ray check's reflectivity
        /// references are loaded too (as auxiliary moments).
        case load(Set<Quantity>?, fillRays: FillRayHandling = .repair)
    }

    /// Sweep-level `how` attributes copied into `Sweep.attributes`.
    static let sweepAttributeKeys = ["task", "task_args", "scan_optimized", "polmode", "malfunc", "scan_index",
                                     "Dclutter", "clutterType", "rpm", "antspeed"]
    /// The only sweep-level `how` attributes read. FMI writes ~55 per sweep; reading them all costs about
    /// 1 ms per volume. Anything `makeSweep`, `makeVolume` or `ODIMMetadata.azimuths` asks of a sweep's
    /// `how` must be listed here.
    static let sweepHowNames = ["NI", "highprf", "lowprf", "prf", "prffac", "pulsewidth",
                                "startazA", "stopazA", "azangels", "astart", "startelA", "stopelA",
                                "wavelength", "beamwH", "beamwV", "beamwidth"] + sweepAttributeKeys

    /// `prefixN` → N for N ≥ 0 written in plain decimal digits.
    static func numberedName(_ name: String, prefix: String) -> Int? {
        guard name.hasPrefix(prefix) else { return nil }
        let digits = name.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.count <= 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    static func walk(_ file: hid_t, name: String, mode: Mode, decoder: ConcurrentDecoder?) throws -> FileRecord {
        let rootWhat = AttributeSet.read(file, group: "what")
        var record = FileRecord(name: name, rootAttributes: AttributeSet.read(file), what: rootWhat,
                                where_: AttributeSet.read(file, group: "where"),
                                how: AttributeSet.read(file, group: "how"), sweeps: [])

        let sweepNames = H5Links.names(in: file)
            .compactMap { link in numberedName(link, prefix: "dataset").map { ($0, link) } }
            .sorted { $0.0 < $1.0 }

        for (index, link) in sweepNames {
            guard let group = H5Links.openGroup(file, link) else { continue }
            let path = "/" + link
            var sweep = SweepRecord(index: index, path: path,
                                    what: AttributeSet.read(group.id, group: "what"),
                                    where_: AttributeSet.read(group.id, group: "where"),
                                    how: AttributeSet.read(group.id, group: "how", names: sweepHowNames), data: [])
            let needDimensions = !sweep.where_.has("nrays") || !sweep.where_.has("nbins")

            let dataNames = H5Links.names(in: group.id)
                .compactMap { link in numberedName(link, prefix: "data").map { ($0, link) } }
                .sorted { $0.0 < $1.0 }
            var seen = Set<Quantity>()

            for (dataIndex, dataLink) in dataNames {
                guard let dataGroup = H5Links.openGroup(group.id, dataLink) else { continue }
                let dataPath = path + "/" + dataLink
                // Only `quantity` until the moment is known to be wanted: attribute reads dominate the walk.
                let whatGroup = H5Handle(allowingInvalid: H5Gopen2(dataGroup.id, "what", HDF5.defaultPlist))
                let whatID = whatGroup.id
                var what = whatGroup.isValid ? AttributeSet.read(whatID, names: ["quantity"]) : .empty
                guard let sourceName = [what, sweep.what].string("quantity")?.trimmingCharacters(in: .whitespaces),
                      !sourceName.isEmpty else { continue }
                let quantity = Quantity(odimName: sourceName)
                guard !seen.contains(quantity) else { continue }

                var wanted = false
                var auxiliary = false
                if case .load(let requested, let fillRays) = mode {
                    wanted = requested?.contains(quantity) ?? true
                    if !wanted, fillRays == .repair, requested != nil, ODIMFillRays.references.contains(quantity) {
                        wanted = true
                        auxiliary = true
                    }
                }
                var data = DataRecord(index: dataIndex, path: dataPath, sourceName: sourceName, quantity: quantity)
                data.auxiliary = auxiliary
                if wanted || (needDimensions && sweep.dataDimensions == nil) {
                    guard let dataset = H5Links.openDataset(dataGroup.id, "data") else { continue }
                    if wanted, let decoder {
                        if whatGroup.isValid { what = AttributeSet.read(whatID) }
                        let scaling = try scaling([what, sweep.what], path: dataPath + "/what")
                        guard let raw = try RawDataset.read(dataset.id, path: dataPath + "/data") else { continue }
                        data.dimensions = (raw.rays, raw.bins)
                        data.decodeTicket = decoder.submit(DecodeJob(quantity: quantity, sourceName: sourceName,
                                                                     scaling: scaling, raw: raw))
                    } else {
                        data.dimensions = try RawDataset.dimensions(dataset.id, path: dataPath + "/data")
                    }
                    if sweep.dataDimensions == nil { sweep.dataDimensions = data.dimensions }
                } else if H5Lexists(dataGroup.id, "data", HDF5.defaultPlist) <= 0 {
                    continue
                }
                seen.insert(quantity)
                sweep.data.append(data)
            }
            record.sweeps.append(sweep)
        }
        return record
    }

    private static func scaling(_ chain: [AttributeSet], path: String) throws -> SourceScaling {
        let gain = chain.number("gain") ?? 1
        let offset = chain.number("offset") ?? 0
        guard gain.isFinite, gain != 0 else { throw ODIMError.invalidAttribute(path: path + "/gain", reason: "\(gain)") }
        guard offset.isFinite else { throw ODIMError.invalidAttribute(path: path + "/offset", reason: "\(offset)") }
        func sentinel(_ name: String) -> Double? { chain.number(name).flatMap { $0.isNaN ? nil : $0 } }
        return SourceScaling(gain: gain, offset: offset, nodata: sentinel("nodata"), undetect: sentinel("undetect"))
    }
}
