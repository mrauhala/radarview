import Foundation

// Range folding (NEXRAD's purple gates) for code that knows only undetect and nodata.
//
// `MomentEncoding.rangeFoldedCode` marks the state; `value(_:)` already returns nil for it. Code that compares
// codes with `undetectCode`/`nodataCode` directly (the dealiaser's mask, the shaders, threshold searches) would
// read it as the lowest value of the scale, so analysis can work on a copy where it is nodata.

extension Moment {
    /// True when this moment has range-folded gates as a state of their own.
    public var hasRangeFoldedState: Bool { encoding.rangeFoldedCode != nil }

    /// Number of range-folded gates.
    public var rangeFoldedCount: Int {
        guard let code = encoding.rangeFoldedCode else { return 0 }
        var n = 0
        for sample in plane.samples where sample == code { n += 1 }
        return n
    }

    /// A copy whose range-folded gates are nodata and whose encoding no longer has the state. `self` when
    /// there is nothing to change.
    public func rangeFoldedAsNodata() -> Moment {
        guard let code = encoding.rangeFoldedCode,
              code != MomentEncoding.undetectCode, code != MomentEncoding.nodataCode else { return self }
        let source = plane.samples
        let copy = PlaneBuffer(rays: plane.rays, bins: plane.bins) { out in
            for i in 0..<out.count {
                let c = source[i]
                out[i] = c == code ? MomentEncoding.nodataCode : c
            }
        }
        var moment = self
        moment.plane = copy
        moment.encoding.rangeFoldedCode = nil
        return moment
    }
}

extension RadarVolume {
    /// The volume with every range-folded gate turned into nodata (see `Moment.rangeFoldedAsNodata()`), for
    /// analysis code written against the two-sentinel encoding. Moments without the state are shared, not copied.
    public func rangeFoldedAsNodata() -> RadarVolume {
        var copy = self
        for s in copy.sweeps.indices {
            for (quantity, moment) in copy.sweeps[s].moments where moment.hasRangeFoldedState {
                copy.sweeps[s].moments[quantity] = moment.rangeFoldedAsNodata()
            }
        }
        return copy
    }
}
