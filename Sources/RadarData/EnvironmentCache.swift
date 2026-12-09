import Foundation
import RadarCore
import Synchronization

/// The environment layer's disk cache: extracted values only (ERA5 tiles, provider profiles, parsed soundings,
/// station lists), never raw downloads. Files live under `~/Library/Caches/RadarView/environment/<provider>/…`,
/// keyed by relative paths the providers build; a small in-memory front keeps the most recent entries.
///
/// Entries are written atomically. An entry's age is its file's modification time; providers decide what is final
/// (ERA5 tiles, old soundings) and what is refetched after a while (ERA5T after 90 days, live MEPS after an hour).
public final class EnvironmentCache: Sendable {
    /// `~/Library/Caches/RadarView/environment`.
    public static let defaultDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("RadarView", isDirectory: true).appendingPathComponent("environment", isDirectory: true)
    }()

    public static let shared = EnvironmentCache(directory: defaultDirectory)

    /// Nil: memory only (tests, or a cache that could not be created).
    public let directory: URL?
    private let memoryLimit: Int
    private struct Entry: Sendable {
        var data: Data
        var stored: Date
    }
    private let memory = Mutex<(entries: [String: Entry], order: [String])>(([:], []))

    public init(directory: URL?, memoryLimit: Int = 256) {
        self.directory = directory
        self.memoryLimit = max(8, memoryLimit)
    }

    /// The entry at `key` when it is younger than `maxAge` (nil: any age).
    public func data(_ key: String, maxAge: TimeInterval? = nil, now: Date = Date()) -> Data? {
        if let entry = memory.withLock({ $0.entries[key] }) {
            if let maxAge, now.timeIntervalSince(entry.stored) > maxAge { return nil }
            return entry.data
        }
        guard let url = fileURL(key), let data = try? Data(contentsOf: url) else { return nil }
        let stored = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
        if let maxAge, now.timeIntervalSince(stored) > maxAge { return nil }
        remember(key, Entry(data: data, stored: stored))
        return data
    }

    /// When the entry at `key` was stored, if it exists.
    public func storedDate(_ key: String) -> Date? {
        if let entry = memory.withLock({ $0.entries[key] }) { return entry.stored }
        guard let url = fileURL(key) else { return nil }
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Stores `data` at `key` (memory always; disk when the cache has a directory). Disk failures are ignored: the
    /// cache is an optimisation.
    public func store(_ data: Data, _ key: String, now: Date = Date()) {
        remember(key, Entry(data: data, stored: now))
        guard let url = fileURL(key) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
    }

    public func remove(_ key: String) {
        memory.withLock { state in
            state.entries[key] = nil
            state.order.removeAll { $0 == key }
        }
        if let url = fileURL(key) { try? FileManager.default.removeItem(at: url) }
    }

    /// A Codable value at `key` (JSON).
    func value<T: Decodable>(_ type: T.Type, _ key: String, maxAge: TimeInterval? = nil, now: Date = Date()) -> T? {
        guard let data = data(key, maxAge: maxAge, now: now) else { return nil }
        return try? Self.decoder.decode(T.self, from: data)
    }

    func storeValue<T: Encodable>(_ value: T, _ key: String, now: Date = Date()) {
        guard let data = try? Self.encoder.encode(value) else { return }
        store(data, key, now: now)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }()

    /// Keys are relative paths of safe components ("era5/2009/06/28/15/61_23.bin"); anything else is refused.
    private func fileURL(_ key: String) -> URL? {
        guard let directory else { return nil }
        let parts = key.split(separator: "/")
        guard !parts.isEmpty, parts.allSatisfy({ part in
            part != "." && part != ".." && part.allSatisfy { $0.isLetter || $0.isNumber || "-_.+".contains($0) }
        }) else { return nil }
        return parts.reduce(directory) { $0.appendingPathComponent(String($1)) }
    }

    private func remember(_ key: String, _ entry: Entry) {
        memory.withLock { state in
            if state.entries.updateValue(entry, forKey: key) == nil { state.order.append(key) }
            while state.order.count > memoryLimit {
                let old = state.order.removeFirst()
                state.entries[old] = nil
            }
        }
    }
}

/// Runs `work` over `items` with at most `limit` running at once, returning results in input order. The first
/// error cancels the rest and is rethrown.
func boundedConcurrentMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int,
                                                    _ work: @escaping @Sendable (T) async throws -> R) async throws -> [R] {
    guard !items.isEmpty else { return [] }
    var results = [R?](repeating: nil, count: items.count)
    try await withThrowingTaskGroup(of: (Int, R).self) { group in
        var next = 0
        for _ in 0..<min(max(1, limit), items.count) {
            let i = next, item = items[i]
            group.addTask { (i, try await work(item)) }
            next += 1
        }
        while let (i, result) = try await group.next() {
            results[i] = result
            if next < items.count {
                let j = next, item = items[j]
                group.addTask { (j, try await work(item)) }
                next += 1
            }
        }
    }
    return results.compactMap { $0 }
}
