import Metal

extension RenderContext {
    /// A premultiplied-alpha blended pipeline into the colour format, from the shared library. For renderer
    /// state built outside `RenderContext.init` (kept out of that file so additions do not collide).
    func makeBlendedPipeline(_ label: String, vertex: String, fragment: String) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.label = label
        guard let v = library.makeFunction(name: vertex), let f = library.makeFunction(name: fragment) else {
            throw RenderError.shader("missing function \(vertex) or \(fragment)")
        }
        d.vertexFunction = v
        d.fragmentFunction = f
        let attachment = d.colorAttachments[0]!
        attachment.pixelFormat = colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try device.makeRenderPipelineState(descriptor: d)
    }
}
