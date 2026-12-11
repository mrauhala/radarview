import Foundation
import Metal
import RadarRender
import Testing

/// What a test needs that a machine may lack: a working Metal render context (GitHub's macOS runners cannot make one) and sample files under
/// `<repo>/Fixtures` (not all committed). A test without them is reported as skipped, with the reason, not as passed:
/// before, such tests returned early and counted as passes, so CI was green while the model, MCP and saved-view tests
/// never ran there.
///
/// Conditions are evaluated outside the main actor, so a fixture is named by its path under `Fixtures/` (a test's own
/// `static let` URL is main-actor isolated in this target).
nonisolated enum TestConditions {
    /// The repository root.
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    /// Whether a `RenderContext` can be made: a Metal device and the compiled shader library. GitHub's macOS runners
    /// report a device, but a plain `swift build` there has no `default.metallib`, so the device alone is not enough.
    static let hasMetal = (try? RenderContext()) != nil

    /// `Fixtures/<path>`.
    static func fixture(_ path: String) -> URL { root.appendingPathComponent("Fixtures").appendingPathComponent(path) }

    /// The paths under `Fixtures/` that are missing.
    static func missing(_ paths: [String]) -> [String] {
        paths.filter { !FileManager.default.fileExists(atPath: fixture($0).path) }
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs only with a Metal device (a `RenderContext`, a `ViewerModel`, `MCPFollowUpTests.makeBox()`).
    nonisolated static var requiresMetal: Self {
        .enabled(if: TestConditions.hasMetal, "needs a Metal device and the shader library (GitHub's macOS runners cannot make a render context)")
    }

    /// Runs only when every file is present under `Fixtures/`.
    nonisolated static func requiresFixtures(_ paths: String...) -> Self {
        .enabled(if: TestConditions.missing(paths).isEmpty, "needs Fixtures/\(paths.joined(separator: ", Fixtures/"))")
    }
}
