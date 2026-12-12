import Foundation

/// A custom source on a local directory tree (an archive mounted as a file system). Files are read in place:
/// references carry file URLs, which `VolumeStore` returns unchanged and never deletes.
struct LocalArchive: ArchiveBackend {
    let root: URL

    var listingConcurrency: Int { 4 }
    var narrowsByPrefix: Bool { false }
    var isRemote: Bool { false }
    var transport: (any VolumeTransport)? { nil }
    func close() async {}

    func directoryURL(_ directory: String) -> URL {
        directory.isEmpty ? root : root.appendingPathComponent(directory, isDirectory: true)
    }

    func list(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry] {
        let url = directoryURL(directory)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) { return [] }
            throw RadarDataError.fileSystem(path: url.path, reason: error.localizedDescription)
        }
        return contents.compactMap { item in
            let name = item.lastPathComponent
            guard S3Archive.isPlainName(name), namePrefix.isEmpty || name.hasPrefix(namePrefix) else { return nil }
            // A symbolic link counts as what it points to.
            let values = try? item.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            return ArchiveEntry(name: name, size: isDirectory ? nil : values?.fileSize, isDirectory: isDirectory)
        }
    }

    func fileURL(directory: String, name: String, day: Date) -> URL? {
        guard S3Archive.isPlainName(name) else { return nil }
        return directoryURL(directory).appendingPathComponent(name, isDirectory: false)
    }
}
