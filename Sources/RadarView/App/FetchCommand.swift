import Foundation
import RadarData
import RadarModel
import Synchronization

/// `RadarView --fetch SOURCE SITE FROM TO DIRECTORY`: lists the volumes of one site between two UTC times
/// (yyyyMMddHHmm, inclusive) through RadarData's source, downloads them with `VolumeStore` (cache inside
/// DIRECTORY/.cache, removed afterwards) and leaves them in DIRECTORY under their archive file names (every part of a
/// multi-part volume). SOURCE may be a custom source of sources.json (`RADARVIEW_SOURCES_FILE` names another file);
/// files of a local directory source are copied, never moved. A verification aid for fixtures; prints one line per file.
enum FetchCommand {
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 5 else {
            RenderPNGCommand.printError("RadarView: --fetch SOURCE SITE FROM TO DIRECTORY (times yyyyMMddHHmm UTC)")
            return 2
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmm"
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        guard let source = RadarSources.source(id: arguments[0]),
              let from = formatter.date(from: arguments[2]), let to = formatter.date(from: arguments[3]), from <= to else {
            RenderPNGCommand.printError("RadarView: --fetch: unknown source or bad times")
            return 2
        }
        let directory = URL(fileURLWithPath: arguments[4], isDirectory: true)
        let siteID = arguments[1]
        let result = Mutex<Int32>(1)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            do {
                guard let site = try await site(siteID, of: source) else {
                    FileHandle.standardError.write(Data("RadarView: --fetch: unknown site \(siteID)\n".utf8))
                    return
                }
                let references = try await source.volumes(site: site, in: DateInterval(start: from, end: to))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let cache = directory.appendingPathComponent(".cache", isDirectory: true)
                let store = VolumeStore(cacheDirectory: cache)
                defer { try? FileManager.default.removeItem(at: cache) }
                var missing = 0
                for reference in references {
                    let fetched = try await store.fetchParts(of: reference)
                    missing += fetched.missing.count
                    for file in fetched.files {
                        let destination = directory.appendingPathComponent(file.part.url.lastPathComponent)
                        try place(file.url, at: destination, cache: cache)
                        print("\(destination.path) \(file.part.byteCount.map { "\($0) B" } ?? "")")
                    }
                }
                if missing > 0 { FileHandle.standardError.write(Data("RadarView: --fetch: \(missing) file(s) not found\n".utf8)) }
                result.withLock { $0 = references.isEmpty ? 1 : 0 }
            } catch {
                FileHandle.standardError.write(Data("RadarView: --fetch: \(RadarErrorText.describe(error))\n".utf8))
            }
        }
        done.wait()
        // SSH connections of custom sources end with the command.
        CustomSourcesFile.closeConnections(waitingAtMost: 5)
        return result.withLock { $0 }
    }

    /// The site with this id (any case). A custom source without a site table that cannot list its sites (no
    /// recent data, or listing not allowed) is asked for the code as given.
    nonisolated static func site(_ id: String, of source: any RadarSource) async throws -> RadarSite? {
        do {
            if let site = try await source.sites().first(where: { $0.id.lowercased() == id.lowercased() }) { return site }
        } catch {
            guard let custom = source as? CustomRadarSource, !custom.hasSiteTable else { throw error }
        }
        return (source as? CustomRadarSource)?.assumedSite(id)
    }

    /// Moves a downloaded file out of the cache; a file outside it (a local source's own) is copied.
    nonisolated static func place(_ file: URL, at destination: URL, cache: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        let inCache = file.standardizedFileURL.path.hasPrefix(cache.standardizedFileURL.path + "/")
        if inCache {
            try FileManager.default.moveItem(at: file, to: destination)
        } else {
            try FileManager.default.copyItem(at: file.resolvingSymlinksInPath(), to: destination)
        }
    }
}
