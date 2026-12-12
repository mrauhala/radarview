import AppKit
import RadarRender

/// What the window does after launch (`--keys`, `--snapshot`, `--snapshot-after`, `--exit-after-snapshot`).
struct LaunchScript {
    var keys: [ViewerCommand] = []
    var snapshot: URL?
    /// Seconds to wait after the keys, before the snapshot.
    var delay: Double = 0
    var exitAfterSnapshot = false

    var isEmpty: Bool { keys.isEmpty && snapshot == nil }
}

/// Times since launch (seconds), for the line `--snapshot` prints.
enum LaunchTiming {
    static let start = ContinuousClock.now
    static var now: Double { start.duration(to: .now).seconds }
    /// The fine tier of place names (basemap-places.bin) handed to the renderer.
    static var finePlaceNames: Double?

    static func text(_ t: Double?) -> String { t.map { String(format: "%.2f s", $0) } ?? "—" }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

extension ViewerWindowController {
    /// Once the launch volumes are loaded and on screen, presses `script.keys` in order (the same commands as the
    /// keyboard and menus); then, for a snapshot, waits `script.delay` seconds and until the loads, the analysis
    /// (derived moments, cells) and an environment fetch are idle (at most 60 s more), writes what the window shows,
    /// prints the timings, and quits if asked. `waitsForData` false: an empty window is ready after its first frame.
    func runLaunchScript(_ script: LaunchScript, waitsForData: Bool) {
        Task { @MainActor in
            var firstFrame: Double?
            // Loads that ended without a volume (a missing or unreadable file, nothing in the archive) end the wait
            // after 10 s of an idle loader (a multi-radar event or --latest looks up its radars before the loader starts):
            // the snapshot then shows the empty window and its error.
            var idleWithoutData: Double?
            while !launchReady(waitsForData: waitsForData) {
                if firstFrame == nil, metalView.framesPresented > 0 { firstFrame = LaunchTiming.now }
                if loader.isBusy || model.current != nil {
                    idleWithoutData = nil
                } else if let since = idleWithoutData {
                    if LaunchTiming.now - since > 10, metalView.framesPresented > 0 { break }
                } else {
                    idleWithoutData = LaunchTiming.now
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if firstFrame == nil { firstFrame = LaunchTiming.now }
            let loaded = LaunchTiming.now
            let noData = waitsForData && model.current == nil
            for command in script.keys { perform(command) }
            let keysDone = LaunchTiming.now
            guard let url = script.snapshot else { return }
            if script.delay > 0 { try? await Task.sleep(for: .seconds(script.delay)) }
            let deadline = LaunchTiming.now + 60
            while !(launchReady(waitsForData: waitsForData && !noData) && launchWorkIdle), LaunchTiming.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            let settled = LaunchTiming.now
            // A frame of the settled state on screen before it is copied.
            metalView.requestRedraw()
            try? await Task.sleep(for: .milliseconds(100))
            do {
                let (image, metalRect) = try windowImage()
                try writePNG(image, to: url)
                let window = self.window?.contentView?.bounds.size ?? .zero
                let line = "window snapshot \(url.path): \(image.width)×\(image.height) px (window content \(Int(window.width))×"
                    + "\(Int(window.height)) pt, map \(Int(metalRect.minX)),\(Int(metalRect.minY)) \(Int(metalRect.width))×"
                    + "\(Int(metalRect.height)) px from the top left); first frame \(LaunchTiming.text(firstFrame)), loaded "
                    + "\(LaunchTiming.text(loaded))\(noData ? " (no volume loaded)" : ""), fine place names \(LaunchTiming.text(LaunchTiming.finePlaceNames)), "
                    + "keys \(script.keys.count) at \(LaunchTiming.text(keysDone)), settled \(LaunchTiming.text(settled))"
                    + (settled >= deadline ? " (still busy after 60 s)" : "") + ", written \(LaunchTiming.text(LaunchTiming.now))"
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
            } catch {
                RenderPNGCommand.printError("RadarView: snapshot failed: \(error)")
            }
            if script.exitAfterSnapshot { NSApp.terminate(nil) }
        }
    }

    /// The launch data on screen: loaded (unless there is none to wait for), no load running, a saved event's view
    /// applied (`--open-saved`), a frame presented.
    private func launchReady(waitsForData: Bool) -> Bool {
        (!waitsForData || model.current != nil) && !loader.isBusy && metalView.framesPresented > 0 && renderer.canEncodeFrame
            && !SavedEventSession.pendingView
    }

    /// No volume analysis, cell segmentation or environment fetch in progress; the hail maps on screen computed.
    private var launchWorkIdle: Bool {
        model.analysis.isIdle && !model.environment.cases.values.contains { $0.status == .planning || $0.status == .fetching }
            && model.hailMapsSettled && model.rotationTracksSettled
    }

    /// What the window shows: the map (the renderer's current scene at the drawable size) with the window's own views
    /// drawn over and around it in their order (status bar, timeline, side panels, probe, prompts). The views draw
    /// themselves into a bitmap (`cacheDisplay`); nothing is read from the screen. Also returns the map's rectangle in
    /// image pixels from the top left.
    func windowImage() throws -> (CGImage, CGRect) {
        guard let content = window?.contentView else { throw SnapshotError.noWindow }
        content.layoutSubtreeIfNeeded()
        let scale = metalView.backingScale
        let bounds = content.bounds
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw SnapshotError.noContext }
        ctx.setFillColor(window?.backgroundColor.cgColor ?? CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        /// A view's rectangle in image pixels (CoreGraphics: origin bottom left).
        func pixels(_ view: NSView) -> CGRect {
            var r = content.convert(view.bounds, from: view)
            if content.isFlipped { r.origin.y = bounds.height - r.maxY }
            return CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale)
        }
        let size = model.drawableSize
        let map = try renderer.renderImage(metalView.scene, width: Int(size.x), height: Int(size.y))
        let mapRect = pixels(metalView)
        for view in content.subviews where !view.isHidden && view.alphaValue > 0 {
            if view === metalView {
                ctx.draw(map, in: mapRect)
                continue
            }
            guard view.bounds.width >= 1, view.bounds.height >= 1, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let image = rep.cgImage { ctx.draw(image, in: pixels(view)) }
        }
        guard let image = ctx.makeImage() else { throw SnapshotError.noContext }
        let fromTop = CGRect(x: mapRect.minX, y: CGFloat(height) - mapRect.maxY, width: mapRect.width, height: mapRect.height)
        return (image, fromTop)
    }

    enum SnapshotError: Error {
        case noWindow, noContext
    }
}
