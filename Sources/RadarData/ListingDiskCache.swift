import Foundation

/// Listings of past days of remote custom sources, and the sites their listings showed, kept on disk between
/// sessions under `~/Library/Caches/RadarView/listings/<source id>/` (an archive's past does not change, and a flat
/// day folder of tens of thousands of files takes seconds and megabytes to list). Each file names its own key, so a
/// changed source definition (another host, bucket or folder) never reads an old listing; names read back are
/// checked like fresh ones. At most `maximumFiles` listings are kept per source, the oldest go first.
///
/// `RADARVIEW_CACHE_DIR` moves this cache and the volume cache (`<dir>/listings`, `<dir>/volumes`), for scripted runs
/// that must leave the user's caches alone.
public final class ListingDiskCache: Sendable {
    public let directory: URL
    let maximumFiles: Int

    public init(directory: URL, maximumFiles: Int = 2000) {
        self.directory = directory
        self.maximumFiles = maximumFiles
    }

    /// `~/Library/Caches/RadarView` (or `RADARVIEW_CACHE_DIR`).
    public static func cacheRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["RADARVIEW_CACHE_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("RadarView", isDirectory: true)
    }

    public static let standard = ListingDiskCache(directory: cacheRoot().appendingPathComponent("listings", isDirectory: true))

    private struct Stored: Codable {
        var key: String
        var names: [String]
        /// -1: unknown size.
        var sizes: [Int]
        var directories: [Bool]
    }

    private struct StoredSites: Codable {
        var key: String
        var codes: [String]
    }

    private func file(_ sourceID: String, _ key: String, suffix: String) -> URL {
        directory.appendingPathComponent(sourceID, isDirectory: true)
            .appendingPathComponent(String(format: "%016llx", VolumeStore.fnv1a(key)) + suffix)
    }

    func entries(sourceID: String, key: String) -> [ArchiveEntry]? {
        guard let data = try? Data(contentsOf: file(sourceID, key, suffix: ".json")),
              let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.key == key,
              stored.names.count == stored.sizes.count, stored.names.count == stored.directories.count else { return nil }
        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(stored.names.count)
        for (i, name) in stored.names.enumerated() where S3Archive.isPlainName(name) {
            entries.append(ArchiveEntry(name: name, size: stored.sizes[i] < 0 ? nil : stored.sizes[i], isDirectory: stored.directories[i]))
        }
        return entries
    }

    func store(_ entries: [ArchiveEntry], sourceID: String, key: String) {
        let stored = Stored(key: key, names: entries.map(\.name), sizes: entries.map { $0.size ?? -1 },
                            directories: entries.map(\.isDirectory))
        write(stored, to: file(sourceID, key, suffix: ".json"))
        trim(sourceID)
    }

    /// Site codes a source's listings have shown (any day), for its radar list before anything is listed.
    func sites(sourceID: String, key: String) -> [String]? {
        guard let data = try? Data(contentsOf: file(sourceID, key, suffix: ".sites")),
              let stored = try? JSONDecoder().decode(StoredSites.self, from: data), stored.key == key else { return nil }
        return stored.codes.filter { $0.wholeMatch(of: CustomSourceDefinition.sitePattern) != nil }
    }

    func storeSites(_ codes: [String], sourceID: String, key: String) {
        write(StoredSites(key: key, codes: codes), to: file(sourceID, key, suffix: ".sites"))
    }

    private func write(_ value: some Encodable, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
    }

    private func trim(_ sourceID: String) {
        let folder = directory.appendingPathComponent(sourceID, isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
            .filter({ $0.pathExtension == "json" }), files.count > maximumFiles else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maximumFiles * 9 / 10) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
