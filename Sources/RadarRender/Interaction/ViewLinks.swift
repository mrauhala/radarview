import Foundation
import RadarModel

/// Which properties linked viewports share (View ▸ Link). All on by default.
public struct ViewLinks: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Plan views share the geographic centre and scale.
    public static let camera = ViewLinks(rawValue: 1)
    /// ↑/↓ moves every PPI to the nearest elevation carrying its own quantity.
    public static let elevation = ViewLinks(rawValue: 2)
    /// Time steps move every viewport.
    public static let time = ViewLinks(rawValue: 4)
    public static let all: ViewLinks = [.camera, .elevation, .time]
}

extension RadarVolume {
    /// NEXRAD Level II (the reader marks the message format).
    public var isNEXRAD: Bool { attributes["messageFormat"] != nil }

    /// The radar's id as shown: NEXRAD ICAO ids in capitals (KTLX; the source keeps them in lower case), others
    /// as they are (fiuta); the name when there is no id.
    public var shownSiteID: String {
        let id = site.id.isEmpty ? site.name : site.id
        return isNEXRAD ? id.uppercased() : id
    }
}

/// Choosing sweeps for PPIs: elevation order, birdbath scans, and the sweep that matches another
/// viewport's (linked elevation, quantity changes, new volumes).
public enum SweepMatching {
    /// Sweeps at or above this elevation point (nearly) vertically ("birdbath" scans for ZDR calibration):
    /// they are not drawn as PPIs and are skipped when stepping elevations.
    public static let birdbathElevation = 88.0
    /// Elevations closer than this are "the same elevation".
    public static let sameElevationTolerance = 0.1

    public static func isBirdbath(_ sweep: Sweep) -> Bool { sweep.elevation >= birdbathElevation }

    /// Sweeps carrying `quantity` that can be drawn as PPIs, by elevation then file order (duplicates of an
    /// elevation are separate steps). NEXRAD: one step per elevation, the preferred of its split cuts and
    /// SAILS/MRLE repeats (`preferredNEXRAD`); the others are in `allPPISweeps`.
    public static func ppiOrder(_ volume: RadarVolume, quantity: Quantity) -> [Int] {
        let all = allPPISweeps(volume, quantity: quantity)
        guard isNEXRAD(volume) else { return all }
        var result: [Int] = []
        var group: [Int] = []
        for s in all {
            if let last = group.last, abs(volume.sweeps[s].elevation - volume.sweeps[last].elevation) > sameElevationTolerance {
                result.append(preferredNEXRAD(group, volume: volume, quantity: quantity))
                group = []
            }
            group.append(s)
        }
        if !group.isEmpty { result.append(preferredNEXRAD(group, volume: volume, quantity: quantity)) }
        return result
    }

    /// Every PPI sweep carrying `quantity`, duplicates included, by elevation then file order.
    public static func allPPISweeps(_ volume: RadarVolume, quantity: Quantity) -> [Int] {
        volume.sweepIndices(with: quantity).filter { !isBirdbath(volume.sweeps[$0]) }
    }

    /// NEXRAD Level II (split cuts: surveillance then Doppler at one angle; SAILS/MRLE: the lowest angles repeated
    /// during the volume).
    public static func isNEXRAD(_ volume: RadarVolume) -> Bool { volume.isNEXRAD }

    /// Of NEXRAD sweeps at one elevation: for velocity and width the highest Nyquist velocity, otherwise the
    /// longest reach (the surveillance cut); then the newest (the last SAILS/MRLE repeat), then file order.
    public static func preferredNEXRAD(_ same: [Int], volume: RadarVolume, quantity: Quantity) -> Int {
        let velocity = QuantityFamily(quantity).isVelocityLike || QuantityFamily(quantity) == .spectrumWidth
        return same.max { a, b in
            let sa = volume.sweeps[a], sb = volume.sweeps[b]
            if velocity {
                let na = sa.nyquistVelocity ?? 0, nb = sb.nyquistVelocity ?? 0
                if abs(na - nb) > 0.05 { return na < nb }
            } else if abs(sa.maxRange - sb.maxRange) > 1 {
                return sa.maxRange < sb.maxRange
            }
            let ta = sa.startTime ?? .distantPast, tb = sb.startTime ?? .distantPast
            if ta != tb { return ta < tb }
            return a < b
        } ?? same[0]
    }

    /// Birdbath sweeps of the volume (listed, never drawn as PPIs).
    public static func birdbathSweeps(_ volume: RadarVolume) -> [Int] {
        volume.sweeps.indices.filter { isBirdbath(volume.sweeps[$0]) }
    }

    /// The PPI sweep carrying `quantity` that best matches `reference` (a sweep of this or another volume,
    /// possibly of another quantity):
    ///   1. at the same elevation (± 0.1°, and of those the nearest to the reference's: FMI's 0.4° 125 m sweep is
    ///      not taken for a 0.5° one): the same sweep (file position) if it carries the quantity, but for
    ///      velocity-like quantities the sweep with the highest Nyquist velocity (FMI scans low-PRF reflectivity
    ///      and Doppler sweeps at the same elevation); otherwise the same gate spacing, then file order;
    ///   2. else the nearest elevation (ties: the same gate spacing, then the lower elevation).
    /// Without a reference: the lowest elevation. Nil when no PPI sweep carries the quantity.
    public static func match(in volume: RadarVolume, quantity: Quantity, like reference: Sweep?) -> Int? {
        let candidates = ppiOrder(volume, quantity: quantity)
        guard let first = candidates.first else { return nil }
        let velocity = QuantityFamily(quantity).isVelocityLike || QuantityFamily(quantity) == .spectrumWidth
        guard let reference else {
            guard velocity else { return first }
            let lowest = volume.sweeps[first].elevation
            return bestAtSameElevation(candidates.filter { abs(volume.sweeps[$0].elevation - lowest) <= sameElevationTolerance },
                                       volume: volume, velocity: true, reference: nil) ?? first
        }
        let within = candidates.filter { abs(volume.sweeps[$0].elevation - reference.elevation) <= sameElevationTolerance }
        if isNEXRAD(volume), !within.isEmpty { return preferredNEXRAD(within, volume: volume, quantity: quantity) }
        let nearest = within.map { abs(volume.sweeps[$0].elevation - reference.elevation) }.min() ?? 0
        let same = within.filter { abs(volume.sweeps[$0].elevation - reference.elevation) <= nearest + 0.01 }
        if let best = bestAtSameElevation(same, volume: volume, velocity: velocity, reference: reference) { return best }
        return candidates.min { a, b in
            let sa = volume.sweeps[a], sb = volume.sweeps[b]
            let ka = (abs(sa.elevation - reference.elevation), sa.rangeStep == reference.rangeStep ? 0 : 1, sa.elevation)
            let kb = (abs(sb.elevation - reference.elevation), sb.rangeStep == reference.rangeStep ? 0 : 1, sb.elevation)
            return ka < kb
        } ?? first
    }

    private static func bestAtSameElevation(_ same: [Int], volume: RadarVolume, velocity: Bool, reference: Sweep?) -> Int? {
        guard !same.isEmpty else { return nil }
        if velocity {
            return same.max { a, b in
                let na = volume.sweeps[a].nyquistVelocity ?? 0, nb = volume.sweeps[b].nyquistVelocity ?? 0
                if na != nb { return na < nb }
                return a > b   // equal Nyquist: the earlier in file order wins
            }
        }
        if let reference {
            if let identical = same.first(where: { volume.sweeps[$0].sourceIndex == reference.sourceIndex }) { return identical }
            if let sameGates = same.first(where: { volume.sweeps[$0].rangeStep == reference.rangeStep }) { return sameGates }
        }
        return same.first
    }
}

/// How linked viewports follow the one being changed. Inputs are per viewport, in viewport order.
public enum LinkLogic {
    /// Cameras after viewport `source` (a plan view) moved to `camera`: every plan view takes the same
    /// camera when cameras are linked, otherwise only the source changes.
    public static func cameras(_ cameras: [Camera?], kinds: [ViewportContentKind], source: Int, camera: Camera,
                               links: ViewLinks) -> [Camera?] {
        var result = cameras
        guard result.indices.contains(source) else { return result }
        result[source] = camera
        guard links.contains(.camera), kinds[safe: source]?.isPlanView == true else { return result }
        for i in result.indices where i != source && kinds[safe: i]?.isPlanView == true {
            result[i] = camera
        }
        return result
    }

    /// PPI sweeps after viewport `source` moved to sweep `newSweep` of its volume: with linked elevations every
    /// other PPI viewport moves to the sweep of its own volume that best matches (its own quantity).
    public static func sweeps(_ sweeps: [Int?], volumes: [RadarVolume?], quantities: [Quantity?],
                              kinds: [ViewportContentKind], source: Int, newSweep: Int, links: ViewLinks) -> [Int?] {
        var result = sweeps
        guard result.indices.contains(source) else { return result }
        result[source] = newSweep
        guard links.contains(.elevation), let sourceVolume = volumes[safe: source] ?? nil,
              sourceVolume.sweeps.indices.contains(newSweep) else { return result }
        let reference = sourceVolume.sweeps[newSweep]
        for i in result.indices where i != source && kinds[safe: i] == .ppi {
            guard let volume = volumes[safe: i] ?? nil, let quantity = quantities[safe: i] ?? nil else { continue }
            if let match = SweepMatching.match(in: volume, quantity: quantity, like: reference) { result[i] = match }
        }
        return result
    }

    /// Volume keys (times) after viewport `source` moved to `key`: every viewport follows with linked time.
    public static func times(_ keys: [String?], source: Int, key: String, links: ViewLinks) -> [String?] {
        var result = keys
        guard result.indices.contains(source) else { return result }
        if links.contains(.time) {
            for i in result.indices { result[i] = key }
        } else {
            result[source] = key
        }
        return result
    }
}
