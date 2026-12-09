import AppKit
import RadarRender

/// A scroll event, reduced to what the gesture table needs.
struct ScrollInput {
    var device: PointerDevice
    var modifiers: KeyModifiers
    /// Wheel: notches; trackpad: points. Positive y = wheel away from the user / fingers up (physical
    /// direction, independent of the natural-scrolling setting); `contentDelta` is AppKit's, for panning.
    var physical: SIMD2<Double>
    var contentDelta: SIMD2<Double>
    var pixel: SIMD2<Double>
    var began: Bool
    var isMomentum: Bool
}

/// Receives map interaction from `RadarMetalView`, in drawable pixels (y down).
protocol RadarInputHandler: AnyObject {
    func scroll(_ input: ScrollInput)
    func zoom(by factor: Double, aboutPixel pixel: SIMD2<Double>)
    /// Drag panning keeps the grabbed point under the pointer (no drift). Section editing in plan views
    /// starts here too (`modifiers` at mouse down; `dragMoved` gets the current ones, e.g. ⇧ to snap).
    func dragBegan(atPixel pixel: SIMD2<Double>, modifiers: KeyModifiers)
    func dragMoved(toPixel pixel: SIMD2<Double>, modifiers: KeyModifiers)
    func dragEnded()
    func click(atPixel pixel: SIMD2<Double>)
    /// Double-click: zoom in on maps, orbit about the hit in 3D.
    func doubleClick(atPixel pixel: SIMD2<Double>)
    /// Trackpad rotation (degrees, counter-clockwise positive).
    func rotate(byDegrees degrees: Double, atPixel pixel: SIMD2<Double>)
    func hover(atPixel pixel: SIMD2<Double>?)
    /// Right-button drag: window/level.
    func secondaryDragBegan(atPixel pixel: SIMD2<Double>)
    func secondaryDragMoved(toPixel pixel: SIMD2<Double>)
    func secondaryDragEnded()
    func openDropped(_ urls: [URL])
}

extension KeyModifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        var m: KeyModifiers = []
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.command) { m.insert(.command) }
        self = m
    }

    var flags: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if contains(.control) { f.insert(.control) }
        if contains(.option) { f.insert(.option) }
        if contains(.shift) { f.insert(.shift) }
        if contains(.command) { f.insert(.command) }
        return f
    }
}

extension RadarMetalView {
    // MARK: Trackpad and wheel

    override func scrollWheel(with event: NSEvent) {
        guard let input else { return }
        let content = SIMD2(Double(event.scrollingDeltaX), Double(event.scrollingDeltaY))
        let physical = event.isDirectionInvertedFromDevice ? -content : content
        let point = convert(event.locationInWindow, from: nil)
        input.scroll(ScrollInput(device: event.hasPreciseScrollingDeltas ? .trackpad : .mouseWheel,
                                 modifiers: KeyModifiers(event.modifierFlags), physical: physical, contentDelta: content,
                                 pixel: pixel(for: point), began: event.phase == .began || event.phase == .mayBegin,
                                 isMomentum: event.momentumPhase != []))
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        input?.zoom(by: max(0.2, 1 + Double(event.magnification)), aboutPixel: pixel(for: point))
    }

    override func rotate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        input?.rotate(byDegrees: Double(event.rotation), atPixel: pixel(for: point))
    }

    override func smartMagnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        input?.zoom(by: 2, aboutPixel: pixel(for: point))
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = pixel(for: convert(event.locationInWindow, from: nil))
        if event.clickCount == 2 {
            input?.doubleClick(atPixel: point)
            return
        }
        input?.dragBegan(atPixel: point, modifiers: KeyModifiers(event.modifierFlags))
        var dragged = false
        let start = event.locationInWindow
        // Track the drag here so a click without movement can pin the cursor.
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let location = next.locationInWindow
            if next.type == .leftMouseUp {
                if !dragged { input?.click(atPixel: pixel(for: convert(location, from: nil))) }
                break
            }
            if !dragged, hypot(location.x - start.x, location.y - start.y) < 3 { continue }
            dragged = true
            input?.dragMoved(toPixel: pixel(for: convert(location, from: nil)), modifiers: KeyModifiers(next.modifierFlags))
        }
        input?.dragEnded()
    }

    override func rightMouseDown(with event: NSEvent) {
        input?.secondaryDragBegan(atPixel: pixel(for: convert(event.locationInWindow, from: nil)))
        while let next = window?.nextEvent(matching: [.rightMouseDragged, .rightMouseUp]) {
            if next.type == .rightMouseUp { break }
            input?.secondaryDragMoved(toPixel: pixel(for: convert(next.locationInWindow, from: nil)))
        }
        input?.secondaryDragEnded()
    }

    override func mouseMoved(with event: NSEvent) {
        input?.hover(atPixel: pixel(for: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        input?.hover(atPixel: nil)
    }

    // MARK: Drag and drop

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        fileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        input?.openDropped(urls)
        return true
    }

    private func fileURLs(from info: any NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }
}
