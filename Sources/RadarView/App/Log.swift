import OSLog

/// Unified logging: `log stream --predicate 'subsystem == "net.radarview.app"'`.
enum Log {
    nonisolated static let app = Logger(subsystem: "net.radarview.app", category: "app")
    nonisolated static let load = Logger(subsystem: "net.radarview.app", category: "load")
    nonisolated static let render = Logger(subsystem: "net.radarview.app", category: "render")
}
