import Foundation

// Quantity names of the derived products. ODIM names are used where ODIM_H5 v2.4 defines one; the others
// are RadarView names. Descriptive Swift names (rather than `.vraddh`) avoid clashing with constants the
// reader may add for the same ODIM names.
//
// Display families (the renderer picks colour scales from the name, `QuantityFamily`): `VRADDH` starts with
// "VRAD" and is already a velocity; `SRV` is not recognised yet and should be mapped to the velocity family
// (Nyquist-centred diverging scale, never smoothed).
extension Quantity {
    /// ODIM `VRADDH`: dealiased radial velocity, m/s, positive away from the radar.
    public static let dealiasedVelocity = Quantity("VRADDH")
    /// Storm-relative radial velocity, m/s (`SRV`; not an ODIM name).
    public static let stormRelativeVelocity = Quantity("SRV")
    /// ODIM `ASHR`: azimuthal shear ∂V/∂s from LLSD, m s⁻¹ km⁻¹ (= 10⁻³ s⁻¹). Positive for cyclonic
    /// (counter-clockwise) rotation.
    public static let azimuthalShear = Quantity("ASHR")
    /// ODIM `RSHR`: radial shear ∂V/∂r from LLSD ("radial divergence"), m s⁻¹ km⁻¹. Positive = divergent
    /// along the beam. For horizontally isotropic divergence D, RSHR = D/2.
    public static let radialShear = Quantity("RSHR")
    /// Number of Nyquist intervals the dealiaser added: VRADDH = corrected VRADH + 2·NI·n (`VFOLD`).
    public static let velocityFoldNumber = Quantity("VFOLD")
    /// Total velocity correction VRADDH − VRADH, m/s, including dual-PRF corrections (`VCORR`).
    public static let velocityCorrection = Quantity("VCORR")
    /// TH − DBZH, dB: what the clutter filter removed (`THMDBZH`). Equivalent to ODIM `CCORH` where a
    /// provider writes that.
    public static let clutterRemoved = Quantity("THMDBZH")
    /// QC flags as a moment (`QCFLAGS`): value = bit set of `QualityControl.Flag`, 0 = passed.
    public static let qcFlags = Quantity("QCFLAGS")
    /// Dealiasing confidence, percent 0…100 (`VCONF`; not an ODIM name): how strongly independent references
    /// support the fold the dealiaser chose (`VelocityDealiaser.SweepResult.confidence`). Below 50 = unresolved.
    public static let dealiasingConfidence = Quantity("VCONF")
}
