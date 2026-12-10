import AppKit
import RadarRender

/// The timeline strip above the status bar: one tick per loaded volume at its real time, the loop range,
/// the current position and the loop state. Click or drag scrubs (to the nearest volume, never waiting:
/// every loaded volume is resident); scrolling over it scrubs too.
final class TimelineView: NSView {
    static let height: CGFloat = 30

    struct State: Equatable {
        var times: [Date] = []
        var current: Int?
        var loop: Range<Int> = 0..<0
        var isPlaying = false
        var mode: LoopPlayer.Mode = .loop
        var speed: Double = LoopPlayer.defaultSpeed
    }

    var state = State() {
        didSet { if state != oldValue { needsDisplay = true } }
    }
    /// Called with the index of the volume to show.
    var onScrub: ((Int) -> Void)?

    private var scrollAccumulator = 0.0
    private let leftWidth: CGFloat = 158

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private static let small: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor,
    ]

    /// The right end: the span ("3 volumes · 10 min") and, at the edge, the loop state ("❚❚ 20 min/s"), measured so
    /// that they never overlap; the track ends where they begin (at least 150 pt from the edge).
    func rightLabels() -> (span: (text: String, frame: NSRect)?, loop: (text: String, frame: NSRect)) {
        let symbol = state.isPlaying ? (state.mode == .rock ? "⇄" : "▶") : "❚❚"
        let loopText = "\(symbol) \(Presentation.loopSpeed(state.speed))"
        let loopSize = (loopText as NSString).size(withAttributes: Self.small)
        let loop = NSRect(x: bounds.width - loopSize.width - 10, y: (bounds.height - loopSize.height) / 2,
                          width: loopSize.width, height: loopSize.height)
        guard let (a, b) = span, b > a else { return (nil, (loopText, loop)) }
        let minutes = Int((b.timeIntervalSince(a) / 60).rounded())
        let spanText = "\(state.times.count) volumes · \(minutes) min"
        let spanSize = (spanText as NSString).size(withAttributes: Self.small)
        let spanFrame = NSRect(x: loop.minX - 12 - spanSize.width, y: (bounds.height - spanSize.height) / 2,
                               width: spanSize.width, height: spanSize.height)
        return ((spanText, spanFrame), (loopText, loop))
    }

    private var rightWidth: CGFloat {
        let labels = rightLabels()
        return max(150, bounds.width - (labels.span?.frame.minX ?? labels.loop.frame.minX) + 8)
    }

    private var track: NSRect {
        NSRect(x: leftWidth, y: 0, width: max(10, bounds.width - leftWidth - rightWidth), height: bounds.height)
    }

    private var span: (Date, Date)? {
        guard let first = state.times.first, let last = state.times.last else { return nil }
        return (first, last)
    }

    private func x(_ t: Date) -> CGFloat {
        let r = track.insetBy(dx: 8, dy: 0)
        guard let (a, b) = span, b > a else { return r.midX }
        return r.minX + CGFloat(t.timeIntervalSince(a) / b.timeIntervalSince(a)) * r.width
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.085, green: 0.09, blue: 0.105, alpha: 1).setFill()
        bounds.fill()
        NSColor(white: 0, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        let small = Self.small
        let strong: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        guard !state.times.isEmpty else {
            ("No volumes loaded" as NSString).draw(at: NSPoint(x: 10, y: 8), withAttributes: small)
            return
        }
        let midY = bounds.height / 2 + 1
        // Current date and time, left.
        if let c = state.current, state.times.indices.contains(c) {
            (Presentation.utcStamp(state.times[c]) as NSString).draw(at: NSPoint(x: 10, y: 8), withAttributes: strong)
        }
        // Loop range.
        let loop = state.loop.clamped(to: 0..<state.times.count)
        if loop.count > 1 {
            let x0 = x(state.times[loop.lowerBound]) - 4, x1 = x(state.times[loop.upperBound - 1]) + 4
            NSColor(srgbRed: 0.29, green: 0.45, blue: 0.7, alpha: 0.28).setFill()
            NSBezierPath(roundedRect: NSRect(x: x0, y: midY - 7, width: x1 - x0, height: 14), xRadius: 3, yRadius: 3).fill()
        }
        // Axis and ticks.
        let r = track.insetBy(dx: 8, dy: 0)
        NSColor(white: 1, alpha: 0.18).setFill()
        NSRect(x: r.minX, y: midY - 0.5, width: r.width, height: 1).fill()
        for (i, t) in state.times.enumerated() {
            let inLoop = loop.contains(i)
            NSColor(white: 1, alpha: inLoop ? 0.75 : 0.35).setFill()
            NSRect(x: x(t).rounded() - 0.5, y: midY - 5, width: 1, height: 10).fill()
        }
        // Dates: at the ends of a span that crosses midnight (UTC), and a dashed line at each midnight in it.
        if let (a, b) = span, b > a, !Self.utc.isDate(a, inSameDayAs: b) {
            let tiny: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            var day = Self.utc.startOfDay(for: a)
            var lastLabelEnd = -CGFloat.infinity
            func label(_ date: Date, at px: CGFloat, alignRight: Bool = false) {
                let text = Self.dayFormatter.string(from: date) as NSString
                let w = text.size(withAttributes: tiny).width
                let x0 = alignRight ? px - w - 2 : px + 2
                guard x0 > lastLabelEnd + 4 else { return }
                text.draw(at: NSPoint(x: x0, y: -1), withAttributes: tiny)
                lastLabelEnd = x0 + w
            }
            label(a, at: r.minX - 2)
            while let next = Self.utc.date(byAdding: .day, value: 1, to: day), next <= b {
                day = next
                let px = x(day).rounded() + 0.5
                let dash = NSBezierPath()
                dash.move(to: NSPoint(x: px, y: 2))
                dash.line(to: NSPoint(x: px, y: bounds.height - 2))
                dash.setLineDash([2, 2], count: 2, phase: 0)
                NSColor(white: 1, alpha: 0.4).setStroke()
                dash.stroke()
                label(day, at: px)
            }
            label(b, at: r.maxX + 2, alignRight: true)
        }
        // Current position.
        if let c = state.current, state.times.indices.contains(c) {
            let cx = x(state.times[c]).rounded()
            NSColor(srgbRed: 1, green: 0.85, blue: 0.4, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: cx - 2, y: midY - 9, width: 4, height: 18), xRadius: 1.5, yRadius: 1.5).fill()
        }
        // The span, then the loop state at the right edge.
        let right = rightLabels()
        if let span = right.span { (span.text as NSString).draw(at: span.frame.origin, withAttributes: small) }
        (right.loop.text as NSString).draw(at: right.loop.frame.origin, withAttributes: small)
    }

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: Scrubbing

    private func nearestIndex(toX px: CGFloat) -> Int? {
        guard !state.times.isEmpty else { return nil }
        return state.times.indices.min { abs(x(state.times[$0]) - px) < abs(x(state.times[$1]) - px) }
    }

    override func mouseDown(with event: NSEvent) {
        scrub(event)
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            scrub(next)
        }
    }

    private func scrub(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let i = nearestIndex(toX: p.x), i != state.current { onScrub?(i) }
    }

    override func scrollWheel(with event: NSEvent) {
        let d = Double(abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY)
        let step = event.hasPreciseScrollingDeltas ? 24.0 : 1.0
        scrollAccumulator += event.isDirectionInvertedFromDevice ? -d : d
        guard abs(scrollAccumulator) >= step, let current = state.current else { return }
        let delta = Int(scrollAccumulator / step)
        scrollAccumulator -= Double(delta) * step
        let next = max(0, min(state.times.count - 1, current + delta))
        if next != current { onScrub?(next) }
    }
}
