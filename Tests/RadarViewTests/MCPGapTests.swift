import Foundation
@testable import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

// MARK: MCP (M7)

/// Gaps found in the waterspout case (FMI Vihti, 24 Aug 2023): the VVP radius hint, column_history's detail levels and
/// the lightning legend's coverage.
@MainActor @Suite(.serialized, .timeLimit(.minutes(10)))
struct MCPGapTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    // MARK: local_wind_profile

    /// Layers rejected for a narrow azimuth span get the smallest radius that would span 15° at that range: a filled
    /// circle needs R·sin((15° + beam)/2) (6.3 km at 45 km), a partly filled one more in proportion to the widest span
    /// seen; nil when no layer failed for the span.
    @Test func smallestRadiusForTheAzimuthSpan() {
        func result(_ spans: [Double], range: Double = 45_000) -> LocalVVP.Result {
            LocalVVP.Result(centre: LatLon(latitude: 60.195, longitude: 24.86), radius: 6000, groundRange: range, azimuth: 120,
                            meridianConvergence: 0, layers: [],
                            rejected: spans.map { LocalVVP.RejectedLayer(bottom: 0, top: 500, gates: 300, azimuthSpan: $0, reason: "span") },
                            velocityQuantities: [], notes: [])
        }
        // The waterspout case: 12–14° with 6 km at 45 km.
        let hint = MCPToolbox.smallestVVPRadius(result([12, 13.5, 14]), radius: 6000, minimumSpan: 15, beamWidth: 1)
        #expect(hint == 6500, "\(String(describing: hint))")
        // Echo filling half the circle's width (7°): about twice the radius.
        #expect(MCPToolbox.smallestVVPRadius(result([7]), radius: 6000, minimumSpan: 15, beamWidth: 1) == 13_000)
        // Farther out a filled circle must be larger.
        #expect(MCPToolbox.smallestVVPRadius(result([14], range: 100_000), radius: 6000, minimumSpan: 15, beamWidth: 1) == 14_000)
        #expect(MCPToolbox.smallestVVPRadius(result([20]), radius: 6000, minimumSpan: 15, beamWidth: 1) == nil)
        #expect(MCPToolbox.smallestVVPRadius(result([]), radius: 6000, minimumSpan: 15, beamWidth: 1) == nil)
    }

    /// ASHR at the waterspout couplet (14:00, 0.7°, 44.7 km): the kernel is already the smallest (3 rays × 3 gates,
    /// 2.3 × 1.5 km), larger than the couplet's 2-gate outbound peak, which the 3×3 median then removes.
    @Test func shearKernelAtTheCoupletsRange() {
        let k = LLSDShear.kernel(range: 44_750, rayWidth: 1, rangeStep: 500)
        #expect(k.rays == 3 && k.bins == 3)
        #expect(abs(k.across - 2343) < 5 && k.along == 1500)
        // Nearer the radar the 2.5 km length sets it; 125 m gates: 7 bins.
        #expect(LLSDShear.kernel(range: 20_000, rayWidth: 1, rangeStep: 125).rays == 7)
        #expect(LLSDShear.kernel(range: 20_000, rayWidth: 1, rangeStep: 125).bins == 7)
    }

    // MARK: column_history

    /// detail "table" (the default) keeps the summary, the time × elevation table, first_echo_aloft and the edge values
    /// in short (count, first, last, value − inner range) and drops the per-sweep records (the waterspout case's call
    /// returned over 25 000 tokens) and the list of edge values (about half of Helsinki's 42 000 characters); "full"
    /// keeps them; "summary" drops the table too.
    @Test(.requiresMetal,
          .requiresFixtures("fmi-supercell-2009/200906281440_fikuo_PVOL.h5", "fmi-supercell-2009/200906281445_fikuo_PVOL.h5",
                            "fmi-supercell-2009/200906281450_fikuo_PVOL.h5"))
    func columnHistoryDetailLevels() async throws {
        let urls = ["200906281440", "200906281445", "200906281450"].map {
            Self.fixtures.appendingPathComponent("fmi-supercell-2009/\($0)_fikuo_PVOL.h5")
        }
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        for url in urls { _ = try MCPQueueTests.load(url, into: model) }
        func run(_ detail: String?) async throws -> (JSONValue, Int) {
            var o: [String: JSONValue] = ["lat": 63.30, "lon": 27.25, "radius_km": 5]
            if let detail { o["detail"] = .string(detail) }
            let r = try await box.columnHistory(MCPArguments(.object(o)), .detached())
            let text = r.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
            return (r.structured ?? .null, text.utf8.count)
        }
        let (table, tableBytes) = try await run(nil)
        let (full, fullBytes) = try await run("full")
        let (summary, summaryBytes) = try await run("summary")
        #expect(table["detail"] == "table" && table["table"] != nil && table["volumes"] == nil && table["edge"]?["values"] == nil)
        // The short form agrees with the list it stands for.
        let values = try #require(full["edge"]?["values"]?.arrayValue)
        let edge = try #require(table["edge"])
        #expect(!values.isEmpty && edge["count"]?.intValue == values.count && full["edge"]?["count"]?.intValue == values.count)
        #expect(edge["first"] == values.first?["time"] && edge["last"] == values.last?["time"] && edge["more"] != nil)
        let changes = values.compactMap { v in v["value"]?.doubleValue.flatMap { a in v["inner_value"]?.doubleValue.map { a - $0 } } }
        let range = (edge["value_minus_inner"]?.arrayValue ?? []).compactMap { $0.doubleValue }
        #expect(range.count == 2 && abs(range[0] - (changes.min() ?? .nan)) < 0.11 && abs(range[1] - (changes.max() ?? .nan)) < 0.11,
                "\(range)")
        #expect(edge["inner_none"]?.intValue == values.count - changes.count)
        #expect(table["first_echo_aloft"] != nil, "first_echo_aloft is kept (null when none)")
        #expect(full["volumes"]?.arrayValue?.count == 3 && full["edge"]?["values"] != nil)
        #expect(summary["table"] == nil && summary["volumes"] == nil && summary["edge"]?["values"] == nil && summary["summary"] != nil)
        #expect(summary["edge"]?["count"] == edge["count"] && summary["edge"]?["first"] == edge["first"])
        #expect(summaryBytes < tableBytes && tableBytes * 2 < fullBytes, "\(summaryBytes) < \(tableBytes) ≪ \(fullBytes)")
    }

    // MARK: Lightning legend

    /// Strokes from nowhere; coverage as FMI's.
    final class FMIRegions: LightningSource, @unchecked Sendable {
        let id = "fake", name = "Fake", attribution = "Lightning: fake (test)"
        var servedRegion: LatLonBox { FMILightningSource.shared.servedRegion }
        var coreRegion: LatLonBox { FMILightningSource.shared.coreRegion }
        var retention: SourceRetention { FMILightningSource.shared.retention }
        func coverage(of box: LatLonBox) -> ObservationCoverage { FMILightningSource.shared.coverage(of: box) }
        func strokes(in box: LatLonBox, during interval: DateInterval) async throws -> LightningData {
            LightningData(sourceID: id, attribution: attribution, box: box, interval: interval, coverage: coverage(of: box), strokes: [])
        }
    }

    /// The legend's "(partial coverage)" is about the map shown, by the test lightning_summary makes for its area:
    /// Vihti's fetched area (300 km) reaches south of FMI's core network (58.5 N), a view of Helsinki does not.
    @Test(.requiresMetal, .requiresFixtures("fmi/202612081800_fivih_PVOL.h5"))
    func lightningLegendCoverageIsTheViewsCoverage() async throws {
        let url = Self.fixtures.appendingPathComponent("fmi/202612081800_fivih_PVOL.h5")
        let context = try RenderContext()
        let model = ViewerModel(context: context, persists: false)
        model.setDrawable(size: SIMD2(1200, 900), scale: 1)
        _ = try MCPQueueTests.load(url, into: model)
        // The fake strokes are put in place directly, not through the overlay's fetch task: that runs at utility
        // priority and, beside the full suite's analyses, waited over two minutes for a thread (merged tree, 10 Dec).
        let source = FMIRegions()
        model.lightning.source = source
        model.lightning.shown = true
        let request = try #require(model.lightningRequest())
        model.installLightning(try await source.strokes(in: request.box, during: request.interval), request: request, fetchedAt: Date())
        let data = try #require(model.lightning.data)
        if case .partial = data.coverage {} else { Issue.record("the fetched area is partly outside the core: \(data.coverage)") }
        func legend(lat: Double, lon: Double, rangeKm: Double) throws -> String {
            let r = model.rect(0)
            model.viewports[0].camera = Camera(centre: GeoPoint(latitude: lat, longitude: lon),
                                               metresPerPixel: rangeKm * 1000 / (Double(min(r.width, r.height)) / 2))
            return try #require(model.lightningLayer(0)).legend
        }
        let helsinki = try legend(lat: 60.2, lon: 24.9, rangeKm: 12)
        #expect(!helsinki.contains("partial"), "\(helsinki)")
        #expect(FMILightningSource.shared.coverage(of: LatLonBox(centre: LatLon(latitude: 60.2, longitude: 24.9), radiusKm: 12)) == .covered,
                "lightning_summary's verdict for the same area")
        let gulf = try legend(lat: 58.6, lon: 24.0, rangeKm: 40)
        #expect(gulf.contains("(partial coverage)"), "\(gulf)")
        model.toggleLightning()
    }
}
