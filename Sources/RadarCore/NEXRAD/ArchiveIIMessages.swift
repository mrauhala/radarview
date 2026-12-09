import Foundation

// The message level of Archive II (RDA/RPG ICD 2620002): every message is a 12-byte CTM header, a 16-byte
// message header and a body. Message 31 (generic digital radar data, Build 10+) is variable length; every other
// message, including legacy Message 1 radials, sits in a fixed 2432-byte frame. Indexing records where each
// radial's moments are, without copying any samples.

/// A three-letter Level II moment name ("REF", "VEL", "SW ", …) packed into an integer.
struct MomentName: Hashable, Sendable, Comparable {
    let raw: UInt32

    init(raw: UInt32) { self.raw = raw }

    /// Up to three ASCII characters, padded with spaces.
    init(_ text: String) {
        let bytes = Array(text.utf8.prefix(3)) + Array(repeating: UInt8(0x20), count: max(0, 3 - text.utf8.count))
        raw = UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
    }

    var text: String {
        let bytes = [UInt8(truncatingIfNeeded: raw >> 16), UInt8(truncatingIfNeeded: raw >> 8), UInt8(truncatingIfNeeded: raw)]
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    static func < (a: MomentName, b: MomentName) -> Bool { a.raw < b.raw }

    static let ref = MomentName("REF"), vel = MomentName("VEL"), sw = MomentName("SW "), zdr = MomentName("ZDR")
    static let phi = MomentName("PHI"), rho = MomentName("RHO"), cfp = MomentName("CFP")
    static let vol = MomentName("VOL"), rad = MomentName("RAD")
}

/// Where one moment of one radial is: samples in a record buffer, and how to read them.
struct MomentRef: Sendable {
    var name: MomentName
    /// Byte offset of the first sample in the record buffer.
    var dataOffset: Int
    var gates: Int
    /// 8 or 16.
    var wordSize: Int
    /// Range to the centre of the first gate and gate spacing, metres.
    var firstGate: Double
    var spacing: Double
    /// value = (code − offset) / scale.
    var scale: Float
    var offset: Float
}

/// One radial (Message 31 or Message 1), indexed.
struct RadialRef: Sendable {
    /// Index of the record buffer holding the samples.
    var record: Int
    /// Milliseconds since 1970-01-01.
    var time: Int64
    /// Degrees, [0, 360), centre of the radial.
    var azimuth: Float
    /// Azimuthal width, degrees (0.5 or 1.0); 0 if the message does not say.
    var azimuthSpacing: Float
    /// Measured antenna elevation, degrees.
    var elevation: Float
    /// Cut index in the volume coverage pattern (1-based).
    var elevationNumber: Int
    /// 0 start of elevation, 1 intermediate, 2 end of elevation, 3 start of volume, 4 end of volume,
    /// 5 start of the last elevation.
    var status: UInt8
    /// m/s, 0 when unknown.
    var nyquist: Float
    /// Metres, 0 when unknown.
    var unambiguousRange: Float
    /// Range of this radial's moments in the record's `moments`.
    var momentStart: Int
    var momentCount: Int
    /// Legacy Message 1.
    var isLegacy: Bool
    /// Volume coverage pattern, legacy Message 1 only (Message 31 has it in the VOL block); 0 if unknown.
    var legacyVCP: Int = 0

    var startsElevation: Bool { status == 0 || status == 3 || status == 5 }
    var endsElevation: Bool { status == 2 || status == 4 }
}

/// Site constants from the VOL block of Message 31.
struct VolumeConstants: Sendable, Hashable {
    var icao: String?
    var latitude: Double
    var longitude: Double
    /// Site (ground) height above MSL and feedhorn height above ground, metres.
    var siteHeight: Double
    var feedhornHeight: Double
    var vcp: Int
    var versionMajor: Int
    var versionMinor: Int
}

/// The volume coverage pattern (Message 5), one entry per elevation cut in scan order.
struct CoveragePattern: Sendable, Hashable {
    struct Cut: Sendable, Hashable {
        var elevation: Double
        /// 1 CS (contiguous surveillance), 2 CDW, 3 CDWO (contiguous Doppler with/without ambiguity
        /// resolution), 4 batch, 5 SPP (staggered pulse pair).
        var waveform: Int
        var superResolution: Int
        /// Bit 0 SAILS cut, bits 1–3 SAILS sequence, bit 4 MRLE cut, bits 5–7 MRLE sequence, bit 9 MPDA
        /// cut, bit 10 base tilt cut.
        var supplemental: Int

        var waveformName: String {
            switch waveform {
            case 1: "CS"
            case 2: "CDW"
            case 3: "CDWO"
            case 4: "B"
            case 5: "SPP"
            default: "waveform \(waveform)"
            }
        }

        var supplementalDescription: String? {
            var parts: [String] = []
            if supplemental & 1 != 0 { parts.append("SAILS \((supplemental >> 1) & 7)") }
            if supplemental & 0x10 != 0 { parts.append("MRLE \((supplemental >> 5) & 7)") }
            if supplemental & 0x200 != 0 { parts.append("MPDA") }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    var number: Int
    /// 0.5 or 1.0 m/s, if given.
    var velocityResolution: Double?
    /// Microseconds (short pulse 1.57, long pulse 4.57), if given.
    var pulseWidth: Double?
    var cuts: [Cut]
}

/// Everything indexed from one record buffer.
struct IndexedRecord: Sendable {
    var buffer: ByteBuffer?
    var radials: [RadialRef] = []
    var moments: [MomentRef] = []
    var pattern: CoveragePattern?
    var constants: VolumeConstants?
    var skippedRadials = 0
    var corrupt = false
    var truncated = false
}

enum ArchiveIIMessages {
    static let ctmSize = 12
    static let headerSize = 16
    static let frameSize = 2432
    static let maximumGates = 4096

    /// Indexes every message in `range` of `buffer`. `record` is the buffer's index for `RadialRef.record`.
    static func index(_ buffer: ByteBuffer, range: Range<Int>, record: Int) -> IndexedRecord {
        var result = IndexedRecord(buffer: buffer)
        let bytes = buffer.bytes
        var offset = range.lowerBound
        let end = min(range.upperBound, bytes.count)
        result.radials.reserveCapacity((end - offset) / 5000)
        result.moments.reserveCapacity((end - offset) / 1000)
        while offset + ctmSize + headerSize <= end {
            let header = offset + ctmSize
            let halfwords = Int(bytes.u16(header))
            let type = Int(bytes.u8(header + 3))
            var length = frameSize
            if halfwords == 65535 {
                // Size in bytes in the segment fields (ICD 2620002P and later).
                length = (Int(bytes.u16(header + 12)) << 16 | Int(bytes.u16(header + 14))) + ctmSize
            } else if halfwords > 0, type == 31 || type == 29 {
                length = ctmSize + 2 * halfwords
            }
            guard length >= ctmSize + headerSize else { break }
            let available = min(length, end - offset)
            let body = header + headerSize
            let bodyLength = available - ctmSize - headerSize
            if halfwords > 0 {
                switch type {
                case 31:
                    if available < length {
                        result.truncated = true
                    } else if !indexMessage31(bytes, body: body, length: bodyLength, record: record, into: &result) {
                        result.skippedRadials += 1
                    }
                case 1:
                    if !indexMessage1(bytes, body: body, length: bodyLength, record: record, into: &result) {
                        result.skippedRadials += 1
                    }
                case 5, 7:
                    if result.pattern == nil { result.pattern = coveragePattern(bytes, body: body, length: bodyLength) }
                default:
                    break
                }
            }
            offset += length
        }
        return result
    }

    // MARK: Message 31

    private static func indexMessage31(_ bytes: BigEndianBytes, body b: Int, length: Int, record: Int,
                                       into result: inout IndexedRecord) -> Bool {
        guard length >= 32, bytes.has(b, length) else { return false }
        let milliseconds = Int64(bytes.u32(b + 4))
        let julian = Int64(bytes.u16(b + 8))
        var azimuth = bytes.f32(b + 12)
        let compression = bytes.u8(b + 16)
        let spacingCode = bytes.u8(b + 20)
        let status = bytes.u8(b + 21)
        let elevationNumber = Int(bytes.u8(b + 22))
        let elevation = bytes.f32(b + 24)
        let blockCount = Int(bytes.u16(b + 30))
        guard compression == 0, julian > 0, milliseconds < 86_400_000,
              azimuth.isFinite, azimuth > -360, azimuth < 720,
              elevation.isFinite, elevation >= -10, elevation <= 91,
              blockCount >= 1, blockCount <= 32, 32 + 4 * blockCount <= length else { return false }
        azimuth = Float(ODIMMetadata.normalisedAzimuth(Double(azimuth)))

        var radial = RadialRef(record: record, time: (julian - 1) * 86_400_000 + milliseconds, azimuth: azimuth,
                               azimuthSpacing: spacingCode == 1 ? 0.5 : (spacingCode == 2 ? 1.0 : 0),
                               elevation: elevation, elevationNumber: elevationNumber, status: status,
                               nyquist: 0, unambiguousRange: 0, momentStart: result.moments.count, momentCount: 0,
                               isLegacy: false)
        for k in 0..<blockCount {
            let pointer = Int(bytes.u32(b + 32 + 4 * k))
            guard pointer >= 32, pointer < length, pointer + 4 <= length else { continue }
            let p = b + pointer
            let kind = bytes.u8(p)
            let name = MomentName(raw: UInt32(bytes.u8(p + 1)) << 16 | UInt32(bytes.u8(p + 2)) << 8 | UInt32(bytes.u8(p + 3)))
            if kind == 0x44 /* D */ {
                guard pointer + 28 <= length else { continue }
                var gates = Int(bytes.u16(p + 8))
                let first = Double(bytes.i16(p + 10))
                let spacing = Double(bytes.i16(p + 12))
                let wordSize = Int(bytes.u8(p + 19))
                let scale = bytes.f32(p + 20), offset = bytes.f32(p + 24)
                guard wordSize == 8 || wordSize == 16, scale.isFinite, scale != 0, offset.isFinite,
                      spacing > 0, gates > 0, gates <= maximumGates else { continue }
                let room = (length - pointer - 28) / (wordSize / 8)
                gates = min(gates, room)
                guard gates > 0 else { continue }
                result.moments.append(MomentRef(name: name, dataOffset: p + 28, gates: gates, wordSize: wordSize,
                                                firstGate: first, spacing: spacing, scale: scale, offset: offset))
                radial.momentCount += 1
            } else if kind == 0x52 /* R */ {
                switch name {
                case .vol:
                    guard result.constants == nil, pointer + 44 <= length else { continue }
                    let latitude = Double(bytes.f32(p + 8)), longitude = Double(bytes.f32(p + 12))
                    guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180,
                          latitude != 0 || longitude != 0 else { continue }
                    result.constants = VolumeConstants(
                        icao: bytes.ascii(b, 4), latitude: latitude, longitude: longitude,
                        siteHeight: Double(bytes.i16(p + 16)), feedhornHeight: Double(bytes.u16(p + 18)),
                        vcp: Int(bytes.u16(p + 40)), versionMajor: Int(bytes.u8(p + 6)), versionMinor: Int(bytes.u8(p + 7)))
                case .rad:
                    guard pointer + 18 <= length else { continue }
                    let range = Float(bytes.i16(p + 6)) * 100
                    let nyquist = Float(bytes.i16(p + 16)) / 100
                    radial.unambiguousRange = range > 0 ? range : 0
                    radial.nyquist = nyquist > 0 ? nyquist : 0
                default:
                    break
                }
            }
        }
        result.radials.append(radial)
        return true
    }

    // MARK: Message 1 (legacy, before 2008)

    private static func indexMessage1(_ bytes: BigEndianBytes, body b: Int, length: Int, record: Int,
                                      into result: inout IndexedRecord) -> Bool {
        guard length >= 100, bytes.has(b, 100) else { return false }
        let milliseconds = Int64(bytes.u32(b))
        let julian = Int64(bytes.u16(b + 4))
        let unambiguous = Float(bytes.i16(b + 6)) * 100
        let angle = 180.0 / 32768.0
        let azimuth = Double(bytes.u16(b + 8)) * angle
        let status = bytes.u16(b + 12)
        let elevationRaw = Double(bytes.u16(b + 14)) * angle
        let elevation = elevationRaw > 180 ? elevationRaw - 360 : elevationRaw
        let elevationNumber = Int(bytes.u16(b + 16))
        guard julian > 0, milliseconds < 86_400_000, status <= 5, elevation >= -10, elevation <= 91,
              elevationNumber < 256 else { return false }
        let survFirst = Double(bytes.i16(b + 18)), dopFirst = Double(bytes.i16(b + 20))
        let survSpacing = Double(bytes.u16(b + 22)), dopSpacing = Double(bytes.u16(b + 24))
        let survGates = Int(bytes.u16(b + 26)), dopGates = Int(bytes.u16(b + 28))
        let refPointer = Int(bytes.u16(b + 36)), velPointer = Int(bytes.u16(b + 38)), swPointer = Int(bytes.u16(b + 40))
        let resolution = bytes.u16(b + 42)
        let vcp = Int(bytes.u16(b + 44))
        let nyquist = Float(bytes.i16(b + 60)) / 100

        var radial = RadialRef(record: record, time: (julian - 1) * 86_400_000 + milliseconds,
                               azimuth: ODIMMetadata.normalisedAzimuth(azimuth), azimuthSpacing: 1,
                               elevation: Float(elevation), elevationNumber: elevationNumber, status: UInt8(status),
                               nyquist: nyquist > 0 ? nyquist : 0, unambiguousRange: unambiguous > 0 ? unambiguous : 0,
                               momentStart: result.moments.count, momentCount: 0, isLegacy: true,
                               legacyVCP: vcp < 1000 ? vcp : 0)
        func add(_ name: MomentName, pointer: Int, gates: Int, first: Double, spacing: Double, scale: Float, offset: Float) {
            guard pointer >= 100, gates > 0, gates <= maximumGates, spacing > 0, pointer < length else { return }
            let usable = min(gates, length - pointer)
            guard usable > 0 else { return }
            result.moments.append(MomentRef(name: name, dataOffset: b + pointer, gates: usable, wordSize: 8,
                                            firstGate: first, spacing: spacing, scale: scale, offset: offset))
            radial.momentCount += 1
        }
        add(.ref, pointer: refPointer, gates: survGates, first: survFirst, spacing: survSpacing, scale: 2, offset: 66)
        if resolution == 2 || resolution == 4 {
            add(.vel, pointer: velPointer, gates: dopGates, first: dopFirst, spacing: dopSpacing,
                scale: resolution == 4 ? 1 : 2, offset: 129)
            add(.sw, pointer: swPointer, gates: dopGates, first: dopFirst, spacing: dopSpacing, scale: 2, offset: 129)
        }
        result.radials.append(radial)
        return true
    }

    // MARK: Message 5

    private static func coveragePattern(_ bytes: BigEndianBytes, body b: Int, length: Int) -> CoveragePattern? {
        guard length >= 22, bytes.has(b, 22) else { return nil }
        let number = Int(bytes.u16(b + 4))
        let count = Int(bytes.u16(b + 6))
        guard count >= 1, count <= 64, 22 + 46 * count <= length, bytes.has(b, 22 + 46 * count) else { return nil }
        let resolution = bytes.u8(b + 10), pulse = bytes.u8(b + 11)
        var cuts: [CoveragePattern.Cut] = []
        for i in 0..<count {
            let c = b + 22 + 46 * i
            var angle = Double(bytes.u16(c)) * 360 / 65536
            if angle > 180 { angle -= 360 }
            guard angle >= -10, angle <= 91 else { return nil }
            cuts.append(CoveragePattern.Cut(elevation: (angle * 1000).rounded() / 1000, waveform: Int(bytes.u8(c + 3)),
                                            superResolution: Int(bytes.u8(c + 4)), supplemental: Int(bytes.u16(c + 28))))
        }
        return CoveragePattern(number: number,
                               velocityResolution: resolution == 2 ? 0.5 : (resolution == 4 ? 1.0 : nil),
                               pulseWidth: pulse == 2 ? 1.57 : (pulse == 4 ? 4.57 : nil), cuts: cuts)
    }
}
