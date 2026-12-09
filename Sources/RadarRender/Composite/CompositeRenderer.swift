import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

/// Encodes composite plan views and sections (Shaders/Composite.metal). Same conventions as `VolumeRenderer`:
/// sets the pipeline, vertex buffer 0, fragment buffers 0, 1 and 3, fragment texture 0, and makes every
/// member's planes resident. No allocation on the draw path.
public final class CompositeRenderer: @unchecked Sendable {
    public let context: RenderContext
    let planPipeline: MTLRenderPipelineState
    let planDebugPipeline: MTLRenderPipelineState
    let sectionPipeline: MTLRenderPipelineState
    let sectionDebugPipeline: MTLRenderPipelineState

    public init(context: RenderContext) throws {
        self.context = context
        func pipeline(_ label: String, vertex: String, fragment: String, format: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.label = label
            guard let v = context.library.makeFunction(name: vertex), let f = context.library.makeFunction(name: fragment) else {
                throw RenderError.shader("missing function \(vertex) or \(fragment)")
            }
            d.vertexFunction = v
            d.fragmentFunction = f
            d.colorAttachments[0].pixelFormat = format
            return try context.device.makeRenderPipelineState(descriptor: d)
        }
        let format = context.colorPixelFormat
        planPipeline = try pipeline("Composite plan", vertex: "compositePlanVertex", fragment: "compositePlanFragment", format: format)
        planDebugPipeline = try pipeline("Composite plan debug", vertex: "compositePlanVertex", fragment: "compositePlanDebugFragment",
                                         format: VolumeRenderer.debugPixelFormat)
        sectionPipeline = try pipeline("Composite section", vertex: "compositeSectionVertex", fragment: "compositeSectionFragment",
                                       format: format)
        sectionDebugPipeline = try pipeline("Composite section debug", vertex: "compositeSectionVertex",
                                            fragment: "compositeSectionDebugFragment", format: VolumeRenderer.debugPixelFormat)
        context.palettes.register([CompositeScales.beamHeight, CompositeScales.difference])
    }

    // MARK: Plan views

    /// Draws a plan product of the composite into `rect` with the map camera (as `VolumeRenderer.encodePlan`).
    public func encodePlan(_ product: PlanProduct, composite: CompositeSampler, layer: CompositeLayer, style: VolumeStyle,
                           camera: Camera, centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>,
                           encoder: MTLRenderCommandEncoder) {
        encodePlan(product, composite: composite, layer: layer, style: style, camera: camera, centrePixel: centrePixel, rect: rect,
                   targetSize: targetSize, encoder: encoder, debug: false)
    }

    func encodePlan(_ product: PlanProduct, composite: CompositeSampler, layer: CompositeLayer, style: VolumeStyle,
                    camera: Camera, centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>,
                    encoder: MTLRenderCommandEncoder, debug: Bool) {
        guard rect.width >= 1, rect.height >= 1 else { return }
        var uniforms = Self.planUniforms(product, composite: composite, layer: layer, style: style, camera: camera,
                                         centrePixel: centrePixel, rect: rect, targetSize: targetSize)
        encoder.setRenderPipelineState(debug ? planDebugPipeline : planPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CompositePlanUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CompositePlanUniforms>.stride, index: 0)
        bind(composite, encoder: encoder)
        encoder.setFragmentTexture(context.palettes.texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    static func planUniforms(_ product: PlanProduct, composite: CompositeSampler, layer: CompositeLayer, style: VolumeStyle,
                             camera: Camera, centrePixel: SIMD2<Double>, rect: CGRect, targetSize: SIMD2<Int>) -> CompositePlanUniforms {
        let base = VolumeRenderer.planUniforms(product, sampler: composite.samplers[0], style: style, camera: camera,
                                               centrePixel: centrePixel, rect: rect, targetSize: targetSize)
        var heights = SIMD2<Double>(0, 0)
        var mode = VolumeSamplingMode.beam
        var pointProduct = false
        switch product {
        case .cappi(let altitude, let m, _):
            heights = SIMD2(altitude, 0)
            mode = m
            pointProduct = true
        case .layer(let bottom, let top, _):
            heights = SIMD2(bottom, top)
            pointProduct = true
        case .lowest:
            pointProduct = true
        case .echoTop, .vil:
            break
        }
        let quantity = composite.samplers[0].quantity
        let params = composite.parameters(layer, productCode: product.code, mode: mode,
                                          layerHeights: SIMD4(0, 0, base.layer.z, base.layer.w), options: base.options,
                                          linearZ: pointProduct && CompositeSampler.averagesLinearZ(quantity))
        let frames = composite.frames(centre: camera.centre, layer: layer) { s in
            let antenna = s.table.antennaHeight
            return SIMD4(Float(heights.x - antenna), Float(heights.y - antenna), 0, 0)
        }
        return CompositePlanUniforms(plan: base, params: params, radars: frames)
    }

    // MARK: Sections

    /// Draws a vertical section through the composite (centre line; slabs and beam-centre lines are single-radar
    /// features). Every radar within 2 % of the path length of the line gets a marker.
    public func encodeSection(_ view: SectionView, options: SectionOptions, composite: CompositeSampler, layer: CompositeLayer,
                              style: VolumeStyle, targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder) {
        encodeSection(view, options: options, composite: composite, layer: layer, style: style, targetSize: targetSize,
                      encoder: encoder, debug: false)
    }

    func encodeSection(_ view: SectionView, options: SectionOptions, composite: CompositeSampler, layer: CompositeLayer,
                       style: VolumeStyle, targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder, debug: Bool) {
        guard view.rect.width >= 1, view.rect.height >= 1 else { return }
        let frame = LocalFrame(origin: layer.centre)
        var uniforms = Self.sectionUniforms(view, options: options, composite: composite, layer: layer, style: style,
                                            targetSize: targetSize)
        withUnsafeTemporaryAllocation(of: SectionSegmentGPU.self, capacity: VolumeSection.maxSegments) { segments in
            let count = view.section.gpuSegments(radar: frame, into: segments)
            guard count > 0, let base = segments.baseAddress else { return }
            uniforms.section.target.z = Float(count)
            encoder.setRenderPipelineState(debug ? sectionDebugPipeline : sectionPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CompositeSectionUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CompositeSectionUniforms>.stride, index: 0)
            bind(composite, encoder: encoder)
            encoder.setFragmentBytes(base, length: count * MemoryLayout<SectionSegmentGPU>.stride, index: 3)
            encoder.setFragmentTexture(context.palettes.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    static func sectionUniforms(_ view: SectionView, options: SectionOptions, composite: CompositeSampler, layer: CompositeLayer,
                                style: VolumeStyle, targetSize: SIMD2<Int>) -> CompositeSectionUniforms {
        var o = options
        o.slab = nil
        o.beamCentreLines = false
        let first = composite.samplers[0].volume.volume.site
        var base = VolumeRenderer.sectionUniforms(view, options: o, site: first, style: style, targetSize: targetSize)
        base.radarMarker = .zero
        let quantity = composite.samplers[0].quantity
        let params = composite.parameters(layer, productCode: PlanProduct.cappi(altitude: 0, mode: options.mode, pseudoFill: false).code,
                                          mode: options.mode, linearZ: CompositeSampler.averagesLinearZ(quantity))
        let frames = composite.frames(centre: layer.centre, layer: layer) { s in
            guard options.radarMarker, let m = view.radarMarker(site: s.volume.volume.site) else { return .zero }
            return SIMD4(Float(m.pixel.x), Float(m.pixel.y), Float(m.opacity), Float(9 * options.uiScale))
        }
        return CompositeSectionUniforms(section: base, params: params, radars: frames)
    }

    // MARK: Shared

    private func bind(_ composite: CompositeSampler, encoder: MTLRenderCommandEncoder) {
        encoder.setFragmentBuffer(composite.pointerBuffer, offset: 0, index: 1)
        encoder.useResources(composite.resources, usage: .read, stages: .fragment)
    }

    // MARK: Debug (tests)

    /// Per pixel (value, state (+8 pseudo), source radar index, radars measuring); uncovered (−1, 0, −1, 0).
    func debugPlan(_ product: PlanProduct, composite: CompositeSampler, layer: CompositeLayer, camera: Camera, width: Int,
                   height: Int, volumeRenderer: VolumeRenderer) throws -> [SIMD4<Float>] {
        let style = VolumeStyle(scale: ColorScales.reflectivity, context: context)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        return try volumeRenderer.renderDebug(width: width, height: height) { encoder in
            encodePlan(product, composite: composite, layer: layer, style: style, camera: camera,
                       centrePixel: SIMD2(Double(width) / 2, Double(height) / 2), rect: rect, targetSize: SIMD2(width, height),
                       encoder: encoder, debug: true)
        }
    }

    func debugSection(_ view: SectionView, options: SectionOptions, composite: CompositeSampler, layer: CompositeLayer, width: Int,
                      height: Int, volumeRenderer: VolumeRenderer) throws -> [SIMD4<Float>] {
        let style = VolumeStyle(scale: ColorScales.reflectivity, context: context)
        return try volumeRenderer.renderDebug(width: width, height: height) { encoder in
            encodeSection(view, options: options, composite: composite, layer: layer, style: style, targetSize: SIMD2(width, height),
                          encoder: encoder, debug: true)
        }
    }
}
