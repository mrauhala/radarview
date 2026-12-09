import Foundation
import RadarModel

/// Which family of colour scales to use: colour-vision-deficiency safe (default) or conventional.
public enum PaletteSet: String, Sendable, Hashable, CaseIterable {
    case cvdSafe
    case conventional
}

/// Groups quantities that share a colour scale and display rules.
public enum QuantityFamily: Sendable, Hashable {
    case reflectivity, velocity, spectrumWidth, differentialReflectivity, correlation
    case specificPhase, differentialPhase, signalToNoise, signalQuality, hydroClass
    case linearDepolarisation
    /// Derived: LLSD azimuthal shear (ASHR) and radial divergence (RSHR), m s⁻¹ km⁻¹.
    case shear
    /// Derived: the dealiaser's fold numbers (VFOLD), integers.
    case foldNumber
    /// Derived: the dealiaser's per-gate confidence in the fold (VCONF), 0…100 %.
    case confidence
    /// Derived: TH − DBZH (THMDBZH), the reflectivity removed by the signal processor's clutter filter, dB.
    case clutterCorrection
    case other

    public init(_ quantity: Quantity) {
        let n = quantity.name.uppercased()
        func starts(_ prefixes: String...) -> Bool { prefixes.contains { n.hasPrefix($0) } }
        if n == "TH" || n == "TV" || starts("DBZ") { self = .reflectivity }
        else if starts("VRAD", "SRV") { self = .velocity }
        else if starts("ASHR", "RSHR") { self = .shear }
        else if n == "VFOLD" { self = .foldNumber }
        else if n == "VCONF" { self = .confidence }
        else if n == "THMDBZH" { self = .clutterCorrection }
        else if starts("WRAD") { self = .spectrumWidth }
        else if starts("ZDR") { self = .differentialReflectivity }
        else if starts("RHOHV") { self = .correlation }
        else if starts("KDP") { self = .specificPhase }
        else if starts("PHIDP", "UPHIDP") { self = .differentialPhase }
        else if starts("SNR") { self = .signalToNoise }
        else if starts("SQI") { self = .signalQuality }
        else if starts("HCLASS", "CLASS") { self = .hydroClass }
        else if starts("LDR") { self = .linearDepolarisation }
        else if n.count > 2, n.hasPrefix("U"), case let base = QuantityFamily(Quantity(String(n.dropFirst()))), base != .other {
            // Uncorrected variants (UZDR, URHOHV, UPHIDP, UKDP, UDBZH, UVRADH, …) share their base quantity's family.
            self = base
        }
        else { self = .other }
    }

    /// Velocity-like quantities are never smoothed (interpolating aliased radial velocity is wrong).
    public var isVelocityLike: Bool { self == .velocity }
}

/// Default colour scales per quantity (features.md, Part D).
///
/// Weak echo must never read as a hole: on the dark theme the published maps' darkest ends are cropped so
/// the lowest in-range colour is at least CIE L* 15 lighter than the background, the undetect colour and the
/// nodata hatch (ColorScaleTests checks every default scale), and the below-range colours are lifted the same
/// way. Every adjusted map says so in its name.
public enum ColorScales {
    /// The scale for `quantity`. `nyquist` sets the velocity range; `dataRange` is used for unknown quantities.
    public static func scale(for quantity: Quantity, nyquist: Double? = nil, set: PaletteSet = .cvdSafe,
                             dataRange: ClosedRange<Double>? = nil) -> ColorScale {
        switch QuantityFamily(quantity) {
        case .reflectivity: set == .conventional ? reflectivityStepped : reflectivity
        case .velocity: velocity(nyquist: nyquist, set: set)
        case .spectrumWidth: spectrumWidth
        case .differentialReflectivity: differentialReflectivity
        case .correlation: correlation
        case .specificPhase: specificPhase
        case .differentialPhase: differentialPhase
        case .signalToNoise: signalToNoise
        case .signalQuality: signalQuality
        case .hydroClass: hydroClass
        case .linearDepolarisation: linearDepolarisation
        case .shear: shear
        case .foldNumber: foldNumber
        case .confidence: confidence
        case .clutterCorrection: clutterCorrection
        case .other: fallback(range: dataRange)
        }
    }

    /// Every LUT a default scale can use, so the palette atlas can be filled once at startup.
    public static var allLUTScales: [ColorScale] {
        [reflectivity, reflectivityStepped, velocity(nyquist: nil, set: .cvdSafe),
         velocity(nyquist: nil, set: .conventional), spectrumWidth, differentialReflectivity, correlation,
         specificPhase, differentialPhase, signalToNoise, signalQuality, hydroClass, linearDepolarisation,
         shear, foldNumber, confidence, clutterCorrection, fallback(range: nil)]
    }

    // MARK: Derived quantities

    /// LLSD azimuthal shear and radial divergence: Crameri vik (diverging, blue = anticyclonic / convergent,
    /// red = cyclonic / divergent), both dark ends cropped like the velocity map so the extremes stand off the
    /// background.
    public static let shear = ColorScale(
        // Cropped so both ends stay ΔL* ≥ 15 off the nodata hatch of the dark theme.
        name: "Crameri vik (diverging, cropped 20–80 %)",
        lut: PublishedColorMaps.vik.cropped(0.2, 0.8, name: "vik cropped").resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: -10...10,
        below: RGBA8(hex: 0x00e5ff), above: RGBA8(hex: 0xffe600), units: "m/s/km", allowsSmoothing: true,
        ticks: [-10, -5, 0, 5, 10])

    /// The dealiaser's fold numbers: 0 (unchanged) recedes, ±1 … ±4 folds in blue (negative) and red
    /// (positive) steps. Categorical (never smoothed or interpolated).
    public static let foldCategories: [ColorCategory] = [
        ColorCategory(value: -4, label: "−4", color: RGBA8(hex: 0x9ad3ff)),
        ColorCategory(value: -3, label: "−3", color: RGBA8(hex: 0x5aa9ff)),
        ColorCategory(value: -2, label: "−2", color: RGBA8(hex: 0x2f74e8)),
        ColorCategory(value: -1, label: "−1", color: RGBA8(hex: 0x4f8fd0)),
        ColorCategory(value: 0, label: "0", color: RGBA8(hex: 0x5b5f68)),
        ColorCategory(value: 1, label: "+1", color: RGBA8(hex: 0xe0794a)),
        ColorCategory(value: 2, label: "+2", color: RGBA8(hex: 0xe8452f)),
        ColorCategory(value: 3, label: "+3", color: RGBA8(hex: 0xff8fb0)),
        ColorCategory(value: 4, label: "+4", color: RGBA8(hex: 0xffc8dc)),
    ]

    public static let foldNumber = ColorScale(
        name: "Fold number (dealiasing)", lut: foldCategories.map(\.color), interpolation: .stepped, range: -4.5...4.5,
        below: RGBA8(hex: 0xb4e0ff), above: RGBA8(hex: 0xffe0ec), units: "", isCategorical: true, allowsSmoothing: false,
        categories: foldCategories, ticks: [])

    /// The dealiaser's confidence in each gate's fold (VCONF): four 25 % bands, the two below 50 % (what the
    /// dealiaser counts as unresolved and the dimming hides) in red and orange, the confident half calm.
    public static let confidence = ColorScale(
        name: "Dealiasing confidence (25 % bands)",
        lut: [RGBA8(hex: 0xe8452f), RGBA8(hex: 0xf39c3f), RGBA8(hex: 0xd9cf72), RGBA8(hex: 0x8fb0d0)],
        interpolation: .stepped, range: 0...100,
        below: RGBA8(hex: 0xe8452f), above: RGBA8(hex: 0x8fb0d0), units: "%", allowsSmoothing: false,
        ticks: [0, 25, 50, 75, 100])

    /// TH − DBZH: what the clutter filter removed (0 … 30 dB).
    public static let clutterCorrection = ColorScale(
        name: "Crameri lajolla (reversed, dark end cropped 30 %)",
        lut: PublishedColorMaps.lajolla.reversed.cropped(0.30, 1.0, name: "lajolla reversed cropped")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...30,
        below: RGBA8(hex: 0x3e64b0), above: RGBA8(hex: 0x00e5ff), units: "dB", allowsSmoothing: true,
        ticks: [0, 5, 10, 15, 20, 25, 30])

    // MARK: Reflectivity

    /// ChaseSpectral starts at black (L* 0) and is L* 20 at −6 dBZ on the −15…75 range, so weak snow echo
    /// near the radar vanished against undetect (L* 17). The lowest 20 % (L* < 40) are cropped.
    public static let reflectivity = ColorScale(
        name: "ChaseSpectral (low end cropped 20 %)",
        lut: PublishedColorMaps.chaseSpectral.cropped(0.20, 1.0, name: "ChaseSpectral cropped")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: -15...75,
        below: RGBA8(hex: 0x6b6e75), above: RGBA8(hex: 0xffffff), units: "dBZ", allowsSmoothing: true,
        ticks: stride(from: -10.0, through: 70, by: 10).map { $0 })

    /// Conventional stepped radar palette, 5 dB bands (the widely used NWS-style hues above 5 dBZ;
    /// greys below, lightened so the weakest band stands off undetect). Not colour-vision-deficiency safe.
    public static let reflectivityStepped: ColorScale = {
        let hexes: [UInt32] = [
            0x5f6273, 0x727688, 0x868a9c, 0x9a9eb0,              // −15 … 5 dBZ: greys, L* 42 … 65
            0x04e9e7, 0x019ff4, 0x0300f4,                        // 5 … 20
            0x02fd02, 0x01c501, 0x008e00,                        // 20 … 35
            0xfdf802, 0xe5bc00, 0xfd9500,                        // 35 … 50
            0xfd0000, 0xd40000, 0xbc0000,                        // 50 … 65
            0xf800fd, 0x9854c6,                                  // 65 … 75
        ]
        return ColorScale(name: "Stepped 5 dB (conventional, light greys below 5 dBZ)", lut: hexes.map { RGBA8(hex: $0) },
                          interpolation: .stepped, range: -15...75,
                          below: RGBA8(hex: 0x6e6650), above: RGBA8(hex: 0xfdfdfd), units: "dBZ",
                          allowsSmoothing: true, ticks: stride(from: -15.0, through: 75, by: 10).map { $0 })
    }()

    // MARK: Velocity

    public static func velocity(nyquist: Double?, set: PaletteSet) -> ColorScale {
        let limit = (nyquist.map { $0 > 0 && $0.isFinite ? $0 : 32 } ?? 32)
        let range = -limit...limit
        switch set {
        case .cvdSafe:
            // The darkest 18 % at each end are cropped (symmetrically, so 0 stays white) so ±Nyquist stands
            // off the dark background and undetect.
            return ColorScale(
                name: "cmocean balance (cropped 18–82 %)",
                lut: PublishedColorMaps.balance.cropped(0.18, 0.82, name: "balance cropped")
                    .resampled(ColorScale.continuousLUTCount),
                interpolation: .continuous, range: range,
                below: RGBA8(hex: 0x00e5ff), above: RGBA8(hex: 0xffe600), units: "m/s", allowsSmoothing: false,
                ticks: symmetricTicks(limit))
        case .conventional:
            return ColorScale(
                name: "Green–red (conventional)", lut: conventionalVelocityMap.resampled(ColorScale.continuousLUTCount),
                interpolation: .continuous, range: range,
                below: RGBA8(hex: 0x00e5ff), above: RGBA8(hex: 0xffe600), units: "m/s", allowsSmoothing: false,
                ticks: symmetricTicks(limit))
        }
    }

    /// Generic green (towards, negative) / red (away, positive) map with a grey zero (near-zero tones kept
    /// clear of the undetect grey).
    static let conventionalVelocityMap = ColorMap(name: "Green–red (conventional)", colors: [
        0xb4ffa0, 0x2fe02f, 0x16a816, 0x0b6b0b, 0x4f634f, 0x7a7a7a, 0x6e5454, 0x7a0d0d, 0xb81818, 0xff2b2b, 0xffb4a8,
    ].map { RGBA8(hex: $0) })

    /// Round ticks with zero and both ends (±limit): the bar states the range in effect, also when it is not a round
    /// number (±7.6 m/s on a low-Nyquist sweep).
    static func symmetricTicks(_ limit: Double) -> [Double] {
        let ticks = ColorScale.ticksWithEnds(-limit...limit, target: 6)
        return ticks.contains(0) ? ticks : (ticks + [0]).sorted()
    }

    // MARK: Spectrum width

    public static let spectrumWidth = ColorScale(
        name: "Crameri lajolla (reversed, dark end cropped 30 %)",
        lut: PublishedColorMaps.lajolla.reversed.cropped(0.30, 1.0, name: "lajolla reversed cropped")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...10,
        below: RGBA8(hex: 0x6a6a6a), above: RGBA8(hex: 0x00e5ff), units: "m/s", allowsSmoothing: true)

    // MARK: ZDR: Crameri oleron with its lightness break placed at 0 dB

    public static let differentialReflectivity: ColorScale = {
        let lower = -2.0, upper = 6.0
        let colors = PublishedColorMaps.oleron.colors
        let half = colors.count / 2
        // The darkest 12 % of the blue half are cropped (−2 dB would otherwise be L* 17).
        let blues = ColorMap(name: "oleron lower", colors: Array(colors[(colors.count * 12 / 100)..<half]))
        let earth = ColorMap(name: "oleron upper", colors: Array(colors[half...]))
        let n = ColorScale.continuousLUTCount
        // Entry i covers the value at its centre; the split falls exactly between two entries at 0 dB.
        let lut: [RGBA8] = (0..<n).map { i in
            let v = lower + (upper - lower) * (Double(i) + 0.5) / Double(n)
            return v < 0 ? blues.sample((v - lower) / (0 - lower)) : earth.sample(v / upper)
        }
        return ColorScale(name: "Crameri oleron (break at 0 dB, dark blue end cropped 12 %)", lut: lut, interpolation: .stepped,
                          range: lower...upper, below: RGBA8(hex: 0x8c4cb0), above: RGBA8(hex: 0xff40ff),
                          units: "dB", allowsSmoothing: true, ticks: [-2, -1, 0, 1, 2, 3, 4, 5, 6])
    }()

    // MARK: RHOHV: batlow on −log10(1 − ρ)

    public static let correlation = ColorScale(
        name: "Crameri batlow (dark end cropped 28 %), −log₁₀(1−ρ)", lutKey: "batlow cropped 28",
        lut: batlowCropped.resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, transform: .oneMinusLog, range: 0.2...1.0,
        below: RGBA8(hex: 0x8a6a9c), above: RGBA8(hex: 0xffffff), units: "", allowsSmoothing: true,
        ticks: [0.2, 0.5, 0.7, 0.8, 0.9, 0.95, 0.98, 0.99, 0.995, 1.0])

    // MARK: KDP: lipari above 0, a grey-blue ramp below 0

    static let batlowCropped = PublishedColorMaps.batlow.cropped(0.28, 1.0, name: "batlow cropped")

    public static let specificPhase: ColorScale = {
        let lower = -1.0, upper = 6.0
        let negative = ColorMap(name: "grey-blue", colors: [RGBA8(hex: 0x9aa3b8), RGBA8(hex: 0x5d6676)])
        let lipari = PublishedColorMaps.lipari.cropped(0.23, 1.0, name: "lipari cropped")
        let n = ColorScale.continuousLUTCount
        let lut: [RGBA8] = (0..<n).map { i in
            let v = lower + (upper - lower) * (Double(i) + 0.5) / Double(n)
            return v < 0 ? negative.sample((v - lower) / (0 - lower)) : lipari.sample(v / upper)
        }
        return ColorScale(name: "Crameri lipari (dark end cropped 23 %, grey below 0)", lut: lut, interpolation: .stepped,
                          range: lower...upper, below: RGBA8(hex: 0xc8cfdc), above: RGBA8(hex: 0xff40ff),
                          units: "°/km", allowsSmoothing: true, ticks: [-1, 0, 1, 2, 3, 4, 5, 6])
    }()

    // MARK: PHIDP: cyclic

    public static let differentialPhase = ColorScale(
        name: "Crameri romaO (cyclic)", lut: PublishedColorMaps.romaO.resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...360,
        below: RGBA8(hex: 0x000000), above: RGBA8(hex: 0x000000), units: "°", isCyclic: true,
        allowsSmoothing: false, ticks: [0, 60, 120, 180, 240, 300, 360])

    // MARK: SNR / SQI: grey sequential

    static let greyName = "Crameri grayC (reversed, dark end cropped 40 %)"
    static let greyLUT = PublishedColorMaps.grayC.reversed.cropped(0.40, 1.0, name: "grayC reversed cropped")
        .resampled(ColorScale.continuousLUTCount)

    public static let signalToNoise = ColorScale(
        name: greyName, lut: greyLUT, interpolation: .continuous, range: -5...50,
        below: RGBA8(hex: 0x3e64b0), above: RGBA8(hex: 0xffc83c), units: "dB", allowsSmoothing: true)

    public static let signalQuality = ColorScale(
        name: greyName, lut: greyLUT, interpolation: .continuous, range: 0...1,
        below: RGBA8(hex: 0x3e64b0), above: RGBA8(hex: 0xffc83c), units: "", allowsSmoothing: true,
        ticks: [0, 0.2, 0.4, 0.6, 0.8, 1])

    // MARK: LDR

    public static let linearDepolarisation = ColorScale(
        name: "Crameri batlow (dark end cropped 28 %)", lutKey: "batlow cropped 28",
        lut: batlowCropped.resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: -35...0,
        below: RGBA8(hex: 0x6a6a6a), above: RGBA8(hex: 0xff40ff), units: "dB", allowsSmoothing: true)

    // MARK: HCLASS: categorical (Vaisala IRIS HydroClass, METEO classifier in the low three bits)

    public static let hydroClassCategories: [ColorCategory] = [
        ColorCategory(value: 1, label: "Non-met", color: RGBA8(hex: 0x857462)),
        ColorCategory(value: 2, label: "Rain", color: RGBA8(hex: 0x3b7dd8)),
        ColorCategory(value: 3, label: "Wet snow", color: RGBA8(hex: 0x2bb3a3)),
        ColorCategory(value: 4, label: "Dry snow", color: RGBA8(hex: 0xc6b8ee)),
        ColorCategory(value: 5, label: "Graupel", color: RGBA8(hex: 0xf0902a)),
        ColorCategory(value: 6, label: "Hail", color: RGBA8(hex: 0xb81a6e)),   // L* 41: stands off the nodata hatch
    ]

    public static let hydroClass: ColorScale = {
        let unknown = RGBA8(hex: 0xe8e8e8)
        let noClass = RGBA8(hex: 0x4a4d55)
        // Entry v is the colour of stored value v; the METEO class is v & 7 (IRIS DB_HCLASS layout).
        let lut: [RGBA8] = (0..<256).map { v in
            let cls = v & 7
            if cls == 0 { return noClass }
            return hydroClassCategories.first { $0.value == cls }?.color ?? unknown
        }
        return ColorScale(name: "HydroClass", lut: lut, interpolation: .stepped, range: -0.5...255.5,
                          below: unknown, above: unknown, units: "", isCategorical: true,
                          allowsSmoothing: false, categories: hydroClassCategories, ticks: [])
    }()

    // MARK: Unknown quantities

    public static func fallback(range: ClosedRange<Double>?) -> ColorScale {
        let r = range.flatMap { $0.upperBound > $0.lowerBound ? $0 : nil } ?? 0...1
        return ColorScale(
            name: "Grey (linear, dark end cropped 40 %)", lutKey: greyName, lut: greyLUT,
            interpolation: .continuous, range: r,
            below: RGBA8(hex: 0x3e64b0), above: RGBA8(hex: 0xffc83c), units: "", allowsSmoothing: true)
    }
}
