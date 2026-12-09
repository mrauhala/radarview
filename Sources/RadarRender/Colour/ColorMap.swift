import Foundation

/// A colour map: control colours spaced evenly over [0, 1], interpolated linearly in sRGB
/// (matching matplotlib's `LinearSegmentedColormap.from_list`), or a list of discrete steps.
public struct ColorMap: Hashable, Sendable {
    public var name: String
    public var colors: [RGBA8]

    public init(name: String, colors: [RGBA8]) {
        precondition(colors.count >= 2, "a colour map needs at least two colours")
        self.name = name
        self.colors = colors
    }

    /// Parses a published table written as concatenated `RRGGBB` hex triplets (whitespace ignored).
    init(name: String, hexTable: String) {
        var colors: [RGBA8] = []
        var digits: [UInt8] = []
        digits.reserveCapacity(6)
        for scalar in hexTable.unicodeScalars {
            let v: UInt8
            switch scalar.value {
            case 0x30...0x39: v = UInt8(scalar.value - 0x30)
            case 0x61...0x66: v = UInt8(scalar.value - 0x61 + 10)
            case 0x41...0x46: v = UInt8(scalar.value - 0x41 + 10)
            default: continue
            }
            digits.append(v)
            if digits.count == 6 {
                colors.append(RGBA8(digits[0] << 4 | digits[1], digits[2] << 4 | digits[3], digits[4] << 4 | digits[5]))
                digits.removeAll(keepingCapacity: true)
            }
        }
        self.init(name: name, colors: colors)
    }

    /// Colour at `t` in [0, 1] (clamped), linear interpolation between neighbouring control colours.
    public func sample(_ t: Double) -> RGBA8 {
        let x = max(0, min(1, t)) * Double(colors.count - 1)
        let i = min(Int(x), colors.count - 2)
        return RGBA8.mix(colors[i], colors[i + 1], x - Double(i))
    }

    /// `count` colours sampled evenly over [0, 1] (the endpoints included).
    public func resampled(_ count: Int) -> [RGBA8] {
        (0..<count).map { sample(Double($0) / Double(count - 1)) }
    }

    public var reversed: ColorMap { ColorMap(name: name + " (reversed)", colors: colors.reversed()) }

    /// The part of the map between `lower` and `upper` (fractions of the map), resampled to 256 colours.
    public func cropped(_ lower: Double, _ upper: Double, name: String) -> ColorMap {
        ColorMap(name: name, colors: (0..<256).map { sample(lower + (upper - lower) * Double($0) / 255) })
    }
}

/// Published perceptual colour maps, reproduced from their published tables (see `PublishedColorMapData`).
public enum PublishedColorMaps {
    public static let chaseSpectral = ColorMap(name: "ChaseSpectral", hexTable: PublishedColorMapData.chaseSpectral)
    public static let balance = ColorMap(name: "cmocean balance", hexTable: PublishedColorMapData.balance)
    public static let plasmidis = ColorMap(name: "plasmidis", hexTable: PublishedColorMapData.plasmidis)
    public static let oleron = ColorMap(name: "Crameri oleron", hexTable: PublishedColorMapData.oleron)
    public static let romaO = ColorMap(name: "Crameri romaO", hexTable: PublishedColorMapData.romaO)
    public static let vik = ColorMap(name: "Crameri vik", hexTable: PublishedColorMapData.vik)
    public static let batlow = ColorMap(name: "Crameri batlow", hexTable: PublishedColorMapData.batlow)
    public static let lajolla = ColorMap(name: "Crameri lajolla", hexTable: PublishedColorMapData.lajolla)
    public static let grayC = ColorMap(name: "Crameri grayC", hexTable: PublishedColorMapData.grayC)
    public static let lipari = ColorMap(name: "Crameri lipari", hexTable: PublishedColorMapData.lipari)

    public static let all: [ColorMap] = [chaseSpectral, balance, plasmidis, oleron, romaO, vik, batlow, lajolla, grayC, lipari]
}
