import AVFoundation
import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RadarRender
import UniformTypeIdentifiers

// MARK: MCP (M7)

/// Image plumbing for the render tools: the caption band, encoding, scaling, GIF and MP4 writing, and contact
/// sheets. Pure CoreGraphics / ImageIO / AVFoundation; nothing here touches the viewer.
nonisolated enum MCPImaging {
    enum ImagingError: Error, LocalizedError {
        case failed(String)
        var errorDescription: String? {
            if case .failed(let what) = self { return "Image writing failed: \(what)" }
            return nil
        }
    }

    static let background = CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1)
    /// `background` as 8-bit sRGB (for mixing colours towards it).
    static let backgroundRGBA = RGBA8(UInt8((0.08 * 255).rounded()), UInt8((0.09 * 255).rounded()), UInt8((0.11 * 255).rounded()))

    static func context(width: Int, height: Int) throws -> CGContext {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ImagingError.failed("bitmap context \(width)×\(height)")
        }
        ctx.interpolationQuality = .high
        return ctx
    }

    /// Height of a caption band of `lines` lines at `scale`.
    static func bandHeight(lines: Int, scale: Double) -> Int {
        Int((Double(lines) * 17 + 12) * scale)
    }

    /// The scene image with a caption band under it (`lines`: text and whether bold). The scene image's height
    /// plus the band is the output height.
    static func captioned(_ scene: CGImage, lines: [(text: String, bold: Bool)], scale: Double) throws -> CGImage {
        let band = bandHeight(lines: lines.count, scale: scale)
        let width = scene.width, height = scene.height + band
        let ctx = try context(width: width, height: height)
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(scene, in: CGRect(x: 0, y: band, width: width, height: scene.height))
        ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.33, blue: 0.38, alpha: 1))
        ctx.fill(CGRect(x: 0, y: band - max(1, Int(scale)), width: width, height: max(1, Int(scale))))
        var y = Double(band) - (6 + 13) * scale
        for line in lines {
            draw(line.text, at: CGPoint(x: 8 * scale, y: y), size: 11.5 * scale, bold: line.bold,
                 color: line.bold ? CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1) : CGColor(srgbRed: 0.72, green: 0.75, blue: 0.8, alpha: 1),
                 maxWidth: Double(width) - 16 * scale, in: ctx)
            y -= 17 * scale
        }
        guard let image = ctx.makeImage() else { throw ImagingError.failed("caption") }
        return image
    }

    /// Width of `text` drawn at `size` (points = pixels here).
    static func textWidth(_ text: String, size: Double, bold: Bool) -> Double {
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    /// Caption lines that fit a band `width` pixels wide at `scale`: a line too long is broken where its parts
    /// are joined ("  |  " between viewports, " · " between credits), so no credit is cut off by the ellipsis.
    /// A single part longer than the width stays one line (and is truncated when drawn).
    static func wrap(_ lines: [(text: String, bold: Bool)], width: Int, scale: Double) -> [(text: String, bold: Bool)] {
        let maxWidth = Double(width) - 16 * scale, size = 11.5 * scale
        var out: [(text: String, bold: Bool)] = []
        for line in lines {
            guard textWidth(line.text, size: size, bold: line.bold) > maxWidth,
                  let separator = ["  |  ", " · "].first(where: { line.text.contains($0) }) else {
                out.append(line)
                continue
            }
            var current = ""
            for part in line.text.components(separatedBy: separator) {
                let joined = current.isEmpty ? part : current + separator + part
                if current.isEmpty || textWidth(joined, size: size, bold: line.bold) <= maxWidth {
                    current = joined
                } else {
                    out.append((current, line.bold))
                    current = part
                }
            }
            if !current.isEmpty { out.append((current, line.bold)) }
        }
        return out
    }

    /// The caption scale of an image `width` pixels wide.
    static func captionScale(width: Int) -> Double { max(1, min(2.5, Double(width) / 1000)) }

    /// One line of text (truncated with an ellipsis to `maxWidth`), baseline at `point`.
    static func draw(_ text: String, at point: CGPoint, size: Double, bold: Bool, color: CGColor, maxWidth: Double, in ctx: CGContext) {
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        if CTLineGetTypographicBounds(line, nil, nil, nil) > maxWidth {
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            line = CTLineCreateTruncatedLine(line, maxWidth, .end, ellipsis) ?? line
        }
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    /// `image` scaled so its longer side is at most `maxSide` (unchanged when already small enough).
    static func downscaled(_ image: CGImage, maxSide: Int) throws -> CGImage {
        let longer = max(image.width, image.height)
        guard longer > maxSide else { return image }
        let f = Double(maxSide) / Double(longer)
        let w = max(1, Int((Double(image.width) * f).rounded())), h = max(1, Int((Double(image.height) * f).rounded()))
        let ctx = try context(width: w, height: h)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw ImagingError.failed("scaling") }
        return out
    }

    static func encode(_ image: CGImage, type: UTType, quality: Double = 0.85) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ImagingError.failed("encoder \(type.identifier)")
        }
        var properties: [CFString: Any] = [:]
        if type == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImagingError.failed("encoding \(type.identifier)") }
        return data as Data
    }

    /// An animated GIF (looping) of `frames` at `fps`.
    static func gif(_ frames: [CGImage], fps: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames.count, nil) else {
            throw ImagingError.failed("GIF encoder")
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps,
                                                                kCGImagePropertyGIFUnclampedDelayTime: 1 / fps]] as CFDictionary
        for frame in frames { CGImageDestinationAddImage(destination, frame, frameProperties) }
        guard CGImageDestinationFinalize(destination) else { throw ImagingError.failed("GIF encoding") }
        return data as Data
    }

    /// An H.264 MP4 of `frames` at `fps`, written to `url` (which must not exist).
    static func mp4(_ frames: [CGImage], fps: Double, to url: URL) async throws {
        guard let first = frames.first else { throw ImagingError.failed("no frames") }
        let width = first.width & ~1, height = first.height & ~1
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(2_000_000, width * height * 4)],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw ImagingError.failed("MP4 input") }
        writer.add(input)
        guard writer.startWriting() else { throw ImagingError.failed("MP4: \(writer.error?.localizedDescription ?? "start")") }
        writer.startSession(atSourceTime: .zero)
        let timescale: Int32 = 600
        for (n, frame) in frames.enumerated() {
            if Task.isCancelled {
                writer.cancelWriting()
                throw CancellationError()
            }
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let pool = adaptor.pixelBufferPool else { throw ImagingError.failed("MP4 buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw ImagingError.failed("MP4 buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer), let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = CMTime(value: CMTimeValue(Double(n) * Double(timescale) / fps), timescale: timescale)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw ImagingError.failed("MP4 frame \(n): \(writer.error?.localizedDescription ?? "append")")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(Double(frames.count) * Double(timescale) / fps), timescale: timescale))
        await writer.finishWriting()
        if writer.status != .completed { throw ImagingError.failed("MP4: \(writer.error?.localizedDescription ?? "finish")") }
    }

    /// A grid of frames with a time label on each, at most `maxWidth` wide.
    static func contactSheet(_ tiles: [(image: CGImage, label: String)], columns: Int, maxWidth: Int, footer: [(text: String, bold: Bool)])
        throws -> CGImage {
        guard let first = tiles.first else { throw ImagingError.failed("no frames") }
        let gap = 4
        let tileWidth = (maxWidth - gap * (columns + 1)) / columns
        let tileHeight = Int(Double(tileWidth) * Double(first.image.height) / Double(first.image.width))
        // Labels scale with the tiles (15 pt at 560 px), so a 4-column sheet stays readable at 100 %.
        let labelSize = max(12.5, min(20, Double(tileWidth) / 37))
        let labelHeight = Int(labelSize * 1.6)
        let rows = (tiles.count + columns - 1) / columns
        let width = gap + columns * (tileWidth + gap)
        let height = gap + rows * (tileHeight + labelHeight + gap)
        let ctx = try context(width: width, height: height)
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (n, tile) in tiles.enumerated() {
            let col = n % columns, row = n / columns
            let x = gap + col * (tileWidth + gap)
            let top = height - gap - row * (tileHeight + labelHeight + gap)
            ctx.draw(tile.image, in: CGRect(x: x, y: top - labelHeight - tileHeight, width: tileWidth, height: tileHeight))
            draw(tile.label, at: CGPoint(x: Double(x) + 3, y: Double(top - labelHeight) + labelSize * 0.4), size: labelSize, bold: true,
                 color: CGColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1), maxWidth: Double(tileWidth) - 6, in: ctx)
        }
        guard let grid = ctx.makeImage() else { throw ImagingError.failed("contact sheet") }
        return try captioned(grid, lines: wrap(footer, width: width, scale: 1), scale: 1)
    }
}
