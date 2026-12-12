import Foundation

/// Colour scales of the derived column products (features.md, Part D: perceptual sequential). The darkest
/// ends are cropped so low values stay visible on the dark background.
public enum VolumeColorScales {
    /// Echo-top height, km above mean sea level.
    public static let echoTop = ColorScale(
        name: "Crameri batlow (dark end cropped 20 %), echo top", lutKey: "volume.echoTop.batlow20",
        lut: PublishedColorMaps.batlow.cropped(0.20, 1.0, name: "batlow cropped 20").resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...15,
        below: RGBA8(hex: 0x3c3f4a), above: RGBA8(hex: 0xffffff), units: "km", allowsSmoothing: false,
        ticks: stride(from: 0.0, through: 15, by: 3).map { $0 })

    /// Echo-top uncertainty: distance (km) from the echo-top sweep to the next sweep up.
    public static let echoTopUncertainty = ColorScale(
        name: "Crameri grayC (reversed, dark end cropped 25 %), echo-top uncertainty", lutKey: "volume.echoTopUncertainty.grayC",
        lut: PublishedColorMaps.grayC.reversed.cropped(0.25, 1.0, name: "grayC reversed cropped 25")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...5,
        below: RGBA8(hex: 0x3c3f4a), above: RGBA8(hex: 0xffffff), units: "km", allowsSmoothing: false,
        ticks: [0, 1, 2, 3, 4, 5])

    /// Vertically integrated liquid, kg/m².
    public static let vil = ColorScale(
        name: "Crameri lipari (dark end cropped 20 %), VIL", lutKey: "volume.vil.lipari20",
        lut: PublishedColorMaps.lipari.cropped(0.20, 1.0, name: "lipari cropped 20").resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...60,
        below: RGBA8(hex: 0x3c3f4a), above: RGBA8(hex: 0xffffff), units: "kg/m²", allowsSmoothing: false,
        ticks: stride(from: 0.0, through: 60, by: 10).map { $0 })

    /// Probability of hail (POH), % (product grids: `ProductGridLayer`).
    public static let probabilityOfHail = ColorScale(
        name: "Crameri lajolla (reversed, dark end cropped 20 %), POH", lutKey: "volume.poh.lajolla20",
        lut: PublishedColorMaps.lajolla.reversed.cropped(0.20, 1.0, name: "lajolla reversed cropped 20")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...100,
        below: RGBA8(hex: 0x3c3f4a), above: RGBA8(hex: 0xffffff), units: "%", allowsSmoothing: false,
        ticks: stride(from: 0.0, through: 100, by: 20).map { $0 })

    /// Maximum expected hail size (MESH, Witt et al. 1998), mm: the POH colours (hail maps share one family), ticks
    /// every 15 mm; 75 mm (3 in) and above white.
    public static let mesh = ColorScale(
        name: "Crameri lajolla (reversed, dark end cropped 20 %), MESH", lutKey: "volume.mesh.lajolla20",
        lut: PublishedColorMaps.lajolla.reversed.cropped(0.20, 1.0, name: "lajolla reversed cropped 20")
            .resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: 0...75,
        below: RGBA8(hex: 0x3c3f4a), above: RGBA8(hex: 0xffffff), units: "mm", allowsSmoothing: false,
        ticks: stride(from: 0.0, through: 75, by: 15).map { $0 })

    /// Rotation tracks (`ViewportContent.rotationTrack`), m s⁻¹ km⁻¹ (= 10⁻³ s⁻¹): the halves of the shear scale's Crameri
    /// vik, red for cyclonic, blue for anticyclonic, as the ASHR PPI, but running from dark (weak) to light (strong)
    /// so the strongest rotation stands out on the dark map, the darkest 15 % of each end left out so the weak end
    /// stays visible over the veil; beyond the range yellow and cyan, as ASHR's. Weaker
    /// values, and points sampled without a shear value, take a light grey veil (`rotationVeil`); points not sampled
    /// draw nothing.
    public static let rotationCyclonic = ColorScale(
        name: "Crameri vik (red half, dark to light), cyclonic rotation track", lutKey: "volume.rotation.cyclonic.vik",
        lut: PublishedColorMaps.vik.cropped(0.55, 0.85, name: "vik red half").reversed.resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: rotationRange,
        below: rotationVeil, above: RGBA8(hex: 0xffe600), units: "m/s/km", allowsSmoothing: false,
        ticks: stride(from: rotationRange.lowerBound, through: rotationRange.upperBound, by: 3).map { $0 })

    /// The anticyclonic track: the most negative values, −16 (light blue) … −4 (dark blue); below −16 cyan.
    public static let rotationAnticyclonic = ColorScale(
        name: "Crameri vik (blue half, dark to light), anticyclonic rotation track", lutKey: "volume.rotation.anticyclonic.vik",
        lut: PublishedColorMaps.vik.cropped(0.15, 0.45, name: "vik blue half").reversed.resampled(ColorScale.continuousLUTCount),
        interpolation: .continuous, range: -rotationRange.upperBound...(-rotationRange.lowerBound),
        below: RGBA8(hex: 0x00e5ff), above: rotationVeil, units: "m/s/km", allowsSmoothing: false,
        ticks: stride(from: -rotationRange.upperBound, through: -rotationRange.lowerBound, by: 3).map { $0 })

    /// The magnitudes the rotation-track scales colour (m s⁻¹ km⁻¹).
    public static let rotationRange = 4.0...16.0
    /// Over the map: sampled, weaker than the scale (or no shear value there).
    public static let rotationVeil = RGBA8(0xb4, 0xb8, 0xc0, 30)

    public static let all = [echoTop, echoTopUncertainty, vil, probabilityOfHail, mesh, rotationCyclonic, rotationAnticyclonic]
}
