import AppKit
import RadarData

/// The custom-source configuration of this process (`CustomSourceConfiguration`: `sources.json` in RadarView's
/// Application Support folder, or the file `RADARVIEW_SOURCES_FILE` names): loaded into `CustomSourceRegistry.shared`
/// before any mode starts (window, `--fetch`, `--mcp`, `--live-demo`), watched while the app runs (a change is
/// reloaded within a few seconds; Settings ▸ Sources reloads at once), and its connections closed when the app quits.
enum CustomSourcesFile {
    static var url: URL { CustomSourceConfiguration.defaultURL() }

    /// Loads the file. Command-line modes print its problems on stderr (never any secret: there is none in it).
    @discardableResult
    static func load(reportProblems: Bool) -> CustomSourceConfiguration {
        let configuration = CustomSourceRegistry.shared.load(from: url)
        if reportProblems {
            for problem in configuration.problems {
                FileHandle.standardError.write(Data("RadarView: custom sources: \(problem)\n".utf8))
            }
        }
        return configuration
    }

    private static var timer: Timer?
    private static var stamp: FileStamp?
    private static var terminationObserver: (any NSObjectProtocol)?

    struct FileStamp: Equatable {
        var modified: Date?
        var size: Int?
        var exists: Bool
    }

    static func currentStamp() -> FileStamp {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return FileStamp(modified: attributes?[.modificationDate] as? Date, size: attributes?[.size] as? Int, exists: attributes != nil)
    }

    /// Polls the file's date and size every 3 s (robust against editors that replace the file and against a folder
    /// that does not exist yet) and reloads on a change; closes SSH connections when the app terminates.
    static func startWatching() {
        guard timer == nil else { return }
        stamp = currentStamp()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = currentStamp()
                guard now != stamp else { return }
                stamp = now
                load(reportProblems: false)
            }
        }
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                                     queue: .main) { _ in
            MainActor.assumeIsolated { closeConnections(waitingAtMost: 3) }
        }
    }

    /// Reloads now (after the settings wrote the file).
    @discardableResult
    static func reload() -> CustomSourceConfiguration {
        stamp = currentStamp()
        return load(reportProblems: false)
    }

    /// Ends kept-open SSH connections, waiting a little for them (process exit follows).
    static func closeConnections(waitingAtMost seconds: Double) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await CustomSourceRegistry.shared.closeConnections()
            done.signal()
        }
        _ = done.wait(timeout: .now() + seconds)
    }
}
