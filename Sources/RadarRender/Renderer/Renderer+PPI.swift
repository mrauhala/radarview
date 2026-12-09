import CoreGraphics
import Foundation
import Metal
import RadarModel
import simd

extension Renderer {
    /// Uniforms for drawing `layer` with `camera`; nil when the layer has no plane for its quantity.
    /// Double precision on the CPU: the camera-to-radar rotation and the camera centre in the radar frame.
    static func ppiUniforms(layer: PPILayer, camera: Camera, centrePixel: SIMD2<Double>, theme: Theme, uiScale: Double,
                            paletteRow: Int, geometry: BeamGeometry = .standard) -> PPIUniforms? {
        guard let sweep = layer.sweep, let gpuSweep = layer.volume.sweeps[safe: layer.sweepIndex],
              let plane = gpuSweep.planes[layer.quantity], sweep.rangeStep > 0 else { return nil }
        let site = layer.volume.volume.site
        let radarPoint = GeoPoint(latitude: site.latitude, longitude: site.longitude)
        let rotation = LocalFrame(origin: camera.centre).rotation(to: LocalFrame(origin: radarPoint))
        let cameraInRadar = rotation.columns.2
        // z − 1 = cos(c) − 1 = −|u_camera − u_radar|² / 2, exact for small separations.
        let chord = Sphere.unitVector(camera.centre) - Sphere.unitVector(radarPoint)
        let zMinusOne = -simd_length_squared(chord) / 2

        let family = QuantityFamily(layer.quantity)
        let smoothing = layer.smoothing && layer.scale.allowsSmoothing && !family.isVelocityLike
            && !layer.scale.isCategorical && !layer.scale.isCyclic
        let elevation = sweep.elevation * .pi / 180
        // Dimming: the threshold as a code of the other plane (codes below it, sentinels excepted, are dimmed).
        var dimCode: Int32 = 0, dimStrength: Float = 0
        if let dim = layer.dim, let other = dimPlane(layer: layer, sweep: gpuSweep, plane: plane) {
            let e = other.encoding
            let code = e.gain > 0 ? ((dim.below - e.offset) / e.gain).rounded(.up) : 0
            if code > 1, code < 65535 {
                dimCode = Int32(code)
                dimStrength = Float(min(max(dim.strength, 0), 1))
            }
        }
        return PPIUniforms(
            cameraInRadar: SIMD4(Float(cameraInRadar.x), Float(cameraInRadar.y), Float(cameraInRadar.z), Float(zMinusOne)),
            rotation0: SIMD4(SIMD3<Float>(rotation.columns.0), 0),
            rotation1: SIMD4(SIMD3<Float>(rotation.columns.1), 0),
            rotation2: SIMD4(SIMD3<Float>(rotation.columns.2), 0),
            projection: SIMD4(Float(centrePixel.x), Float(centrePixel.y), Float(camera.metresPerPixel), Float(1 / Sphere.radius)),
            beam: SIMD4(Float(geometry.effectiveRadius), Float(sin(elevation)), Float(cos(elevation)),
                        Float(Sphere.radius / geometry.effectiveRadius)),
            grid: SIMD4(Float(plane.bins), Float(plane.rays), Float(sweep.rangeStart), Float(1 / sweep.rangeStep)),
            encoding: SIMD4(Float(plane.encoding.gain), Float(plane.encoding.offset), Float(Sphere.radius), 0),
            flags: SIMD4(smoothing ? 1 : 0, Int32(plane.encoding.rangeFoldedCode ?? 0), dimCode, 0),
            undetectColor: theme.undetect.floats,
            nodataColor: theme.background.floats,
            hatchColor: theme.nodataHatch.floats,
            hatch: SIMD4(Float(max(4, (6 * uiScale).rounded())), Float(max(1, uiScale.rounded())), dimStrength, 0),
            scale: ScaleUniforms(scale: layer.scale, paletteRow: paletteRow),
            foldedColor: theme.rangeFolded.floats)
    }

    /// The plane `layer.dim` reads: the same sweep's plane of the dim quantity, when it has the layer's gates.
    static func dimPlane(layer: PPILayer, sweep: GPUSweep, plane: GPUPlane) -> GPUPlane? {
        guard let dim = layer.dim, let other = sweep.planes[dim.quantity], other.rays == plane.rays, other.bins == plane.bins
        else { return nil }
        return other
    }

    static let coverageSegments = 72
    /// Vertices `writeCoverage` may write.
    static let coverageCapacity = coverageSegments * 3

    /// Writes triangles (framebuffer pixels) that cover the sweep's coverage circle: a circumscribed
    /// 72-gon, or the whole viewport when the camera centre is inside the coverage. Returns the vertex count
    /// (0 when the coverage is off-screen).
    static func writeCoverage(site: GeoPoint, sweep: Sweep, camera: Camera, centrePixel: SIMD2<Double>, clip: CGRect,
                              geometry: BeamGeometry = .standard, into out: UnsafeMutablePointer<SIMD2<Float>>) -> Int {
        let maxGround = geometry.groundDistance(range: sweep.maxRange, elevation: sweep.elevation)
        guard maxGround > 0, maxGround.isFinite else { return 0 }
        let x0 = Float(clip.minX), y0 = Float(clip.minY), x1 = Float(clip.maxX), y1 = Float(clip.maxY)
        let separation = Sphere.distanceAndBearing(from: camera.centre, to: site).distance
        if separation < maxGround * 1.05 || maxGround > 0.25 * .pi * Sphere.radius {
            out[0] = SIMD2(x0, y0); out[1] = SIMD2(x1, y0); out[2] = SIMD2(x0, y1)
            out[3] = SIMD2(x1, y0); out[4] = SIMD2(x1, y1); out[5] = SIMD2(x0, y1)
            return 6
        }
        let frame = LocalFrame(origin: site)
        let c = maxGround / Sphere.radius
        let mpp = camera.metresPerPixel
        func pixel(_ v: SIMD3<Double>) -> SIMD2<Double> {
            let xy = camera.project(unitVector: v)
            return SIMD2(centrePixel.x + xy.x / mpp, centrePixel.y - xy.y / mpp)
        }
        let centre = pixel(frame.up)
        var lo = centre, hi = centre
        var previous = SIMD2<Double>.zero, first = SIMD2<Double>.zero
        var count = 0
        for i in 0...coverageSegments {
            var p: SIMD2<Double>
            if i == coverageSegments {
                p = first
            } else {
                let b = Double(i) * 2 * .pi / Double(coverageSegments)
                p = pixel(frame.world(SIMD3(sin(c) * sin(b), sin(c) * cos(b), cos(c))))
                // Push outwards so the polygon circumscribes the (slightly distorted) circle.
                let radial = p - centre
                let length = simd_length(radial)
                if length > 0 { p = centre + radial * 1.01 + radial / length * 2 }
                lo = simd_min(lo, p)
                hi = simd_max(hi, p)
            }
            if i == 0 {
                first = p
            } else {
                out[count] = SIMD2<Float>(centre)
                out[count + 1] = SIMD2<Float>(previous)
                out[count + 2] = SIMD2<Float>(p)
                count += 3
            }
            previous = p
        }
        guard hi.x > Double(x0), lo.x < Double(x1), hi.y > Double(y0), lo.y < Double(y1) else { return 0 }
        return count
    }

    func encodePPI(_ layer: PPILayer, viewport: Viewport, clip: CGRect, theme: Theme, encoder: MTLRenderCommandEncoder,
                   arena: FrameArena) {
        guard let sweep = layer.sweep, let gpuSweep = layer.volume.sweeps[safe: layer.sweepIndex],
              let plane = gpuSweep.planes[layer.quantity],
              var uniforms = Self.ppiUniforms(layer: layer, camera: viewport.camera, centrePixel: viewport.centrePixel,
                                              theme: theme, uiScale: uiScale, paletteRow: context.palettes.row(for: layer.scale)),
              let slot = arena.allocate(SIMD2<Float>.self, count: Self.coverageCapacity) else { return }
        let site = layer.volume.volume.site
        let vertexCount = Self.writeCoverage(site: GeoPoint(latitude: site.latitude, longitude: site.longitude), sweep: sweep,
                                             camera: viewport.camera, centrePixel: viewport.centrePixel, clip: clip,
                                             into: slot.pointer)
        guard vertexCount > 0 else { return }
        encoder.setRenderPipelineState(context.ppiPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<PPIUniforms>.stride, index: 0)
        encoder.setVertexBuffer(arena.buffer, offset: slot.offset, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PPIUniforms>.stride, index: 0)
        encoder.setFragmentBuffer(plane.buffer, offset: 0, index: 1)
        let dim = uniforms.flags.z != 0 ? Self.dimPlane(layer: layer, sweep: gpuSweep, plane: plane) : nil
        encoder.setFragmentBuffer((dim ?? plane).buffer, offset: 0, index: 2)
        encoder.setFragmentTexture(gpuSweep.azimuthTexture, index: 1)
        encoder.setFragmentTexture(gpuSweep.rayTexture, index: 2)
        encoder.setFragmentTexture(context.palettes.texture, index: 3)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
