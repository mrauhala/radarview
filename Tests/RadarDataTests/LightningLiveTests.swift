import Foundation
import Testing
@testable import RadarData

/// Against the real FMI WFS. Off by default; run with `RADARVIEW_LIVE_TESTS=1 swift test --filter LightningLive`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_TESTS"] == "1"), .serialized)
struct LightningLiveTests {
    /// Regression: the trombi case of 2026-08-16 (5-min bins labelled by their start, `[start, start + 5 min)`).
    @Test func trombiTimeline() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = FMILightningSource(cacheDirectory: directory)
        let data = try await source.strokes(in: TrombiCase.area.boundingBox, during: TrombiCase.interval)
        let summary = LightningSummary.compute(data, area: TrombiCase.area)
        let active = summary.bins.filter { $0.counts.total > 0 }
            .map { "\(UTC.iso8601($0.start).dropFirst(11).prefix(5)) \($0.counts.total)/\($0.counts.cloudToGround)" }
        print("LIVE lightning 12 km of 61.365N 23.41E: \(summary.totals.total) strokes (\(summary.totals.cloudToGround) CG); "
              + "bins total/CG: \(active.joined(separator: ", "))")
        #expect(data.coverage == .covered)
        #expect(summary.firstActiveBin?.start == utcDate(2026, 8, 16, 13, 15))
        #expect(summary.peakBin?.start == utcDate(2026, 8, 16, 13, 40))
        #expect(summary.peakBin?.counts.total == 81)
        #expect(summary.peakBin?.counts.cloudToGround == 14)
        #expect(data.strokes.contains { $0.locationAccuracyKm != nil && $0.multiplicity != nil })
    }
}
