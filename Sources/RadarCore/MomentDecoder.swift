import CDeflate
import Foundation

/// Source scaling of a moment: physical value = raw × gain + offset; nil sentinels are absent.
struct SourceScaling: Sendable, Equatable {
    var gain: Double
    var offset: Double
    var nodata: Double?
    var undetect: Double?
}

/// One moment to inflate and convert outside the HDF5 lock.
struct DecodeJob: Sendable {
    var quantity: Quantity
    var sourceName: String
    var scaling: SourceScaling
    var raw: RawDataset
}

/// Inflates and converts moments to the canonical encoding (see `MomentEncoding`):
/// `UInt16` codes, 0 = undetect, 65535 = nodata, value = code × gain + offset.
///
/// Conversion rules, chosen so that no valid source code can collide with a sentinel:
///  - 8- and 16-bit integers: the valid code range is the type's range with sentinels trimmed off both
///    ends. If it spans at most 65534 codes (always true for 8-bit, and for 16-bit with sentinels at the
///    ends, e.g. uint16 0/65535 or int16 −32768/−32767), codes are shifted by `1 − lo` exactly and the
///    offset is adjusted (`offset' = offset − shift × gain`). uint8 0/255 and uint16 0/65535 come out
///    unchanged; FR VRADH uint8 (undetect 254, nodata 255) shifts by +1; SE int16 shifts by +32767.
///    uint16 with undetect 0 and nodata 65535 is inflated straight into the plane (no conversion pass).
///  - Wider integers: the same shift computed from the data's actual min/max when it fits, exact.
///  - Floats (and integers whose data span more than 65534 codes): requantised in physical units with
///    the finest 1-2-5 step that fits the data range into 65000 codes; error ≤ step / 2. NaN/inf → nodata.
///  - If undetect == nodata, matching samples become undetect.
enum MomentDecoder {

    /// Decodes one job with a fresh libdeflate decompressor.
    static func decode(_ job: DecodeJob) throws -> Moment {
        guard let inflater = libdeflate_alloc_decompressor() else {
            throw ODIMError.corruptData(path: job.raw.path, reason: "cannot allocate a decompressor")
        }
        defer { libdeflate_free_decompressor(inflater) }
        return try decode(job, inflater: inflater)
    }

    static func decode(_ job: DecodeJob, inflater: OpaquePointer) throws -> Moment {
        let raw = job.raw
        let plan = ConversionPlan(type: raw.type, scaling: job.scaling)
        var encoding = MomentEncoding(gain: job.scaling.gain, offset: job.scaling.offset)
        let plane = try PlaneBuffer(rays: raw.rays, bins: raw.bins) { out in
            guard let destination = out.baseAddress else { return }
            switch plan {
            case .identity:
                try assemble(raw, into: UnsafeMutableRawPointer(destination), inflater: inflater)
            case .small(let shift, let undetect, let nodata):
                try withSourceSamples(raw, inflater: inflater) { source in
                    convertSmall(source, type: raw.type, count: out.count, shift: shift,
                                 undetect: undetect, nodata: nodata, into: destination)
                }
                encoding.offset = job.scaling.offset - Double(shift) * job.scaling.gain
            case .general:
                try withSourceSamples(raw, inflater: inflater) { source in
                    encoding = convertGeneral(source, type: raw.type, count: out.count,
                                              scaling: job.scaling, into: destination)
                }
            }
        }
        let sourceEncoding = SourceEncoding(dataType: raw.type.rawValue, gain: job.scaling.gain,
                                            offset: job.scaling.offset,
                                            nodata: job.scaling.nodata ?? .nan,
                                            undetect: job.scaling.undetect ?? .nan)
        return Moment(quantity: job.quantity, sourceName: job.sourceName, encoding: encoding,
                      sourceEncoding: sourceEncoding, plane: plane)
    }

    // MARK: Assembly

    /// Gives `body` the full `rays × bins` source samples in native layout.
    private static func withSourceSamples(_ raw: RawDataset, inflater: OpaquePointer,
                                          _ body: (UnsafeRawPointer) throws -> Void) throws {
        let byteCount = raw.rays * raw.bins * raw.type.byteCount
        if case .samples(let bytes) = raw.storage {
            guard bytes.count == byteCount else {
                throw ODIMError.corruptData(path: raw.path, reason: "read \(bytes.count) bytes, expected \(byteCount)")
            }
            try bytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                try body(base)
            }
            return
        }
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        defer { scratch.deallocate() }
        try assemble(raw, into: scratch, inflater: inflater)
        try body(UnsafeRawPointer(scratch))
    }

    /// Writes the `rays × bins` samples (source type, native layout) to `destination`.
    private static func assemble(_ raw: RawDataset, into destination: UnsafeMutableRawPointer,
                                 inflater: OpaquePointer) throws {
        let elementSize = raw.type.byteCount
        let rowBytes = raw.bins * elementSize
        switch raw.storage {
        case .samples(let bytes):
            guard bytes.count == raw.rays * rowBytes else {
                throw ODIMError.corruptData(path: raw.path, reason: "read \(bytes.count) bytes, expected \(raw.rays * rowBytes)")
            }
            bytes.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress { destination.copyMemory(from: base, byteCount: buffer.count) }
            }

        case .chunks(let chunkRays, let chunkBins, let chunks):
            let chunkBytes = chunkRays * chunkBins * elementSize
            // One chunk covering exactly the dataset: inflate in place.
            if chunks.count == 1, chunkRays == raw.rays, chunkBins == raw.bins {
                try unpack(chunks[0], into: destination, byteCount: chunkBytes, path: raw.path, inflater: inflater)
                return
            }
            let scratch = UnsafeMutableRawPointer.allocate(byteCount: chunkBytes, alignment: 64)
            defer { scratch.deallocate() }
            for chunk in chunks {
                guard chunk.rayOffset >= 0, chunk.rayOffset < raw.rays, chunk.binOffset >= 0, chunk.binOffset < raw.bins else {
                    throw ODIMError.invalidLayout(path: raw.path, reason: "chunk offset (\(chunk.rayOffset), \(chunk.binOffset)) outside dataset")
                }
                try unpack(chunk, into: scratch, byteCount: chunkBytes, path: raw.path, inflater: inflater)
                // Edge chunks are stored full-size: crop to the dataset.
                let rays = min(chunkRays, raw.rays - chunk.rayOffset)
                let copyBytes = min(chunkBins, raw.bins - chunk.binOffset) * elementSize
                let chunkRowBytes = chunkBins * elementSize
                var target = destination + chunk.rayOffset * rowBytes + chunk.binOffset * elementSize
                var source = UnsafeRawPointer(scratch)
                for _ in 0..<rays {
                    target.copyMemory(from: source, byteCount: copyBytes)
                    target += rowBytes
                    source += chunkRowBytes
                }
            }
        }
    }

    /// Inflates (or copies) one chunk; its decompressed size must be exactly `byteCount`.
    private static func unpack(_ chunk: RawChunk, into destination: UnsafeMutableRawPointer, byteCount: Int,
                               path: String, inflater: OpaquePointer) throws {
        try chunk.bytes.withUnsafeBytes { input in
            guard let inputBase = input.baseAddress else {
                throw ODIMError.corruptData(path: path, reason: "empty chunk at (\(chunk.rayOffset), \(chunk.binOffset))")
            }
            if !chunk.compressed {
                guard input.count == byteCount else {
                    throw ODIMError.corruptData(path: path, reason: "unfiltered chunk of \(input.count) bytes, expected \(byteCount)")
                }
                destination.copyMemory(from: inputBase, byteCount: byteCount)
                return
            }
            var produced = 0
            let result = libdeflate_zlib_decompress(inflater, inputBase, input.count, destination, byteCount, &produced)
            guard result == LIBDEFLATE_SUCCESS else {
                let reason = result == LIBDEFLATE_INSUFFICIENT_SPACE ? "inflates to more than \(byteCount) bytes" : "zlib stream invalid (libdeflate \(result.rawValue))"
                throw ODIMError.corruptData(path: path, reason: "chunk at (\(chunk.rayOffset), \(chunk.binOffset)) \(reason)")
            }
            guard produced == byteCount else {
                throw ODIMError.corruptData(path: path, reason: "chunk at (\(chunk.rayOffset), \(chunk.binOffset)) inflates to \(produced) bytes, expected \(byteCount)")
            }
        }
    }

    // MARK: Conversion

    enum ConversionPlan: Equatable {
        /// uint16 with undetect 0 and nodata 65535: the source codes are already canonical.
        case identity
        /// Exact shift for 8/16-bit integers; sentinels absent are `Int32.min` (never matches).
        case small(shift: Int32, undetect: Int32, nodata: Int32)
        /// Data-dependent (wide integers, floats, 16-bit with too few sentinels).
        case general

        init(type: SampleType, scaling: SourceScaling) {
            let range: ClosedRange<Int64>
            switch type {
            case .uint8: range = 0...255
            case .int8: range = -128...127
            case .uint16: range = 0...65535
            case .int16: range = -32768...32767
            default: self = .general; return
            }
            let undetect = integralSentinel(scaling.undetect, in: range)
            let nodata = integralSentinel(scaling.nodata, in: range)
            var lo = range.lowerBound, hi = range.upperBound
            while lo <= hi, lo == undetect || lo == nodata { lo += 1 }
            while hi >= lo, hi == undetect || hi == nodata { hi -= 1 }
            guard hi - lo + 1 <= 65534 else { self = .general; return }
            let shift = 1 - lo
            if type == .uint16, shift == 0, undetect == nil || undetect == 0, nodata == nil || nodata == 65535 {
                self = .identity
            } else {
                self = .small(shift: Int32(shift), undetect: undetect.map { Int32($0) } ?? .min,
                              nodata: nodata.map { Int32($0) } ?? .min)
            }
        }
    }

    /// A sentinel that can actually occur in an integer type: integral and in range.
    static func integralSentinel(_ value: Double?, in range: ClosedRange<Int64>) -> Int64? {
        guard let value, value.isFinite, value == value.rounded(),
              value >= Double(range.lowerBound), value <= Double(range.upperBound) else { return nil }
        return Int64(value)
    }

    private static func convertSmall(_ source: UnsafeRawPointer, type: SampleType, count: Int, shift: Int32,
                                     undetect: Int32, nodata: Int32, into out: UnsafeMutablePointer<UInt16>) {
        switch type {
        case .uint8: shiftLoop(source, UInt8.self, count, shift, undetect, nodata, out)
        case .int8: shiftLoop(source, Int8.self, count, shift, undetect, nodata, out)
        case .uint16: shiftLoop(source, UInt16.self, count, shift, undetect, nodata, out)
        case .int16: shiftLoop(source, Int16.self, count, shift, undetect, nodata, out)
        default: preconditionFailure("convertSmall called for \(type)")
        }
    }

    @inline(__always)
    private static func shiftLoop<T: FixedWidthInteger>(_ source: UnsafeRawPointer, _: T.Type, _ count: Int,
                                                         _ shift: Int32, _ undetect: Int32, _ nodata: Int32,
                                                         _ out: UnsafeMutablePointer<UInt16>) {
        source.withMemoryRebound(to: T.self, capacity: count) { input in
            for i in 0..<count {
                let code = Int32(truncatingIfNeeded: input[i])
                var value = UInt16(truncatingIfNeeded: code &+ shift)
                value = code == nodata ? 65535 : value
                value = code == undetect ? 0 : value
                out[i] = value
            }
        }
    }

    private static func convertGeneral(_ source: UnsafeRawPointer, type: SampleType, count: Int,
                                       scaling: SourceScaling, into out: UnsafeMutablePointer<UInt16>) -> MomentEncoding {
        switch type {
        case .uint8: generalLoop(source, UInt8.self, count, scaling, out)
        case .int8: generalLoop(source, Int8.self, count, scaling, out)
        case .uint16: generalLoop(source, UInt16.self, count, scaling, out)
        case .int16: generalLoop(source, Int16.self, count, scaling, out)
        case .uint32: generalLoop(source, UInt32.self, count, scaling, out)
        case .int32: generalLoop(source, Int32.self, count, scaling, out)
        case .uint64: generalLoop(source, UInt64.self, count, scaling, out)
        case .int64: generalLoop(source, Int64.self, count, scaling, out)
        case .float32: generalLoop(source, Float.self, count, scaling, out)
        case .float64: generalLoop(source, Double.self, count, scaling, out)
        }
    }

    private static func generalLoop<T: RawSample>(_ source: UnsafeRawPointer, _: T.Type, _ count: Int,
                                                   _ scaling: SourceScaling,
                                                   _ out: UnsafeMutablePointer<UInt16>) -> MomentEncoding {
        source.withMemoryRebound(to: T.self, capacity: count) { input in
            let nodata = T.sentinel(scaling.nodata)
            let undetect = T.sentinel(scaling.undetect)

            // Pass 1: range of valid raw values.
            var lo = Double.infinity, hi = -Double.infinity
            for i in 0..<count {
                let v = input[i]
                if v == nodata || v == undetect { continue }
                let d = v.doubleValue
                guard d.isFinite else { continue }
                lo = min(lo, d)
                hi = max(hi, d)
            }
            if lo > hi { lo = 0; hi = 0 }    // nothing valid

            // Exact integer shift when the data fit.
            if T.isInteger, hi - lo <= 65533 {
                let shift = 1 - lo
                for i in 0..<count {
                    let v = input[i]
                    // Clamp in floating point first: sentinel codes may lie far outside [lo, hi].
                    var value = UInt16(min(max(v.doubleValue + shift, 0), 65535))
                    if v == nodata { value = 65535 }
                    if v == undetect { value = 0 }
                    out[i] = value
                }
                return MomentEncoding(gain: scaling.gain, offset: scaling.offset - shift * scaling.gain)
            }

            // Requantise physical values.
            let p0 = lo * scaling.gain + scaling.offset, p1 = hi * scaling.gain + scaling.offset
            let physicalLo = min(p0, p1), physicalHi = max(p0, p1)
            let step = niceStep(covering: physicalHi - physicalLo)
            let offset = ((physicalLo / step).rounded(.down) - 1) * step
            let inverseStep = 1 / step
            for i in 0..<count {
                let v = input[i]
                let physical = v.doubleValue * scaling.gain + scaling.offset
                var value: UInt16
                let code = ((physical - offset) * inverseStep).rounded()
                if physical.isFinite, !code.isNaN {
                    // NaN when the file's gain makes the range overflow (offset or step NaN): nodata, not a trap.
                    value = UInt16(min(max(code, 1), 65534))
                } else {
                    value = 65535
                }
                if v == nodata { value = 65535 }
                if v == undetect { value = 0 }
                out[i] = value
            }
            return MomentEncoding(gain: step, offset: offset)
        }
    }

    /// The finest 1-2-5 × 10ⁿ step that spans `range` in at most 65000 codes.
    static func niceStep(covering range: Double) -> Double {
        let target = max(range / 65000, 1e-9)
        let decade = pow(10, (log10(target)).rounded(.down))
        for multiplier in [1.0, 2.0, 5.0, 10.0] where multiplier * decade >= target * (1 - 1e-12) {
            return multiplier * decade
        }
        return 10 * decade
    }
}

/// Sample types the general converter handles.
protocol RawSample: Equatable {
    var doubleValue: Double { get }
    static var isInteger: Bool { get }
    /// The sentinel as it can appear in this type, or nil if it cannot occur.
    static func sentinel(_ value: Double?) -> Self?
}

extension RawSample where Self: FixedWidthInteger {
    static var isInteger: Bool { true }
    var doubleValue: Double { Double(self) }
    static func sentinel(_ value: Double?) -> Self? { value.flatMap { $0.isFinite ? Self(exactly: $0) : nil } }
}

extension RawSample where Self: BinaryFloatingPoint {
    static var isInteger: Bool { false }
    static func sentinel(_ value: Double?) -> Self? { value.map { Self($0) } }
}

extension UInt8: RawSample {}
extension Int8: RawSample {}
extension UInt16: RawSample {}
extension Int16: RawSample {}
extension UInt32: RawSample {}
extension Int32: RawSample {}
extension UInt64: RawSample {}
extension Int64: RawSample {}
extension Float: RawSample { var doubleValue: Double { Double(self) } }
extension Double: RawSample { var doubleValue: Double { self } }

/// Decodes moments on the global concurrent queue as soon as their bytes have been collected, so
/// inflation overlaps the rest of the serial, lock-held file walk.
final class ConcurrentDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<Moment, any Error>?] = []    // guarded by `lock`
    private let group = DispatchGroup()
    private let queue = DispatchQueue.global(qos: .userInitiated)

    /// Starts decoding `job`; returns the ticket to collect it with after `wait()`.
    func submit(_ job: DecodeJob) -> Int {
        let ticket = lock.withLock {
            results.append(nil)
            return results.count - 1
        }
        queue.async(group: group) { [self] in
            let result = Result { try MomentDecoder.decode(job) }
            lock.withLock { results[ticket] = result }
        }
        return ticket
    }

    /// Blocks until every submitted job has finished.
    func wait() { group.wait() }

    /// The decoded moment for `ticket`; call after `wait()`. Rethrows the job's error.
    func moment(_ ticket: Int) throws -> Moment {
        let result = lock.withLock { results.indices.contains(ticket) ? results[ticket] : nil }
        guard let result else { throw ODIMError.corruptData(path: "", reason: "decode job \(ticket) did not run") }
        return try result.get()
    }
}
