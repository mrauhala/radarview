import Foundation

// The data level of IRIS RAW products: sweeps made of records, and the run-length compressed rays in them.
//
// A sweep starts on a new record (the `raw_prod_bhdr` sweep number changes) with one `ingest_data_header` per
// data type, then its rays, interleaved by type: ray 0 of every type in header order, ray 1 of every type, …
// The rays form one stream of 16-bit words that runs on from record to record (each record's 12-byte header
// is skipped); a run may cross a record boundary. Each ray is coded as control words:
//
//   0x8000 + n   n data words follow (copied)
//   n (2…0x7fff) n zero words (0 and 2 are not used by IRIS; read here as 0 and 2 zero words)
//   1            end of ray
//
// Decoded, a ray is a 6-word header (BIN2 azimuth and elevation at the start, BIN2 azimuth and elevation at the
// end, bins, seconds since the sweep started) followed by the bins: one word each for 2-byte types, two bins
// per word (low byte first) for 1-byte types. Bins after the last coded word are zero. A ray with no words at
// all is a ray that was not recorded. With extended headers, data type 0 comes first in each group; its ray is
// read as the same 6-word header followed by the extended header, whose first field is the time in milliseconds
// since the sweep started (SINT4). The guide lists the extended header's fields but not whether a ray header
// precedes them; this layout has not been checked against a real file with extended headers.

/// One sweep of one file: its compressed stream and, after `index()`, where each ray starts and what its
/// header says.
struct IRISSweep: Sendable {
    var headers: [IRISIngestDataHeader]
    /// The compressed stream: the sweep's record payloads after the ingest data headers, in order.
    var words: [UInt16]
    /// `raw_prod_bhdr` sweep number.
    var number: Int
    /// The stream had to stop at the end of the file (or of the sweep's records) before its last ray.
    var cutShort = false

    // Filled by `index()`.
    var rays = 0
    var types = 0
    /// Word index of the first control word of ray `r` of type `t` at `r * types + t`; −1 when not reached.
    var rayStart: [Int32] = []
    /// Bins of ray `r` of type `t` (its header), −1 for a ray without a header (not recorded, or malformed).
    var rayBins: [Int32] = []
    /// Per ray, from the first non-extended-header type with a header.
    var hasGeometry: [Bool] = []
    var azimuthStart: [Float] = []
    var azimuthStop: [Float] = []
    var elevationStart: [Float] = []
    var elevationStop: [Float] = []
    /// Seconds since the sweep start (ray header), or milliseconds / 1000 from the extended header.
    var time: [Double] = []
    /// Every ray of every type ended with an end-of-ray code.
    var complete = false
    /// Rays shorter than their 6-word header.
    var malformedRays = 0

    /// Largest rays per sweep and bins per ray accepted (IRIS allows 0.1° rays and a few thousand bins).
    static let maxRays = 1 << 14
    static let maxBins = 1 << 15
    /// Output words read from an extended-header ray.
    static let extendedHeaderWords = 8

    /// Walks the stream once: ray starts, ray headers, completeness. Reads only control words and headers.
    mutating func index() {
        types = headers.count
        rays = headers.first.map { max(0, min(Self.maxRays, $0.raysExpected)) } ?? 0
        let total = rays * types
        rayStart = [Int32](repeating: -1, count: total)
        rayBins = [Int32](repeating: -1, count: total)
        hasGeometry = [Bool](repeating: false, count: rays)
        azimuthStart = [Float](repeating: 0, count: rays)
        azimuthStop = [Float](repeating: 0, count: rays)
        elevationStart = [Float](repeating: 0, count: rays)
        elevationStop = [Float](repeating: 0, count: rays)
        time = [Double](repeating: .nan, count: rays)
        complete = total > 0
        let isExtended = headers.map { $0.dataType == IRISDataType.extendedHeader }
        let n = words.count
        var w = 0
        var head = [UInt16](repeating: 0, count: Self.extendedHeaderWords)

        words.withUnsafeBufferPointer { stream in
            outer: for r in 0..<rays {
                for t in 0..<types {
                    let slot = r * types + t
                    rayStart[slot] = Int32(truncatingIfNeeded: w)
                    let want = isExtended[t] ? Self.extendedHeaderWords : 6
                    var p = 0          // output words so far
                    var ended = false
                    while w < n {
                        let c = stream[w]
                        w += 1
                        if c & 0x8000 != 0 {
                            let k = Int(c & 0x7fff)
                            guard k <= n - w else { w = n; break }   // a data run past the end of the stream
                            var j = 0
                            while p < want, j < k { head[p] = stream[w + j]; p += 1; j += 1 }
                            p += k - j
                            w += k
                        } else if c == 1 {
                            ended = true
                            break
                        } else {
                            let k = Int(c)
                            var j = 0
                            while p < want, j < k { head[p] = 0; p += 1; j += 1 }
                            p += k - j
                        }
                    }
                    guard ended else {
                        rayStart[slot] = -1
                        complete = false
                        break outer
                    }
                    if p == 0 { continue }   // not recorded
                    guard p >= 6 else { malformedRays += 1; continue }
                    rayBins[slot] = Int32(min(Self.maxBins, Int(head[4])))
                    if isExtended[t] {
                        if p >= 8 {
                            let ms = Int32(bitPattern: UInt32(head[6]) | UInt32(head[7]) << 16)
                            if ms >= 0, ms < 3_600_000 { time[r] = Double(ms) / 1000 }
                        }
                    } else if !hasGeometry[r] {
                        hasGeometry[r] = true
                        azimuthStart[r] = Float(Double(head[0]) * 360 / 65536)
                        elevationStart[r] = Self.signedElevation(head[1])
                        azimuthStop[r] = Float(Double(head[2]) * 360 / 65536)
                        elevationStop[r] = Self.signedElevation(head[3])
                        if time[r].isNaN { time[r] = Double(head[5]) }
                    }
                }
            }
        }
    }

    static func signedElevation(_ binary: UInt16) -> Float {
        let degrees = Double(binary) * 360 / 65536
        return Float(degrees > 180 ? degrees - 360 : degrees)
    }

    /// Ray groups fully present (every type's ray ended).
    var decodedRays: Int {
        guard types > 0 else { return 0 }
        if complete { return rays }
        var r = 0
        while r < rays, rayStart[r * types + types - 1] >= 0 { r += 1 }
        return r
    }

    /// Writes type `t`'s rays into `plane` (`rays × bins`, already nodata): a recorded ray's bins up to its own
    /// bin count are undetect, then its coded words overwrite them. `table` maps 1-byte samples (two per word);
    /// nil copies 2-byte codes as they are.
    func fill(type t: Int, table: [UInt16]?, plane: UnsafeMutablePointer<UInt16>, bins: Int) {
        let n = words.count
        let is8 = table != nil
        words.withUnsafeBufferPointer { stream in
            (table ?? []).withUnsafeBufferPointer { lut in
                for r in 0..<min(rays, decodedRays) {
                    let slot = r * types + t
                    let rayBinCount = Int(rayBins[slot])
                    guard rayBinCount >= 0, rayStart[slot] >= 0 else { continue }
                    let nb = min(rayBinCount, bins)
                    let row = plane + r * bins
                    if nb > 0 { row.update(repeating: MomentEncoding.undetectCode, count: nb) }
                    var w = Int(rayStart[slot])
                    var p = 0   // output words, header included
                    while w < n {
                        let c = stream[w]
                        w += 1
                        if c & 0x8000 != 0 {
                            let k = Int(c & 0x7fff)
                            guard k <= n - w else { break }
                            // Words p..<p+k of the ray; the bins start at word 6.
                            var j = max(0, 6 - p)
                            if is8 {
                                while j < k {
                                    let b = 2 * (p + j - 6)
                                    guard b < nb else { break }
                                    let word = stream[w + j]
                                    row[b] = lut[Int(word & 0xff)]
                                    if b + 1 < nb { row[b + 1] = lut[Int(word >> 8)] }
                                    j += 1
                                }
                            } else {
                                let first = p + j - 6
                                let count = min(k - j, nb - first)
                                if count > 0 {
                                    (row + first).update(from: stream.baseAddress! + w + j, count: count)
                                }
                            }
                            p += k
                            w += k
                        } else if c == 1 {
                            break
                        } else {
                            p += Int(c)   // zeros: the row already holds undetect there
                        }
                    }
                }
            }
        }
    }
}

extension IRISSweep {
    /// Splits the data records (record 2 on) into sweeps by the `raw_prod_bhdr` sweep number. A record cut
    /// short by the end of the file contributes what it has. Problems (a sweep without ingest data headers)
    /// are returned as text; the sweep is left out.
    static func split(_ bytes: LittleEndianBytes, maxTypes: Int = 160) -> (sweeps: [IRISSweep], problems: [String]) {
        let size = IRISLayout.recordSize
        var sweeps: [IRISSweep] = []
        var problems: [String] = []
        var record = 2
        while bytes.has(record * size, IRISLayout.bhdrSize) {
            let number = Int(bytes.i16(record * size + 2))
            // The run of records with this sweep number.
            var end = record + 1
            while bytes.has(end * size, IRISLayout.bhdrSize), Int(bytes.i16(end * size + 2)) == number { end += 1 }
            defer { record = end }
            // Records with sweep number 0 or less are padding (zero-filled tails), not sweeps.
            guard number > 0 else { continue }

            var headers: [IRISIngestDataHeader] = []
            var o = record * size + IRISLayout.bhdrSize
            let recordEnd = min(bytes.count, (record + 1) * size)
            while headers.count < maxTypes, o + IRISLayout.ingestDataHeaderSize <= recordEnd,
                  bytes.i16(o) == IRISLayout.ingestDataHeaderID {
                headers.append(IRISIngestDataHeader(bytes, at: o))
                o += IRISLayout.ingestDataHeaderSize
            }
            guard !headers.isEmpty else {
                problems.append("sweep \(number) (record \(record)): no ingest data header")
                continue
            }
            // The stream: the rest of the first record, then every following record after its 12-byte header.
            var ranges: [Range<Int>] = [o..<recordEnd]
            for r in (record + 1)..<end {
                let lo = r * size + IRISLayout.bhdrSize
                ranges.append(lo..<min(bytes.count, (r + 1) * size))
            }
            let total = ranges.reduce(0) { $0 + max(0, $1.count) / 2 }
            var words = [UInt16](repeating: 0, count: total)
            words.withUnsafeMutableBytes { out in
                guard let dst = out.baseAddress else { return }
                var at = 0
                for range in ranges where range.count >= 2 {
                    let count = range.count / 2 * 2
                    dst.advanced(by: at).copyMemory(from: bytes.base.advanced(by: range.lowerBound), byteCount: count)
                    at += count
                }
            }
            #if _endian(big)
            for i in words.indices { words[i] = UInt16(littleEndian: words[i]) }
            #endif
            let cut = !bytes.has(record * size, (end - record) * size)
            sweeps.append(IRISSweep(headers: headers, words: words, number: number, cutShort: cut))
        }
        return (sweeps, problems)
    }
}
