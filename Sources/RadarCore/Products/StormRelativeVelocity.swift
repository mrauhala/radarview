import Foundation

/// Storm-relative radial velocity (SRV).
///
/// `SRV = V − (u sin az + v cos az) cos el`, with `(u, v)` the storm motion (m/s, east/north), `az` the ray's
/// centre azimuth and `el` the sweep elevation. Radial velocity is positive away from the radar (ODIM), so a
/// storm moving away from the radar is slowed towards zero. Undetect and nodata gates keep their sentinel.
///
/// **Aliasing.** On raw (not dealiased) velocity the subtraction moves values outside ±NI. With
/// `.refold` (the default for raw input when NI is known) the result is wrapped back into [−NI, NI), which is
/// what GR2Analyst and similar viewers show; dealiased input is never refolded. Range-folded gates (NEXRAD)
/// stay range folded. Without a Nyquist velocity (TDWR files declare none; `VelocityDealiaser.VolumeResult.applied`
/// fills in the derived one) raw input is not refolded.
public enum StormRelativeVelocity {
    public enum Aliasing: Sendable, Hashable {
        /// Refold when the input is not dealiased (`VRADDH`) and the sweep's Nyquist velocity is known.
        case automatic
        /// Plain subtraction, values may exceed ±NI.
        case keep
        /// Wrap into [−NI, NI) (needs the Nyquist velocity; otherwise behaves like `.keep`).
        case refold
    }

    /// SRV of `quantity` (default: `VRADDH` when present, else `VRADH`).
    ///
    /// - Parameter encodingCap: the result is encoded over ±L, L = the largest |SRV| rounded up to 8 m/s, at
    ///   least 32, at most `encodingCap` (`DerivedEncoding.velocity(limit:)`, read back with
    ///   `DerivedEncoding.velocityLimit(of:)`); nil = the fixed ±327 m/s encoding (0.01 m/s).
    /// - Returns: a moment named `SRV`.
    public static func compute(sweep: Sweep, motion: WindVector, quantity: Quantity? = nil,
                               aliasing: Aliasing = .automatic, encodingCap: Double? = 100) throws -> Moment {
        let choice = VelocityInput.choose(sweep)
        let q = quantity ?? choice?.quantity ?? .vradh
        guard let moment = sweep.moments[q] else { throw ProductError.missingQuantity(q, sweep: sweep.sourceIndex) }
        let nyquist = sweep.nyquistVelocity
        let refold: Bool
        switch aliasing {
        case .automatic: refold = !(quantity == nil ? (choice?.dealiased ?? false) : q == .dealiasedVelocity) && nyquist != nil
        case .keep: refold = false
        case .refold: refold = nyquist != nil
        }
        let geometry = SweepGeometry(sweep)
        var values = moment.physicalValues()
        let cosEl = cos(sweep.elevation * .pi / 180)
        let half = nyquist ?? 0
        let bins = geometry.bins
        values.withUnsafeMutableBufferPointer { v in
            for ray in 0..<geometry.rays {
                let a = geometry.azimuthCenter[ray] * .pi / 180
                let component = (motion.u * sin(a) + motion.v * cos(a)) * cosEl
                let base = ray * bins
                for bin in 0..<bins where !v[base + bin].isNaN {
                    var x = Double(v[base + bin]) - component
                    if refold { x = wrapSymmetric(x, half: half) }
                    v[base + bin] = Float(x)
                }
            }
        }
        let encoding = encodingCap.map {
            DerivedEncoding.velocity(limit: DerivedEncoding.velocityLimit(of: values, cap: $0))
        } ?? DerivedEncoding.velocity
        return MomentEncoder.encode(values, rays: geometry.rays, bins: bins, quantity: .stormRelativeVelocity,
                                    encoding: encoding, sentinels: moment.plane,
                                    rangeFoldedCode: moment.encoding.rangeFoldedCode)
    }
}
