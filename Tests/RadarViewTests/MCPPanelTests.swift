import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import Testing
@testable import RadarView

/// The panels over MCP (the waterspout case's agent concluded there was no hodograph): vad_profile and environment
/// with `image` return the window's VAD panel (hodograph, time–height) and environment panel (skew-T, hodograph) as
/// PNGs; session_status says when the viewer's environment waits for a click and how to load it without one.
@MainActor @Suite(.serialized, .timeLimit(.minutes(8)))
struct MCPPanelTests {
    static func images(_ r: ToolResult) -> [Data] {
        r.content.compactMap { if case .image(let d, _) = $0 { d } else { nil } }
    }

    @Test func panelImagesAndTheEnvironmentWaitingForConsent() async throws {
        let url = MCPGapTests.fixtures.appendingPathComponent("fmi-supercell-2009/200906281500_fikuo_PVOL.h5")
        guard FileManager.default.fileExists(atPath: url.path), let (box, model) = try MCPFollowUpTests.makeBox() else { return }
        box.waitLimit = 900   // the analysis in a debug build
        // "Ask" with a costly model: the viewer's case waits at the prompt bar.
        model.environment.preferences.policy = .ask
        model.environment.planner = { EnvironmentStoreTests.plan($0, cheap: false) }
        model.environment.fetcher = { plan, soundings, _ in
            var d = EnvironmentStoreTests.data(plan, soundings: soundings)
            d.hourly = [EnvironmentStoreTests.profile(at: EnvironmentStoreTests.t0)].compactMap { $0 }
            return d
        }
        _ = try MCPQueueTests.load(url, into: model)
        model.refreshEnvironment()
        // Generous: the target runs on the main actor, which the full parallel suite can block for a minute.
        let deadline = Date().addingTimeInterval(240)
        while model.environmentCase?.status != .awaitingConsent, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let waiting = box.environmentStatus()["not_loaded"]?.stringValue ?? ""
        #expect(waiting.hasPrefix("awaiting consent") && waiting.contains("environment without lat/lon"),
                "\(waiting); status \(String(describing: model.environmentCase?.status))")

        let vad = try await box.vadProfile(MCPArguments(["image": true]), .detached())
        let vadPath = try #require(vad.structured?["image"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: vadPath) && vadPath.hasSuffix("-vad.png"))
        #expect(Self.images(vad).first?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]), "the panel inline as PNG")
        #expect(vad.content.contains { if case .resourceLink = $0 { true } else { false } })
        // Without image: numbers only, as before.
        #expect(Self.images(try await box.vadProfile(MCPArguments([:]), .detached())).isEmpty)

        // The loaded radar's case: fetched, applied and drawn.
        let environment = try await box.environmentTool(MCPArguments(["image": true, "soundings": false]), .detached())
        #expect(environment.structured?["applied_to_viewer"] == true)
        let environmentPath = try #require(environment.structured?["image"]?.stringValue, "\(String(describing: environment.structured))")
        #expect(FileManager.default.fileExists(atPath: environmentPath) && Self.images(environment).count == 1)
        #expect(box.environmentStatus()["not_loaded"] == nil, "loaded now")
        // A point: not the viewer's case, so no panel; the result says which call draws it.
        let point = try await box.environmentTool(MCPArguments(["lat": 62.9, "lon": 27.4, "time": "2009-06-28T15:00Z", "image": true,
                                                                 "soundings": false]), .detached())
        #expect(Self.images(point).isEmpty && point.structured?["image_note"]?.stringValue?.contains("without lat/lon") == true)
    }
}
