import Foundation
import RadarCore

/// The previous-volume chaining rule of `AnalysisStore` (see its documentation) on plain values: which volume a
/// volume chains from, which results are final, and what each volume needs computed next.
struct DealiasChainPlanner {
    struct Node {
        var key: String
        /// Radar id: volumes chain only within one radar.
        var site: String
        var time: Date
        /// Bumped whenever the volume's dealiased velocity is (re)computed.
        var generation: Int
        /// How the current result was chained; nil: not analysed yet.
        var chain: DealiasChainLink?
        /// SRV and LLSD were made with the current storm motion and shear mask.
        var productsCurrent: Bool
        /// The dealiasing was made with the environment first guess the settings want (false: redo it in full).
        var dealiasCurrent = true
    }

    var nodes: [String: Node]
    var chaining: Bool
    /// The newest earlier volume of the radar at most this old (s) is the predecessor.
    var maximumAge: TimeInterval = VelocityDealiaser.Options().maximumPreviousAge

    /// The volume just before `key` in its run, when chaining is on: the newest earlier volume of the same radar
    /// within `maximumAge` (ties on time: the greater key).
    func predecessor(of key: String) -> String? {
        guard chaining, let e = nodes[key] else { return nil }
        var best: Node?
        for c in nodes.values where c.site == e.site && c.key != key {
            let gap = e.time.timeIntervalSince(c.time)
            guard gap > 0, gap <= maximumAge else { continue }
            if let b = best, (c.time, c.key) <= (b.time, b.key) { continue }
            best = c
        }
        return best?.key
    }

    /// Whether each analysed volume's dealiasing is final: unchained when chaining is off; otherwise chained from
    /// the current generation of its predecessor, which is final itself (the first of a run needs no predecessor).
    func finality() -> [String: Bool] {
        var memo: [String: Bool] = [:]
        func final(_ key: String, depth: Int) -> Bool {
            if let m = memo[key] { return m }
            guard let e = nodes[key], let chain = e.chain, depth < 10_000 else { return false }
            let result: Bool
            if !e.dealiasCurrent {
                result = false
            } else if !chaining {
                result = chain.previousKey == nil
            } else if let p = predecessor(of: key) {
                result = !chain.provisional && chain.previousKey == p
                    && chain.previousGeneration == nodes[p]?.generation && final(p, depth: depth + 1)
            } else {
                // First of its run: no previous volume — or one chained from a volume no longer loaded.
                result = chain.previousKey.map { nodes[$0] == nil } ?? true
            }
            memo[key] = result
            return result
        }
        for key in nodes.keys { _ = final(key, depth: 0) }
        return memo
    }

    /// The work `key` needs now; nil when it is up to date or must wait for its predecessor. A volume never
    /// analysed gets a provisional result at once when its predecessor is not final yet (nothing waits on the
    /// chain); a provisional one is redone chained once the predecessor is final.
    func job(for key: String, finals: [String: Bool]) -> AnalysisStore.Job? {
        guard let e = nodes[key] else { return nil }
        guard e.chain != nil else {
            guard let p = predecessor(of: key) else { return .full(previous: nil) }
            return finals[p] == true ? .full(previous: p) : .provisional
        }
        if finals[key] != true {
            if !chaining { return .full(previous: nil) }
            guard let p = predecessor(of: key) else { return .full(previous: nil) }
            if finals[p] == true { return .full(previous: p) }
        }
        return e.productsCurrent ? nil : .products
    }
}
