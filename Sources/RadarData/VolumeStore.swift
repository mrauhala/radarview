import Foundation
import Synchronization

/// Downloads volumes and keeps them in an on-disk cache.
///
/// Layout: `<cacheDirectory>/<sourceID>/<siteID>/<filename>`, by default under
/// `~/Library/Caches/RadarView/volumes`. A download streams into a hidden `.part` file next to its destination and
/// is renamed into place only when complete, so a partial file is never visible under the final name.
/// Concurrent requests for the same volume share one download; a caller that is cancelled stops waiting at
/// once, and the download itself is cancelled when nobody is waiting for it any more.
/// The cache is kept under `byteLimit` bytes of file content by evicting the least recently used files
/// (modification date, refreshed on every cache hit).
public actor VolumeStore {
    public static let shared = VolumeStore()

    public nonisolated let cacheDirectory: URL
    public nonisolated let byteLimit: Int
    nonisolated let session: URLSession
    /// The download path of a custom source (signed S3, SFTP) by source id; nil: a plain GET.
    nonisolated let transports: @Sendable (String) -> (any VolumeTransport)?

    /// Hidden temporary files older than this are leftovers from a crash and are deleted during eviction.
    static let stalePartAge: TimeInterval = 3600
    /// An eviction frees the cache down to this fraction of `byteLimit`: a full cache is otherwise rescanned (every
    /// file enumerated) after every download that pushes it over again.
    static let evictionLowWater = 0.9

    private final class Download {
        let generation: UInt64
        let progress: ProgressFanout
        var task: Task<Void, Never>?
        var waiters: [UInt64: CheckedContinuation<URL, any Error>] = [:]
        init(generation: UInt64, progress: ProgressFanout) {
            self.generation = generation
            self.progress = progress
        }
    }

    /// In-flight downloads keyed by destination path.
    private var downloads: [String: Download] = [:]
    private var nextID: UInt64 = 0
    /// Bytes in the cache as of the last eviction scan plus what was downloaded since; nil before the first
    /// scan. Eviction enumerates the whole cache, so it runs only when this estimate exceeds the limit
    /// (a multi-part volume finishes ~100 small downloads in a few seconds).
    private var estimatedBytes: Int?

    public init(cacheDirectory: URL? = nil, session: URLSession? = nil, byteLimit: Int = 20 << 30) {
        self.init(cacheDirectory: cacheDirectory, session: session, byteLimit: byteLimit,
                  transports: { CustomSourceRegistry.shared.transport(forSourceID: $0) })
    }

    init(cacheDirectory: URL?, session: URLSession?, byteLimit: Int,
         transports: @escaping @Sendable (String) -> (any VolumeTransport)?) {
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory()
        self.session = session ?? RadarHTTP.session
        self.byteLimit = max(0, byteLimit)
        self.transports = transports
    }

    /// `~/Library/Caches/RadarView/volumes` (`RADARVIEW_CACHE_DIR/volumes` when that is set).
    static func defaultCacheDirectory() -> URL {
        ListingDiskCache.cacheRoot().appendingPathComponent("volumes", isDirectory: true)
    }

    // MARK: - Public API

    /// Returns a local file URL, downloading if needed. Concurrent calls for the same reference share one download.
    ///
    /// Local-file references are returned unchanged. `progress` receives values in 0…1 on an arbitrary thread;
    /// it is called with 1 when the file is ready (immediately on a cache hit).
    public func localURL(for reference: VolumeReference,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        if reference.url.isFileURL {
            progress?(1)
            return reference.url
        }
        return try await fetch(url: reference.url, expectedBytes: reference.byteCount,
                               destination: cacheURL(for: reference), transport: transports(reference.sourceID), progress: progress)
    }

    /// Local file of one part of a multi-part volume, downloading it if needed (same sharing, cancellation and
    /// caching rules as `localURL(for:)`). Parts are cached next to single-file volumes of the same site.
    public func localURL(for part: VolumePart, of reference: VolumeReference,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        if part.url.isFileURL {
            progress?(1)
            return part.url
        }
        return try await fetch(url: part.url, expectedBytes: part.byteCount,
                               destination: cacheURL(for: part, of: reference), transport: transports(reference.sourceID),
                               progress: progress)
    }

    private func fetch(url: URL, expectedBytes: Int?, destination: URL, transport: (any VolumeTransport)?,
                       progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        if FileManager.default.fileExists(atPath: destination.path) {
            Self.touch(destination)
            progress?(1)
            return destination
        }
        try Task.checkCancellation()

        let key = destination.path
        let download = downloads[key] ?? startDownload(url: url, expectedBytes: expectedBytes, to: destination, key: key,
                                                       transport: transport)
        let generation = download.generation
        nextID += 1
        let waiterID = nextID
        if let progress { download.progress.add(waiterID, progress) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                // Runs synchronously on the actor before any suspension, so the entry is still the one above.
                guard !Task.isCancelled, let entry = downloads[key], entry.generation == generation else {
                    download.progress.remove(waiterID)
                    continuation.resume(throwing: CancellationError())
                    removeIfAbandoned(key: key, generation: generation)
                    return
                }
                entry.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, generation: generation, waiterID: waiterID) }
        }
    }

    /// True if the volume is available without a download (for a multi-part volume: every part).
    public func isCached(_ reference: VolumeReference) -> Bool {
        if reference.isMultiPart {
            return reference.parts.allSatisfy { part in
                FileManager.default.fileExists(atPath: part.url.isFileURL ? part.url.path : cacheURL(for: part, of: reference).path)
            }
        }
        if reference.url.isFileURL { return FileManager.default.fileExists(atPath: reference.url.path) }
        return FileManager.default.fileExists(atPath: cacheURL(for: reference).path)
    }

    /// Where a part of `reference` is (or would be) cached: `<source>/<site>/<file name>[.<revision>]`.
    public nonisolated func cacheURL(for part: VolumePart, of reference: VolumeReference) -> URL {
        var name = Self.pathComponent(part.url.lastPathComponent)
        if name == "unknown" || name.hasPrefix(".") {
            name = String(format: "%016llx", Self.fnv1a(part.url.absoluteString))
        }
        if let revision = part.revision, !revision.isEmpty {
            name += "." + String(format: "%016llx", Self.fnv1a(revision))
        }
        return cacheDirectory
            .appendingPathComponent(Self.pathComponent(reference.sourceID), isDirectory: true)
            .appendingPathComponent(Self.pathComponent(reference.siteID), isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    /// Where `reference` is (or would be) cached.
    public nonisolated func cacheURL(for reference: VolumeReference) -> URL {
        let source = Self.pathComponent(reference.sourceID)
        let site = Self.pathComponent(reference.siteID)
        var name = Self.pathComponent(reference.url.lastPathComponent)
        if name == "unknown" || name.hasPrefix(".") {
            name = String(format: "%016llx", Self.fnv1a(reference.id))
        }
        return cacheDirectory
            .appendingPathComponent(source, isDirectory: true)
            .appendingPathComponent(site, isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    /// Evicts least recently used files until the cache holds at most `byteLimit` bytes (then down to
    /// `evictionLowWater` of it).
    public func trim() {
        evict(protecting: [])
    }

    /// Deletes a cached download that turned out unreadable (damaged in an earlier session or download), so the
    /// next open downloads it again instead of failing on the same bytes. Only files inside the cache directory
    /// are touched, never the user's own files. Returns true when a file was deleted.
    @discardableResult
    public nonisolated func discardUnreadable(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let root = cacheDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard path.hasPrefix(root) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    // MARK: - Download bookkeeping

    private func startDownload(url: URL, expectedBytes expected: Int?, to destination: URL, key: String,
                               transport: (any VolumeTransport)?) -> Download {
        nextID += 1
        let generation = nextID
        let fanout = ProgressFanout()
        let entry = Download(generation: generation, progress: fanout)
        downloads[key] = entry
        let session = self.session
        entry.task = Task {
            let outcome: Result<Void, any Error>
            do {
                try await Self.download(url: url, to: destination, session: session,
                                        expectedBytes: expected, progress: fanout, transport: transport)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self.finish(key: key, generation: generation, destination: destination, outcome: outcome)
        }
        return entry
    }

    private func finish(key: String, generation: UInt64, destination: URL, outcome: Result<Void, any Error>) {
        guard let entry = downloads[key], entry.generation == generation else { return }
        downloads[key] = nil
        switch outcome {
        case .success:
            entry.progress.report(1, force: true)
            for continuation in entry.waiters.values { continuation.resume(returning: destination) }
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if let known = estimatedBytes, known + size <= byteLimit {
                estimatedBytes = known + size
            } else {
                evict(protecting: [destination.path])
            }
        case .failure(let error):
            for continuation in entry.waiters.values { continuation.resume(throwing: error) }
        }
        entry.waiters.removeAll()
    }

    private func cancelWaiter(key: String, generation: UInt64, waiterID: UInt64) {
        guard let entry = downloads[key], entry.generation == generation,
              let continuation = entry.waiters.removeValue(forKey: waiterID) else { return }
        entry.progress.remove(waiterID)
        continuation.resume(throwing: CancellationError())
        removeIfAbandoned(key: key, generation: generation)
    }

    /// Cancels a download nobody waits for any more.
    private func removeIfAbandoned(key: String, generation: UInt64) {
        guard let entry = downloads[key], entry.generation == generation, entry.waiters.isEmpty else { return }
        entry.task?.cancel()
        downloads[key] = nil
    }

    // MARK: - Transfer

    /// Streams `url` into a temporary file beside `destination` (through `transport` when given) and renames it into
    /// place.
    @concurrent
    static func download(url: URL, to destination: URL, session: URLSession,
                         expectedBytes: Int?, progress: ProgressFanout, transport: (any VolumeTransport)? = nil) async throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw RadarDataError.fileSystem(path: directory.path, reason: error.localizedDescription)
        }
        let partURL = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).part")
        guard fileManager.createFile(atPath: partURL.path, contents: nil) else {
            throw RadarDataError.fileSystem(path: partURL.path, reason: "cannot create temporary file")
        }
        var moved = false
        defer { if !moved { try? fileManager.removeItem(at: partURL) } }

        if let transport {
            try await transport.download(url, to: partURL, expectedBytes: expectedBytes, progress: progress)
        } else {
            try await transfer(url: url, to: partURL, session: session, expectedBytes: expectedBytes, progress: progress)
        }
        try Task.checkCancellation()
        // rename(2) is atomic within a volume and replaces any file that appeared meanwhile.
        guard rename(partURL.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            throw RadarDataError.fileSystem(path: destination.path, reason: "cannot move download into place: \(reason)")
        }
        moved = true
    }

    /// A plain GET streamed into `partURL`.
    private static func transfer(url: URL, to partURL: URL, session: URLSession, expectedBytes: Int?,
                                 progress: ProgressFanout) async throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: partURL)
        } catch {
            throw RadarDataError.fileSystem(path: partURL.path, reason: error.localizedDescription)
        }
        var request = URLRequest(url: url)
        request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let transfer = StreamingTransfer(handle: handle, url: url, expectedBytes: expectedBytes, progress: progress)
        do {
            try await transfer.run(session: session, request: request)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

    // MARK: - Eviction

    private func evict(protecting protected: Set<String>) {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fileManager.enumerator(at: cacheDirectory, includingPropertiesForKeys: keys,
                                                      options: [], errorHandler: { _, _ in true }) else { return }
        struct Item { var url: URL; var size: Int; var date: Date }
        var items: [Item] = []
        var total = 0
        let now = Date()
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let date = values.contentModificationDate ?? .distantPast
            if url.lastPathComponent.hasPrefix(".") {
                // In-flight downloads keep writing, so only old temporary files are leftovers.
                if url.pathExtension == "part", now.timeIntervalSince(date) > Self.stalePartAge {
                    try? fileManager.removeItem(at: url)
                }
                continue
            }
            let size = values.fileSize ?? 0
            total += size
            items.append(Item(url: url, size: size, date: date))
        }
        defer { estimatedBytes = total }
        guard total > byteLimit else { return }
        let target = Int(Double(byteLimit) * Self.evictionLowWater)
        items.sort { $0.date < $1.date }
        for item in items where total > target {
            if protected.contains(item.url.path) { continue }
            if (try? fileManager.removeItem(at: item.url)) != nil { total -= item.size }
        }
    }

    // MARK: - Helpers

    static func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// A safe single path component: `[A-Za-z0-9._-]`, other characters replaced by `_`.
    static func pathComponent(_ text: String) -> String {
        let mapped = String(text.unicodeScalars.map { scalar -> Character in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", "-": Character(scalar)
            default: "_"
            }
        }.prefix(200))
        if mapped.isEmpty || mapped.allSatisfy({ $0 == "." }) { return "unknown" }
        return mapped
    }

    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

// MARK: - Progress fan-out

/// Forwards download progress to every caller waiting for the same download.
final class ProgressFanout: Sendable {
    private struct State {
        var handlers: [UInt64: @Sendable (Double) -> Void] = [:]
        var last: Double = -1
    }
    private let state = Mutex(State())

    func add(_ id: UInt64, _ handler: @escaping @Sendable (Double) -> Void) {
        state.withLock { $0.handlers[id] = handler }
    }

    func remove(_ id: UInt64) {
        _ = state.withLock { $0.handlers.removeValue(forKey: id) }
    }

    /// Reports `fraction` (clamped to 0…1) if it moved by at least half a percent since the last report.
    func report(_ fraction: Double, force: Bool = false) {
        let value = min(1, max(0, fraction))
        let handlers: [@Sendable (Double) -> Void] = state.withLock { state in
            guard force || value - state.last >= 0.005 else { return [] }
            state.last = value
            return Array(state.handlers.values)
        }
        for handler in handlers { handler(value) }
    }
}

// MARK: - Streaming transfer

/// One data task whose body is written straight to a file handle, with progress and status checking.
final class StreamingTransfer: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var handle: FileHandle
        var continuation: CheckedContinuation<Void, any Error>?
        var status: Int?
        var expected: Int64
        var received: Int64 = 0
        var errorBody = Data()
        var writeError: (any Error)?
    }
    private let state: Mutex<State>
    private let url: URL
    private let progress: ProgressFanout
    /// Signed requests: a redirect is not followed (its 3xx is reported), so credentials never reach another host.
    private let refusesRedirects: Bool

    init(handle: FileHandle, url: URL, expectedBytes: Int?, progress: ProgressFanout, refusesRedirects: Bool = false) {
        state = Mutex(State(handle: handle, expected: Int64(expectedBytes ?? 0)))
        self.url = url
        self.progress = progress
        self.refusesRedirects = refusesRedirects
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(refusesRedirects ? nil : request)
    }

    func run(session: URLSession, request: URLRequest) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { $0.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        state.withLock { state in
            state.status = (response as? HTTPURLResponse)?.statusCode
            if response.expectedContentLength > 0 { state.expected = response.expectedContentLength }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (fraction, failed): (Double?, Bool) = state.withLock { state in
            guard let status = state.status, (200..<300).contains(status) else {
                if state.errorBody.count < 4096 { state.errorBody.append(data.prefix(4096 - state.errorBody.count)) }
                return (nil, false)
            }
            guard state.writeError == nil else { return (nil, true) }
            do {
                try state.handle.write(contentsOf: data)
            } catch {
                state.writeError = error
                return (nil, true)
            }
            state.received += Int64(data.count)
            guard state.expected > 0 else { return (nil, false) }
            return (Double(state.received) / Double(state.expected), false)
        }
        if failed { dataTask.cancel() }
        if let fraction { progress.report(min(fraction, 0.999)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, outcome): (CheckedContinuation<Void, any Error>?, Result<Void, any Error>) = state.withLock { state in
            let continuation = state.continuation
            state.continuation = nil
            if let writeError = state.writeError {
                return (continuation, .failure(RadarDataError.fileSystem(path: "download of \(url.lastPathComponent)",
                                                                        reason: writeError.localizedDescription)))
            }
            if let error {
                if (error as? URLError)?.code == .cancelled { return (continuation, .failure(CancellationError())) }
                return (continuation, .failure(error))
            }
            guard let status = state.status else {
                return (continuation, .failure(RadarDataError.invalidResponse(url: url, reason: "not an HTTP response")))
            }
            guard (200..<300).contains(status) else {
                return (continuation, .failure(RadarDataError.httpStatus(code: status, url: url,
                                                                         detail: RadarHTTP.excerpt(state.errorBody))))
            }
            if let response = task.response, response.expectedContentLength > 0,
               state.received < response.expectedContentLength {
                return (continuation, .failure(RadarDataError.invalidResponse(
                    url: url, reason: "truncated: \(state.received) of \(response.expectedContentLength) bytes")))
            }
            return (continuation, .success(()))
        }
        continuation?.resume(with: outcome)
    }
}
