import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

/// What the scene is doing, for content whose full quality costs more than a frame.
public enum SceneMotion: Hashable, Sendable {
    /// Nothing moving: draw everything at full quality.
    case idle
    /// The user is dragging or scrolling (camera, section, window/level): heavy volume products are drawn at
    /// half resolution and thick slabs with fewer samples, so interaction keeps the frame rate.
    case interacting
    /// The time loop is playing: full resolution, but MAX side panels are computed coarsely.
    case animating
}

/// Draws vertical sections, CAPPI, MAX (with side panels), echo top and VIL with `VolumeRenderer`.
/// One per `Renderer`; per-viewport state (panel tables, reduced-resolution targets) is keyed by viewport index.
final class VolumeContentEncoder: ViewportContentEncoder {
    let volumeRenderer: VolumeRenderer
    let compositeRenderer: CompositeRenderer
    private let quadPipeline: MTLRenderPipelineState

    private struct StyleKey: Hashable {
        let lutKey: String
        let name: String
        let lower: Double
        let upper: Double
        let theme: Theme
        let uiScale: Double
    }

    private var styles: [StyleKey: VolumeStyle] = [:]
    private var panelCaches: [Int: MaxPanelCache] = [:]
    /// Reduced-resolution renders made in `prepare` for this frame: texture and destination rect.
    private var proxies: [Int: (texture: MTLTexture, rect: CGRect)] = [:]
    private var proxyTargets: [Int: MTLTexture] = [:]

    /// A volume view at rest, drawn once at full quality and then reused (only a blit) until anything it shows
    /// changes. Thick-slab sections are drawn with 2×2 blocks first, then refined to one slab per pixel in bands
    /// of about `refinePixels` per frame.
    private struct RestImage {
        var texture: MTLTexture
        var key = 0
        var refinedRows = 0
    }
    private var restImages: [Int: RestImage] = [:]
    /// Per-pixel slab refinement per frame (≈ 2–2.5 ns per pixel with 16 samples across: about 3 ms).
    static let refinePixels = 1_200_000
    /// A composite plan image at rest is drawn in bands of about this many pixel × radar evaluations per frame
    /// (≈ 0.04 ns each on an M2 Max: about 3 ms), the half-resolution image shown until it is complete, so the
    /// settling frame of a many-radar composite on a large window stays within the frame budget.
    static let compositeSettlePixelRadars = 75_000_000

    init(context: RenderContext) throws {
        volumeRenderer = try VolumeRenderer(context: context)
        compositeRenderer = try CompositeRenderer(context: context)
        quadPipeline = try context.makeBlendedPipeline("Texture quad", vertex: "textureQuadVertex",
                                                       fragment: "textureQuadFragment")
    }

    var panelBytes: Int {
        panelCaches.values.reduce(0) { $0 + $1.byteCount } + restImages.values.reduce(0) { $0 + $1.texture.allocatedSize }
    }

    /// Frees the at-rest images of viewports that are gone or no longer volume views.
    func dropRestImages(keeping scene: Scene) {
        guard !restImages.isEmpty else { return }
        for index in restImages.keys {
            let kind = index < scene.viewports.count ? scene.viewports[index].content.kind : .ppi
            let composite = index < scene.viewports.count && scene.viewports[index].composite != nil
            if (!kind.isVolumeView && !composite) || kind == .volume3D { restImages[index] = nil }
        }
    }

    // MARK: Inputs

    /// What a volume view draws from: one radar's sampler, or a composite of several.
    enum Source {
        case single(VolumeSampler)
        case composite(CompositeSampler, CompositeLayer)

        func hash(into h: inout Hasher) {
            switch self {
            case .single(let s):
                h.combine(ObjectIdentifier(s))
            case .composite(let c, let layer):
                h.combine(ObjectIdentifier(c))
                h.combine(layer.method)
                h.combine(layer.diagnostic)
                h.combine(layer.weighting)
                h.combine(layer.centre.latitude)
                h.combine(layer.centre.longitude)
                for m in layer.members {
                    h.combine(m.weight)
                    h.combine(m.index)
                }
            }
        }

        var single: VolumeSampler? {
            if case .single(let s) = self { return s }
            return nil
        }
    }

    private func source(_ viewport: Viewport, context: RenderContext) -> Source? {
        if let layer = viewport.composite {
            guard let c = context.compositeSamplers.sampler(layer, selection: viewport.content.sweepSelection, context: context) else {
                return nil
            }
            return .composite(c, layer)
        }
        guard let layer = viewport.volumeLayers.first,
              let s = context.volumeSamplers.sampler(layer.volume, quantity: layer.quantity, selection: viewport.content.sweepSelection,
                                                     dim: layer.dim)
        else { return nil }
        return .single(s)
    }

    private func scale(_ viewport: Viewport) -> ColorScale? {
        viewport.composite?.scale ?? viewport.volumeLayers.first?.scale
    }

    private func styleKey(_ viewport: Viewport, theme: Theme, uiScale: Double) -> StyleKey? {
        guard let scale = scale(viewport) else { return nil }
        return StyleKey(lutKey: scale.lutKey, name: scale.name, lower: scale.range.lowerBound, upper: scale.range.upperBound,
                        theme: theme, uiScale: uiScale)
    }

    private func style(_ viewport: Viewport, theme: Theme, uiScale: Double, context: RenderContext) -> VolumeStyle? {
        guard let scale = scale(viewport), let key = styleKey(viewport, theme: theme, uiScale: uiScale) else { return nil }
        if let style = styles[key] { return style }
        if styles.count > 48 { styles.removeAll() }   // window/level drags make one per frame
        let style = VolumeStyle(scale: scale, context: context, theme: theme, uiScale: uiScale)
        styles[key] = style
        return style
    }

    private func planProduct(_ content: ViewportContent, composite: Bool = false) -> PlanProduct? {
        switch content {
        case .ppi: composite ? .lowest : nil
        case .cappi(let p): .cappi(altitude: p.height, mode: p.mode, pseudoFill: p.pseudo)
        case .max(let p): .layer(bottom: p.bottom, top: p.top, operator: p.operator)
        case .echoTop(let p): .echoTop(threshold: p.threshold, output: p.output)
        case .vil(let p): .vil(cap: p.cap)
        default: nil
        }
    }

    /// Products drawn at half resolution while interacting (full-window cost ≳ 8 ms at 7680 × 3240); every
    /// composite (each pixel samples several radars).
    private func isHeavy(_ content: ViewportContent, composite: Bool) -> Bool {
        if composite { return true }
        return switch content {
        case .max, .echoTop, .vil: true
        case .verticalSection(let p): p.slabHalfWidth > 0
        default: false
        }
    }

    private func sectionOptions(_ p: VerticalSectionParameters, uiScale: Double, motion: SceneMotion, theme: Theme) -> SectionOptions {
        var options = SectionOptions(mode: p.mode, slab: p.slab)
        if var slab = options.slab {
            // At rest every pixel resolves its own slab (no 2×2 stair steps); while moving, blocks and 4 samples.
            if motion == .idle {
                slab.perPixel = true
            } else {
                slab.maxSamples = 4
            }
            options.slab = slab
        }
        options.beamCentreLines = p.beamCentreLines
        options.uiScale = uiScale
        options.gridColor = theme.axisLines
        return options
    }

    // MARK: ViewportContentEncoder

    func prepare(_ viewport: Viewport, index: Int, commandBuffer: MTLCommandBuffer, renderer: Renderer) {
        proxies[index] = nil
        let context = renderer.context
        let composite = viewport.composite != nil
        guard viewport.content.kind.isVolumeView || composite, viewport.content.kind != .volume3D,
              let source = source(viewport, context: context),
              let style = style(viewport, theme: renderer.frameTheme, uiScale: renderer.uiScale, context: context) else { return }

        // MAX side panels: computed when volume, box or options change; coarse while anything moves.
        if case .max(let p) = viewport.content, let layout = viewport.maxLayout, let sampler = source.single {
            let cache = panelCaches[index] ?? MaxPanelCache()
            panelCaches[index] = cache
            let coarse = renderer.motion != .idle
            var options = MaxPanelOptions.idle(layout: layout, mode: p.panelMode, operator: p.operator)
            if coarse {
                let along = Int(max(layout.plan.width, layout.plan.height)), height = Int(layout.eastWest.height)
                options.cellsAlong = max(64, min(1024, along / 2))
                options.cellsHeight = max(32, min(256, height / 2))
                options.steps = 96
            }
            volumeRenderer.prepareMaxPanels(cache, sampler: sampler, box: viewport.maxProjectionBox(altitudeRange: p.bottom...p.top),
                                            options: options, commandBuffer: commandBuffer)
        }

        // At rest: the full-quality image (drawn once). Moving: the same image while this view does not change
        // (another view is being dragged), else drawn afresh below.
        var settling = false
        if prepareAtRest(viewport, index: index, source: source, style: style, commandBuffer: commandBuffer, renderer: renderer,
                         settling: &settling) {
            return
        }

        // Half resolution while interacting, and while a composite's image at rest is still being drawn in bands.
        guard renderer.motion == .interacting || settling, isHeavy(viewport.content, composite: composite) else { return }
        let destination: CGRect
        if case .verticalSection = viewport.content {
            guard let view = viewport.sectionView(uiScale: renderer.uiScale) else { return }
            destination = view.rect
        } else {
            destination = viewport.mapRect
        }
        let factor = 2.0
        let width = max(1, Int((destination.width / factor).rounded(.up))), height = max(1, Int((destination.height / factor).rounded(.up)))
        guard let target = proxyTarget(index, width: width, height: height, context: context) else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "Volume view (reduced)"
        let size = SIMD2(width, height)
        let local = CGRect(x: 0, y: 0, width: width, height: height)
        let scaleX = Double(destination.width) / Double(width)
        switch viewport.content {
        case .verticalSection(let p):
            guard let view = viewport.sectionView(uiScale: renderer.uiScale) else { break }
            let reduced = SectionView(section: view.section, rect: local, distanceRange: view.distanceRange,
                                      altitudeRange: view.altitudeRange)
            drawSection(source, view: reduced, options: sectionOptions(p, uiScale: renderer.uiScale / factor, motion: renderer.motion,
                                                                       theme: renderer.frameTheme),
                        style: style, targetSize: size, encoder: encoder)
        default:
            guard let product = planProduct(viewport.content, composite: composite) else { break }
            var camera = viewport.camera
            camera.metresPerPixel *= scaleX
            let centre = (viewport.centrePixel - SIMD2(Double(destination.minX), Double(destination.minY))) / scaleX
            drawPlan(source, product: product, style: style, camera: camera, centrePixel: centre, rect: local, targetSize: size,
                     encoder: encoder)
        }
        encoder.endEncoding()
        proxies[index] = (target, destination)
    }

    /// At rest, draws (or refines) the cached full-quality image of a volume view when what it shows changed; while
    /// anything moves, only reuses a finished one that still matches. Returns whether it is this frame's proxy.
    private func prepareAtRest(_ viewport: Viewport, index: Int, source: Source, style: VolumeStyle,
                               commandBuffer: MTLCommandBuffer, renderer: Renderer, settling: inout Bool) -> Bool {
        var h = Hasher()
        source.hash(into: &h)
        h.combine(styleKey(viewport, theme: renderer.frameTheme, uiScale: renderer.uiScale))
        let destination: CGRect
        var section: (view: SectionView, options: SectionOptions)?
        var plan: (product: PlanProduct, camera: Camera, centre: SIMD2<Double>)?
        switch viewport.content {
        case .verticalSection(let p):
            guard let view = viewport.sectionView(uiScale: renderer.uiScale) else { return false }
            destination = view.rect
            let local = SectionView(section: view.section, rect: CGRect(x: 0, y: 0, width: view.rect.width.rounded(), height: view.rect.height.rounded()),
                                    distanceRange: view.distanceRange, altitudeRange: view.altitudeRange)
            section = (local, sectionOptions(p, uiScale: renderer.uiScale, motion: .idle, theme: renderer.frameTheme))
            h.combine(local)
            h.combine(section!.options)
        default:
            guard let product = planProduct(viewport.content, composite: viewport.composite != nil) else { return false }
            destination = viewport.mapRect
            let centre = viewport.centrePixel - SIMD2(Double(destination.minX), Double(destination.minY))
            plan = (product, viewport.camera, centre)
            h.combine(product)
            h.combine(viewport.camera)
            h.combine(centre)
        }
        let width = max(1, Int(destination.width.rounded())), height = max(1, Int(destination.height.rounded()))
        h.combine(width)
        h.combine(height)
        let key = h.finalize()
        let shown = CGRect(x: destination.minX, y: destination.minY, width: CGFloat(width), height: CGFloat(height))
        if renderer.motion != .idle {
            guard let image = restImages[index], image.key == key, image.refinedRows >= height,
                  image.texture.width == width, image.texture.height == height else { return false }
            proxies[index] = (image.texture, shown)
            return true
        }

        var image: RestImage
        if let c = restImages[index], c.texture.width == width, c.texture.height == height {
            image = c
        } else {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: renderer.context.colorPixelFormat, width: width,
                                                             height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let t = renderer.context.device.makeTexture(descriptor: d) else { return false }
            t.label = "Volume view at rest \(index)"
            image = RestImage(texture: t)
        }
        let fresh = image.key != key
        let refining = section?.options.slab != nil
        // Composite plans: rows per frame within the settle budget (every row at once for few radars or small views).
        var bandRows = height
        if plan != nil, case .composite(_, let layer) = source {
            bandRows = max(16, Self.compositeSettlePixelRadars / max(1, width * max(1, layer.members.count)))
        }
        let banded = bandRows < height
        if fresh || ((refining || banded) && image.refinedRows < height) {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = image.texture
            pass.colorAttachments[0].loadAction = fresh ? .clear : .load
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
            encoder.label = fresh ? "Volume view at rest" : "Section slab at rest (refining)"
            let size = SIMD2(width, height)
            if let (view, options) = section {
                var o = options
                if fresh {
                    o.slab?.perPixel = false
                    image.refinedRows = refining ? 0 : height
                } else {
                    let rows = min(height - image.refinedRows, max(8, Self.refinePixels / width))
                    encoder.setScissorRect(MTLScissorRect(x: 0, y: image.refinedRows, width: width, height: rows))
                    image.refinedRows += rows
                }
                drawSection(source, view: view, options: o, style: style, targetSize: size, encoder: encoder)
            } else if let (product, camera, centre) = plan {
                if fresh { image.refinedRows = 0 }
                let rows = min(height - image.refinedRows, bandRows)
                if banded {
                    encoder.setScissorRect(MTLScissorRect(x: 0, y: image.refinedRows, width: width, height: rows))
                }
                drawPlan(source, product: product, style: style, camera: camera, centrePixel: centre,
                         rect: CGRect(x: 0, y: 0, width: width, height: height), targetSize: size, encoder: encoder)
                image.refinedRows += rows
            }
            encoder.endEncoding()
            image.key = key
            if image.refinedRows < height { renderer.requestFollowUpFrame() }
        }
        restImages[index] = image
        if banded, image.refinedRows < height {
            settling = true
            return false
        }
        proxies[index] = (image.texture, shown)
        return true
    }

    private func proxyTarget(_ index: Int, width: Int, height: Int, context: RenderContext) -> MTLTexture? {
        if let t = proxyTargets[index], t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: context.colorPixelFormat, width: width, height: height,
                                                         mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let t = context.device.makeTexture(descriptor: d)
        t?.label = "Volume view (reduced) \(index)"
        proxyTargets[index] = t
        return t
    }

    /// Draws a plan product from one radar or a composite.
    private func drawPlan(_ source: Source, product: PlanProduct, style: VolumeStyle, camera: Camera, centrePixel: SIMD2<Double>,
                          rect: CGRect, targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder) {
        switch source {
        case .single(let sampler):
            volumeRenderer.encodePlan(product, sampler: sampler, style: style, camera: camera, centrePixel: centrePixel, rect: rect,
                                      targetSize: targetSize, encoder: encoder)
        case .composite(let composite, let layer):
            compositeRenderer.encodePlan(product, composite: composite, layer: layer, style: style, camera: camera,
                                         centrePixel: centrePixel, rect: rect, targetSize: targetSize, encoder: encoder)
        }
    }

    private func drawSection(_ source: Source, view: SectionView, options: SectionOptions, style: VolumeStyle,
                             targetSize: SIMD2<Int>, encoder: MTLRenderCommandEncoder) {
        switch source {
        case .single(let sampler):
            volumeRenderer.encodeSection(view, options: options, sampler: sampler, style: style, targetSize: targetSize, encoder: encoder)
        case .composite(let composite, let layer):
            compositeRenderer.encodeSection(view, options: options, composite: composite, layer: layer, style: style,
                                            targetSize: targetSize, encoder: encoder)
        }
    }

    func encodeContent(_ viewport: Viewport, index: Int, pass: ViewportPass) -> Bool {
        let renderer = pass.renderer
        let context = renderer.context
        guard let source = source(viewport, context: context),
              let style = style(viewport, theme: pass.theme, uiScale: pass.uiScale, context: context) else { return false }
        let encoder = pass.encoder

        // Background under the data (sections: the whole viewport; plan views show the map's background).
        if case .verticalSection = viewport.content {
            renderer.encodePlaceholderBackground(viewport, pass: pass)
        }
        if let proxy = proxies[index] {
            var rect = SIMD4(Float(proxy.rect.minX), Float(proxy.rect.minY), Float(proxy.rect.maxX), Float(proxy.rect.maxY))
            encoder.setRenderPipelineState(quadPipeline)
            encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.setFragmentTexture(proxy.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else {
            switch viewport.content {
            case .verticalSection(let p):
                guard let view = viewport.sectionView(uiScale: pass.uiScale) else { return false }
                drawSection(source, view: view, options: sectionOptions(p, uiScale: pass.uiScale, motion: renderer.motion, theme: pass.theme),
                            style: style, targetSize: pass.targetSize, encoder: encoder)
            default:
                guard let product = planProduct(viewport.content, composite: viewport.composite != nil) else { return false }
                let rect = viewport.mapRect.intersection(pass.clip)
                guard !rect.isNull else { return true }
                drawPlan(source, product: product, style: style, camera: viewport.camera, centrePixel: viewport.centrePixel, rect: rect,
                         targetSize: pass.targetSize, encoder: encoder)
            }
        }
        if source.single != nil, let layout = viewport.maxLayout, let cache = panelCaches[index] {
            encodeMaxPanels(viewport, layout: layout, cache: cache, style: style, pass: pass)
        }
        return true
    }

    /// The side panels with their altitude labels and a frame.
    private func encodeMaxPanels(_ viewport: Viewport, layout: MAXLayout, cache: MaxPanelCache, style: VolumeStyle,
                                 pass: ViewportPass) {
        let renderer = pass.renderer
        var rects = InstanceWriter<RectInstance>(arena: pass.arena, capacity: 3)
        for r in [layout.eastWest, layout.northSouth, layout.corner] {
            rects.append(RectInstance(rect: SIMD4(Float(r.minX), Float(r.minY), Float(r.maxX), Float(r.maxY)),
                                      color: pass.theme.placeholderBackground.floats))
        }
        renderer.drawRects(rects, encoder: pass.encoder, arena: pass.arena)
        volumeRenderer.encodeMaxPanel(.eastWest, cache: cache, style: style, rect: layout.eastWest, transposed: false,
                                      uiScale: pass.uiScale, gridColor: pass.theme.axisLines, targetSize: pass.targetSize,
                                      encoder: pass.encoder)
        volumeRenderer.encodeMaxPanel(.northSouth, cache: cache, style: style, rect: layout.northSouth, transposed: true,
                                      uiScale: pass.uiScale, gridColor: pass.theme.axisLines, targetSize: pass.targetSize,
                                      encoder: pass.encoder)
        guard let box = cache.box else { return }
        var labels: [VolumeAxisLabel] = []
        labels += box.panelAnnotations(.eastWest, rect: layout.eastWest, transposed: false, uiScale: pass.uiScale)
        labels += box.panelAnnotations(.northSouth, rect: layout.northSouth, transposed: true, uiScale: pass.uiScale)
        renderer.drawAxisLabels(labels, pass: pass)
        // Which panel is which: the projection's name in its top-right corner (below the title strip).
        let inset = 5 * pass.uiScale
        let ew = layout.eastWest, ns = layout.northSouth
        let top = Double(ns.minY) + titleStripPoints * pass.uiScale + inset
        renderer.drawAxisLabels([
            VolumeAxisLabel(text: "W–E", position: SIMD2(Double(ew.maxX) - inset, Double(ew.minY) + inset), anchor: .topRight),
            VolumeAxisLabel(text: "S–N", position: SIMD2(Double(ns.maxX) - inset, top), anchor: .topRight),
        ], pass: pass)
    }
}

extension Renderer {
    /// Draws labels positioned by anchor (volume views give their labels as data). A label that would overlap one
    /// already drawn is left out (narrow panels).
    func drawAxisLabels(_ labels: [VolumeAxisLabel], pass: ViewportPass, color: RGBA8? = nil) {
        guard !labels.isEmpty else { return }
        var glyphs = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: labels.reduce(0) { $0 + $1.text.count + 2 })
        var placed: [CGRect] = []
        for label in labels {
            let run = textCache.run(label.text, atlas: labelAtlas)
            let w = Double(run.width), a = Double(run.ascent), d = Double(run.descent)
            var x = label.position.x, baseline = label.position.y
            switch label.anchor {
            case .centre: x -= w / 2; baseline += (a - d) / 2
            case .left: baseline += (a - d) / 2
            case .right: x -= w; baseline += (a - d) / 2
            case .top: x -= w / 2; baseline += a
            case .bottom: x -= w / 2; baseline -= d
            case .topLeft: baseline += a
            case .topRight: x -= w; baseline += a
            case .bottomLeft: baseline -= d
            case .bottomRight: x -= w; baseline -= d
            }
            let box = CGRect(x: x, y: baseline - a, width: w, height: a + d).insetBy(dx: -2 * pass.uiScale, dy: 0)
            guard !placed.contains(where: { $0.intersects(box) }) else { continue }
            placed.append(box)
            appendRun(run, origin: SIMD2(Float(x).rounded(), Float(baseline).rounded()), color: color ?? pass.theme.ringLabel,
                      halo: pass.theme.textHalo, to: &glyphs)
        }
        drawGlyphs(glyphs, atlas: labelAtlas, encoder: pass.encoder, arena: pass.arena)
    }
}
