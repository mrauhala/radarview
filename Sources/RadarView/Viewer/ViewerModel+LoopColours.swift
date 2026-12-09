import Foundation
import RadarCore
import RadarModel
import RadarRender

/// One velocity colour range for a loop. The adaptive range of a derived velocity (`VelocityRange`) follows each
/// frame's field, so while a loop plays (or MCP renders one) a colour would stand for another speed from frame to
/// frame. The frames therefore share one range: the robust maximum of their own (`VelocityRange.loopLimit`), unless
/// the user set a range.
extension ViewerModel {
    /// The frames whose velocity colours are shared: a loop being rendered, else the playing loop's; nil otherwise.
    var colourLoopKeys: [String]? {
        if let keys = renderLoopKeys { return keys }
        guard isPlaying else { return nil }
        let range = loopIndices
        guard range.count > 1 else { return nil }
        return timeline[range].map(\.key)
    }

    /// Viewport `i`'s adaptive velocity limit in each of the volumes `keys` (another radar's viewport: that radar's
    /// volume nearest each), on the sweep it would show there. Empty unless it shows a derived velocity on the
    /// adaptive range (not raw velocity, not a range the user set, not with the adaptive range off).
    func adaptiveVelocityLimits(_ i: Int, over keys: [String]) -> [Double] {
        guard analysis.settings.adaptiveVelocityRange, let state = viewports[safe: i], let quantity = state.quantity,
              QuantityFamily(quantity) == .velocity, rangeOverrides[ScaleGroup(quantity)] == nil else { return [] }
        let reference = currentSweep(i)
        var limits: [Double] = []
        for key in keys {
            guard let k = matchedKey(key, viewport: i), let volume = volumes.first(where: { $0.key == k })?.volume else { continue }
            // The sweep the viewport would draw there (the scale's sweep: the matched PPI, else the first carrying it).
            let s = state.content.kind == .ppi ? SweepMatching.match(in: volume, quantity: quantity, like: reference)
                : volume.sweepIndices(with: quantity).first
            guard let s, let sweep = volume.sweeps[safe: s], sweep.moments[quantity]?.sourceEncoding.dataType == "derived",
                  let limit = Presentation.adaptiveLimit(quantity, sweep: sweep) else { continue }
            limits.append(limit)
        }
        return limits
    }

    /// The limit viewport `i`'s velocity colours keep over the loop (`colourLoopKeys`); nil when no loop plays or
    /// renders, or the viewport's colours are not adaptive.
    func loopVelocityLimit(_ i: Int) -> Double? {
        guard let keys = colourLoopKeys else { return nil }
        return VelocityRange.loopLimit(adaptiveVelocityLimits(i, over: keys))
    }
}
