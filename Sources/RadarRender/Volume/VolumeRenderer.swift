import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

// MARK: Parameters

/// Colours of the non-data states plus the colour axis of a quantity, resolved once (the palette-row lookup
/// takes a lock): build it when the scale or theme changes, not per frame.
public struct VolumeStyle: Sendable {
    public let scale: ColorScale
    var uniforms: VolumeStyleUniforms

    /// - Parameters:
    ///   - gap: between beams (beam mode); default the background.
    ///   - outside: below the lowest / above the highest beam; default the background darkened.
    ///   - pseudo: hatch over pseudo-CAPPI fill and open echo tops.
    public init(scale: ColorScale, context: RenderContext, theme: Theme = .dark, uiScale: Double = 2,
                gap: RGBA8? = nil, outside: RGBA8? = nil, pseudo: RGBA8 = RGBA8(hex: 0xffffff, alpha: 90)) {
        self.scale = scale
        let row = context.palettes.row(for: scale)
        let background = theme.background
        let outsideColor = outside ?? RGBA8.mix(background, RGBA8(0, 0, 0), 0.35)
        uniforms = VolumeStyleUniforms(
            undetectColor: theme.undetect.floats,
            nodataColor: background.floats,
            hatchColor: theme.nodataHatch.floats,
            gapColor: (gap ?? background).floats,
            outsideColor: outsideColor.floats,
            pseudoColor: pseudo.floats,
            hatch: SIMD4(Float(max(4, (6 * uiScale).rounded())), Float(max(1, uiScale.rounded())),
                         Float(max(6, (8 * uiScale).rounded())), Float(max(1, uiScale.rounded()))),
            scale: ScaleUniforms(scale: scale, paletteRow: row),
            foldedColor: theme.rangeFolded.floats)
    }
}

/// Thick-slab section: samples across the path combined per pixel.
public struct SectionSlab: Sendable, Hashable {
    /// Half-width perpendicular to the path (m), 0…10 km.
    public var halfWidth: Double
    public var `operator`: VolumeOperator
    /// Samples across the slab (1…16), in addition to the centre line (always included).
    public var maxSamples: Int
    /// Fewer samples where the data are coarse across the slab: about one per data cell crossed (ray width at the
    /// pixel's range for paths along radials, range step for paths across them), at most `maxSamples`.
    public var adaptive: Bool
    /// Every pixel evaluates its own slab (at rest); otherwise each 2×2 block shares one (a quarter of the work).
    public var perPixel: Bool

    public init(halfWidth: Double, operator op: VolumeOperator = .max, maxSamples: Int = 16, adaptive: Bool = true,
                perPixel: Bool = false) {
        self.halfWidth = halfWidth
        self.operator = op
        self.maxSamples = maxSamples
        self.adaptive = adaptive
        self.perPixel = perPixel
    }
}

/// A horizontal line at a given altitude (e.g. the 0 °C height), drawn across the section.
public struct SectionReferenceLine: Sendable, Hashable {
    /// Metres above mean sea level.
    public var altitude: Double
    public var color: RGBA8
    public var label: String

    public init(altitude: Double, color: RGBA8 = RGBA8(hex: 0x7fd3ff, alpha: 230), label: String = "") {
        self.altitude = altitude
        self.color = color
        self.label = label
    }
}

public struct SectionOptions: Sendable, Hashable {
    /// `beam` (default) shows every sweep as its real curved band with gaps.
    public var mode: VolumeSamplingMode = .beam
    /// nil = thin section.
    public var slab: SectionSlab?
    public var beamCentreLines = true
    public var grid = true
    public var radarMarker = true
    /// Up to four.
    public var referenceLines: [SectionReferenceLine] = []
    public var gridColor = RGBA8(hex: 0xffffff, alpha: 40)
    public var beamLineColor = RGBA8(hex: 0xffffff, alpha: 110)
    public var radarColor = RGBA8(hex: 0xffd24a)
    /// Framebuffer pixels per point (line widths, grid spacing).
    public var uiScale: Double = 2

    public init(mode: VolumeSamplingMode = .beam, slab: SectionSlab? = nil) {
        self.mode = mode
        self.slab = slab
    }
}

/// Plan-view products in the PPI's camera.
public enum PlanProduct: Hashable, Sendable {
    /// Constant altitude (m above mean sea level). With `pseudoFill`, where the altitude is below the lowest
    /// beam (far) or above the highest (near), the lowest / highest sweep's gate above / below that ground point
    /// is shown, hatched.
    case cappi(altitude: Double, mode: VolumeSamplingMode, pseudoFill: Bool)
    /// Generalised MAX: every gate whose half-power beam intersects [bottom, top] (m MSL) above the ground point,
    /// combined with the operator (one gate per elevation group).
    case layer(bottom: Double, top: Double, operator: VolumeOperator)
    /// Highest beam top (km MSL) with a value ≥ `threshold`; `.uncertainty` shows the distance (km) from that
    /// sweep's beam centre to the next sweep up. Tops with no sweep above (open) are hatched.
    case echoTop(threshold: Double, output: EchoTopOutput)
    /// Vertically integrated liquid (kg/m², Greene & Clark), reflectivity capped at `cap` dBZ.
    case vil(cap: Double)
    /// The lowest sweep over each ground point (the first elevation group whose beam centre reaches it): what a
    /// PPI of the lowest elevation shows; composites of it are the classic lowest-elevation mosaic.
    case lowest

    var code: Int32 {
        switch self {
        case .cappi: 0
        case .layer: 1
        case .echoTop: 2
        case .vil: 3
        case .lowest: 4
        }
    }
}

public enum EchoTopOutput: Int32, Sendable, Hashable {
    case height = 0
    case uncertainty = 1
}

// MARK: Renderer

/// Encodes the views that cut a volume — vertical sections, CAPPI, layer MAX / echo top / VIL, MAX side
/// panels — into a caller's render pass. Create one per `RenderContext`.
///
/// Every `encode…` call sets: the render pipeline, vertex buffer 0, fragment buffers 0–3, fragment textures
/// 0–1, and makes the sampler's textures resident (`useResources`). It does not touch vertex buffer 1, the
/// scissor rect or the viewport. It does not allocate or lock; call from the render thread.
public final class VolumeRenderer: @unchecked Sendable {
    public let context: RenderContext
    let sectionPipeline: MTLRenderPipelineState
    let sectionDebugPipeline: MTLRenderPipelineState
    let cappiPipeline: MTLRenderPipelineState
    let layerPipeline: MTLRenderPipelineState
    let echoTopPipeline: MTLRenderPipelineState
    let vilPipeline: MTLRenderPipelineState
    let lowestPipeline: MTLRenderPipelineState
    let planDebugPipeline: MTLRenderPipelineState
    let panelPipeline: MTLRenderPipelineState
    let projectionPipeline: MTLComputePipelineState

    /// Debug render format: (value, state, entry code, weight) per pixel.
    public static let debugPixelFormat: MTLPixelFormat = .rgba32Float

    public init(context: RenderContext) throws {
        self.context = context
        let device = context.device
        let library = context.library
        func pipeline(_ label: String, vertex: String, fragment: String, format: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = label
            guard let v = library.makeFunction(name: vertex), let f = library.makeFunction(name: fragment) else {
                throw RenderError.shader("missing function \(vertex) or \(fragment)")
            }
            d.vertexFunction = v
            d.fragmentFunction = f
            d.colorAttachments[0].pixelFormat = format
            return try device.makeRenderPipelineState(descriptor: d)
        }
        let format = context.colorPixelFormat
        sectionPipeline = try pipeline("Section", vertex: "sectionVertex", fragment: "sectionFragment", format: format)
        sectionDebugPipeline = try pipeline("Section debug", vertex: "sectionVertex", fragment: "sectionDebugFragment",
                                            format: Self.debugPixelFormat)
        cappiPipeline = try pipeline("CAPPI", vertex: "planVertex", fragment: "cappiFragment", format: format)
        layerPipeline = try pipeline("Layer", vertex: "planVertex", fragment: "layerFragment", format: format)
        echoTopPipeline = try pipeline("Echo top", vertex: "planVertex", fragment: "echoTopFragment", format: format)
        vilPipeline = try pipeline("VIL", vertex: "planVertex", fragment: "vilFragment", format: format)
        lowestPipeline = try pipeline("Lowest sweep", vertex: "planVertex", fragment: "lowestFragment", format: format)
        planDebugPipeline = try pipeline("Plan debug", vertex: "planVertex", fragment: "planDebugFragment",
                                         format: Self.debugPixelFormat)
        panelPipeline = try pipeline("MAX panel", vertex: "panelVertex", fragment: "panelFragment", format: format)
        guard let kernel = library.makeFunction(name: "volumeProjectionKernel") else {
            throw RenderError.shader("missing function volumeProjectionKernel")
        }
        projectionPipeline = try device.makeComputePipelineState(function: kernel)
        context.palettes.register(VolumeColorScales.all)
    }

    // MARK: Section

    /// Draws a vertical section into `view.rect` of a `targetSize` render target.
    public func encodeSection(_ view: SectionView, options: SectionOptions, sampler: VolumeSampler, style: VolumeStyle,
                              targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder) {
        encodeSection(view, options: options, sampler: sampler, style: style, targetSize: targetSize, encoder: encoder,
                      debug: false)
    }

    func encodeSection(_ view: SectionView, options: SectionOptions, sampler: VolumeSampler, style: VolumeStyle,
                       targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder, debug: Bool) {
        guard view.rect.width >= 1, view.rect.height >= 1 else { return }
        let site = sampler.volume.volume.site
        let radar = LocalFrame(origin: GeoPoint(latitude: site.latitude, longitude: site.longitude))
        var uniforms = Self.sectionUniforms(view, options: options, site: site, style: style, targetSize: targetSize)
        withUnsafeTemporaryAllocation(of: SectionSegmentGPU.self, capacity: VolumeSection.maxSegments) { segments in
            let count = view.section.gpuSegments(radar: radar, into: segments)
            guard count > 0, let base = segments.baseAddress else { return }
            uniforms.target.z = Float(count)
            encoder.setRenderPipelineState(debug ? sectionDebugPipeline : sectionPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SectionUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SectionUniforms>.stride, index: 0)
            bindSampler(sampler, encoder: encoder)
            encoder.setFragmentBytes(base, length: count * MemoryLayout<SectionSegmentGPU>.stride, index: 3)
            encoder.setFragmentTexture(context.palettes.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    static func sectionUniforms(_ view: SectionView, options: SectionOptions, site: RadarSite, style: VolumeStyle,
                                targetSize: SIMD2<Int>) -> SectionUniforms {
        let steps = view.gridSteps(uiScale: options.uiScale)
        let ui = Float(options.uiScale)
        var references = SIMD4<Float>(repeating: -1e9)
        var c0 = SIMD4<Float>.zero, c1 = SIMD4<Float>.zero, c2 = SIMD4<Float>.zero, c3 = SIMD4<Float>.zero
        for (i, line) in options.referenceLines.prefix(4).enumerated() {
            references[i] = Float(line.altitude)
            switch i {
            case 0: c0 = line.color.floats
            case 1: c1 = line.color.floats
            case 2: c2 = line.color.floats
            default: c3 = line.color.floats
            }
        }
        var marker = SIMD4<Float>.zero
        if options.radarMarker, let m = view.radarMarker(site: site) {
            marker = SIMD4(Float(m.pixel.x), Float(m.pixel.y), Float(m.opacity), Float(9 * options.uiScale))
        }
        let slab = options.slab
        return SectionUniforms(
            rect: SIMD4(Float(view.rect.minX), Float(view.rect.minY), Float(view.rect.maxX), Float(view.rect.maxY)),
            target: SIMD4(Float(targetSize.x), Float(targetSize.y), 0, Float(options.mode.rawValue)),
            axes: SIMD4(Float(view.distanceRange.lowerBound), Float(view.metresPerPixelAlong),
                        Float(view.altitudeRange.upperBound), Float(view.metresPerPixelVertical)),
            slab: SIMD4(Float(max(0, min(10_000, slab?.halfWidth ?? 0))), Float(max(1, min(16, slab?.maxSamples ?? 1))),
                        Float(slab?.operator.rawValue ?? 0), Float((slab?.adaptive == true ? 1 : 0) + (slab?.perPixel == true ? 2 : 0))),
            grid: SIMD4(Float(steps.distance), Float(steps.altitude), 0.5 * ui, 0.6 * ui),
            gridColor: options.grid ? options.gridColor.floats : .zero,
            beamLineColor: options.beamCentreLines ? options.beamLineColor.floats : .zero,
            referenceAltitudes: references,
            referenceColor0: c0, referenceColor1: c1, referenceColor2: c2, referenceColor3: c3,
            radarMarker: marker,
            radarColor: options.radarColor.floats,
            style: style.uniforms)
    }

    // MARK: Plan views

    /// Draws a plan product into `rect` with the PPI's camera (`camera`, `centrePixel` as in `Viewport`).
    /// Pixels beyond the radar's reach are not drawn (the background / basemap shows).
    public func encodePlan(_ product: PlanProduct, sampler: VolumeSampler, style: VolumeStyle, camera: Camera,
                           centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>,
                           encoder: MTLRenderCommandEncoder) {
        encodePlan(product, sampler: sampler, style: style, camera: camera, centrePixel: centrePixel, rect: rect,
                   targetSize: targetSize, encoder: encoder, debug: false)
    }

    func encodePlan(_ product: PlanProduct, sampler: VolumeSampler, style: VolumeStyle, camera: Camera,
                    centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder,
                    debug: Bool) {
        guard rect.width >= 1, rect.height >= 1 else { return }
        var uniforms = Self.planUniforms(product, sampler: sampler, style: style, camera: camera, centrePixel: centrePixel,
                                         rect: rect, targetSize: targetSize)
        let pipeline: MTLRenderPipelineState
        if debug {
            pipeline = planDebugPipeline
        } else {
            switch product {
            case .cappi: pipeline = cappiPipeline
            case .layer: pipeline = layerPipeline
            case .echoTop: pipeline = echoTopPipeline
            case .vil: pipeline = vilPipeline
            case .lowest: pipeline = lowestPipeline
            }
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PlanUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PlanUniforms>.stride, index: 0)
        bindSampler(sampler, encoder: encoder)
        encoder.setFragmentTexture(context.palettes.texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    static func planUniforms(_ product: PlanProduct, sampler: VolumeSampler, style: VolumeStyle, camera: Camera,
                             centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>) -> PlanUniforms {
        let site = sampler.volume.volume.site
        let radarPoint = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        // As the PPI: camera ENU → radar ENU in double, the camera centre in the radar frame with z − 1 exact.
        let rotation = LocalFrame(origin: camera.centre).rotation(to: LocalFrame(origin: radarPoint))
        let cameraInRadar = rotation.columns.2
        let chord = Sphere.unitVector(camera.centre) - Sphere.unitVector(radarPoint)
        let zMinusOne = -simd_length_squared(chord) / 2
        let antenna = sampler.table.antennaHeight
        var layer = SIMD4<Float>.zero
        var options = SIMD4<Int32>.zero
        var mode = VolumeSamplingMode.beam
        switch product {
        case .cappi(let altitude, let m, let pseudoFill):
            layer.x = Float(altitude - antenna)
            mode = m
            options.y = pseudoFill ? 1 : 0
        case .layer(let bottom, let top, let op):
            layer.x = Float(bottom - antenna)
            layer.y = Float(top - antenna)
            options.x = op.rawValue
        case .echoTop(let threshold, let output):
            layer.z = Float(threshold)
            options.z = output.rawValue
        case .vil(let cap):
            layer.w = Float(cap)
        case .lowest:
            break
        }
        return PlanUniforms(
            rect: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY)),
            target: SIMD4(Float(targetSize.x), Float(targetSize.y), Float(product.code), Float(mode.rawValue)),
            cameraInRadar: SIMD4(Float(cameraInRadar.x), Float(cameraInRadar.y), Float(cameraInRadar.z), Float(zMinusOne)),
            rotation0: SIMD4(SIMD3<Float>(rotation.columns.0), 0),
            rotation1: SIMD4(SIMD3<Float>(rotation.columns.1), 0),
            rotation2: SIMD4(SIMD3<Float>(rotation.columns.2), 0),
            projection: SIMD4(Float(centrePixel.x), Float(centrePixel.y), Float(camera.metresPerPixel), Float(1 / Sphere.radius)),
            layer: layer,
            options: options,
            style: style.uniforms)
    }

    // MARK: MAX side panels

    /// Computes the side-panel tables when the sampler, box or options changed since the last call (nothing
    /// otherwise). Encodes a compute pass into `commandBuffer`: call it before the frame's render pass.
    /// Returns true when it encoded work.
    @discardableResult
    public func prepareMaxPanels(_ cache: MaxPanelCache, sampler: VolumeSampler, box: MaxProjectionBox,
                                 options: MaxPanelOptions = MaxPanelOptions(), commandBuffer: MTLCommandBuffer) -> Bool {
        let resolved = options.resolved(for: box)
        if cache.sampler === sampler, cache.box == box, cache.options == resolved { return false }
        guard let eastWest = cache.texture(.eastWest, width: resolved.cellsAlong, height: resolved.cellsHeight, device: context.device),
              let northSouth = cache.texture(.northSouth, width: resolved.cellsAlong, height: resolved.cellsHeight, device: context.device),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        encoder.label = "MAX side panels"
        encoder.setComputePipelineState(projectionPipeline)
        encoder.setBuffer(sampler.tableBuffer, offset: 0, index: 1)
        encoder.setBuffer(sampler.argumentBuffer, offset: 0, index: 2)
        encoder.useResources(sampler.resources, usage: .read)
        for axis in MaxPanelAxis.allCases {
            let texture = axis == .eastWest ? eastWest : northSouth
            var uniforms = Self.projectionUniforms(axis, sampler: sampler, box: box, options: resolved)
            encoder.setBytes(&uniforms, length: MemoryLayout<ProjectionUniforms>.stride, index: 0)
            encoder.setTexture(texture, index: 0)
            // One column of up to 256 height cells per threadgroup (they share the ground points along v).
            let group = min(256, resolved.cellsHeight, projectionPipeline.maxTotalThreadsPerThreadgroup)
            encoder.dispatchThreads(MTLSize(width: resolved.cellsAlong, height: resolved.cellsHeight, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 1, height: group, depth: 1))
        }
        encoder.endEncoding()
        cache.sampler = sampler
        cache.box = box
        cache.options = resolved
        return true
    }

    static func projectionUniforms(_ axis: MaxPanelAxis, sampler: VolumeSampler, box: MaxProjectionBox,
                                   options: MaxPanelOptions) -> ProjectionUniforms {
        let site = sampler.volume.volume.site
        let radar = LocalFrame(origin: GeoPoint(latitude: site.latitude, longitude: site.longitude))
        let frame = LocalFrame(origin: box.centre)
        let beta = radians(box.rotation)
        let north = frame.north * cos(beta) + frame.east * sin(beta)
        let east = frame.east * cos(beta) - frame.north * sin(beta)
        let (u, v, halfU, halfV) = axis == .eastWest
            ? (east, north, box.halfWidth, box.halfHeight)
            : (north, east, box.halfHeight, box.halfWidth)
        let antenna = sampler.table.antennaHeight
        return ProjectionUniforms(
            centre: SIMD4(SIMD3<Float>(radar.local(Sphere.unitVector(box.centre))), Float(options.mode.rawValue)),
            axisU: SIMD4(SIMD3<Float>(radar.local(u)), Float(halfU)),
            axisV: SIMD4(SIMD3<Float>(radar.local(v)), Float(halfV)),
            cells: SIMD4(Float(options.cellsAlong), Float(options.cellsHeight), Float(options.steps ?? 1),
                         Float(options.operator.rawValue)),
            heights: SIMD4(Float(box.altitudeRange.lowerBound - antenna), Float(box.altitudeRange.upperBound - antenna), 0, 0))
    }

    /// Draws a side panel prepared by `prepareMaxPanels`. `transposed`: height runs along x (left = bottom) and
    /// the panel axis along y (up = +u), as for a panel to the right of the plan view.
    public func encodeMaxPanel(_ axis: MaxPanelAxis, cache: MaxPanelCache, style: VolumeStyle, rect: CGRect,
                               transposed: Bool = false, grid: Bool = true, uiScale: Double = 2,
                               gridColor: RGBA8 = RGBA8(hex: 0xffffff, alpha: 40), targetSize: SIMD2<Int>,
                               encoder: MTLRenderCommandEncoder) {
        guard rect.width >= 1, rect.height >= 1, let box = cache.box,
              let texture = axis == .eastWest ? cache.eastWest : cache.northSouth else { return }
        let steps = box.gridSteps(axis, rect: rect, transposed: transposed, uiScale: uiScale)
        let halfU = axis == .eastWest ? box.halfWidth : box.halfHeight
        let span = box.altitudeRange.upperBound - box.altitudeRange.lowerBound
        var uniforms = PanelUniforms(
            rect: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY)),
            target: SIMD4(Float(targetSize.x), Float(targetSize.y), transposed ? 1 : 0, cache.sampler?.dimStrength ?? 0),
            window: SIMD4(0, 1, 0, 1),
            grid: SIMD4(Float(steps.along / (2 * halfU)), Float(steps.altitude / span), Float(0.5 * uiScale), 0),
            gridColor: grid ? gridColor.floats : .zero,
            style: style.uniforms)
        encoder.setRenderPipelineState(panelPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PanelUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PanelUniforms>.stride, index: 0)
        encoder.setFragmentTexture(context.palettes.texture, index: 0)
        encoder.setFragmentTexture(texture, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: Shared

    private func bindSampler(_ sampler: VolumeSampler, encoder: MTLRenderCommandEncoder) {
        encoder.setFragmentBuffer(sampler.tableBuffer, offset: 0, index: 1)
        encoder.setFragmentBuffer(sampler.argumentBuffer, offset: 0, index: 2)
        encoder.useResources(sampler.resources, usage: .read, stages: .fragment)
    }
}
