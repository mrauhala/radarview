import Foundation
import Synchronization

/// Counters written from Metal completion handlers and read by the UI. Lock-free.
public final class RenderStatistics: Sendable {
    private let completed = Atomic<UInt64>(0)
    private let gpuTimeBits = Atomic<UInt64>(0)
    private let gpuTimeAverageBits = Atomic<UInt64>(0)

    public init() {}

    /// Frames whose GPU work has finished.
    public var framesCompleted: UInt64 { completed.load(ordering: .acquiring) }

    /// GPU time of the last completed frame, milliseconds.
    public var lastGPUTime: Double { Double(bitPattern: gpuTimeBits.load(ordering: .relaxed)) }

    /// Exponential moving average of the GPU time, milliseconds.
    public var averageGPUTime: Double { Double(bitPattern: gpuTimeAverageBits.load(ordering: .relaxed)) }

    func frameCompleted(gpuMilliseconds: Double) {
        gpuTimeBits.store(gpuMilliseconds.bitPattern, ordering: .relaxed)
        let previous = Double(bitPattern: gpuTimeAverageBits.load(ordering: .relaxed))
        let average = previous == 0 ? gpuMilliseconds : previous * 0.9 + gpuMilliseconds * 0.1
        gpuTimeAverageBits.store(average.bitPattern, ordering: .relaxed)
        completed.add(1, ordering: .releasing)
    }
}
