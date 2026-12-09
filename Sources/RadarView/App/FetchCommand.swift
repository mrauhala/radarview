import Foundation
import RadarData
import RadarModel
import Synchronization

/// `RadarView --fetch SOURCE SITE FROM TO DIRECTORY`: lists the volumes of one site between two UTC times
/// (yyyyMMddHHmm, inclusive) through RadarData's source, downloads them with `VolumeStore` (cache inside
/// DIRECTORY/.cache, removed afterwards) and leaves them in DIRECTORY under their archive file names.
/// A verification aid for fixtures; prints one line per file.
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
                guard let site = try await source.sites().first(where: { $0.id == siteID }) else {
                    FileHandle.standardError.write(Data("RadarView: --fetch: unknown site \(siteID)\n".utf8))
                    return
                }
                let references = try await source.volumes(site: site, in: DateInterval(start: from, end: to))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let cache = directory.appendingPathComponent(".cache", isDirectory: true)
                let store = VolumeStore(cacheDirectory: cache)
                for reference in references {
                    let local = try await store.localURL(for: reference)
                    let destination = directory.appendingPathComponent(reference.url.lastPathComponent)
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: local, to: destination)
                    print("\(destination.path) \(reference.byteCount.map { "\($0) B" } ?? "")")
                }
                try? FileManager.default.removeItem(at: cache)
                result.withLock { $0 = references.isEmpty ? 1 : 0 }
            } catch {
                FileHandle.standardError.write(Data("RadarView: --fetch: \(error.localizedDescription)\n".utf8))
            }
        }
        done.wait()
        return result.withLock { $0 }
    }
}
