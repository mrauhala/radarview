import Foundation
import Metal
import simd

/// A 2D product on a square ground grid around a radar (POH, echo top, MESH, …: `ColumnProducts.Result` and its
/// `GroundGrid`), with an optional per-point reliability 0…1 on the same grid.
///
/// The plane is the radar's azimuthal-equidistant plane, the one `LatLon.planeCoordinates(of:)` and `GroundGrid`
/// use: x east, y north, metres of great-circle distance from the site. Point `p` is column `p % nx`, row `p / nx`,
/// at (`originX` + column · spacing, `originY` + row · spacing); a pixel shows the point nearest to it.
/// NaN values draw nothing (the map beneath shows); a NaN reliability counts as reliable (no statement). Colours are
/// blended over the map by their alpha: a scale's translucent `below` or `above` colour veils the map (a rotation
/// track's "sampled, weaker than the scale").
public final class ProductGrid: @unchecked Sendable {
    public let site: GeoPoint
    public let spacing: Double
    public let nx: Int
    public let ny: Int
    public let originX: Double
    public let originY: Double
    public let values: [Float]
    public let reliability: [Float]?

    private let lock = NSLock()
    private var textures: (values: MTLTexture, reliability: MTLTexture?)?

    /// nil when the arrays do not match the grid.
    public init?(site: GeoPoint, spacing: Double, nx: Int, ny: Int, originX: Double, originY: Double, values: [Float],
                 reliability: [Float]? = nil) {
        guard nx > 0, ny > 0, spacing > 0, values.count == nx * ny, reliability.map({ $0.count == nx * ny }) ?? true else { return nil }
        self.site = site
        self.spacing = spacing
        self.nx = nx
        self.ny = ny
        self.originX = originX
        self.originY = originY
        self.values = values
        self.reliability = reliability
    }

    /// The grid point nearest to `point` (the shader's lookup, in double precision), nil outside the grid.
    public func index(at point: GeoPoint) -> Int? {
        let (distance, bearing) = Sphere.distanceAndBearing(from: site, to: point)
        let b = bearing * .pi / 180
        let column = Int(((distance * sin(b) - originX) / spacing).rounded())
        let row = Int(((distance * cos(b) - originY) / spacing).rounded())
        guard column >= 0, column < nx, row >= 0, row < ny else { return nil }
        return row * nx + column
    }

    /// The values and reliability as R32Float textures (column = x, row = y), made once.
    func textures(device: MTLDevice) -> (values: MTLTexture, reliability: MTLTexture?)? {
        lock.withLock {
            if let textures { return textures }
            func texture(_ data: [Float]) -> MTLTexture? {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: nx, height: ny, mipmapped: false)
                d.usage = .shaderRead
                d.storageMode = .shared
                guard let t = device.makeTexture(descriptor: d) else { return nil }
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    t.replace(region: MTLRegionMake2D(0, 0, nx, ny), mipmapLevel: 0, withBytes: base, bytesPerRow: nx * 4)
                }
                return t
            }
            guard let v = texture(values) else { return nil }
            let made = (values: v, reliability: reliability.flatMap(texture))
            textures = made
            return made
        }
    }
}

/// How a product map shows its points of low reliability.
public enum LowReliabilityStyle: Hashable, Sendable {
    /// Towards the background by `strength` (0…1), as low-confidence velocity gates are.
    case dim(strength: Double)
    /// Diagonal stripes of the background over a lighter dimming: readable on a grey print.
    case hatch
}

/// A product grid drawn over a plan view (above the radar data, under the map lines and labels), coloured by
/// `scale`. Points whose reliability is below `reliableAbove` are dimmed or hatched; the colour bar says so
/// (`legendNote`).
public struct ProductGridLayer: Sendable {
    public var grid: ProductGrid
    public var scale: ColorScale
    public var reliableAbove: Double
    public var lowReliability: LowReliabilityStyle
    /// Drawn under the colour bar instead of the reliability note ("grey: sampled, < 3").
    public var note: String?

    public init(grid: ProductGrid, scale: ColorScale, reliableAbove: Double = 0.5, lowReliability: LowReliabilityStyle = .dim(strength: 0.7),
                note: String? = nil) {
        self.grid = grid
        self.scale = scale
        self.reliableAbove = reliableAbove
        self.lowReliability = lowReliability
        self.note = note
    }

    /// Drawn under the colour bar: `note`, else when the grid has a reliability "reliability < 0.5 dimmed".
    public var legendNote: String? {
        if let note { return note }
        guard grid.reliability != nil else { return nil }
        let style = switch lowReliability {
        case .dim: "dimmed"
        case .hatch: "hatched"
        }
        return String(format: "reliability < %g %@", reliableAbove, style)
    }

    /// Whether point `p` is drawn as unreliable (the shader's test).
    public func isLowReliability(_ p: Int) -> Bool {
        guard let r = grid.reliability?[p], r.isFinite else { return false }
        return Double(r) < reliableAbove
    }
}
