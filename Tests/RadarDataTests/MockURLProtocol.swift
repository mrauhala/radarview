import Foundation
import Synchronization
@testable import RadarData

/// A scripted HTTP response for `MockURLProtocol`.
struct MockResponse: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var chunks: [Data] = []
    /// Pause before each chunk.
    var chunkDelay: Duration = .zero
    /// Fail with a network error after this many chunks instead of finishing.
    var failAfterChunks: Int?
    /// Hold the transfer before chunk `gateIndex` until the gate is released (or the request is stopped).
    var gate: Gate?
    var gateIndex = 0
    /// Fail at once with this error (offline, DNS) instead of answering.
    var error: URLError.Code?

    static func failure(_ code: URLError.Code) -> MockResponse {
        var response = MockResponse()
        response.error = code
        return response
    }

    static func body(_ data: Data, chunks count: Int = 1, delay: Duration = .zero, contentLength: Bool = true) -> MockResponse {
        let size = max(1, (data.count + count - 1) / max(1, count))
        let pieces = stride(from: 0, to: data.count, by: size).map { data.subdata(in: $0..<min($0 + size, data.count)) }
        var response = MockResponse(chunks: pieces, chunkDelay: delay)
        if contentLength { response.headers["Content-Length"] = String(data.count) }
        return response
    }

    static func text(_ text: String, status: Int = 200) -> MockResponse {
        MockResponse.body(Data(text.utf8)).with(status: status)
    }

    func with(status: Int) -> MockResponse {
        var copy = self
        copy.status = status
        return copy
    }
}

/// A count tests await: `wait(for:)` returns once `increment()` has brought it to `n`, or when the waiting task is
/// cancelled (a test's time limit). No clock: on a loaded machine it waits for the event itself, however long.
final class AsyncCounter: Sendable {
    private struct State {
        var count = 0
        var waiters: [UUID: (n: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    }
    private let state = Mutex(State())

    var value: Int { state.withLock { $0.count } }

    func increment() {
        let due = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.count += 1
            let ready = s.waiters.filter { $0.value.n <= s.count }
            for key in ready.keys { s.waiters[key] = nil }
            return ready.values.map(\.continuation)
        }
        for c in due { c.resume() }
    }

    func wait(for n: Int) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now = state.withLock { s -> Bool in
                    if s.count >= n || Task.isCancelled { return true }
                    s.waiters[id] = (n, c)
                    return false
                }
                if now { c.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.continuation.resume()
        }
    }
}

/// A latch the test opens to let a held transfer continue. `held` counts the transfers that have reached it.
final class Gate: Sendable {
    private let state = Mutex(false)
    let held = AsyncCounter()
    func release() { state.withLock { $0 = true } }
    var isOpen: Bool { state.withLock { $0 } }
}

/// Counts and records requests, thread-safely, and the most transfers that were under way at once.
final class RequestLog: Sendable {
    private let state = Mutex<[URLRequest]>([])
    private let stops = Mutex(0)
    private let flight = Mutex((now: 0, most: 0))

    func record(_ request: URLRequest) { state.withLock { $0.append(request) } }
    func recordStop() { stops.withLock { $0 += 1 } }
    var requests: [URLRequest] { state.withLock { $0 } }
    var count: Int { state.withLock { $0.count } }
    var stopCount: Int { stops.withLock { $0 } }

    /// A transfer started (`startLoading`) or ended (before the client hears that it finished, failed or stopped,
    /// so a client that starts the next one on that news never overlaps it).
    func began() { flight.withLock { $0.now += 1; $0.most = max($0.most, $0.now) } }
    func ended() { flight.withLock { $0.now -= 1 } }
    var mostInFlight: Int { flight.withLock { $0.most } }
}

/// URLProtocol that serves scripted responses per host. Each test registers a unique host, so tests can run
/// in parallel without seeing each other's handlers.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> MockResponse

    private static let handlers = Mutex<[String: (Handler, RequestLog)]>([:])
    private let stopped = Mutex(false)

    /// Registers a handler for a fresh host and returns the host and its request log.
    static func register(_ handler: @escaping Handler) -> (host: String, log: RequestLog) {
        let host = "mock-\(UUID().uuidString.lowercased()).test"
        let log = RequestLog()
        handlers.withLock { $0[host] = (handler, log) }
        return (host, log)
    }

    /// A session that routes every request through this protocol.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let (handler, log) = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        log.record(request)
        log.began()
        let response = handler(request)
        if let code = response.error {
            log.ended()
            client?.urlProtocol(self, didFailWithError: URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: url]))
            return
        }
        Thread.detachNewThread { [self] in
            guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1",
                                             headerFields: response.headers) else { log.ended(); return }
            if stopped.withLock({ $0 }) { log.recordStop(); log.ended(); return }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            for (index, chunk) in response.chunks.enumerated() {
                if response.chunkDelay > .zero { Thread.sleep(forTimeInterval: response.chunkDelay.seconds) }
                if let gate = response.gate, index == response.gateIndex {
                    gate.held.increment()
                    while !gate.isOpen, !stopped.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.005) }
                }
                if stopped.withLock({ $0 }) { log.recordStop(); log.ended(); return }
                if let failAfter = response.failAfterChunks, index >= failAfter {
                    log.ended()
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    return
                }
                client?.urlProtocol(self, didLoad: chunk)
            }
            log.ended()
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

extension Duration {
    var seconds: Double {
        let (s, attoseconds) = components
        return Double(s) + Double(attoseconds) * 1e-18
    }
}

/// Polls `condition` until it holds or `timeout` passes.
func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Waits until `condition` holds, for a state the test has made certain (a transfer held at a gate, so its bytes can
/// only settle), however long a loaded machine takes; returns early only when the task is cancelled (time limit).
func until(_ condition: @Sendable () async -> Bool) async {
    while !(await condition()), !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// A fresh, empty temporary directory.
func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("RadarDataTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Deterministic test bytes.
func testBytes(_ count: Int, seed: UInt8 = 7) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}
