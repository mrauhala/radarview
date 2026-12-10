import Foundation
import Metal
import RadarModel
import simd
import Synchronization

/// GPU side of a composite: the members' samplers and a small buffer of pointers to their sweep tables and
/// plane argument buffers (`CompositeRadarPointers`). Immutable; cheap to build (CPU only).
public final class CompositeSampler: @unchecked Sendable {
    /// One sampler per member that carries the quantity, in member order.
    public let samplers: [VolumeSampler]
    /// Position in `CompositeLayer.members` of each sampler (members without the quantity are left out).
    public let memberPositions: [Int]
    let pointerBuffer: MTLBuffer
    /// Every buffer and texture the pointers reach (made resident per draw).
    let resources: [any MTLResource]

    init?(samplers: [VolumeSampler], memberPositions: [Int], device: MTLDevice) {
        guard !samplers.isEmpty, samplers.count <= CompositeLayer.maxMembers,
              let buffer = device.makeBuffer(length: CompositeLayer.maxMembers * MemoryLayout<CompositeRadarPointersGPU>.stride,
                                             options: .storageModeShared) else { return nil }
        buffer.label = "Composite radars"
        let pointers = buffer.contents().bindMemory(to: CompositeRadarPointersGPU.self, capacity: CompositeLayer.maxMembers)
        for i in 0..<CompositeLayer.maxMembers { pointers[i] = CompositeRadarPointersGPU(table: 0, textures: 0) }
        var resources: [any MTLResource] = []
        for (i, s) in samplers.enumerated() {
            pointers[i] = CompositeRadarPointersGPU(table: s.tableBuffer.gpuAddress, textures: s.argumentBuffer.gpuAddress)
            resources.append(s.tableBuffer)
            resources.append(s.argumentBuffer)
            resources.append(contentsOf: s.resources)
        }
        self.samplers = samplers
        self.memberPositions = memberPositions
        pointerBuffer = buffer
        self.resources = resources
    }

    /// The CPU mirror with the layer's weights and indices.
    public func reference(_ layer: CompositeLayer) -> CompositeReference {
        CompositeReference(radars: zip(samplers, memberPositions).map { s, p in
            let m = layer.members[p]
            return CompositeReference.Radar(reference: s.reference, weight: m.weight, index: m.index, label: m.label,
                                            timeOffset: m.timeOffset)
        }, method: layer.resolvedMethod, diagnostic: layer.diagnostic, weighting: layer.weighting)
    }

    // MARK: Frames

    /// A radar's frame relative to a frame centred at `centre` (map camera centre, session centre): the rotation
    /// centre ENU → radar ENU in double, the centre in the radar frame with z − 1 exact.
    static func frame(centre: GeoPoint, sampler: VolumeSampler, weight: Double, index: Int) -> CompositeRadarFrameGPU {
        let site = sampler.volume.volume.site
        let radarPoint = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let rotation = LocalFrame(origin: centre).rotation(to: LocalFrame(origin: radarPoint))
        let origin = rotation.columns.2
        let chord = Sphere.unitVector(centre) - Sphere.unitVector(radarPoint)
        let zMinusOne = -simd_length_squared(chord) / 2
        return CompositeRadarFrameGPU(
            origin: SIMD4(Float(origin.x), Float(origin.y), Float(origin.z), Float(zMinusOne)),
            rotation0: SIMD4(SIMD3<Float>(rotation.columns.0), 0),
            rotation1: SIMD4(SIMD3<Float>(rotation.columns.1), 0),
            rotation2: SIMD4(SIMD3<Float>(rotation.columns.2), 0),
            info: SIMD4(Float(max(1e-6, weight)), Float(sampler.table.maxGroundReach), Float(index), Float(sampler.table.antennaHeight)),
            extra: .zero)
    }

    /// Frames of every sampler relative to `centre`; `extra` per sampler from the closure.
    func frames(centre: GeoPoint, layer: CompositeLayer, extra: (VolumeSampler) -> SIMD4<Float> = { _ in .zero })
        -> CompositeRadarFramesGPU {
        var frames = CompositeFrames.empty
        for (i, (s, p)) in zip(samplers, memberPositions).enumerated() {
            let m = layer.members[p]
            var f = Self.frame(centre: centre, sampler: s, weight: m.weight, index: m.index)
            f.extra = extra(s)
            CompositeFrames.set(&frames, i, f)
        }
        return frames
    }

    /// Combination parameters for a product code and sampling mode.
    func parameters(_ layer: CompositeLayer, productCode: Int32, mode: VolumeSamplingMode, layerHeights: SIMD4<Float> = .zero,
                    options: SIMD4<Int32> = .zero, linearZ: Bool) -> CompositeParametersGPU {
        var pair = SIMD4<Int32>(-1, -1, productCode, mode.rawValue)
        if case .difference(let a, let b) = layer.diagnostic {
            for (i, p) in memberPositions.enumerated() {
                if layer.members[p].index == a { pair.x = Int32(i) }
                if layer.members[p].index == b { pair.y = Int32(i) }
            }
        }
        let w = layer.weighting
        return CompositeParametersGPU(
            counts: SIMD4(Int32(samplers.count), layer.resolvedMethod.rawValue, layer.diagnostic.code, linearZ ? 1 : 0),
            pair: pair,
            weighting: SIMD4(Float(max(1, w.rangeScale)), Float(max(1, w.heightScale)), Float(w.undetectValue), 0),
            layer: layerHeights,
            options: options)
    }

    /// A composite brick's inputs: frames in the session frame (the brick's AEQD centre), values only (3D shows the
    /// combined value; provenance comes from the probe).
    func brickInput(_ layer: CompositeLayer, mode: VolumeSamplingMode) -> BrickComposite {
        var l = layer
        l.diagnostic = .value
        let params = parameters(l, productCode: 0, mode: mode, linearZ: Self.averagesLinearZ(samplers[0].quantity))
        return BrickComposite(sampler: self, uniforms: CompositeBrickUniforms(params: params, radars: frames(centre: l.centre, layer: l)))
    }

    /// What distinguishes composite bricks of the same members: method, weights, session centre.
    static func brickVariant(_ layer: CompositeLayer) -> Int {
        var h = Hasher()
        h.combine(layer.resolvedMethod)
        h.combine(layer.weighting)
        h.combine(layer.centre.latitude)
        h.combine(layer.centre.longitude)
        for m in layer.members {
            h.combine(m.weight)
            h.combine(m.index)
        }
        return h.finalize()
    }

    /// Whether a quantity's means are taken in linear Z (reflectivity of point products).
    static func averagesLinearZ(_ quantity: Quantity) -> Bool {
        QuantityFamily(quantity) == .reflectivity
    }
}

/// Composite samplers by their members' (volume, quantity) and the sweep set, shared by the renderer's views
/// and the app's probe. Looked up without allocating; built on a miss.
public final class CompositeSamplerCache: Sendable {
    private struct Entry {
        var sampler: CompositeSampler?
        var volumes: [ObjectIdentifier]
        var quantities: [Quantity]
        var selection: SweepSelection
        var dim: PPIDim?
        var used: UInt64
    }

    private struct State {
        var entries: [Int: Entry] = [:]
        var clock: UInt64 = 0
    }

    private let state = Mutex(State())
    private let capacity: Int

    init(capacity: Int = 24) {
        self.capacity = capacity
    }

    /// The composite sampler of `layer`'s members over `selection`; nil when no member carries its quantity.
    public func sampler(_ layer: CompositeLayer, selection: SweepSelection = .all, context: RenderContext) -> CompositeSampler? {
        var h = Hasher()
        for m in layer.members {
            h.combine(ObjectIdentifier(m.volume))
            h.combine(m.quantity)
        }
        h.combine(selection)
        h.combine(layer.dim)
        let key = h.finalize()
        let hit = state.withLock { s -> CompositeSampler?? in
            s.clock += 1
            guard var entry = s.entries[key], entry.selection == selection, entry.dim == layer.dim,
                  entry.volumes.count == layer.members.count else { return nil }
            for (i, m) in layer.members.enumerated() where entry.volumes[i] != ObjectIdentifier(m.volume) || entry.quantities[i] != m.quantity {
                return nil
            }
            entry.used = s.clock
            s.entries[key] = entry
            return .some(entry.sampler)
        }
        if let hit { return hit }
        var samplers: [VolumeSampler] = []
        var positions: [Int] = []
        for (i, m) in layer.members.prefix(CompositeLayer.maxMembers).enumerated() {
            guard let s = context.volumeSamplers.sampler(m.volume, quantity: m.quantity, selection: selection, dim: layer.dim) else { continue }
            samplers.append(s)
            positions.append(i)
        }
        let sampler = CompositeSampler(samplers: samplers, memberPositions: positions, device: context.device)
        state.withLock { s in
            s.entries[key] = Entry(sampler: sampler, volumes: layer.members.map { ObjectIdentifier($0.volume) },
                                   quantities: layer.members.map(\.quantity), selection: selection, dim: layer.dim, used: s.clock)
            if s.entries.count > capacity, let oldest = s.entries.min(by: { $0.value.used < $1.value.used })?.key {
                s.entries[oldest] = nil
            }
        }
        return sampler
    }

    /// Forgets composites holding volumes not in `volumes`.
    public func keepOnly(_ volumes: [GPUVolume]) {
        let keep = Set(volumes.map(ObjectIdentifier.init))
        state.withLock { s in s.entries = s.entries.filter { $0.value.volumes.allSatisfy(keep.contains) } }
    }

    public var count: Int { state.withLock { $0.entries.count } }
}
