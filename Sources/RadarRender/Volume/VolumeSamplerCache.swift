import Foundation
import Metal
import RadarModel
import Synchronization

/// Volume samplers by (volume, quantity, sweep set, low-confidence dimming), shared by the renderer (every volume view of a frame)
/// and the app (probe readouts from `VolumeSampler.reference`). Samplers are cheap to build but hold their
/// volume, so the cache keeps at most `capacity` and drops volumes the app no longer has
/// (`keepOnly(_:)`).
public final class VolumeSamplerCache: Sendable {
    struct Key: Hashable {
        let volume: ObjectIdentifier
        let quantity: Quantity
        let selection: SweepSelection
        let dim: PPIDim?
    }

    private struct Entry {
        var sampler: VolumeSampler?
        var used: UInt64
    }

    private struct State {
        var entries: [Key: Entry] = [:]
        var clock: UInt64 = 0
    }

    public let capacity: Int
    private let device: MTLDevice
    private let state = Mutex(State())

    init(device: MTLDevice, capacity: Int = 48) {
        self.device = device
        self.capacity = capacity
    }

    /// The sampler of `quantity` in `volume` over `selection`; nil when no sweep of the set carries it. With `dim`,
    /// low-confidence gates come out dimmed (a sampler of its own: views without dimming share the plain one).
    public func sampler(_ volume: GPUVolume, quantity: Quantity, selection: SweepSelection = .all,
                        dim: PPIDim? = nil) -> VolumeSampler? {
        let key = Key(volume: ObjectIdentifier(volume), quantity: quantity, selection: selection, dim: dim)
        if let hit = state.withLock({ s -> Entry? in
            s.clock += 1
            guard var entry = s.entries[key] else { return nil }
            entry.used = s.clock
            s.entries[key] = entry
            return entry
        }) { return hit.sampler }
        // Built outside the lock (microseconds; two small buffers).
        let sampler = VolumeSampler(volume: volume, quantity: quantity, selection: selection, dim: dim, device: device)
        state.withLock { s in
            s.entries[key] = Entry(sampler: sampler, used: s.clock)
            if s.entries.count > capacity, let oldest = s.entries.min(by: { $0.value.used < $1.value.used })?.key {
                s.entries[oldest] = nil
            }
        }
        return sampler
    }

    /// Forgets the samplers of every volume not in `volumes` (call when volumes are released).
    public func keepOnly(_ volumes: [GPUVolume]) {
        let keep = Set(volumes.map(ObjectIdentifier.init))
        state.withLock { s in s.entries = s.entries.filter { keep.contains($0.key.volume) } }
    }

    /// Samplers held.
    public var count: Int { state.withLock { $0.entries.count } }
}
