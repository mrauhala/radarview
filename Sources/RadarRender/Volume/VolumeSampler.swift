import Foundation
import Metal
import RadarModel
import simd

/// GPU side of volume sampling for one (volume, quantity, selection): the sweep table as a constant buffer
/// and an argument buffer pointing at the volume's existing plane buffers (the CPU planes, zero-copy) and
/// azimuth LUTs (no copies).
///
/// Immutable and cheap to build (CPU only, microseconds; no GPU work): build it on any thread when the
/// volume, quantity, selection or beam width changes, and reuse it for every view.
///
/// With `dim`, gates whose companion quantity (VCONF: same sweep, same gates) is below the threshold come out
/// dimmed in every view drawn from this sampler (`VolumeSample.dim` in the shaders; `lowConfidence` in the CPU
/// reference).
///
/// Memory: the table (15.3 KB) and the argument buffer (896 B). The planes themselves are the `GPUVolume`'s.
public final class VolumeSampler: @unchecked Sendable {
    public let volume: GPUVolume
    public let quantity: Quantity
    public let selection: SweepSelection
    /// Low-confidence dimming as asked for, and its strength as applied: 0 when off or when no sweep of the table
    /// carries the companion quantity (then nothing is dimmed, and the view should not say it is).
    public let dim: PPIDim?
    public let dimStrength: Float
    public var dimsLowConfidence: Bool { dimStrength > 0 }
    public let table: VolumeSweepTable
    /// CPU reference with identical rules (probe readouts, tests).
    public let reference: VolumeSamplerReference

    let tableBuffer: MTLBuffer
    let argumentBuffer: MTLBuffer
    /// Every buffer and texture the argument buffer references (made resident per draw with `useResources`).
    let resources: [any MTLResource]

    /// Bytes this sampler allocates (excluding the volume's planes).
    public var byteCount: Int { tableBuffer.length + argumentBuffer.length }

    /// nil when no sweep carries `quantity` (on the GPU) after the selection.
    /// - Parameter beamWidth: full beam width (degrees); nil = the volume's vertical width, else 1°.
    public init?(volume: GPUVolume, quantity: Quantity, selection: SweepSelection = .all, beamWidth: Double? = nil,
                 rules: VolumeSamplingRules? = nil, dim: PPIDim? = nil, device: MTLDevice) {
        // Only planes laid out as their sweep (the shaders index `ray * binCount + bin` within the sweep's grid).
        let available = Set(volume.sweeps.indices.filter { index in
            guard let plane = volume.sweeps[index].planes[quantity] else { return false }
            let sweep = volume.volume.sweeps[index]
            return plane.bins == sweep.binCount && plane.rays == sweep.rayCount
        })
        let table = VolumeSweepTable(volume: volume.volume, quantity: quantity, selection: selection,
                                     beamWidth: beamWidth, rules: rules, available: available)
        guard !table.entries.isEmpty,
              let tableBuffer = device.makeBuffer(length: VolumeTableLayout.byteCount, options: .storageModeShared),
              let argumentBuffer = device.makeBuffer(length: VolumeTableLayout.argumentByteCount, options: .storageModeShared)
        else { return nil }
        tableBuffer.label = "Volume table \(quantity)"
        argumentBuffer.label = "Volume planes \(quantity)"
        Self.write(table, into: tableBuffer)

        var resources: [any MTLResource] = []
        let base = argumentBuffer.contents()
        base.initializeMemory(as: UInt8.self, repeating: 0, count: argumentBuffer.length)
        let addresses = base.bindMemory(to: UInt64.self, capacity: VolumeTableLayout.maxSweeps)
        let ids = (base + VolumeTableLayout.lutsOffset).bindMemory(to: MTLResourceID.self, capacity: VolumeTableLayout.maxSweeps)
        let dimAddresses = (base + VolumeTableLayout.dimPlanesOffset).bindMemory(to: UInt64.self, capacity: VolumeTableLayout.maxSweeps)
        let dimBelow = (base + VolumeTableLayout.dimBelowOffset).bindMemory(to: UInt32.self, capacity: VolumeTableLayout.maxSweeps)
        var dimmed = false
        for (k, entry) in table.entries.enumerated() {
            let sweep = volume.sweeps[entry.sweepIndex]
            guard let plane = sweep.planes[quantity] else { continue }
            addresses[k] = plane.buffer.gpuAddress
            ids[k] = sweep.azimuthTexture.gpuResourceID
            resources.append(plane.buffer)
            resources.append(sweep.azimuthTexture)
            // The companion plane must index exactly as the sampled one (same rays and bins).
            if let dim, let other = sweep.planes[dim.quantity], other.rays == plane.rays, other.bins == plane.bins,
               let below = dim.belowCode(other.encoding) {
                dimAddresses[k] = other.buffer.gpuAddress
                dimBelow[k] = below
                resources.append(other.buffer)
                dimmed = true
            }
        }
        let strength: Float = dimmed ? Float(min(max(dim?.strength ?? 0, 0), 1)) : 0
        if strength > 0 {
            // Header `reserved.w`: the dimming strength (0 = the shaders skip the companion planes).
            let header = tableBuffer.contents().bindMemory(to: VolumeTableHeaderGPU.self, capacity: 1)
            header.pointee.reserved.w = strength
        }
        self.volume = volume
        self.quantity = quantity
        self.selection = selection
        self.dim = dim
        dimStrength = strength
        self.table = table
        self.tableBuffer = tableBuffer
        self.argumentBuffer = argumentBuffer
        self.resources = resources
        reference = VolumeSamplerReference(volume: volume.volume, table: table, luts: volume.sweeps.map(\.lut),
                                           dim: strength > 0 ? dim : nil)
    }

    /// Writes the table in the `VolumeTable` layout.
    static func write(_ table: VolumeSweepTable, into buffer: MTLBuffer) {
        let base = buffer.contents()
        base.initializeMemory(as: UInt8.self, repeating: 0, count: buffer.length)
        let R = table.geometry.effectiveRadius
        let a = BeamGeometry.earthRadius
        let flags = Int32((table.rules.interpolable ? 1 : 0) | (table.rules.undetectFloor != nil ? 2 : 0))
        let header = VolumeTableHeaderGPU(
            earth: SIMD4(Float(R), Float(a), Float(a / R), Float(table.antennaHeight)),
            beam: SIMD4(Float(table.halfBeamWidth), Float(table.rules.undetectFloor ?? 0), Float(table.maxGroundReach),
                        Float(table.rangeFoldedCode ?? 0)),
            counts: SIMD4(Int32(table.entries.count), Int32(table.bands.count), flags, Int32(table.groupCount)),
            reserved: SIMD4(Float(table.narrowestRay), Float(Double(VolumeTableLayout.rangeCells) / rangeCellSpan(table)),
                            Float(table.entries.map(\.rangeStep).min() ?? 250), 0))
        base.storeBytes(of: header, as: VolumeTableHeaderGPU.self)

        let entries = (base + VolumeTableLayout.entriesOffset).bindMemory(to: VolumeSweepEntryGPU.self,
                                                                          capacity: VolumeTableLayout.maxSweeps)
        let b = table.halfBeamWidth
        for (k, e) in table.entries.enumerated() {
            let el = radians(e.elevation)
            entries[k] = VolumeSweepEntryGPU(
                elevation: SIMD4(Float(el), Float(sin(el)), Float(cos(el)), Float(e.group)),
                edges: SIMD4(Float(sin(el - b)), Float(cos(el - b)), Float(sin(el + b)), Float(cos(el + b))),
                range: SIMD4(Float(e.rangeStart), Float(1 / e.rangeStep), Float(e.maxRange), Float(e.rangeStep)),
                grid: SIMD4(Float(e.binCount), Float(e.rayCount), Float(e.gain), Float(e.offset)),
                index: SIMD4(Int32(e.sweepIndex), Int32(k), Int32(e.groupFirst), Int32(e.groupSize)))
        }

        let bands = (base + VolumeTableLayout.bandsOffset).bindMemory(to: VolumeBandGPU.self,
                                                                      capacity: VolumeTableLayout.maxBands)
        let usedBands = min(table.bands.count, VolumeTableLayout.maxBands)
        for (i, band) in table.bands.prefix(usedBands).enumerated() {
            var words = [UInt32](repeating: 0, count: 8)
            var elevations = [Float](repeating: 1e9, count: 32)
            for (j, entry) in band.entries.enumerated() {
                words[j >> 2] |= UInt32(entry) << UInt32((j & 3) * 8)
                elevations[j] = Float(radians(table.entries[entry].elevation))
            }
            func e4(_ i: Int) -> SIMD4<Float> { SIMD4(elevations[4 * i], elevations[4 * i + 1], elevations[4 * i + 2], elevations[4 * i + 3]) }
            bands[i] = VolumeBandGPU(limits: SIMD4(Float(band.from), Float(min(band.to, 1e30)), Float(band.entries.count), 0),
                                     entries0: SIMD4(words[0], words[1], words[2], words[3]),
                                     entries1: SIMD4(words[4], words[5], words[6], words[7]),
                                     elevations: (e4(0), e4(1), e4(2), e4(3), e4(4), e4(5), e4(6), e4(7)))
        }

        // Range cells: the last band starting at or before the cell start, less a metre (the shader walks up).
        let cells = (base + VolumeTableLayout.rangeCellsOffset).bindMemory(to: UInt8.self, capacity: VolumeTableLayout.rangeCells)
        let cellSize = rangeCellSpan(table) / Double(VolumeTableLayout.rangeCells)
        var band = 0
        for i in 0..<VolumeTableLayout.rangeCells {
            let start = Double(i) * cellSize - 1
            while band + 1 < usedBands, table.bands[band + 1].from <= start { band += 1 }
            cells[i] = UInt8(band)
        }
    }

    /// Slant ranges the range cells span: up to the farthest finite band start.
    static func rangeCellSpan(_ table: VolumeSweepTable) -> Double {
        max(1_000, table.bands.map(\.from).filter { $0 < VolumeSweepTable.farRange }.max() ?? 1_000)
    }
}
