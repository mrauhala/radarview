import Testing

extension Trait where Self == ConditionTrait {
    /// Runs only with a Metal device: without one the test is reported as skipped, not passed (before, such tests
    /// returned early and counted as passes). GitHub's macOS runners have none, and CI skips this target anyway.
    static var requiresMetal: Self {
        .enabled(if: PPIRenderTests.context != nil, "needs a Metal device (GitHub's macOS runners have none)")
    }
}

/// Waits until `condition` holds, for a state the test has made certain (tiles queued in the background), however long
/// a loaded machine takes; returns early only when the test is cancelled (its `.timeLimit`).
func until(_ condition: () async -> Bool) async {
    while !(await condition()), !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(10))
    }
}
