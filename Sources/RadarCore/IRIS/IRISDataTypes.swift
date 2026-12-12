import Foundation

/// An IRIS data type (IRIS Programming Guide, "Data Types" and the 1-byte and 2-byte format pages): its code,
/// mnemonic, canonical quantity, sample size and scaling.
///
/// **Quantities.** DBT → `TH` (total power, before the clutter filter), DBZ → `DBZH` (clutter-filtered),
/// DBZC → `DBZHC` (fully corrected), VEL → `VRADH`, VELC → `VRADDH` (velocity unfolded by IRIS; the products
/// decide themselves whether to trust it, `VelocityInput`), WIDTH → `WRADH`, ZDR → `ZDR`, ZDRC → `ZDRC`,
/// KDP → `KDP`, PHIDP → `PHIDP`, RHOHV → `RHOHV`, SQI → `SQIH`, SNR → `SNR`, LDRH → `LDR`, LDRV → `LDRV`,
/// DBTV → `TV`, DBZV → `DBZV`, HCLASS → `HCLASS` (class codes as stored: the METEO class is the value & 7),
/// and the provider-specific PMI, LOG, CSP, CCOR (→ `CCORH`), DBTE, DBZE under their own names. The 1-byte and
/// 2-byte variants of a type map to the same quantity.
///
/// **Formats.** 1-byte: DBT, DBZ, SNR, LOG, CSP (N − 64)/2 dB; ZDR (N − 128)/16 dB; PHIDP 180·(N − 1)/254°; VELC
/// 75·(N − 128)/127 m/s; LDR (N − 1)/5 − 45 dB; PMI like SQI. 2-byte: (N − 32768)/100 in the type's unit, except
/// WIDTH2 N/100, RHOHV2, SQI2 and PMI16 (N − 1)/65533, PHIDP2 360·(N − 1)/65534°, HCLASS2 the class code. Codes
/// 59–74 (vertical channel, SNR, DBTE, DBZE) are not on the public constants page; their scaling here is that of
/// the sibling types (2-byte ones checked gate by gate against an ODIM conversion of real files, which carries
/// DBTE and DBZE under other names). AH, AV, AZDR, rain rate, CCOR8 and the
/// product-only types are not converted.
///
/// **States.** Stored 0 ("no data": below threshold) is undetect; the largest code (255, 65535: "area not
/// scanned") is nodata. Rays that are not in the file are nodata; bins past a ray's end are zero, so undetect.
///
/// **Encoding.** 2-byte codes are kept as they are (all 2-byte formats are linear, 0 and 65535 are already the
/// model's sentinels). 1-byte linear codes are kept too, with the format's gain and offset. 1-byte formats that
/// are not linear (RHOHV and SQI: a square root; KDP: logarithmic, depends on the wavelength) are converted
/// through a 256-entry table to the 2-byte scale of the same quantity.
struct IRISDataType: Sendable {
    enum Scale: Sendable {
        /// value = N · gain + offset.
        case linear(gain: Double, offset: Double)
        /// 1-byte velocity: (N − 128) / 127 · Nyquist (the dual-PRF extended Nyquist).
        case velocity8
        /// 1-byte spectrum width: N / 256 · Nyquist.
        case width8
        /// 1-byte KDP: ±0.25 · 600^((N − 129)/126) / λ deg/km above code 128, mirrored below, 0 at 128 (λ in cm).
        case kdp8
        /// 1-byte RHOHV, SQI and PMI: √((N − 1) / 253).
        case sqrt8
    }

    var code: Int
    var mnemonic: String
    var quantity: Quantity
    /// 8 or 16.
    var bits: Int
    var scale: Scale

    /// The extended-header pseudo type: per-ray times (and more), not a moment.
    static let extendedHeader = 0

    static let dbz8 = Scale.linear(gain: 0.5, offset: -32)
    static let hundredths16 = Scale.linear(gain: 0.01, offset: -327.68)
    static let unit16 = Scale.linear(gain: 1.0 / 65533, offset: -1.0 / 65533)
    static let zdr8 = Scale.linear(gain: 1.0 / 16, offset: -8)
    static let ldr8 = Scale.linear(gain: 0.2, offset: -45.2)
    static let classes = Scale.linear(gain: 1, offset: 0)

    /// The types the reader converts, by code. Anything else (rain rates, heights, flags, user types) is left
    /// out and listed in the sweep's `unsupportedIRISTypes` attribute.
    static let table: [Int: IRISDataType] = {
        let entries: [(Int, String, String, Int, Scale)] = [
            (1, "DBT", "TH", 8, dbz8),
            (2, "DBZ", "DBZH", 8, dbz8),
            (3, "VEL", "VRADH", 8, .velocity8),
            (4, "WIDTH", "WRADH", 8, .width8),
            (5, "ZDR", "ZDR", 8, zdr8),
            (7, "DBZC", "DBZHC", 8, dbz8),
            (8, "DBT2", "TH", 16, hundredths16),
            (9, "DBZ2", "DBZH", 16, hundredths16),
            (10, "VEL2", "VRADH", 16, hundredths16),
            (11, "WIDTH2", "WRADH", 16, .linear(gain: 0.01, offset: 0)),
            (12, "ZDR2", "ZDR", 16, hundredths16),
            (14, "KDP", "KDP", 8, .kdp8),
            (15, "KDP2", "KDP", 16, hundredths16),
            (16, "PHIDP", "PHIDP", 8, .linear(gain: 180.0 / 254, offset: -180.0 / 254)),
            (17, "VELC", "VRADDH", 8, .linear(gain: 75.0 / 127, offset: -128 * 75.0 / 127)),
            (18, "SQI", "SQIH", 8, .sqrt8),
            (19, "RHOHV", "RHOHV", 8, .sqrt8),
            (20, "RHOHV2", "RHOHV", 16, unit16),
            (21, "DBZC2", "DBZHC", 16, hundredths16),
            (22, "VELC2", "VRADDH", 16, hundredths16),
            (23, "SQI2", "SQIH", 16, unit16),
            (24, "PHIDP2", "PHIDP", 16, .linear(gain: 360.0 / 65534, offset: -360.0 / 65534)),
            (25, "LDRH", "LDR", 8, ldr8),
            (26, "LDRH2", "LDR", 16, hundredths16),
            (27, "LDRV", "LDRV", 8, ldr8),
            (28, "LDRV2", "LDRV", 16, hundredths16),
            (55, "HCLASS", "HCLASS", 8, classes),
            (56, "HCLASS2", "HCLASS", 16, classes),
            (57, "ZDRC", "ZDRC", 8, zdr8),
            (58, "ZDRC2", "ZDRC", 16, hundredths16),
            (61, "DBTV8", "TV", 8, dbz8),
            (62, "DBTV16", "TV", 16, hundredths16),
            (63, "DBZV8", "DBZV", 8, dbz8),
            (64, "DBZV16", "DBZV", 16, hundredths16),
            (65, "SNR8", "SNR", 8, dbz8),
            (66, "SNR16", "SNR", 16, hundredths16),
            (71, "DBTE8", "DBTE", 8, dbz8),
            (72, "DBTE16", "DBTE", 16, hundredths16),
            (73, "DBZE8", "DBZE", 8, dbz8),
            (74, "DBZE16", "DBZE", 16, hundredths16),
            (75, "PMI8", "PMI", 8, .sqrt8),
            (76, "PMI16", "PMI", 16, unit16),
            (77, "LOG8", "LOG", 8, dbz8),
            (78, "LOG16", "LOG", 16, hundredths16),
            (79, "CSP8", "CSP", 8, dbz8),
            (80, "CSP16", "CSP", 16, hundredths16),
            (82, "CCOR16", "CCORH", 16, hundredths16),
        ]
        var table: [Int: IRISDataType] = [:]
        for (code, mnemonic, quantity, bits, scale) in entries {
            table[code] = IRISDataType(code: code, mnemonic: mnemonic, quantity: Quantity(quantity), bits: bits, scale: scale)
        }
        return table
    }()

    /// A short name for a code the table does not know ("type 13").
    static func name(_ code: Int) -> String {
        code == extendedHeader ? "XHDR" : table[code]?.mnemonic ?? "type \(code)"
    }

    /// How the samples of this type become model codes.
    struct Conversion: Sendable {
        var encoding: MomentEncoding
        var source: SourceEncoding
        /// 1-byte types: stored byte → model code. Nil for 2-byte types (codes kept as stored).
        var table: [UInt16]?
    }

    /// The conversion, or nil when it needs a Nyquist velocity or a wavelength that is unknown.
    func conversion(nyquist: Double?, wavelength: Double?) -> Conversion? {
        let nodata: Double = bits == 8 ? 255 : 65535
        func linear(_ gain: Double, _ offset: Double) -> Conversion {
            let table: [UInt16]? = bits == 8
                ? (0..<256).map { $0 == 255 ? MomentEncoding.nodataCode : UInt16($0) } : nil
            return Conversion(encoding: MomentEncoding(gain: gain, offset: offset),
                              source: SourceEncoding(dataType: bits == 8 ? "uint8" : "uint16", gain: gain, offset: offset,
                                                     nodata: nodata, undetect: 0),
                              table: table)
        }
        /// A 1-byte non-linear format mapped onto a 2-byte linear scale: code = round((v − offset) / gain).
        func mapped(gain: Double, offset: Double, _ value: (Int) -> Double) -> Conversion {
            let table: [UInt16] = (0..<256).map { n in
                if n == 0 { return MomentEncoding.undetectCode }
                if n == 255 { return MomentEncoding.nodataCode }
                let code = ((value(n) - offset) / gain).rounded()
                return UInt16(max(1, min(65534, code.isFinite ? code : 1)))
            }
            return Conversion(encoding: MomentEncoding(gain: gain, offset: offset),
                              source: SourceEncoding(dataType: "uint8", gain: .nan, offset: .nan, nodata: 255, undetect: 0),
                              table: table)
        }
        switch scale {
        case let .linear(gain, offset):
            return linear(gain, offset)
        case .velocity8:
            guard let nyquist, nyquist > 0 else { return nil }
            return linear(nyquist / 127, -128 * nyquist / 127)
        case .width8:
            guard let nyquist, nyquist > 0 else { return nil }
            return linear(nyquist / 256, 0)
        case .sqrt8:
            return mapped(gain: 1.0 / 65533, offset: -1.0 / 65533) { n in (Double(n - 1) / 253).squareRoot() }
        case .kdp8:
            guard let wavelength, wavelength > 0 else { return nil }
            return mapped(gain: 0.01, offset: -327.68) { n in
                if n == 128 { return 0 }
                if n > 128 { return 0.25 * pow(600, Double(n - 129) / 126) / wavelength }
                return -0.25 * pow(600, Double(127 - n) / 126) / wavelength
            }
        }
    }
}
