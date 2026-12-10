import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

/// Memory and timing of the 3D view.
public struct Volume3DStatistics: Sendable, Hashable {
    public var bricks: Int
    public var brickBytes: Int
    public var imageBytes: Int
    /// GPU milliseconds of the most recent brick build (resampling, macro cells, shadow).
    public var lastBuildMilliseconds: Double?
    /// Build times of every cached brick (ms).
    public var buildMilliseconds: [Double]
    /// Brick dimensions in use.
    public var dimensions: SIMD3<Int>?
}

/// World-space polylines written straight into the frame arena: xyz = east, north, altitude (true metres);
/// w = 1 where a segment starts.
struct WorldLineWriter {
    let pointer: UnsafeMutablePointer<SIMD4<Float>>?
    let offset: Int
    let capacity: Int
    private(set) var count = 0

    init(arena: FrameArena, capacity: Int) {
        let slot = arena.allocate(SIMD4<Float>.self, count: capacity)
        pointer = slot?.pointer
        offset = slot?.offset ?? 0
        self.capacity = slot == nil ? 0 : capacity
    }

    mutating func strip(_ n: Int, _ point: (Int) -> SIMD3<Double>) {
        guard let pointer, n >= 2, count + n <= capacity else { return }
        for k in 0..<n {
            let p = point(k)
            pointer[count] = SIMD4(Float(p.x), Float(p.y), Float(p.z), k < n - 1 ? 1 : 0)
            count += 1
        }
    }

    mutating func segment(_ a: SIMD3<Double>, _ b: SIMD3<Double>, pieces: Int = 1) {
        strip(pieces + 1) { a + (b - a) * (Double($0) / Double(pieces)) }
    }
}

/// Triangles (world points) in the frame arena.
struct WorldFillWriter {
    let pointer: UnsafeMutablePointer<SIMD4<Float>>?
    let offset: Int
    let capacity: Int
    private(set) var count = 0

    init(arena: FrameArena, capacity: Int) {
        let slot = arena.allocate(SIMD4<Float>.self, count: capacity)
        pointer = slot?.pointer
        offset = slot?.offset ?? 0
        self.capacity = slot == nil ? 0 : capacity
    }

    mutating func quad(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, _ d: SIMD3<Double>) {
        guard let pointer, count + 6 <= capacity else { return }
        for p in [a, b, c, a, c, d] {
            pointer[count] = SIMD4(Float(p.x), Float(p.y), Float(p.z), 1)
            count += 1
        }
    }
}

/// Draws `.volume3D` viewports: brick resampling and ray marching before the frame's pass (into an image per
/// viewport, half resolution while anything moves, jittered accumulation when still and then nothing until
/// something changes), and in the pass the ground, the basemap, the image and the scene's lines.
final class Volume3DContentEncoder: ViewportContentEncoder {
    let renderer3D: Volume3DRenderer
    let cache = BrickCache()
    private var states: [Int: ViewState] = [:]
    /// Why a viewport's 3D image was not made this frame (the placeholder says it).
    private var failures: [Int: String] = [:]

    func placeholderReason(index: Int) -> String? { failures[index] }
    private var frameNumber = 0
    private var opacityTables: [Int: [Float]] = [:]
    private var levelTables: [Int: [IsoLevel]] = [:]

    final class ViewState {
        var key = 0
        var frames = 0
        var full: (colour: MTLTexture, depth: MTLTexture)?
        var reduced: (colour: MTLTexture, depth: MTLTexture)?
        var shown: (colour: MTLTexture, depth: MTLTexture)?
        var geometry: Volume3DGeometry?
        var brick: VolumeBrick?
        var scale: ScaleUniforms?
        var opacity: [Float] = []
        var plane: ClipPlane3D?
        var clipLow = SIMD3<Double>(repeating: 0)
        var clipHigh = SIMD3<Double>(repeating: 0)
        var site = GeoPoint(latitude: 0, longitude: 0)
        var antennaHeight = 0.0
        var reach = 0.0
        var parameters = Volume3DParameters()
        var table: VolumeSweepTable?
        var reference: VolumeSamplerReference?
        /// The radars drawn (mast, cross): position in the view's frame (m), antenna altitude, id (composites).
        var radars: [(position: SIMD2<Double>, antenna: Double, label: String)] = []
        /// What `radars` was computed for (they are rebuilt only when it changes).
        var radarsKey: Int?
        /// Composites: the members' joint coverage (computed with `radars`).
        var coverage = VolumeRegion.coverage(reach: 250_000)
        var isComposite = false
    }

    init(context: RenderContext) throws {
        renderer3D = try Volume3DRenderer(context: context)
    }

    var byteCount: Int {
        cache.byteCount + states.values.reduce(0) { total, s in
            total + [s.full?.colour, s.full?.depth, s.reduced?.colour, s.reduced?.depth].reduce(0) { $0 + ($1?.allocatedSize ?? 0) }
        }
    }

    var statistics: Volume3DStatistics {
        let latest = cache.bricks.values.max { $0.lastUsed < $1.lastUsed }
        return Volume3DStatistics(bricks: cache.bricks.count, brickBytes: cache.byteCount, imageBytes: byteCount - cache.byteCount,
                                  lastBuildMilliseconds: latest?.timing.milliseconds,
                                  buildMilliseconds: cache.bricks.values.compactMap(\.timing.milliseconds),
                                  dimensions: latest?.dims)
    }

    // MARK: Before the pass

    func prepare(_ viewport: Viewport, index: Int, commandBuffer: MTLCommandBuffer, renderer: Renderer) {
        let context = renderer.context
        failures[index] = nil
        guard case .volume3D(let p) = viewport.content else {
            states[index]?.shown = nil
            return
        }
        // One radar, or a composite brick in the session frame (AEQD around the composite's centre).
        let single = viewport.composite == nil ? viewport.volumeLayers.first : nil
        let compositeInput = viewport.composite.flatMap { l in context.compositeSamplers.sampler(l, selection: .all, context: context).map { (l, $0) } }
        guard let sampler = single.flatMap({ context.volumeSamplers.sampler($0.volume, quantity: $0.quantity, selection: .all, dim: $0.dim) })
                ?? compositeInput?.1.samplers.first,
              let quantity = single?.quantity ?? compositeInput?.0.quantity,
              let layerScale = single?.scale ?? compositeInput?.0.scale else {
            states[index]?.shown = nil
            failures[index] = viewport.volumeLayers.isEmpty && viewport.composite == nil
                ? "No volume to build it from" : "No usable sweeps carry the quantity"
            return
        }
        let state = states[index] ?? ViewState()
        states[index] = state
        let table = sampler.table
        let coverage: VolumeRegion
        let site: GeoPoint
        if let (l, c) = compositeInput {
            site = l.centre
            var h = Hasher()
            h.combine(ObjectIdentifier(c))
            h.combine(l.centre.latitude)
            h.combine(l.centre.longitude)
            let radarsKey = h.finalize()
            if state.radarsKey != radarsKey {
                state.radars = l.radarPositions
                state.coverage = l.coverage(reach: CompositeLayer.reach(of:))
                state.radarsKey = radarsKey
            }
            coverage = state.coverage
            state.reach = 0                 // no rings around the session centre
            state.table = nil               // sweep cones are one radar's
            state.reference = nil
        } else {
            coverage = .coverage(reach: table.maxGroundReach)
            let s = sampler.volume.volume.site
            site = GeoPoint(latitude: s.latitude, longitude: s.longitude)
            if state.radarsKey != 0 || state.radars.first?.antenna != table.antennaHeight {
                state.radars = [(.zero, table.antennaHeight, "")]
                state.radarsKey = 0
            }
            state.reach = table.maxGroundReach
            state.table = table
            state.reference = sampler.reference
        }
        state.isComposite = compositeInput != nil
        let region = p.resolvedRegion(coverage: coverage)
        let size = SIMD2(Double(viewport.rect.width), Double(viewport.rect.height))
        let exaggeration = p.resolvedExaggeration(coverage: coverage)
        let camera = p.resolvedCamera(coverage: coverage, aspect: size.x / max(1, size.y))
        let geometry = Volume3DGeometry(region: region, exaggeration: exaggeration, camera: camera, size: size)
        state.geometry = geometry
        state.site = site
        state.antennaHeight = table.antennaHeight
        state.parameters = p

        // The brick: cached, or the previous one (clipped) while a region drag is in progress, or built now.
        let dims = p.quality.dimensions
        var key = BrickKey(volume: ObjectIdentifier(sampler.volume), quantity: quantity, region: region, dims: dims, sampling: p.sampling)
        var brickComposite: BrickComposite?
        // Low-confidence dimming: the sampler's (a composite: any member's, at the composite's strength).
        var dimStrength = sampler.dimStrength
        if let (l, c) = compositeInput {
            key.volume = ObjectIdentifier(c)
            key.variant = CompositeSampler.brickVariant(l)
            brickComposite = c.brickInput(l, mode: p.sampling)
            dimStrength = c.samplers.map(\.dimStrength).max() ?? 0
        }
        key.dimmed = dimStrength > 0
        var brick = cache.cached(key)
        if brick == nil, renderer.motion == .interacting, let older = cache.latest(volume: key.volume, quantity: key.quantity),
           older.key.dims == dims, older.key.sampling == p.sampling, older.key.dimmed == key.dimmed {
            brick = older
        }
        if brick == nil, let build = context.queue.makeCommandBuffer() {
            // Its own command buffer, committed now so it runs just before this frame (and is timed).
            build.label = "Brick build"
            brick = cache.brick(key, sampler: sampler, composite: brickComposite, dimStrength: dimStrength, builder: renderer3D.builder,
                                context: context, commandBuffer: build)
            if let timing = brick?.timing {
                build.addCompletedHandler { cb in timing.store((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
            }
            build.commit()
        }
        guard let brick else {
            state.shown = nil
            failures[index] = "The volume brick could not be built (GPU memory)"
            return
        }
        state.brick = brick

        // Second quantity colouring the isosurfaces.
        var fusion: VolumeBrick?
        var fusionKind: Int32 = 0
        var fusionScale = ScaleUniforms(scale: VolumeColorScales.echoTop, paletteRow: context.palettes.row(for: VolumeColorScales.echoTop))
        if p.mode == .isosurface, single != nil {
            switch p.fusion {
            case .none: break
            case .height: fusionKind = 2
            case .quantity(let q):
                if let fl = viewport.volumeLayers.dropFirst().first(where: { $0.quantity == q }),
                   let fs = context.volumeSamplers.sampler(fl.volume, quantity: q, selection: Self.fusionSweeps(fl.volume, quantity: q), dim: fl.dim) {
                    var fk = BrickKey(volume: ObjectIdentifier(fl.volume), quantity: q, region: brick.region, dims: brick.dims, sampling: p.sampling)
                    fk.dimmed = fs.dimsLowConfidence
                    fusion = cache.cached(fk)
                    if fusion == nil {
                        fusion = cache.brick(fk, sampler: fs, dimStrength: fs.dimStrength, builder: renderer3D.builder, context: context,
                                             commandBuffer: commandBuffer, protecting: [brick.key])
                    }
                    fusionKind = fusion == nil ? 0 : 1
                    fusionScale = ScaleUniforms(scale: fl.scale, paletteRow: context.palettes.row(for: fl.scale))
                }
            }
        }

        // Transfer function.
        let preset = p.transferPreset(for: quantity)
        let scale = ScaleUniforms(scale: layerScale, paletteRow: context.palettes.row(for: layerScale))
        var th = Hasher()
        th.combine(preset)
        th.combine(p.opacityShift)
        th.combine(p.opacityGain)
        th.combine(layerScale.lutKey)
        th.combine(layerScale.range.lowerBound)
        th.combine(layerScale.range.upperBound)
        let tableKey = th.finalize()
        let opacity: [Float], levels: [IsoLevel]
        if let cached = opacityTables[tableKey], let cachedLevels = levelTables[tableKey] {
            opacity = cached
            levels = cachedLevels
        } else {
            if opacityTables.count > 64 { opacityTables.removeAll(); levelTables.removeAll() }
            opacity = preset.opacityTable(scale: layerScale, shift: p.opacityShift, gain: p.opacityGain)
            levels = preset.windowedLevels(shift: p.opacityShift, gain: p.opacityGain)
            opacityTables[tableKey] = opacity
            levelTables[tableKey] = levels
        }

        // Dual-pol presets show their field only inside echo of some strength (the volume's reflectivity).
        var mask: VolumeBrick?
        if preset.echoMask != nil, single != nil, QuantityFamily(quantity) != .reflectivity,
           let ml = viewport.volumeLayers.dropFirst().last(where: { QuantityFamily($0.quantity) == .reflectivity }) {
            let mk = BrickKey(volume: ObjectIdentifier(ml.volume), quantity: ml.quantity, region: brick.region, dims: brick.dims, sampling: p.sampling)
            mask = cache.cached(mk)
            if mask == nil, let ms = context.volumeSamplers.sampler(ml.volume, quantity: ml.quantity, selection: .all) {
                mask = cache.brick(mk, sampler: ms, builder: renderer3D.builder, context: context, commandBuffer: commandBuffer,
                                   protecting: [brick.key])
            }
        }
        state.scale = scale
        state.opacity = opacity

        // Clipping: the current region (a drag may run ahead of the brick), floor and ceiling, the plane.
        var low = region.minimum, high = region.maximum
        if let f = p.floor { low.z = max(low.z, f) }
        if let c = p.ceiling { high.z = min(high.z, c) }
        state.clipLow = low
        state.clipHigh = high
        state.plane = p.effectiveClipPlane(section: geometry.sectionClipPlane(viewport.localizers, site: site))

        // Prepare the next time steps of a playing loop, after this frame.
        if let layer = single, let next = layer.upcoming.lazy.compactMap({ v -> (BrickKey, VolumeSampler)? in
            guard let s = context.volumeSamplers.sampler(v, quantity: layer.quantity, selection: .all, dim: layer.dim) else { return nil }
            var k = BrickKey(volume: ObjectIdentifier(v), quantity: layer.quantity, region: region, dims: dims, sampling: p.sampling)
            k.dimmed = s.dimsLowConfidence
            return self.cache.bricks[k] == nil ? (k, s) : nil
        }).first, let prebuild = context.queue.makeCommandBuffer() {
            prebuild.label = "Brick prebuild"
            commandBuffer.enqueue()
            if let timing = cache.brick(next.0, sampler: next.1, dimStrength: next.1.dimStrength, builder: renderer3D.builder, context: context,
                                        commandBuffer: prebuild, protecting: [brick.key])?.timing {
                prebuild.addCompletedHandler { cb in timing.store((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
            }
            prebuild.enqueue()
            prebuild.commit()
        }

        // Image: re-rendered when anything it shows changes; accumulated while still, then left alone.
        let reduced = renderer.motion != .idle
        var h = Hasher()
        h.combine(p)
        h.combine(camera)
        h.combine(region)
        h.combine(Int(size.x))
        h.combine(Int(size.y))
        h.combine(reduced)
        h.combine(ObjectIdentifier(brick))
        h.combine(fusion.map { ObjectIdentifier($0) })
        h.combine(mask.map { ObjectIdentifier($0) })
        h.combine(tableKey)
        h.combine(state.plane)
        h.combine(layerScale.lutKey)
        h.combine(fusionScale.axis)
        h.combine(renderer.frameTheme.background)
        let imageKey = h.finalize()
        if imageKey != state.key {
            state.key = imageKey
            state.frames = 0
        }
        let goal = reduced ? 1 : Volume3DRenderer.accumulationFrames
        let factor = reduced ? 0.5 : 1.0
        let width = max(1, Int((size.x * factor).rounded(.up))), height = max(1, Int((size.y * factor).rounded(.up)))
        func targets(_ existing: (colour: MTLTexture, depth: MTLTexture)?) -> (colour: MTLTexture, depth: MTLTexture)? {
            if let e = existing, e.colour.width == width, e.colour.height == height { return e }
            return renderer3D.makeTargets(width: width, height: height, label: "3D view \(index)\(reduced ? " (reduced)" : "")")
        }
        if reduced { state.reduced = targets(state.reduced) } else { state.full = targets(state.full) }
        guard let target = reduced ? state.reduced : state.full else {
            state.shown = nil
            failures[index] = "No image buffer for the 3D view (GPU memory)"
            return
        }
        state.shown = target
        guard state.frames < goal else { return }

        let n = state.frames
        let subpixel = n == 0 ? SIMD2<Double>(0, 0) : SIMD2(Self.halton(n, 2) - 0.5, Self.halton(n, 3) - 0.5)
        frameNumber += 1
        // Adaptive sampling: coarser steps for many pixels and while moving (accumulation refines when still).
        let pixels = Double(width * height)
        let step = (reduced ? 1.5 : 1.0) * (pixels > 12e6 ? 1.5 : 1.0)
        let input = MarchInput(brick: brick, fusion: fusion, fusionKind: fusionKind, geometry: geometry, mode: p.mode,
                               minimum: QuantityFamily(quantity) == .correlation,
                               clipLow: low, clipHigh: high, cutFloor: p.floor != nil, cutCeiling: p.ceiling != nil,
                               plane: state.plane, levels: levels,
                               scale: scale, fusionScale: fusionScale, opacity: opacity, step: step, skipping: p.skipping,
                               jitter: true, frame: frameNumber, subpixel: subpixel, mask: mask, maskThreshold: preset.echoMask ?? 0,
                               dimColour: renderer.frameTheme.background.floats)
        renderer3D.encodeMarch(input, colour: target.colour, depth: target.depth, weight: 1 / Double(n + 1), commandBuffer: commandBuffer)
        state.frames += 1
        if state.frames < goal { renderer.requestFollowUpFrame() }
    }

    /// Sweeps a second quantity colouring the isosurfaces is taken from: for velocity only the sweeps with the
    /// higher Nyquist velocities (FMI's low-PRF sweeps alias at ±8 m/s and would speckle the surfaces).
    static func fusionSweeps(_ volume: GPUVolume, quantity: Quantity) -> SweepSelection {
        guard QuantityFamily(quantity) == .velocity else { return .all }
        let carrying = volume.volume.sweeps.enumerated().filter { $0.element.moments[quantity] != nil }
        let nyquists = carrying.compactMap(\.element.nyquistVelocity)
        guard let top = nyquists.max(), let low = nyquists.min(), low < 0.5 * top else { return .all }
        let fast = carrying.filter { ($0.element.nyquistVelocity ?? 0) >= 0.5 * top }.map(\.offset)
        return fast.count >= 2 ? .sweeps(Set(fast)) : .all
    }

    /// Releases the images of viewports that no longer show 3D (layout or content changed).
    func dropStates(keeping scene: Scene) {
        guard !states.isEmpty else { return }
        for index in states.keys where index >= scene.viewports.count || scene.viewports[index].content.kind != .volume3D {
            states[index] = nil
            failures[index] = nil
        }
    }

    static func halton(_ index: Int, _ base: Int) -> Double {
        var f = 1.0, r = 0.0, i = index
        while i > 0 {
            f /= Double(base)
            r += f * Double(i % base)
            i /= base
        }
        return r
    }

    // MARK: In the pass

    func encodeContent(_ viewport: Viewport, index: Int, pass: ViewportPass) -> Bool {
        guard let state = states[index], let g = state.geometry, let shown = state.shown, let scale = state.scale else { return false }
        let renderer = pass.renderer
        let encoder = pass.encoder
        let theme = pass.theme
        let p = state.parameters
        let region = g.region
        let rect = viewport.rect
        let drawable = SIMD2(Double(pass.targetSize.x), Double(pass.targetSize.y))
        let frame = LocalFrame(origin: state.site)
        var u = Scene3DUniforms(
            matrix: g.drawableMatrix(rect: rect, drawable: drawable),
            eye: SIMD4(SIMD3<Float>(g.eye), Float(g.exaggeration)),
            viewport: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.width), Float(rect.height)),
            depth: SIMD4(Float(g.far), 0.22, 0.004, 0),
            siteEast: SIMD4(SIMD3<Float>(frame.east), Float(Sphere.radius)),
            siteNorth: SIMD4(SIMD3<Float>(frame.north), 0),
            siteUp: SIMD4(SIMD3<Float>(frame.up), 0),
            footprint: SIMD4(Float(region.minimum.x), Float(region.minimum.y), Float(region.maximum.x), Float(region.maximum.y)),
            colour: SIMD4(0.13, 0.14, 0.16, 1),
            shadow: SIMD4(Float(region.minimum.x), Float(region.minimum.y), Float(1 / (2 * region.halfSize)), Float(1 / (2 * region.halfSize))))
        encoder.setVertexBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 3)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
        encoder.setFragmentTexture(shown.depth, index: 0)

        // Ground: a plate under the region, the column-maximum shadow, basemap and range rings.
        let lo = region.minimum, hi = region.maximum
        var ground = WorldFillWriter(arena: pass.arena, capacity: 6)
        ground.quad(SIMD3(lo.x, lo.y, 0), SIMD3(hi.x, lo.y, 0), SIMD3(hi.x, hi.y, 0), SIMD3(lo.x, hi.y, 0))
        if ground.count > 0 {
            encoder.setRenderPipelineState(renderer3D.fill)
            encoder.setVertexBuffer(pass.arena.buffer, offset: ground.offset, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ground.count)
            if p.showsShadow, let brick = state.brick, QuantityFamily(brick.key.quantity) == .reflectivity {
                var su = u
                let b = brick.region
                su.colour = SIMD4(Float(brick.coding.lo), Float(brick.coding.step), 0.55, 0)
                su.shadow = SIMD4(Float(b.minimum.x), Float(b.minimum.y), Float(1 / (2 * b.halfSize)), Float(1 / (2 * b.halfSize)))
                var s = scale
                encoder.setRenderPipelineState(renderer3D.shadow)
                encoder.setFragmentBytes(&su, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&s, length: MemoryLayout<ScaleUniforms>.stride, index: 2)
                state.opacity.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 4) }
                encoder.setFragmentTexture(brick.shadow, index: 1)
                encoder.setFragmentTexture(renderer.context.palettes.texture, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ground.count)
                encoder.setFragmentBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
            }
        }
        if let basemap = renderer.basemap, let buffer = basemap.vertexBuffer {
            encoder.setRenderPipelineState(renderer3D.geoLine)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            // Only the chunks that reach the ground footprint (its farthest corner from the site, plus a margin).
            let farthest = simd_length(region.centre) + region.halfSize * 2.squareRoot()
            let angle = (farthest * 1.02 + 2_000) / Sphere.radius
            for batch in basemap.batches where batch.kind == .coastline || batch.kind == .border || batch.kind == .lake {
                guard let style = theme.basemap[batch.kind], batch.segmentCount > 0 else { continue }
                var ls = renderer.lineStyle(color: style.color, width: style.width)
                encoder.setVertexBytes(&ls, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
                encoder.setFragmentBytes(&ls, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
                for range in BasemapResources.visibleRanges(batch, centre: frame.up, angle: angle, includingCovered: true) {
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count - 1,
                                           baseInstance: range.lowerBound)
                }
            }
        }
        let ringStep = AxisFormat.niceStep(region.halfSize / 3)
        let ringCount = min(40, Int(state.reach / ringStep))
        var rings = WorldLineWriter(arena: pass.arena, capacity: ringCount * 129 + 2)
        for k in 1...max(1, ringCount) where ringCount > 0 {
            let r = Double(k) * ringStep
            rings.strip(129) { i in
                let a = Double(i) / 128 * 2 * .pi
                return SIMD3(r * sin(a), r * cos(a), 0)
            }
        }
        drawLines(rings, color: theme.rings, width: 0.8, uniforms: &u, pass: pass)

        // The ray-marched image (premultiplied, upscaled when reduced).
        var quadRect = SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY))
        encoder.setRenderPipelineState(renderer3D.quad)
        encoder.setVertexBytes(&quadRect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(shown.colour, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.setFragmentTexture(shown.depth, index: 0)

        // Above the ground: drawn faint where the volume is in front.
        u.depth.w = 1
        u.footprint = SIMD4(1, 1, 0, 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 3)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
        var labels = InstanceWriter<GlyphInstance>(arena: pass.arena, capacity: 400)
        encodeBox(state, geometry: g, rect: rect, labels: &labels, uniforms: &u, pass: pass)
        encodeLocalizers(viewport, state: state, geometry: g, uniforms: &u, pass: pass)
        if let plane = state.plane { encodePlaneOutline(plane, state: state, uniforms: &u, pass: pass) }
        if p.showsSweepCones { encodeSweepCones(state, uniforms: &u, pass: pass) }
        encodeCursor(state, geometry: g, uniforms: &u, pass: pass)
        encodeGizmo(geometry: g, rect: rect, labels: &labels, pass: pass)
        renderer.drawGlyphs(labels, atlas: renderer.labelAtlas, encoder: encoder, arena: pass.arena)
        return true
    }

    private func drawLines(_ lines: WorldLineWriter, color: RGBA8, width: Double, casing: Double = 0, casingColor: RGBA8 = RGBA8(0, 0, 0, 0),
                           uniforms: inout Scene3DUniforms, pass: ViewportPass) {
        guard lines.count >= 2 else { return }
        var style = pass.renderer.lineStyle(color: color, width: width, casing: casing, casingColor: casingColor)
        let encoder = pass.encoder
        encoder.setRenderPipelineState(renderer3D.line)
        encoder.setVertexBuffer(pass.arena.buffer, offset: lines.offset, index: 0)
        encoder.setVertexBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&style, length: MemoryLayout<LineStyleUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: lines.count - 1)
    }

    private func drawFills(_ fills: WorldFillWriter, color: RGBA8, uniforms: inout Scene3DUniforms, pass: ViewportPass) {
        guard fills.count >= 3 else { return }
        var u = uniforms
        u.colour = color.floats
        let encoder = pass.encoder
        encoder.setRenderPipelineState(renderer3D.fill)
        encoder.setVertexBuffer(pass.arena.buffer, offset: fills.offset, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fills.count)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Scene3DUniforms>.stride, index: 1)
    }

    private func label(_ text: String, at pixel: SIMD2<Double>, anchor: VolumeAxisLabel.Anchor, color: RGBA8,
                       labels: inout InstanceWriter<GlyphInstance>, pass: ViewportPass) {
        let renderer = pass.renderer
        let run = renderer.textCache.run(text, atlas: renderer.labelAtlas)
        var x = Float(pixel.x), y = Float(pixel.y)
        switch anchor {
        case .right, .topRight, .bottomRight: x -= run.width
        case .centre, .top, .bottom: x -= run.width / 2
        default: break
        }
        switch anchor {
        case .top, .topLeft, .topRight: y += run.ascent
        case .bottom, .bottomLeft, .bottomRight: y -= run.descent
        default: y += (run.ascent - run.descent) / 2
        }
        renderer.appendRun(run, origin: SIMD2(x, y), color: color, halo: pass.theme.textHalo, to: &labels)
    }

    /// Box outline with altitude ticks on the leftmost vertical edge, and the radar.
    private func encodeBox(_ state: ViewState, geometry g: Volume3DGeometry, rect: CGRect, labels: inout InstanceWriter<GlyphInstance>,
                           uniforms u: inout Scene3DUniforms, pass: ViewportPass) {
        let r = g.region
        let lo = r.minimum, hi = r.maximum
        let corners = (0..<8).map { i in SIMD3(i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z) }
        let edges = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
        var box = WorldLineWriter(arena: pass.arena, capacity: edges.count * 25 + 64)
        for (a, b) in edges { box.segment(corners[a], corners[b], pieces: 24) }
        // Altitude ticks on the vertical edge furthest left on screen.
        let origin = SIMD2(Double(rect.minX), Double(rect.minY))
        let bottoms = (0..<4).compactMap { i -> (Int, Double)? in g.pixel(of: corners[i]).map { (i, $0.x) } }
        let tickColor = pass.theme.axisLines.withAlpha(220)
        if let (corner, _) = bottoms.min(by: { $0.1 < $1.1 }) {
            let base = corners[corner]
            let outward = simd_normalize(SIMD2(base.x - r.centre.x, base.y - r.centre.y)) * (0.025 * 2 * r.halfSize)
            let step = max(1_000, AxisFormat.niceStep((r.top - r.bottom) / 6))
            let heights = AxisFormat.ticks(r.bottom...r.top, step: step)
            var anchors: [(text: String, pixel: SIMD2<Double>)] = []
            for h in heights {
                let a = SIMD3(base.x, base.y, h), b = SIMD3(base.x + outward.x, base.y + outward.y, h)
                box.segment(a, b)
                if let px = g.pixel(of: b + SIMD3(outward.x, outward.y, 0) * 0.3) { anchors.append((AxisFormat.kilometres(h), px + origin)) }
            }
            // A short view (or a steep camera) squeezes the heights together: labels that would touch the one above are
            // left out, their ticks stay.
            let run = pass.renderer.textCache.run("0 km", atlas: pass.renderer.labelAtlas)
            let gap = run.ascent + run.descent + 2 * Float(pass.uiScale)
            for k in Renderer.spacedLabels(anchors.map { Float($0.pixel.y) }, minimumGap: gap) {
                // Inside the view: a label cut at its left edge would read as another height ("5 km" for "15 km").
                let width = Double(pass.renderer.textCache.run(anchors[k].text, atlas: pass.renderer.labelAtlas).width)
                var at = anchors[k].pixel
                at.x = max(at.x, Double(rect.minX) + 4 * pass.uiScale + width)
                label(anchors[k].text, at: at, anchor: .right, color: pass.theme.ringLabel, labels: &labels, pass: pass)
            }
        }
        // The radars: a mast to the antenna and a ground cross each, when inside the region (composites: labelled).
        let inside = state.radars.filter { r.contains(SIMD3($0.position.x, $0.position.y, max(r.bottom, 0))) }
        let arm = 0.012 * 2 * r.halfSize
        for radar in inside {
            let c = radar.position
            box.segment(SIMD3(c.x - arm, c.y, 0), SIMD3(c.x + arm, c.y, 0))
            box.segment(SIMD3(c.x, c.y - arm, 0), SIMD3(c.x, c.y + arm, 0))
        }
        drawLines(box, color: tickColor, width: 0.9, uniforms: &u, pass: pass)
        if !inside.isEmpty {
            var mast = WorldLineWriter(arena: pass.arena, capacity: 2 * inside.count)
            for radar in inside {
                let top = max(radar.antenna, 0) + 0.04 * (r.top - r.bottom)
                mast.segment(SIMD3(radar.position.x, radar.position.y, 0), SIMD3(radar.position.x, radar.position.y, top))
                if !radar.label.isEmpty, let px = g.pixel(of: SIMD3(radar.position.x, radar.position.y, top)) {
                    label(radar.label, at: px + origin, anchor: .bottom, color: pass.theme.ringLabel, labels: &labels, pass: pass)
                }
            }
            drawLines(mast, color: pass.theme.placeDot, width: 1.4, uniforms: &u, pass: pass)
        }
    }

    /// Other views' planes: vertical sections as translucent walls, CAPPI levels and MAX layer bounds as
    /// horizontal sheets.
    private func encodeLocalizers(_ viewport: Viewport, state: ViewState, geometry g: Volume3DGeometry,
                                  uniforms u: inout Scene3DUniforms, pass: ViewportPass) {
        let r = g.region
        for l in viewport.localizers {
            switch l.trace {
            case .groundTrack(let points) where points.count >= 2:
                let local = points.map { Volume3DGeometry.local($0, site: state.site) }
                var fills = WorldFillWriter(arena: pass.arena, capacity: 6 * (local.count - 1))
                var lines = WorldLineWriter(arena: pass.arena, capacity: 2 * local.count + 6)
                for k in 1..<local.count {
                    let a = local[k - 1], b = local[k]
                    fills.quad(SIMD3(a.x, a.y, r.bottom), SIMD3(b.x, b.y, r.bottom), SIMD3(b.x, b.y, r.top), SIMD3(a.x, a.y, r.top))
                }
                lines.strip(local.count) { SIMD3(local[$0].x, local[$0].y, r.top) }
                lines.strip(local.count) { SIMD3(local[$0].x, local[$0].y, r.bottom) }
                lines.segment(SIMD3(local[0].x, local[0].y, r.bottom), SIMD3(local[0].x, local[0].y, r.top), pieces: 8)
                let e = local[local.count - 1]
                lines.segment(SIMD3(e.x, e.y, r.bottom), SIMD3(e.x, e.y, r.top), pieces: 8)
                drawFills(fills, color: l.color.withAlpha(state.parameters.sectionClip ? 0 : 26), uniforms: &u, pass: pass)
                drawLines(lines, color: l.color.withAlpha(220), width: 1.2, uniforms: &u, pass: pass)
            case .height(let h) where h >= r.bottom && h <= r.top:
                let lo = r.minimum, hi = r.maximum
                var fills = WorldFillWriter(arena: pass.arena, capacity: 6)
                fills.quad(SIMD3(lo.x, lo.y, h), SIMD3(hi.x, lo.y, h), SIMD3(hi.x, hi.y, h), SIMD3(lo.x, hi.y, h))
                var lines = WorldLineWriter(arena: pass.arena, capacity: 5 * 17)
                let c = [SIMD3(lo.x, lo.y, h), SIMD3(hi.x, lo.y, h), SIMD3(hi.x, hi.y, h), SIMD3(lo.x, hi.y, h)]
                for k in 0..<4 { lines.segment(c[k], c[(k + 1) % 4], pieces: 16) }
                drawFills(fills, color: l.color.withAlpha(20), uniforms: &u, pass: pass)
                drawLines(lines, color: l.color.withAlpha(200), width: 1.1, uniforms: &u, pass: pass)
            default:
                continue
            }
        }
    }

    /// The clip plane's outline inside the crop box.
    private func encodePlaneOutline(_ plane: ClipPlane3D, state: ViewState, uniforms u: inout Scene3DUniforms, pass: ViewportPass) {
        let points = Self.planePolygon(plane, low: state.clipLow, high: state.clipHigh)
        guard points.count >= 3 else { return }
        var lines = WorldLineWriter(arena: pass.arena, capacity: (points.count + 1) * 17)
        for k in 0..<points.count { lines.segment(points[k], points[(k + 1) % points.count], pieces: 16) }
        drawLines(lines, color: pass.theme.localizer, width: 1.4, uniforms: &u, pass: pass)
    }

    /// Corners of a plane's intersection with a box, in order around the polygon.
    static func planePolygon(_ plane: ClipPlane3D, low: SIMD3<Double>, high: SIMD3<Double>) -> [SIMD3<Double>] {
        let corners = (0..<8).map { i in SIMD3(i & 1 == 0 ? low.x : high.x, i & 2 == 0 ? low.y : high.y, i & 4 == 0 ? low.z : high.z) }
        let edges = [(0, 1), (2, 3), (4, 5), (6, 7), (0, 2), (1, 3), (4, 6), (5, 7), (0, 4), (1, 5), (2, 6), (3, 7)]
        var points: [SIMD3<Double>] = []
        for (a, b) in edges {
            let da = plane.distance(corners[a]), db = plane.distance(corners[b])
            if (da < 0) != (db < 0) {
                let t = da / (da - db)
                points.append(corners[a] + (corners[b] - corners[a]) * t)
            }
        }
        guard points.count >= 3 else { return points }
        let centre = points.reduce(SIMD3<Double>(repeating: 0), +) / Double(points.count)
        let n = plane.normal
        let helper = abs(n.z) < 0.9 ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(1, 0, 0)
        let e1 = simd_normalize(simd_cross(n, helper)), e2 = simd_cross(n, e1)
        return points.sorted {
            atan2(simd_dot($0 - centre, e2), simd_dot($0 - centre, e1)) < atan2(simd_dot($1 - centre, e2), simd_dot($1 - centre, e1))
        }
    }

    /// Beam-centre surfaces of the lowest and highest sweeps: radials every 30° and rings.
    private func encodeSweepCones(_ state: ViewState, uniforms u: inout Scene3DUniforms, pass: ViewportPass) {
        guard let table = state.table, let reference = state.reference,
              let lowest = table.entries.map(\.elevation).min(), let highest = table.entries.map(\.elevation).max() else { return }
        let r = state.geometry?.region ?? .coverage(reach: state.reach)
        for (elevation, alpha) in [(lowest, UInt8(200)), (highest, UInt8(160))] {
            let reach = min(state.reach, table.entries.filter { $0.elevation == elevation }.map(\.maxRange).max() ?? state.reach)
            var lines = WorldLineWriter(arena: pass.arena, capacity: 12 * 33 + 4 * 97)
            func point(_ s: Double, _ azimuth: Double) -> SIMD3<Double> {
                let h = reference.rayHeight(elevation: elevation * .pi / 180, groundDistance: s) + state.antennaHeight
                return SIMD3(s * sin(azimuth), s * cos(azimuth), min(h, r.top))
            }
            for k in 0..<12 {
                let a = Double(k) * .pi / 6
                lines.strip(33) { point(reach * Double($0) / 32, a) }
            }
            for ring in 1...4 {
                let s = reach * Double(ring) / 4
                lines.strip(97) { point(s, Double($0) / 96 * 2 * .pi) }
            }
            drawLines(lines, color: pass.theme.localizer.withAlpha(alpha / 2), width: 0.7, uniforms: &u, pass: pass)
        }
    }

    /// The shared cursor: a 3D crosshair with a drop line to the ground, or a column where the height is unknown.
    private func encodeCursor(_ state: ViewState, geometry g: Volume3DGeometry, uniforms u: inout Scene3DUniforms, pass: ViewportPass) {
        guard let cursor = pass.renderer.frameCursor else { return }
        let r = g.region
        let p = Volume3DGeometry.local(cursor.cursor.point, site: state.site)
        guard p.x >= r.minimum.x - r.halfSize * 0.05, p.x <= r.maximum.x + r.halfSize * 0.05,
              p.y >= r.minimum.y - r.halfSize * 0.05, p.y <= r.maximum.y + r.halfSize * 0.05 else { return }
        let arm = 0.03 * r.halfSize
        var lines = WorldLineWriter(arena: pass.arena, capacity: 32)
        lines.segment(SIMD3(p.x - arm, p.y, 0), SIMD3(p.x + arm, p.y, 0))
        lines.segment(SIMD3(p.x, p.y - arm, 0), SIMD3(p.x, p.y + arm, 0))
        if let h = cursor.cursor.height {
            let z = arm / g.exaggeration
            lines.segment(SIMD3(p.x - arm, p.y, h), SIMD3(p.x + arm, p.y, h))
            lines.segment(SIMD3(p.x, p.y - arm, h), SIMD3(p.x, p.y + arm, h))
            lines.segment(SIMD3(p.x, p.y, h - z), SIMD3(p.x, p.y, h + z))
            lines.segment(SIMD3(p.x, p.y, 0), SIMD3(p.x, p.y, h), pieces: 8)
        } else {
            lines.segment(SIMD3(p.x, p.y, r.bottom), SIMD3(p.x, p.y, r.top), pieces: 8)
        }
        let color = cursor.pinned ? pass.theme.crosshair : pass.theme.hoverCrosshair
        drawLines(lines, color: color, width: 1.1, casing: 0.8, casingColor: pass.theme.crosshairOutline, uniforms: &u, pass: pass)
    }

    /// North / east / up axes in the lower-left corner.
    private func encodeGizmo(geometry g: Volume3DGeometry, rect: CGRect, labels: inout InstanceWriter<GlyphInstance>, pass: ViewportPass) {
        let s = pass.uiScale
        let centre = SIMD2(Double(rect.minX) + 38 * s, Double(rect.maxY) - 38 * s)
        let length = 24 * s
        func screen(_ v: SIMD3<Double>) -> SIMD2<Double> {
            centre + SIMD2(simd_dot(v, g.right), -simd_dot(v, g.up)) * length
        }
        let axes: [(SIMD3<Double>, String, RGBA8)] = [(SIMD3(0, 1, 0), "N", RGBA8(235, 235, 240, 255)),
                                                      (SIMD3(1, 0, 0), "E", RGBA8(170, 175, 185, 230)),
                                                      (SIMD3(0, 0, 1), "", RGBA8(120, 125, 135, 220))]
        for (v, name, color) in axes {
            let end = screen(v)
            pass.renderer.drawScreenPolylines([[centre, end]], style: pass.renderer.lineStyle(color: color, width: name == "N" ? 1.6 : 1.1),
                                              pass: pass)
            if !name.isEmpty {
                let d = end - centre
                let away = simd_length(d) > 1 ? d / simd_length(d) * 8 * s : SIMD2(0, -8 * s)
                label(name, at: end + away, anchor: .centre, color: color, labels: &labels, pass: pass)
            }
        }
    }
}

extension Volume3DGeometry {
    /// (east, north) of a point on the radar's azimuthal-equidistant plane (m).
    public static func local(_ p: GeoPoint, site: GeoPoint) -> SIMD2<Double> {
        let r = Sphere.distanceAndBearing(from: site, to: p)
        let b = r.bearing * .pi / 180
        return SIMD2(r.distance * sin(b), r.distance * cos(b))
    }

    /// The geographic point at (east, north) on the radar's azimuthal-equidistant plane.
    public static func geoPoint(_ local: SIMD2<Double>, site: GeoPoint) -> GeoPoint {
        let s = simd_length(local)
        guard s > 0.01 else { return site }
        return Sphere.destination(from: site, bearing: atan2(local.x, local.y) * 180 / .pi, distance: s)
    }
}
