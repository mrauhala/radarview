import Foundation

// The header level of Vaisala IRIS RAW product files (IRIS Programming Guide, "RAW Product Format"). Every
// structure is little-endian. The file is a sequence of 6144-byte records:
//
//   record 0   `product_hdr` (structure id 27): `product_configuration` (id 26) and `product_end`
//   record 1   `ingest_header` (id 23): `ingest_configuration` and `task_configuration` (id 22)
//   record 2…  data records, each starting with a 12-byte `raw_prod_bhdr` (record number, sweep number, …);
//              the first record of a sweep then carries one 76-byte `ingest_data_header` (id 24) per data type,
//              followed by the run-length compressed rays (`IRISRays`).
//
// Offsets below are bytes from the start of the named structure. Angles are binary: BIN2 = value · 360 / 2¹⁶,
// BIN4 = value · 360 / 2³².

/// Bounds-checked little-endian loads. Callers check `has(_:_:)` once per structure, then load inside it.
struct LittleEndianBytes {
    let base: UnsafeRawPointer
    let count: Int

    @inline(__always) func has(_ offset: Int, _ length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= count - length
    }

    @inline(__always) func u8(_ o: Int) -> UInt8 { base.load(fromByteOffset: o, as: UInt8.self) }
    @inline(__always) func u16(_ o: Int) -> UInt16 { UInt16(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
    @inline(__always) func i16(_ o: Int) -> Int16 { Int16(bitPattern: u16(o)) }
    @inline(__always) func u32(_ o: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
    @inline(__always) func i32(_ o: Int) -> Int32 { Int32(bitPattern: u32(o)) }

    /// A fixed-width text field: up to the first NUL, printable ASCII only (anything else ends the text),
    /// surrounding spaces removed. "" when out of range.
    func text(_ offset: Int, _ length: Int) -> String {
        guard has(offset, length) else { return "" }
        var scalars = String.UnicodeScalarView()
        for i in 0..<length {
            let c = u8(offset + i)
            guard c >= 0x20, c < 0x7f else { break }
            scalars.append(Unicode.Scalar(c))
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }

    /// BIN2 angle in degrees, [0, 360).
    @inline(__always) func bin2(_ o: Int) -> Double { Double(u16(o)) * 360 / 65536 }
    /// BIN4 angle in degrees, [0, 360).
    @inline(__always) func bin4(_ o: Int) -> Double { Double(u32(o)) * 360 / 4_294_967_296 }
}

enum IRISLayout {
    static let recordSize = 6144
    /// `structure_header.structure_identifier` values.
    static let productHeaderID: Int16 = 27
    static let productConfigurationID: Int16 = 26
    static let ingestHeaderID: Int16 = 23
    static let taskConfigurationID: Int16 = 22
    static let ingestDataHeaderID: Int16 = 24
    /// `product_configuration.product_type`: RAW.
    static let rawProductType = 15
    static let bhdrSize = 12
    static let ingestDataHeaderSize = 76

    // Absolute offsets of the structures in records 0 and 1.
    static let productConfiguration = 12
    static let productEnd = 332
    static let ingestConfiguration = recordSize + 12
    static let taskConfiguration = recordSize + 12 + 480
    static let taskDSP = taskConfiguration + 132
    static let taskCalibration = taskConfiguration + 452
    static let taskRange = taskConfiguration + 772
    static let taskScan = taskConfiguration + 932
    static let taskMisc = taskConfiguration + 1252
    static let taskEnd = taskConfiguration + 1572
    /// Bytes of records 0 and 1.
    static let headerBytes = 2 * recordSize

    /// `task_scan_info.scan_mode`.
    enum ScanMode: Int {
        case ppiSector = 1, rhi = 2, manual = 3, ppiContinuous = 4, file = 5
    }
}

/// `ymds_time`: seconds since midnight, milliseconds with flags, year, month, day.
struct IRISTime: Sendable, Hashable {
    var seconds: Int
    /// Low 10 bits: milliseconds. Bit 10: the time is daylight saving time; bit 11: the time is UTC.
    var millisecondsWord: UInt16
    var year: Int
    var month: Int
    var day: Int

    static let size = 12
    static let dstFlag: UInt16 = 1 << 10
    static let utcFlag: UInt16 = 1 << 11

    init(seconds: Int, millisecondsWord: UInt16, year: Int, month: Int, day: Int) {
        self.seconds = seconds; self.millisecondsWord = millisecondsWord
        self.year = year; self.month = month; self.day = day
    }

    init(_ bytes: LittleEndianBytes, at o: Int) {
        seconds = Int(bytes.i32(o))
        millisecondsWord = bytes.u16(o + 4)
        year = Int(bytes.i16(o + 6))
        month = Int(bytes.i16(o + 8))
        day = Int(bytes.i16(o + 10))
    }

    var milliseconds: Int { Int(millisecondsWord & 0x3ff) }
    var isUTC: Bool { millisecondsWord & Self.utcFlag != 0 }
    var isDST: Bool { millisecondsWord & Self.dstFlag != 0 }

    /// The instant, or nil for an impossible date (zeroed headers, garbage). A time not flagged UTC is the
    /// radar's recorded standard time, `minutesWest` minutes behind UTC (plus one hour when flagged DST).
    func date(minutesWest: Int) -> Date? {
        guard (1970...2200).contains(year), (1...12).contains(month), (0...86_400).contains(seconds),
              milliseconds < 1000 else { return nil }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let monthDays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...monthDays).contains(day) else { return nil }
        let days = ODIMMetadata.daysFromCivil(year: year, month: month, day: day)
        var t = Double(days) * 86_400 + Double(seconds) + Double(milliseconds) / 1000
        if !isUTC {
            t += Double(minutesWest) * 60
            if isDST { t -= 3600 }
        }
        return Date(timeIntervalSince1970: t)
    }
}

/// What the reader needs from records 0 and 1.
struct IRISHeader: Sendable {
    // product_hdr
    /// `product_hdr.structure_header.bytes`: for a RAW product the size of the whole file.
    var declaredSize: Int
    var productType: Int
    var productTaskName: String
    var productSiteName: String

    // ingest_configuration
    var volumeStart: IRISTime
    var rayHeaderBytes: Int
    var extendedRayHeaderBytes: Int
    var irisVersion: String
    var hardwareName: String
    var siteName: String
    var recordedMinutesWest: Int
    var latitude: Double
    var longitude: Double
    var groundHeight: Int
    var towerHeight: Int
    var altitudeCentimetres: Int
    var raysPer360: Int
    var firstRayIndex: Int

    // task_dsp_info
    /// Data type codes recorded (the current data mask, bits 0–159), ascending.
    var dataTypes: [Int]
    var prf: Int
    /// 1/100 µs.
    var pulseWidth: Int
    /// 0 = single PRF, 1 = 2:3, 2 = 3:4, 3 = 4:5.
    var multiPRF: Int
    var samples: Int

    // task_range_info
    var firstBinCentimetres: Int
    var lastBinCentimetres: Int
    var outputBins: Int
    var outputStepCentimetres: Int

    // task_scan_info
    var scanMode: Int
    var sweepCount: Int
    /// Fixed angles of the scan (elevations for PPI, azimuths for RHI), degrees, `sweepCount` entries (≤ 40).
    var scanAngles: [Double]

    // task_misc_info
    /// Centimetres (stored in 1/100 cm).
    var wavelength: Double
    /// 0 horizontal only, 1 vertical only, 2 alternating H/V, 3 simultaneous H/V.
    var polarization: Int
    var beamWidthH: Double
    var beamWidthV: Double

    // task_end_info
    var taskMajor: Int
    var taskMinor: Int
    var taskName: String
    var hybridTaskCount: Int

    /// True when the first bytes look like an IRIS product: `product_hdr` (27) whose `product_configuration`
    /// (26) follows at byte 12. 14 bytes are enough.
    static func looksLikeIRIS(_ bytes: LittleEndianBytes) -> Bool {
        guard bytes.has(0, 14) else { return false }
        return bytes.i16(0) == IRISLayout.productHeaderID && bytes.i16(IRISLayout.productConfiguration) == IRISLayout.productConfigurationID
    }

    /// Parses and validates records 0 and 1. `name` is for messages.
    static func parse(_ bytes: LittleEndianBytes, name: String) throws -> IRISHeader {
        guard looksLikeIRIS(bytes) else { throw IRISError.notIRIS(name) }
        guard bytes.has(0, IRISLayout.headerBytes) else { throw IRISError.notIRIS("\(name): shorter than its two header records") }
        let productType = Int(bytes.u16(IRISLayout.productConfiguration + 12))
        guard productType == IRISLayout.rawProductType else { throw IRISError.notRawProduct(name, productType: productType) }
        guard bytes.i16(IRISLayout.recordSize) == IRISLayout.ingestHeaderID,
              bytes.i16(IRISLayout.taskConfiguration) == IRISLayout.taskConfigurationID else {
            throw IRISError.notIRIS("\(name): record 1 is not an ingest_header")
        }

        let ic = IRISLayout.ingestConfiguration
        let dsp = IRISLayout.taskDSP
        // dsp_data_mask: word 0, the extended header type, then words 1–4.
        let maskWords = [bytes.u32(dsp + 4), bytes.u32(dsp + 12), bytes.u32(dsp + 16), bytes.u32(dsp + 20), bytes.u32(dsp + 24)]
        var types: [Int] = []
        for (w, word) in maskWords.enumerated() where word != 0 {
            for bit in 0..<32 where word & (1 << UInt32(bit)) != 0 { types.append(w * 32 + bit) }
        }

        let range = IRISLayout.taskRange
        let scan = IRISLayout.taskScan
        let sweepCount = Int(bytes.i16(scan + 6))
        let angles = (0..<max(0, min(40, sweepCount))).map { bytes.bin2(scan + 12 + 2 * $0) }
        let misc = IRISLayout.taskMisc
        let end = IRISLayout.taskEnd

        func signedDegrees(_ d: Double) -> Double { d > 180 ? d - 360 : d }
        return IRISHeader(
            declaredSize: Int(bytes.i32(4)),
            productType: productType,
            productTaskName: bytes.text(IRISLayout.productConfiguration + 74, 12),
            productSiteName: bytes.text(IRISLayout.productEnd, 16),
            volumeStart: IRISTime(bytes, at: ic + 88),
            rayHeaderBytes: Int(bytes.i16(ic + 112)),
            extendedRayHeaderBytes: Int(bytes.i16(ic + 114)),
            irisVersion: bytes.text(ic + 124, 8),
            hardwareName: bytes.text(ic + 132, 16),
            siteName: bytes.text(ic + 150, 16),
            recordedMinutesWest: Int(bytes.i16(ic + 166)),
            latitude: signedDegrees(bytes.bin4(ic + 168)),
            longitude: signedDegrees(bytes.bin4(ic + 172)),
            groundHeight: Int(bytes.i16(ic + 176)),
            towerHeight: Int(bytes.i16(ic + 178)),
            altitudeCentimetres: Int(bytes.i32(ic + 188)),
            raysPer360: Int(bytes.u16(ic + 180)),
            firstRayIndex: Int(bytes.u16(ic + 182)),
            dataTypes: types,
            prf: Int(bytes.i32(dsp + 136)),
            pulseWidth: Int(bytes.i32(dsp + 140)),
            multiPRF: Int(bytes.u16(dsp + 144)),
            samples: Int(bytes.i16(dsp + 150)),
            firstBinCentimetres: Int(bytes.i32(range)),
            lastBinCentimetres: Int(bytes.i32(range + 4)),
            outputBins: Int(bytes.i16(range + 10)),
            outputStepCentimetres: Int(bytes.i32(range + 16)),
            scanMode: Int(bytes.u16(scan)),
            sweepCount: sweepCount,
            scanAngles: angles,
            wavelength: Double(bytes.i32(misc)) / 100,
            polarization: Int(bytes.u16(misc + 26)),
            beamWidthH: bytes.bin4(misc + 64),
            beamWidthV: bytes.bin4(misc + 68),
            taskMajor: Int(bytes.i16(end)),
            taskMinor: Int(bytes.i16(end + 2)),
            taskName: bytes.text(end + 4, 12),
            hybridTaskCount: Int(bytes.i32(end + 96)))
    }

    /// The task name: `task_end_info`'s, else the product configuration's.
    var task: String { taskName.isEmpty ? productTaskName : taskName }

    /// Antenna height above mean sea level, metres: the recorded altitude, else ground height plus tower.
    var antennaHeight: Double {
        altitudeCentimetres != 0 ? Double(altitudeCentimetres) / 100 : Double(groundHeight + towerHeight)
    }

    /// The multi-PRF ratio's lower term N (N:N+1), 1 for single PRF; nil for an unknown mode.
    var prfRatioLow: Int? {
        switch multiPRF {
        case 0: 1
        case 1: 2
        case 2: 3
        case 3: 4
        default: nil
        }
    }

    /// The low PRF of a dual-PRF scan (the stored PRF is the high one): PRF · N/(N+1); the PRF itself for a
    /// single PRF.
    var lowPRF: Double? {
        guard prf > 0, let n = prfRatioLow else { return nil }
        return n == 1 ? Double(prf) : Double(prf) * Double(n) / Double(n + 1)
    }

    /// Nyquist velocity, m/s: λ·PRF/4 for a single PRF; for dual PRF N:N+1 the extended interval
    /// λ·PRF·N/4 (= λ / (4 (1/PRF_low − 1/PRF_high))), which the stored velocities fold at.
    var nyquistVelocity: Double? {
        guard prf > 0, wavelength > 0, let n = prfRatioLow else { return nil }
        return wavelength / 100 * Double(prf) * Double(n) / 4
    }
}

/// `ingest_data_header`: one per data type at the start of each sweep.
struct IRISIngestDataHeader: Sendable, Hashable {
    var sweepStart: IRISTime
    var sweepNumber: Int
    var raysPer360: Int
    var firstRayIndex: Int
    var raysExpected: Int
    var raysWritten: Int
    /// Degrees: elevation for PPI, azimuth for RHI.
    var fixedAngle: Double
    var bitsPerBin: Int
    var dataType: Int

    init(_ bytes: LittleEndianBytes, at o: Int) {
        sweepStart = IRISTime(bytes, at: o + 12)
        sweepNumber = Int(bytes.i16(o + 24))
        raysPer360 = Int(bytes.i16(o + 26))
        firstRayIndex = Int(bytes.i16(o + 28))
        raysExpected = Int(bytes.i16(o + 30))
        raysWritten = Int(bytes.i16(o + 32))
        fixedAngle = bytes.bin2(o + 34)
        bitsPerBin = Int(bytes.i16(o + 36))
        dataType = Int(bytes.u16(o + 38))
    }

    init(sweepStart: IRISTime, sweepNumber: Int, raysPer360: Int, firstRayIndex: Int, raysExpected: Int,
         raysWritten: Int, fixedAngle: Double, bitsPerBin: Int, dataType: Int) {
        self.sweepStart = sweepStart; self.sweepNumber = sweepNumber; self.raysPer360 = raysPer360
        self.firstRayIndex = firstRayIndex; self.raysExpected = raysExpected; self.raysWritten = raysWritten
        self.fixedAngle = fixedAngle; self.bitsPerBin = bitsPerBin; self.dataType = dataType
    }
}
