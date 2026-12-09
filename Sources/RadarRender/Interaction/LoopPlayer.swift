import Foundation

/// Loop playback that steps by real time: each frame is held for its real time gap to the next frame
/// divided by `speed` (scan times are irregular and gaps should look like gaps), clamped so a missing hour
/// does not freeze the loop. The newest frame dwells. Rock mode runs back and forth.
public struct LoopPlayer: Hashable, Sendable {
    public enum Mode: String, Hashable, Sendable, Codable {
        case loop
        case rock
    }

    public var mode: Mode
    /// Seconds of data per wall-clock second.
    public var speed: Double
    /// Extra hold on the newest frame (wall seconds).
    public var dwell: TimeInterval
    public var minimumHold: TimeInterval
    public var maximumHold: TimeInterval

    /// Frame shown, as an index into the loop's frames.
    public private(set) var position = 0
    /// +1 forwards, −1 backwards (rock mode).
    public private(set) var direction = 1
    /// Wall time spent on the current frame.
    public private(set) var elapsed: TimeInterval = 0

    /// Speed steps for the speed control (data minutes per second: 5, 10, 20, 40, 80, 160).
    public static let speeds: [Double] = [300, 600, 1200, 2400, 4800, 9600]
    public static let defaultSpeed = 1200.0

    public init(mode: Mode = .loop, speed: Double = LoopPlayer.defaultSpeed, dwell: TimeInterval = 1.0,
                minimumHold: TimeInterval = 0.06, maximumHold: TimeInterval = 1.5) {
        self.mode = mode
        self.speed = speed
        self.dwell = dwell
        self.minimumHold = minimumHold
        self.maximumHold = maximumHold
    }

    /// Restarts on frame `index` going forwards.
    public mutating func start(at index: Int) {
        position = max(0, index)
        direction = 1
        elapsed = 0
    }

    /// How long frame `index` is shown before the next step, going in `direction`.
    public func hold(of index: Int, direction: Int, times: [Date]) -> TimeInterval {
        let last = times.count - 1
        guard last > 0, times.indices.contains(index) else { return .infinity }
        if index == last && direction > 0 { return max(dwell, minimumHold) }
        let neighbour = index + (direction > 0 ? 1 : -1)
        guard times.indices.contains(neighbour) else { return minimumHold }
        let gap = abs(times[neighbour].timeIntervalSince(times[index]))
        return min(maximumHold, max(minimumHold, gap / max(1, speed)))
    }

    /// Advances the clock by `wall` seconds over frames at `times` (ascending) and returns the frame to show.
    public mutating func advance(by wall: TimeInterval, times: [Date]) -> Int {
        let count = times.count
        guard count > 1 else {
            position = 0
            return 0
        }
        if position >= count { position = count - 1 }
        elapsed += max(0, wall)
        var guardSteps = 4 * count + 8
        while guardSteps > 0 {
            let h = hold(of: position, direction: direction, times: times)
            guard elapsed >= h else { break }
            elapsed -= h
            step(count: count)
            guardSteps -= 1
        }
        if guardSteps == 0 { elapsed = 0 }
        return position
    }

    private mutating func step(count: Int) {
        let last = count - 1
        switch mode {
        case .loop:
            position = position >= last ? 0 : position + 1
            direction = 1
        case .rock:
            if direction > 0 {
                if position >= last { direction = -1; position = max(0, last - 1) } else { position += 1 }
            } else {
                if position <= 0 { direction = 1; position = min(last, 1) } else { position -= 1 }
            }
        }
    }

    /// One wall-clock cycle through the loop (for display and tests).
    public func cycleDuration(times: [Date]) -> TimeInterval {
        guard times.count > 1 else { return 0 }
        var copy = self
        copy.start(at: 0)
        var total: TimeInterval = 0
        let steps = mode == .loop ? times.count : 2 * (times.count - 1)
        for _ in 0..<steps {
            let h = copy.hold(of: copy.position, direction: copy.direction, times: times)
            total += h
            copy.step(count: times.count)
        }
        return total
    }
}

/// The loop range: the newest `length` frames of the loaded volumes.
public struct LoopRange: Hashable, Sendable {
    /// Number of frames; nil = all loaded.
    public var length: Int?

    public init(length: Int? = nil) { self.length = length }

    /// Indices (ascending) into a list of `count` frames.
    public func indices(count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let n = min(count, max(2, length ?? count))
        return (count - n)..<count
    }

    /// `[` shortens (never below 2 frames), `]` lengthens (up to all).
    public func adjusted(by delta: Int, count: Int) -> LoopRange {
        let current = length.map { min($0, count) } ?? count
        let next = current + delta
        if next >= count { return LoopRange(length: nil) }
        return LoopRange(length: max(2, next))
    }
}
