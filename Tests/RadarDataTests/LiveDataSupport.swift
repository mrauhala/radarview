import Foundation
import Synchronization
import Testing
@testable import RadarData

/// Paths of the repository's `Fixtures/` (HDF5 samples are not checked in; text fixtures are).
enum DataFixtures {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    static func url(_ path: String) -> URL { root.appendingPathComponent(path) }
    static func data(_ path: String) throws -> Data { try Data(contentsOf: url(path)) }
    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }

    /// All HDF5 files of a fixture directory whose name contains every fragment.
    static func files(_ directory: String, containing fragments: [String] = []) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url(directory).path)) ?? []
        return names.filter { name in name.hasSuffix(".h5") && fragments.allSatisfy { name.contains($0) } }
            .sorted().map { url(directory).appendingPathComponent($0) }
    }

    static var hasHDF5: Bool {
        !files("fmi").isEmpty && !files("ord").isEmpty && !files("dwd").isEmpty
    }

    /// `key size` lines of an ORD listing fixture as objects under `base`.
    static func ordObjects(_ site: String, base: String = "https://s3.r1.cloud.eumetsat.int/openradar-24h/") throws -> [ORDObject] {
        let text = String(decoding: try data("ord/listings/\(site).keys"), as: UTF8.self)
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count == 2, let key = ORDKey(key: String(fields[0])), let url = URL(string: base + fields[0]) else { return nil }
            return ORDObject(key: key, url: url, size: Int(fields[1]), etag: nil, lastModified: nil)
        }
    }
}

func utcDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)) ?? .distantPast
}

func queryItem(_ request: URLRequest, _ name: String) -> String? {
    guard let url = request.url else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

/// A ListObjectsV2 page for `(key, size)` rows.
func s3Listing(_ rows: [(String, Int)], truncatedWith token: String? = nil) -> String {
    let contents = rows.map { "<Contents><Key>\($0.0)</Key><Size>\($0.1)</Size><ETag>&quot;e\($0.1)&quot;</ETag></Contents>" }.joined()
    let tokenXML = token.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
    return """
    <?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">\
    \(tokenXML)<IsTruncated>\(token != nil)</IsTruncated>\(contents)</ListBucketResult>
    """
}

/// Thread-safe value box for tests.
final class Box<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value { state.withLock { $0 } }
    func update<R: Sendable>(_ body: (inout Value) -> R) -> R { state.withLock { body(&$0) } }
}

/// A clock whose sleeps return at once and advance `now`.
func instantClock(start: Date) -> (FeedClock, Box<Date>) {
    let now = Box(start)
    let clock = FeedClock(now: { now.value }, sleep: { seconds in
        try Task.checkCancellation()
        now.update { $0 = $0.addingTimeInterval(max(0, seconds)) }
        await Task.yield()
    })
    return (clock, now)
}

/// Collects events until `stop` says so (or `limit` events), then cancels the stream.
func collect(_ stream: AsyncThrowingStream<FeedEvent, any Error>, limit: Int = 500,
             until stop: @escaping ([FeedEvent]) -> Bool) async throws -> [FeedEvent] {
    var events: [FeedEvent] = []
    for try await event in stream {
        events.append(event)
        if stop(events) || events.count >= limit { break }
    }
    return events
}
