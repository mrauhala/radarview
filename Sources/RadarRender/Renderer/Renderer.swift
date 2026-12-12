import CoreGraphics
import Foundation
import Metal
import RadarModel

/// Encodes a `Scene` into one render target: every viewport, its content and overlays, in one pass, so
/// linked viewports always change in the same frame.
///
/// Use from one thread. The frame path does not allocate (beyond Metal's own command objects), takes no
/// locks across GPU calls and never waits: if all frame slots are still in flight, `encode` returns false
/// and the caller tries again on the next display refresh.
public final class Renderer {
    public let context: RenderContext
    public let statistics = RenderStatistics()
    public private(set) var uiScale: Double

    var labelAtlas: GlyphAtlas
    var titleAtlas: GlyphAtlas
    var basemap: BasemapResources?
    /// High-detail coastline and lake tiles, and the level each plan viewport draws.
    var basemapDetail: BasemapDetailCache?
    var detailChoices: [Int: BasemapDetailChoice] = [:]
    /// Screen-space polylines (localizer traces, section axes), built from the shared library.
    let screenLinePipeline: MTLRenderPipelineState
    /// Drawers of the non-PPI content kinds (sections, CAPPI, MAX, 3D). Kinds without one show a placeholder.
    var contentEncoders: [ViewportContentKind: any ViewportContentEncoder] = [:]
    /// Sections, CAPPI, MAX, echo top and VIL.
    let volumeContent: VolumeContentEncoder
    /// The 3D view.
    let volume3DContent: Volume3DContentEncoder
    let chartContent: ChartContentEncoder
    /// The frame being encoded: what moves, its theme and cursor (read by the content encoders).
    private(set) var motion: SceneMotion = .idle
    private(set) var frameTheme: Theme = .dark
    private(set) var frameCursor: SceneCursor?
    /// Set while encoding when a view needs another frame without any change of the scene (the 3D view's
    /// jittered accumulation): the owner should draw again.
    public private(set) var wantsFollowUpFrame = false
    /// Annotation labels the last frame left out although their point was on the map (`annotationLabels`), per
    /// viewport index: an exported image's caller is told which.
    public internal(set) var labelsLeftOut: [AnnotationLabelLeftOut] = []

    static let slotCount = 3
    let arenas: [FrameArena]
    private(set) var framesEncoded: UInt64 = 0

    // Caches, rebuilt only when their inputs change.
    var ringCache: [RangeRingGeometry.Key: RangeRingGeometry] = [:]
    var textCache = TextRunCache()
    var titleCache = TextRunCache()
    var colorBarCache: [ColorBarLayout.Key: ColorBarLayout] = [:]
    var placeScratch: [SIMD4<Float>] = []
    /// The characters the label atlas holds besides `GlyphAtlas.baseCharacters` (the place names').
    private var labelAtlasExtra: Set<Character> = []
    /// The credit line's box (pixels) in the viewport it is drawn in, this frame: place names keep clear of it.
    var creditReserve: (index: Int, box: SIMD4<Float>)?

    public init(context: RenderContext, uiScale: Double = 2) throws {
        self.context = context
        self.uiScale = uiScale
        // Shared with the other renderers on the device (made once; see GlyphFonts).
        labelAtlas = try GlyphAtlas.shared(device: context.device, style: .label, scale: uiScale)
        titleAtlas = try GlyphAtlas.shared(device: context.device, style: .title, scale: uiScale)
        arenas = try (0..<Self.slotCount).map {
            try FrameArena(device: context.device, capacity: 12 << 20, label: "Frame arena \($0)")
        }
        screenLinePipeline = try context.makeBlendedPipeline("Screen lines", vertex: "screenLineVertex",
                                                             fragment: "geoLineFragment")
        placeScratch.reserveCapacity(512)
        volumeContent = try VolumeContentEncoder(context: context)
        for kind in [ViewportContentKind.verticalSection, .cappi, .max, .echoTop, .vil] {
            contentEncoders[kind] = volumeContent
        }
        volume3DContent = try Volume3DContentEncoder(context: context)
        contentEncoders[.volume3D] = volume3DContent
        chartContent = try ChartContentEncoder(context: context)
        contentEncoders[.hodograph] = chartContent
    }

    /// GPU memory of the MAX side-panel tables and the 3D view's bricks and images.
    public var volumeViewBytes: Int { volumeContent.panelBytes + volume3DContent.byteCount + chartContent.byteCount }

    /// The 3D view's resources: brick count and bytes, image bytes, the last brick build (GPU ms, when known).
    public var volume3DStatistics: Volume3DStatistics { volume3DContent.statistics }

    func requestFollowUpFrame() { wantsFollowUpFrame = true }

    /// Registers the drawer of a content kind (replacing any previous one).
    func register(_ encoder: any ViewportContentEncoder, for kind: ViewportContentKind) {
        contentEncoders[kind] = encoder
    }

    /// Replaces the basemap. Builds GPU buffers and indexes the place names (call when loading, not per frame).
    public func setBasemap(polylines: [BasemapPolylines], labels: [BasemapLabel]) throws {
        let index = BasemapPlaceIndex(labels: labels)
        try fitLabelAtlas(to: index.characters)
        basemap = try BasemapResources(device: context.device, polylines: polylines, placeIndex: index, atlas: labelAtlas)
    }

    /// Replaces the basemap's place names, keeping its lines: the fine tier, added after the first frame. Prepare
    /// the labels off the main thread (`PreparedBasemapLabels`); this takes about a millisecond.
    public func setBasemapLabels(_ prepared: PreparedBasemapLabels) throws {
        guard let old = basemap else {
            try setBasemap(polylines: [], labels: prepared.labels)
            return
        }
        try fitLabelAtlas(to: prepared.index.characters)
        basemap = BasemapResources(geometryOf: old, placeIndex: prepared.index, atlas: labelAtlas)
    }

    /// A label atlas with `characters` besides the base set: rebuilt (text caches cleared) when they are not all in.
    private func fitLabelAtlas(to characters: Set<Character>) throws {
        guard !characters.isSubset(of: GlyphAtlas.baseCharacters.union(labelAtlasExtra)) else { return }
        labelAtlas = try GlyphAtlas.shared(device: context.device, style: .label, scale: uiScale, extraCharacters: characters)
        labelAtlasExtra = characters
        clearTextCaches()
    }

    /// Changes the pixel density of text and UI elements (backing scale factor changed).
    public func setUIScale(_ scale: Double) throws {
        guard scale != uiScale, scale > 0 else { return }
        uiScale = scale
        labelAtlas = try GlyphAtlas.shared(device: context.device, style: .label, scale: scale, extraCharacters: labelAtlasExtra)
        titleAtlas = try GlyphAtlas.shared(device: context.device, style: .title, scale: scale)
        clearTextCaches()
        if let old = basemap {
            basemap = BasemapResources(geometryOf: old, placeIndex: old.placeIndex, atlas: labelAtlas)
        }
    }

    private func clearTextCaches() {
        ringCache.removeAll()
        colorBarCache.removeAll()
        textCache.removeAll()
        titleCache.removeAll()
    }

    /// True when a frame slot is free (a call to `encode` would succeed).
    public var canEncodeFrame: Bool {
        framesEncoded - statistics.framesCompleted < UInt64(Self.slotCount)
    }

    /// Encodes `scene` into `target` (cleared to the theme background). Returns false, encoding nothing,
    /// when every frame slot is still in flight.
    @discardableResult
    public func encode(_ scene: Scene, commandBuffer: MTLCommandBuffer, target: MTLTexture) -> Bool {
        guard canEncodeFrame else { return false }
        let arena = arenas[Int(framesEncoded % UInt64(Self.slotCount))]
        arena.reset()
        framesEncoded += 1

        motion = scene.motion
        frameTheme = scene.theme
        frameCursor = scene.cursor
        wantsFollowUpFrame = false
        labelsLeftOut = []
        basemapDetail?.beginFrame()
        let stats = statistics
        commandBuffer.addCompletedHandler { buffer in
            let ms = max(0, buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            stats.frameCompleted(gpuMilliseconds: ms)
        }

        // Work that must precede the render pass (compute resampling of volume views).
        for (index, viewport) in scene.viewports.enumerated() {
            drawer(for: viewport)?.prepare(viewport, index: index, commandBuffer: commandBuffer, renderer: self)
        }
        volume3DContent.dropStates(keeping: scene)
        volumeContent.dropRestImages(keeping: scene)
        chartContent.dropImages(keeping: scene)

        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        attachment.texture = target
        attachment.loadAction = .clear
        attachment.storeAction = .store
        let bg = scene.theme.background.floats
        attachment.clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return true }
        encoder.label = "Scene"
        var frame = FrameUniforms(screen: SIMD4(Float(target.width), Float(target.height), Float(uiScale), 0))
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        let bounds = CGRect(x: 0, y: 0, width: target.width, height: target.height)
        let showsFocus = scene.viewports.count > 1
        let credit = creditLayout(scene)
        creditReserve = credit.map { ($0.index, $0.box) }
        for (index, viewport) in scene.viewports.enumerated() {
            let clipped = viewport.rect.integral.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { continue }
            encoder.setScissorRect(MTLScissorRect(x: Int(clipped.minX), y: Int(clipped.minY),
                                                  width: Int(clipped.width), height: Int(clipped.height)))
            let pass = ViewportPass(renderer: self, encoder: encoder, arena: arena, clip: clipped, theme: scene.theme,
                                    uiScale: uiScale, targetSize: SIMD2(target.width, target.height))
            encodeViewport(viewport, index: index, scene: scene, pass: pass, showsFocus: showsFocus)
        }
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
        if !scene.dividers.isEmpty {
            var rects = InstanceWriter<RectInstance>(arena: arena, capacity: scene.dividers.count)
            let color = scene.theme.divider.floats
            for d in scene.dividers {
                rects.append(RectInstance(rect: SIMD4(Float(d.minX), Float(d.minY), Float(d.maxX), Float(d.maxY)), color: color))
            }
            drawRects(rects, encoder: encoder, arena: arena)
        }
        if let credit {
            // On a band like the title strip's, each line's own width (a dark halo round light text over light data
            // looked blotchy), the text without a halo.
            let r = scene.viewports[credit.index].mapRect
            let s = Float(uiScale)
            var glyphs = InstanceWriter<GlyphInstance>(arena: arena, capacity: credit.lines.reduce(0) { $0 + $1.count } + 2 * credit.lines.count)
            var band = InstanceWriter<RectInstance>(arena: arena, capacity: credit.lines.count)
            for line in Self.creditLines(credit.lines, box: credit.box, bottom: Float(r.maxY), scale: s,
                                         measure: { self.textCache.run($0, atlas: self.labelAtlas) }) {
                band.append(RectInstance(rect: line.band, color: scene.theme.titleBand.floats))
                appendRun(line.run, origin: line.origin, color: scene.theme.titleDetailText, halo: RGBA8(0, 0, 0, 0), to: &glyphs)
            }
            drawRects(band, encoder: encoder, arena: arena)
            drawGlyphs(glyphs, atlas: labelAtlas, encoder: encoder, arena: arena)
        }
        encoder.endEncoding()
        return true
    }

    /// The viewport the credit goes in: `scene.creditViewport` when it is a map view with a basemap, else the first
    /// map view with a basemap, else the first 3D view (whose image draws the basemap's lines too: an image of the 3D
    /// view alone carries the credit).
    static func creditViewport(_ scene: Scene) -> Int? {
        func isMap(_ v: Viewport) -> Bool { v.content.isPlanView && v.overlays.basemap }
        if let preferred = scene.creditViewport, let v = scene.viewports[safe: preferred], isMap(v) { return preferred }
        return scene.viewports.firstIndex(where: isMap) ?? scene.viewports.firstIndex { $0.content.kind == .volume3D }
    }

    /// The map credit's lines in `creditViewport` (its index), and the box they cover (pixels), or nil without a
    /// credit.
    private func creditLayout(_ scene: Scene) -> (index: Int, lines: [String], box: SIMD4<Float>)? {
        guard let credit = scene.credit, !credit.isEmpty, let index = Self.creditViewport(scene) else { return nil }
        let map = scene.viewports[index]
        let s = Float(uiScale)
        var r = map.mapRect
        // 3D: right of the orientation gizmo in the lower-left corner (it reaches 78 points in).
        if map.content.kind == .volume3D { r = CGRect(x: r.minX + CGFloat(74 * s), y: r.minY, width: max(1, r.width - CGFloat(74 * s)), height: r.height) }
        // Too long for the map's width (a narrow viewport of a many-panel layout): wrapped at the " · " between
        // credits, bottom line last.
        let measure = { (text: String) in self.textCache.run(text, atlas: self.labelAtlas).width }
        let lineHeight = { (line: String) in
            let run = self.textCache.run(line, atlas: self.labelAtlas)
            return run.ascent + run.descent + 2 * s
        }
        var lines = Self.wrapCredit(credit, width: Float(r.width) - 12 * s, measure: measure)
        // A colour bar reaching down to the credit's lines: wrapped short of it instead of drawn over it.
        if let bar = colorBarPanel(map, clip: map.rect),
           bar.w > Float(r.maxY) - 5 * s - lines.map(lineHeight).reduce(0, +),
           measure(lines.max { measure($0) < measure($1) } ?? "") > bar.x - Float(r.minX) - 12 * s {
            lines = Self.wrapCredit(credit, width: bar.x - Float(r.minX) - 12 * s, measure: measure)
        }
        // Likewise the lightning legend at the lower right, and the station legend (above it, or there without
        // lightning) where it reaches down to the credit's lines.
        if let legend = lightningLegendBox(map, clip: map.rect, uiScale: uiScale),
           measure(lines.max { measure($0) < measure($1) } ?? "") > legend.x - Float(r.minX) - 12 * s {
            lines = Self.wrapCredit(credit, width: legend.x - Float(r.minX) - 12 * s, measure: measure)
        }
        if let legend = stationLegendBox(map, clip: map.rect, uiScale: uiScale),
           legend.w > Float(r.maxY) - 5 * s - lines.map(lineHeight).reduce(0, +),
           measure(lines.max { measure($0) < measure($1) } ?? "") > legend.x - Float(r.minX) - 12 * s {
            lines = Self.wrapCredit(credit, width: legend.x - Float(r.minX) - 12 * s, measure: measure)
        }
        let top = Float(r.maxY) - 5 * s - lines.map(lineHeight).reduce(0, +)
        let width = lines.map(measure).max() ?? 0
        // The box the credit's bands cover (`creditLines`): 6 points either side of the widest line.
        return (index, lines, SIMD4(Float(r.minX), top - s, Float(r.minX) + 6 * s + width + 6 * s, Float(r.maxY)))
    }

    /// Where the credit's lines are drawn, bottom line last: each line's text origin and its band (pixels, x0 y0 x1
    /// y1), as wide as the line, the bands stacked without gaps from the top of `box` to `bottom` (the map's foot).
    static func creditLines(_ lines: [String], box: SIMD4<Float>, bottom: Float, scale s: Float, measure: (String) -> TextRun)
        -> [(run: TextRun, origin: SIMD2<Float>, band: SIMD4<Float>)] {
        var result: [(run: TextRun, origin: SIMD2<Float>, band: SIMD4<Float>)] = []
        var y = bottom - 5 * s
        var below = bottom
        for (n, line) in lines.enumerated().reversed() {
            let run = measure(line)
            let origin = SIMD2(box.x + 6 * s, y - run.descent)
            let top = n == 0 ? box.y : y - run.ascent - run.descent - s
            result.append((run, origin, SIMD4(box.x, top.rounded(), (origin.x + run.width + 6 * s).rounded(), below.rounded())))
            below = top
            y -= run.ascent + run.descent + 2 * s
        }
        return result.reversed()
    }

    /// `credit` in lines no wider than `width` (measured by `measure`), broken at " · " between credits; a credit
    /// wider than a line of its own (an ERA5 licence sentence in a narrow view) is broken between its words. Only a
    /// single word wider than `width` runs past it.
    static func wrapCredit(_ credit: String, width: Float, measure: (String) -> Float) -> [String] {
        guard measure(credit) > width else { return [credit] }
        var lines: [String] = []
        var line = ""
        let parts = credit.components(separatedBy: " · ")
        for (n, part) in parts.enumerated() {
            let separator = n < parts.count - 1 ? " ·" : ""
            let candidate = line.isEmpty ? part : line + " · " + part
            if measure(candidate + separator) <= width {
                line = candidate
                continue
            }
            if !line.isEmpty { lines.append(line + " ·") }
            line = ""
            guard measure(part + separator) > width else {
                line = part
                continue
            }
            // The part alone is too wide: its words, as many to a line as fit (the last one with the separator).
            let words = part.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            for (k, word) in words.enumerated() {
                let next = line.isEmpty ? word : line + " " + word
                if line.isEmpty || measure(next + (k == words.count - 1 ? separator : "")) <= width {
                    line = next
                } else {
                    lines.append(line)
                    line = word
                }
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    private func setScissor(_ r: CGRect, encoder: MTLRenderCommandEncoder) {
        encoder.setScissorRect(MTLScissorRect(x: Int(r.minX), y: Int(r.minY), width: Int(r.width), height: Int(r.height)))
    }

    /// The drawer of a viewport's content: composites (except 3D, which builds its brick from them) go to the
    /// volume views; PPIs of one radar have none (drawn directly).
    func drawer(for viewport: Viewport) -> (any ViewportContentEncoder)? {
        let kind = viewport.content.kind
        if viewport.composite != nil, kind != .volume3D, kind != .hodograph { return volumeContent }
        return kind == .ppi ? nil : contentEncoders[kind]
    }

    private func encodeViewport(_ viewport: Viewport, index: Int, scene: Scene, pass: ViewportPass, showsFocus: Bool) {
        let kind = viewport.content.kind
        var drewContent = true
        if kind == .ppi, viewport.composite == nil {
            for layer in viewport.layers {
                encodePPI(layer, viewport: viewport, clip: pass.clip, theme: pass.theme, encoder: pass.encoder, arena: pass.arena)
            }
        } else if let drawer = drawer(for: viewport) {
            drewContent = drawer.encodeContent(viewport, index: index, pass: pass)
        } else {
            // A hail map or a rotation track is its product grid (drawn below with the plan view's grids); while there
            // is none, the viewport's message or hint says why.
            drewContent = kind == .hail || kind == .rotationTrack
        }
        if !drewContent, !kind.isPlanView { encodePlaceholderBackground(viewport, pass: pass) }
        if kind.isPlanView {
            for grid in viewport.productGrids {
                encodeProductGrid(grid, viewport: viewport, clip: pass.clip, theme: pass.theme, encoder: pass.encoder, arena: pass.arena)
            }
        }
        // Annotation labels and readout panels, laid out once: place names, the labels and the loupe agree on them.
        var labelLayout: [AnnotationLabelPlacement] = []
        if kind.isPlanView {
            // A MAX view's map overlays stay in its plan, clear of the side panels.
            let map = viewport.mapRect.integral.intersection(pass.clip)
            let clipsMap = map != pass.clip && !map.isNull
            if clipsMap { setScissor(map, encoder: pass.encoder) }
            let credit = creditReserve?.index == index ? creditReserve?.box : nil
            let labels = annotationLabels(viewport, clip: clipsMap ? map : pass.clip, avoiding: credit)
            labelLayout = labels.placements
            labelsLeftOut += labels.leftOut.map { var l = $0; l.viewport = index; return l }
            // Station plots after the annotation labels (they keep clear of them), before the place names (which
            // give way to them).
            let stationLayout = stationPlotLayout(viewport, clip: clipsMap ? map : pass.clip, avoiding: credit, labels: labelLayout)
            encodeGeoLines(viewport, index: index, theme: pass.theme, encoder: pass.encoder, arena: pass.arena)
            encodeGroundTracks(viewport, pass: pass)
            encodeAnnotations(viewport, pass: pass)
            encodeLightning(viewport, pass: pass)
            encodeStationPlots(viewport, layout: stationLayout, pass: pass)
            encodeMarkersAndLabels(viewport, clip: clipsMap ? map : pass.clip, theme: pass.theme, encoder: pass.encoder,
                                   arena: pass.arena, avoiding: credit, labels: labelLayout, stations: stationLayout.map(\.box))
            encodeAnnotationLabels(viewport, layout: labelLayout, pass: pass)
            encodeLightningLegend(viewport, pass: pass)
            encodeStationLegend(viewport, pass: pass)
            if clipsMap { setScissor(pass.clip, encoder: pass.encoder) }
        } else if kind == .verticalSection {
            encodeSectionFrame(viewport, pass: pass, drawsGrid: !drewContent)
        }
        if !drewContent { encodePlaceholderLabel(viewport, index: index, pass: pass) }
        // The loupe keeps clear of the readout panels and of an exported image's credit where a corner allows.
        let credit = creditReserve?.index == index ? creditReserve.map { [$0.box] } ?? [] : []
        encodeOverlayText(viewport, index: index, scene: scene, pass: pass,
                          loupeObstacles: labelLayout.filter(\.isPanel).map(\.box) + credit)
        encodeChrome(viewport, clip: pass.clip, theme: pass.theme, encoder: pass.encoder, arena: pass.arena)
        if showsFocus, viewport.isFocused { encodeFocusRing(pass: pass) }
    }
}
