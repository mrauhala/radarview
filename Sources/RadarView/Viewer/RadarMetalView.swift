import AppKit
import Metal
import QuartzCore
import RadarRender

/// An NSView backed by a `CAMetalLayer`, drawn on demand by a `CAMetalDisplayLink` (up to 120 Hz).
/// The scene is a plain value set by the owner; a frame is encoded only after `requestRedraw()`.
/// Every frame, including during live resize, comes from the display link: a layer driven by
/// `CAMetalDisplayLink` must never call `nextDrawable()` itself (AppKit raises an exception).
final class RadarMetalView: NSView {
    let renderer: Renderer
    /// What to draw. Set by the owner when its state changes.
    var scene = Scene() {
        didSet { requestRedraw() }
    }
    /// Called with the new drawable size in pixels (and the backing scale) after a resize, and once with the
    /// current size when set: the view is usually sized (window layout, restored frame) before its owner listens.
    var onDrawableSizeChange: ((SIMD2<Double>, Double) -> Void)? {
        didSet { onDrawableSizeChange?(drawablePixelSize, backingScale) }
    }
    /// The layer's drawable size in pixels.
    var drawablePixelSize: SIMD2<Double> { SIMD2(Double(metalLayer.drawableSize.width), Double(metalLayer.drawableSize.height)) }
    /// Input handling (pan, zoom, keys) is forwarded here.
    weak var input: RadarInputHandler?

    private let metalLayer = CAMetalLayer()
    private var displayLink: CAMetalDisplayLink?
    private var needsRedraw = true
    private(set) var framesPresented: UInt64 = 0

    init(renderer: Renderer) {
        self.renderer = renderer
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        metalLayer.device = renderer.context.device
        metalLayer.pixelFormat = renderer.context.colorPixelFormat
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 2
        metalLayer.displaySyncEnabled = true
        metalLayer.isOpaque = true
        // Keep the old frame unscaled and pinned to the top-left until the next one arrives during resize.
        metalLayer.contentsGravity = .topLeft
        metalLayer.backgroundColor = NSColor(srgbRed: 0x15 / 255, green: 0x17 / 255, blue: 0x1b / 255, alpha: 1).cgColor
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: Size and scale

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        updateDrawableSize()
        if displayLink == nil {
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            link.preferredFrameLatency = 1
            link.delegate = self
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        requestRedraw()
        window?.acceptsMouseMovedEvents = true
        updateTrackingAreas()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    var backingScale: Double { Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2) }

    private func updateDrawableSize() {
        let scale = backingScale
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        guard metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        onDrawableSizeChange?(SIMD2(Double(size.width), Double(size.height)), scale)
        requestRedraw()
    }

    /// Pixel (y down) for a point in view coordinates.
    func pixel(for point: NSPoint) -> SIMD2<Double> {
        let scale = backingScale
        return SIMD2(Double(point.x) * scale, Double(point.y) * scale)
    }

    // MARK: Drawing

    func requestRedraw() {
        needsRedraw = true
        if let link = displayLink, link.isPaused { link.isPaused = false }
    }

    private func render(_ update: CAMetalDisplayLink.Update) {
        guard needsRedraw else {
            displayLink?.isPaused = true
            return
        }
        guard renderer.canEncodeFrame, let commandBuffer = renderer.context.queue.makeCommandBuffer() else { return }
        commandBuffer.label = "Frame"
        let drawable = update.drawable
        renderer.encode(scene, commandBuffer: commandBuffer, target: drawable.texture)
        commandBuffer.present(drawable)
        commandBuffer.commit()
        // The 3D view refines a still image over a few frames, then stops (no GPU work once converged).
        needsRedraw = renderer.wantsFollowUpFrame
        framesPresented += 1
        if framesPresented == 1 {
            Log.render.info("first frame \(Int(drawable.texture.width))×\(Int(drawable.texture.height))")
        }
    }

    // MARK: Pointer tracking

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
}

/// Isolated conformance: the link is added to the main run loop, so callbacks arrive on the main thread.
extension RadarMetalView: @MainActor CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        render(update)
    }
}
