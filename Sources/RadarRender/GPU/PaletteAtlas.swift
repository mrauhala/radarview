import Foundation
import Metal
import Synchronization

/// All colour-scale LUTs in one RGBA8 texture, one row per distinct LUT (`ColorScale.lutKey`).
/// Rows are written once when a LUT is first seen; changing a scale's range never touches the texture.
public final class PaletteAtlas: @unchecked Sendable {
    public static let width = ColorScale.maxLUTCount
    public static let rowCount = 64

    let texture: MTLTexture
    private let rows = Mutex<[String: Int]>([:])

    init(device: MTLDevice) throws {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: Self.width,
                                                         height: Self.rowCount, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d) else { throw RenderError.resource("palette atlas") }
        texture.label = "Palettes"
        self.texture = texture
    }

    public func register(_ scales: [ColorScale]) {
        for scale in scales { _ = row(for: scale) }
    }

    /// Row of `scale`'s LUT, uploading it on first use. Falls back to row 0 when the atlas is full.
    public func row(for scale: ColorScale) -> Int {
        rows.withLock { rows in
            if let row = rows[scale.lutKey] { return row }
            guard rows.count < Self.rowCount else { return 0 }
            let row = rows.count
            rows[scale.lutKey] = row
            var bytes = [UInt8](repeating: 0, count: Self.width * 4)
            for (i, c) in scale.lut.prefix(Self.width).enumerated() {
                bytes[4 * i] = c.r; bytes[4 * i + 1] = c.g; bytes[4 * i + 2] = c.b; bytes[4 * i + 3] = c.a
            }
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.replace(region: MTLRegionMake2D(0, row, Self.width, 1), mipmapLevel: 0,
                                withBytes: base, bytesPerRow: Self.width * 4)
            }
            return row
        }
    }
}
