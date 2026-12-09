import Foundation
import Metal
import RadarModel

/// One moment plane on the GPU: the CPU `PlaneBuffer` itself, wrapped without a copy as a shared
/// `MTLBuffer` (`UInt16` codes, row-major, `rays × bins`, row stride = `bins`). The probe and the shaders read
/// the same memory, so a resident volume costs its decoded size once, not twice.
public struct GPUPlane: @unchecked Sendable {
    /// Codes, `rays × bins`, ray-major. Bind it to a `device const ushort*` and index `ray * bins + bin`.
    public let buffer: MTLBuffer
    public let rays: Int
    public let bins: Int
    public let encoding: MomentEncoding
    /// Physical range of the valid codes, for quantities without a default colour range.
    public let valueRange: ClosedRange<Double>?

    init(buffer: MTLBuffer, rays: Int, bins: Int, encoding: MomentEncoding, valueRange: ClosedRange<Double>?, label: String) {
        self.buffer = buffer
        self.rays = rays
        self.bins = bins
        self.encoding = encoding
        self.valueRange = valueRange
        buffer.label = label
    }

    /// Bytes of the codes.
    public var byteCount: Int { rays * bins * 2 }
}

/// GPU resources of one sweep: azimuth lookup, ray table and every moment plane.
public final class GPUSweep: @unchecked Sendable {
    public let index: Int
    public let lut: AzimuthLUT
    let azimuthTexture: MTLTexture
    let rayTexture: MTLTexture
    public let planes: [Quantity: GPUPlane]

    init(index: Int, lut: AzimuthLUT, azimuthTexture: MTLTexture, rayTexture: MTLTexture, planes: [Quantity: GPUPlane]) {
        self.index = index
        self.lut = lut
        self.azimuthTexture = azimuthTexture
        self.rayTexture = rayTexture
        self.planes = planes
    }
}

/// A radar volume with all of its planes visible to the GPU. Immutable; build with `upload`.
/// Keeps the CPU volume, whose planes the GPU reads in place.
public final class GPUVolume: @unchecked Sendable {
    public let volume: RadarVolume
    public let sweeps: [GPUSweep]
    /// Bytes of plane memory (shared by the CPU probe and the GPU; lazily created textures not included).
    public let byteCount: Int

    init(volume: RadarVolume, sweeps: [GPUSweep], byteCount: Int) {
        self.volume = volume
        self.sweeps = sweeps
        self.byteCount = byteCount
    }

    /// Makes every plane of `volume` (or only `quantities`) GPU-visible. The planes are wrapped without a
    /// copy (`makeBuffer(bytesNoCopy:)` over the page-aligned `PlaneBuffer`); each buffer keeps its plane
    /// alive until Metal releases it, so a frame in flight never reads freed memory. Only the small azimuth
    /// tables are uploaded. Call off the main thread (it scans planes of unknown quantities for their range).
    public static func upload(_ volume: RadarVolume, context: RenderContext,
                              quantities: Set<Quantity>? = nil) throws -> GPUVolume {
        let device = context.device
        var sweeps: [GPUSweep] = []
        var bytes = 0
        for (index, sweep) in volume.sweeps.enumerated() {
            let lut = AzimuthLUT(azimuthStart: sweep.azimuthStart, azimuthStop: sweep.azimuthStop)
            let azimuthTexture = try makeTexture1D(device: device, values: lut.cells, label: "Azimuth LUT \(index)")
            let rayTexture = try makeTexture1D(device: device,
                                               values: lut.rays.isEmpty ? [SIMD4<Float>(0, -1, -1, 0)] : lut.rays,
                                               label: "Rays \(index)")
            var planes: [Quantity: GPUPlane] = [:]
            for (quantity, moment) in sweep.moments where quantities?.contains(quantity) ?? true {
                let plane = moment.plane
                guard plane.bins <= 16384, plane.rays <= 16384 else { continue }
                guard let buffer = device.makeBuffer(bytesNoCopy: plane.baseAddress, length: plane.allocatedByteCount,
                                                     options: .storageModeShared,
                                                     deallocator: { _, _ in withExtendedLifetime(plane) {} }) else {
                    throw RenderError.resource("plane buffer \(quantity) sweep \(index)")
                }
                buffer.label = "\(quantity) sweep \(index)"
                bytes += plane.count * 2
                let range = QuantityFamily(quantity) == .other ? physicalRange(moment) : nil
                planes[quantity] = GPUPlane(buffer: buffer, rays: plane.rays, bins: plane.bins, encoding: moment.encoding,
                                            valueRange: range, label: "\(quantity) sweep \(index)")
            }
            sweeps.append(GPUSweep(index: index, lut: lut, azimuthTexture: azimuthTexture,
                                   rayTexture: rayTexture, planes: planes))
        }
        return GPUVolume(volume: volume, sweeps: sweeps, byteCount: bytes)
    }

    /// `base` with the moments of `volume` (the same sweeps, e.g. with derived moments added): planes whose
    /// memory `base` already wraps and the azimuth tables are shared; only new or replaced planes are wrapped
    /// (no copy). Cheap; safe off the main thread.
    public static func augmenting(_ base: GPUVolume, with volume: RadarVolume, context: RenderContext) throws -> GPUVolume {
        guard volume.sweeps.count == base.sweeps.count else {
            throw RenderError.resource("augmented volume has \(volume.sweeps.count) sweeps, the base \(base.sweeps.count)")
        }
        let device = context.device
        var sweeps: [GPUSweep] = []
        var bytes = 0
        for (index, sweep) in volume.sweeps.enumerated() {
            let old = base.sweeps[index]
            let oldMoments = base.volume.sweeps[index].moments
            var planes: [Quantity: GPUPlane] = [:]
            for (quantity, moment) in sweep.moments {
                let plane = moment.plane
                if let existing = old.planes[quantity], oldMoments[quantity]?.plane.baseAddress == plane.baseAddress {
                    planes[quantity] = existing
                    bytes += existing.byteCount
                    continue
                }
                guard plane.bins <= 16384, plane.rays <= 16384, plane.rays == sweep.rayCount else { continue }
                guard let buffer = device.makeBuffer(bytesNoCopy: plane.baseAddress, length: plane.allocatedByteCount,
                                                     options: .storageModeShared,
                                                     deallocator: { _, _ in withExtendedLifetime(plane) {} }) else {
                    throw RenderError.resource("plane buffer \(quantity) sweep \(index)")
                }
                bytes += plane.count * 2
                let range = QuantityFamily(quantity) == .other ? physicalRange(moment) : nil
                planes[quantity] = GPUPlane(buffer: buffer, rays: plane.rays, bins: plane.bins, encoding: moment.encoding,
                                            valueRange: range, label: "\(quantity) sweep \(index)")
            }
            sweeps.append(GPUSweep(index: index, lut: old.lut, azimuthTexture: old.azimuthTexture,
                                   rayTexture: old.rayTexture, planes: planes))
        }
        return GPUVolume(volume: volume, sweeps: sweeps, byteCount: bytes)
    }

    static func makeTexture1D(device: MTLDevice, values: [SIMD4<Float>], label: String) throws -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type1D
        d.pixelFormat = .rgba32Float
        d.width = max(1, values.count)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d) else { throw RenderError.resource(label) }
        texture.label = label
        values.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(region: MTLRegionMake1D(0, values.count), mipmapLevel: 0, withBytes: base,
                                bytesPerRow: values.count * 16)
            }
        }
        return texture
    }

    /// Range of physical values over the valid codes of a moment.
    static func physicalRange(_ moment: Moment) -> ClosedRange<Double>? {
        var lo = UInt16.max, hi = UInt16.min
        for code in moment.plane.samples where code != MomentEncoding.undetectCode && code != MomentEncoding.nodataCode {
            lo = min(lo, code)
            hi = max(hi, code)
        }
        guard lo <= hi, let a = moment.encoding.value(lo), let b = moment.encoding.value(hi) else { return nil }
        return min(a, b)...max(a, b)
    }
}
