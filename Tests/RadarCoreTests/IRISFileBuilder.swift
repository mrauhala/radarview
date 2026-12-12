import Foundation
@testable import RadarCore

/// Writes synthetic IRIS RAW product files for the reader tests, from the layout in the IRIS Programming Guide
/// ("RAW Product Format", "Data Compression Algorithm", the header structures): record 0 `product_hdr`, record 1
/// `ingest_header`, then 6144-byte data records with a 12-byte `raw_prod_bhdr`, one `ingest_data_header` per data
/// type at the start of each sweep, and the run-length compressed rays. All names and values are made up.
struct IRISFileBuilder {
    struct DataType {
        var code: Int
        var bits: Int
    }

    struct Ray {
        var azimuthStart: Double
        var azimuthStop: Double
        var elevationStart: Double
        var elevationStop: Double
        /// Seconds since the sweep start (ray header).
        var seconds: Int
        /// Milliseconds since the sweep start, written to the extended header when the file has one.
        var milliseconds: Int = 0
        /// Stored codes per data type (in `types` order), one per bin: 0…255 or 0…65535.
        var samples: [[Int]]
        /// False: a zero-length placeholder ray for every type.
        var recorded = true
        /// Bin count written in the ray header; nil = the samples' count.
        var headerBins: Int?
    }

    struct SweepSpec {
        var elevation: Double
        /// Seconds after `volumeStart` the sweep starts.
        var offset: Int
        var rays: [Ray]
        var raysPer360 = 360
        var firstRayIndex = 0
    }

    var types: [DataType]
    var sweeps: [SweepSpec]
    var site = "ABC"
    var task = "SCAN_A"
    var latitude = 61.25
    var longitude = 25.5
    var groundHeight = 150
    var towerHeight = 30
    /// 1/100 cm.
    var wavelength = 532
    var prf = 1000
    /// 0 = single PRF, 1 = 2:3, 2 = 3:4, 3 = 4:5.
    var multiPRF = 0
    /// 1/100 µs.
    var pulseWidth = 80
    var firstBinCentimetres = 0
    var stepCentimetres = 50_000
    var bins = 100
    /// 4 = PPI (continuous), 1 = PPI sector, 2 = RHI.
    var scanMode = 4
    var extendedHeaders = false
    /// Volume start (and sweep starts) as recorded.
    var volumeStart = IRISTime(seconds: 12 * 3600, millisecondsWord: IRISTime.utcFlag, year: 2025, month: 5, day: 20)
    var minutesWest = 0
    /// Longest data run written; smaller values split rays into many runs.
    var maxDataRun = 32767
    /// Drop the zeros at the end of a ray (IRIS does: bins past the last coded word are zero).
    var omitTrailingZeros = true

    /// Data runs that straddle a record boundary in the last `data()` call's output (a property of the layout, for
    /// tests that want such runs).
    private(set) var runsCrossingRecords = 0

    static let recordSize = 6144
    static let payloadPerRecord = recordSize - 12

    // MARK: Sample rays

    /// `count` rays of a full PPI, ray k centred on k·360/count, clockwise, one second apart; samples from `sample`.
    static func ppi(count: Int = 360, elevation: Double, types: Int, bins: Int,
                    sample: (_ ray: Int, _ type: Int, _ bin: Int) -> Int) -> [Ray] {
        let width = 360 / Double(count)
        return (0..<count).map { k in
            Ray(azimuthStart: (Double(k) - 0.5) * width, azimuthStop: (Double(k) + 0.5) * width,
                elevationStart: elevation, elevationStop: elevation, seconds: k * 20 / count, milliseconds: k * 20_000 / count,
                samples: (0..<types).map { t in (0..<bins).map { sample(k, t, $0) } })
        }
    }

    // MARK: Writing

    mutating func data() -> Data {
        var out = ByteWriter(count: 2 * Self.recordSize)
        // Record 0: product_hdr (structure header 12 bytes, product_configuration at 12, product_end at 332).
        out.i16(0, 27)
        out.i16(12, 26)
        out.u16(12 + 12, 15)   // RAW
        out.text(12 + 74, task, 12)
        out.text(332, site, 16)

        // Record 1: ingest_header: structure header, ingest_configuration at 12, task_configuration at 492.
        let base = Self.recordSize
        out.i16(base, 23)
        let ic = base + 12
        out.time(ic + 88, volumeStart)
        out.i16(ic + 112, 12)
        out.i16(ic + 114, extendedHeaders ? 20 : 0)
        out.text(ic + 124, "8.13", 8)
        out.text(ic + 132, "SYNTHETIC", 16)
        out.text(ic + 150, site, 16)
        out.i16(ic + 166, minutesWest)
        out.u32(ic + 168, Self.bin4(latitude))
        out.u32(ic + 172, Self.bin4(longitude))
        out.i16(ic + 176, groundHeight)
        out.i16(ic + 178, towerHeight)
        out.u16(ic + 180, sweeps.first?.raysPer360 ?? 360)
        let tc = base + 492
        out.i16(tc, 22)
        let dsp = tc + 132
        var mask = [UInt32](repeating: 0, count: 5)
        for code in (extendedHeaders ? [0] : []) + types.map(\.code) { mask[code / 32] |= 1 << UInt32(code % 32) }
        out.u32(dsp + 4, Int(mask[0]))
        for w in 1..<5 { out.u32(dsp + 8 + 4 * w, Int(mask[w])) }
        out.i32(dsp + 136, prf)
        out.i32(dsp + 140, pulseWidth)
        out.u16(dsp + 144, multiPRF)
        out.i16(dsp + 150, 32)
        let range = tc + 772
        out.i32(range, firstBinCentimetres)
        out.i32(range + 4, firstBinCentimetres + (bins - 1) * stepCentimetres)
        out.i16(range + 8, bins)
        out.i16(range + 10, bins)
        out.i32(range + 12, stepCentimetres)
        out.i32(range + 16, stepCentimetres)
        let scan = tc + 932
        out.u16(scan, scanMode)
        out.i16(scan + 2, 1000)
        out.i16(scan + 6, sweeps.count)
        for (i, sweep) in sweeps.prefix(40).enumerated() { out.u16(scan + 12 + 2 * i, Int(Self.bin2(sweep.elevation))) }
        let misc = tc + 1252
        out.i32(misc, wavelength)
        out.u16(misc + 26, 3)
        out.u32(misc + 64, Self.bin4(0.95))
        out.u32(misc + 68, Self.bin4(0.95))
        let end = tc + 1572
        out.i16(end, 1)
        out.i16(end + 2, 0)
        out.text(end + 4, task, 12)

        // Data records.
        runsCrossingRecords = 0
        var record = 2
        let allTypes = (extendedHeaders ? [DataType(code: 0, bits: 16)] : []) + types
        for (s, sweep) in sweeps.enumerated() {
            var payload = ByteWriter(count: 76 * allTypes.count)
            var start = volumeStart
            start.seconds += sweep.offset
            for (t, type) in allTypes.enumerated() {
                let o = 76 * t
                payload.i16(o, 24)
                payload.time(o + 12, start)
                payload.i16(o + 24, s + 1)
                payload.i16(o + 26, sweep.raysPer360)
                payload.i16(o + 28, sweep.firstRayIndex)
                payload.i16(o + 30, sweep.rays.count)
                payload.i16(o + 32, sweep.rays.filter(\.recorded).count)
                payload.u16(o + 34, Int(Self.bin2(sweep.elevation)))
                payload.i16(o + 36, type.bits)
                payload.u16(o + 38, type.code)
            }
            for ray in sweep.rays {
                for (t, type) in allTypes.enumerated() {
                    let words = ray.recorded ? rayWords(ray, type: type, index: extendedHeaders ? t - 1 : t) : []
                    for run in compress(words) {
                        if run.isData {
                            let first = payload.count + 2, last = payload.count + 2 * run.words.count - 1
                            if first / Self.payloadPerRecord != last / Self.payloadPerRecord { runsCrossingRecords += 1 }
                        }
                        payload.append(run.words)
                    }
                }
            }
            // Split into records: 12-byte raw_prod_bhdr, then up to 6132 bytes; the last record padded.
            var offset = 0
            while offset < payload.count {
                let chunk = min(Self.payloadPerRecord, payload.count - offset)
                var rec = ByteWriter(count: Self.recordSize)
                rec.i16(0, record)
                rec.i16(2, s + 1)
                rec.i16(4, -1)
                rec.bytes.replaceSubrange(12..<(12 + chunk), with: payload.bytes[offset..<(offset + chunk)])
                out.bytes += rec.bytes
                offset += chunk
                record += 1
            }
        }
        out.i32(4, out.count)
        return Data(out.bytes)
    }

    /// A ray's words before compression: the 6-word ray header, then the bins (2-byte types: one word each;
    /// 1-byte types: two per word, low byte first), or for the extended header the time in milliseconds and
    /// spare words.
    private func rayWords(_ ray: Ray, type: DataType, index: Int) -> [UInt16] {
        let samples = index >= 0 ? ray.samples[index] : []
        var words: [UInt16] = [Self.bin2(ray.azimuthStart), Self.bin2(ray.elevationStart), Self.bin2(ray.azimuthStop),
                               Self.bin2(ray.elevationStop), UInt16(truncatingIfNeeded: ray.headerBins ?? samples.count),
                               UInt16(ray.seconds)]
        if type.code == 0 {
            words[4] = 20
            words += [UInt16(ray.milliseconds & 0xffff), UInt16(ray.milliseconds >> 16), 0x55, 0, 0, 0, 0, 0, 0, 0]
        } else if type.bits == 16 {
            words += samples.map { UInt16($0) }
        } else {
            for i in stride(from: 0, to: samples.count, by: 2) {
                let low = UInt16(samples[i]), high = i + 1 < samples.count ? UInt16(samples[i + 1]) : 0
                words.append(low | high << 8)
            }
        }
        return words
    }

    struct Run {
        var isData: Bool
        var words: [UInt16]
    }

    /// Run-length coding: 0x8000 + n then n data words; n (3…32767) for n zero words; 1 at the end of the ray.
    /// One or two zeros stay in a data run.
    private func compress(_ words: [UInt16]) -> [Run] {
        var runs: [Run] = []
        var end = words.count
        if omitTrailingZeros { while end > 6, words[end - 1] == 0 { end -= 1 } }
        var i = 0
        while i < end {
            var z = i
            while z < end, words[z] == 0 { z += 1 }
            if z - i >= 3 {
                let n = min(z - i, 32767)
                runs.append(Run(isData: false, words: [UInt16(n)]))
                i += n
                continue
            }
            var j = i
            while j < end, j - i < maxDataRun {
                if words[j] == 0, j + 2 < end, words[j + 1] == 0, words[j + 2] == 0 { break }
                j += 1
            }
            runs.append(Run(isData: true, words: [0x8000 | UInt16(j - i)] + words[i..<j]))
            i = j
        }
        runs.append(Run(isData: false, words: [1]))
        return runs
    }

    static func bin2(_ degrees: Double) -> UInt16 {
        var d = degrees.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        return UInt16(Int((d / 360 * 65536).rounded()) & 0xffff)
    }

    static func bin4(_ degrees: Double) -> Int {
        var d = degrees.truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        return Int((d / 360 * 4_294_967_296).rounded()) & 0xffff_ffff
    }
}

/// Little-endian writes into a growing byte array.
struct ByteWriter {
    var bytes: [UInt8]
    init(count: Int) { bytes = [UInt8](repeating: 0, count: count) }
    var count: Int { bytes.count }

    mutating func u16(_ o: Int, _ v: Int) {
        bytes[o] = UInt8(v & 0xff)
        bytes[o + 1] = UInt8((v >> 8) & 0xff)
    }
    mutating func i16(_ o: Int, _ v: Int) { u16(o, v & 0xffff) }
    mutating func u32(_ o: Int, _ v: Int) {
        for i in 0..<4 { bytes[o + i] = UInt8((v >> (8 * i)) & 0xff) }
    }
    mutating func i32(_ o: Int, _ v: Int) { u32(o, v & 0xffff_ffff) }
    mutating func text(_ o: Int, _ s: String, _ length: Int) {
        let utf8 = Array(s.utf8.prefix(length))
        for i in 0..<length { bytes[o + i] = i < utf8.count ? utf8[i] : 0x20 }
    }
    mutating func time(_ o: Int, _ t: IRISTime) {
        i32(o, t.seconds)
        u16(o + 4, Int(t.millisecondsWord))
        i16(o + 6, t.year)
        i16(o + 8, t.month)
        i16(o + 10, t.day)
    }
    mutating func append(_ words: [UInt16]) {
        for w in words {
            bytes.append(UInt8(w & 0xff))
            bytes.append(UInt8(w >> 8))
        }
    }
}
