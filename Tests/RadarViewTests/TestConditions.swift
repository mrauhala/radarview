import Foundation
import Metal
import Testing

/// What a test needs that a machine may lack: a Metal device (GitHub's macOS runners have none) and sample files under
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
    /// A Metal device, as `RenderContext()` needs.
    static let hasMetal = MTLCreateSystemDefaultDevice() != nil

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
        .enabled(if: TestConditions.hasMetal, "needs a Metal device (GitHub's macOS runners have none)")
    }

    /// Runs only when every file is present under `Fixtures/`.
    nonisolated static func requiresFixtures(_ paths: String...) -> Self {
        .enabled(if: TestConditions.missing(paths).isEmpty, "needs Fixtures/\(paths.joined(separator: ", Fixtures/"))")
    }
}
