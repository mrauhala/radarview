import Foundation
import Synchronization
import Testing
@testable import RadarMCP

/// A test's wait that took too long (the tests never wait unboundedly: a hung server fails the test instead).
struct TimedOut: Error, CustomStringConvertible {
    var what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Runs `body` and returns what it returns, however long that takes: no clock of its own (a fixed limit failed on a
/// slow runner while the event was certain), the suite's `.timeLimit` is the hang guard. When the test is cancelled
/// (that limit) it fails with `TimedOut`, and the body, which runs in a task of its own, is cancelled and abandoned, so
/// even an await that ignores cancellation (a task's `value`) cannot hang the test.
func bounded<T: Sendable>(_ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let wait = BoundedWait<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            guard wait.start(continuation) else {
                continuation.resume(throwing: TimedOut(what: what))
                return
            }
            wait.run(Task {
                let result: Result<T, any Error>
                do { result = .success(try await body()) } catch { result = .failure(error) }
                wait.finish()?.resume(with: result)
            })
        }
    } onCancel: {
        wait.finish(cancelling: true)?.resume(throwing: TimedOut(what: what))
    }
}

/// The state of one `bounded` wait: its continuation (resumed once) and the body's task.
final class BoundedWait<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var work: Task<Void, Never>?
        var done = false
    }
    private let state = Mutex(State())

    /// False when the wait was cancelled before it started.
    func start(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
        state.withLock { s in
            if s.done { return false }
            s.continuation = continuation
            return true
        }
    }

    func run(_ work: Task<Void, Never>) {
        let cancel = state.withLock { s -> Bool in
            s.work = work
            return s.done
        }
        if cancel { work.cancel() }
    }

    /// The continuation to resume, the first time only; `cancelling` also cancels the body.
    func finish(cancelling: Bool = false) -> CheckedContinuation<T, any Error>? {
        let (continuation, work) = state.withLock { s -> (CheckedContinuation<T, any Error>?, Task<Void, Never>?) in
            defer {
                s.continuation = nil
                s.done = true
            }
            return (s.continuation, s.work)
        }
        if cancelling { work?.cancel() }
        return continuation
    }
}


/// A fresh directory for a socket, short enough for `sun_path` (104 bytes) and never the app's real
/// `~/Library/Application Support/RadarView/mcp.sock`, which a running RadarView may be serving.
func temporarySocketDirectory() throws -> URL {
    var template = Array("/tmp/rmcp-XXXXXX".utf8CString)
    guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) else {
        throw UnixSocket.SocketError.system("mkdtemp", errno)
    }
    let url = URL(fileURLWithPath: String(cString: made), isDirectory: true)
    #expect(!url.path.contains("Application Support"))
    return url
}

/// Drives an `MCPServer` over a `MemoryTransport` and collects what it writes.
private final class Harness: @unchecked Sendable {
    let transport = MemoryTransport()
    let server: MCPServer
    private var iterator: AsyncStream<Data>.AsyncIterator
    let runTask: Task<Void, Never>

    init(tools: [MCPTool], prompts: [MCPPrompt] = [], queueLimit: Duration = .seconds(60)) {
        server = MCPServer(info: ServerInfo(name: "test", title: "Test", version: "0"), instructions: "Use the tools.",
                           tools: tools, prompts: prompts, queueLimit: queueLimit)
        iterator = transport.outgoing.makeAsyncIterator()
        let server = self.server, transport = self.transport
        runTask = Task { await server.run(transport) }
    }

    func send(_ message: JSONValue) { transport.deliver(message) }

    /// The next message the server wrote; fails at the time limit instead of waiting for ever.
    func next() async throws -> JSONValue {
        let box = IteratorBox(iterator)
        let data = try await bounded("a server message") { await box.next() }
        iterator = box.iterator
        guard let data else { throw TimedOut(what: "a server message (the server closed its output)") }
        return try JSONValue.parse(data)
    }

    /// Ends the client's side and waits (bounded) until the server's `run()` has returned.
    func finish() async throws {
        transport.finishInput()
        let task = runTask
        try await bounded("the server to finish") { await task.value }
    }

    /// Reads messages until the response to `id`, returning it and the notifications before it.
    func response(to id: Int) async throws -> (JSONValue, [JSONValue]) {
        var notes: [JSONValue] = []
        while true {
            let m = try await next()
            if m["id"] == .number(Double(id)) { return (m, notes) }
            notes.append(m)
        }
    }

    func initialize(version: String = "2025-06-18") async throws -> JSONValue {
        send(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
            "protocolVersion": .string(version), "capabilities": [:], "clientInfo": ["name": "tests", "version": "1"],
        ]])
        let (r, _) = try await response(to: 0)
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return r
    }

    func call(_ id: Int, _ name: String, _ arguments: JSONValue, progressToken: JSONValue? = nil) {
        var params: [String: JSONValue] = ["name": .string(name), "arguments": arguments]
        if let progressToken { params["_meta"] = ["progressToken": progressToken] }
        send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": "tools/call", "params": .object(params)])
    }
}

/// Moves an iterator into a child task and back.
private final class IteratorBox: @unchecked Sendable {
    var iterator: AsyncStream<Data>.AsyncIterator
    init(_ iterator: AsyncStream<Data>.AsyncIterator) { self.iterator = iterator }
    func next() async -> Data? { await iterator.next() }
}

private let echo = MCPTool(
    name: "echo", title: "Echo", description: "Echoes a word.",
    inputSchema: Schema.object(["word": Schema.string("A word", maxLength: 20)], required: ["word"]),
    outputSchema: Schema.object(["word": Schema.string("The word")]),
    annotations: .reading
) { arguments, context in
    await context.progress(1, of: 2, "half")
    await context.progress(2, of: 2, "done")
    let word = arguments["word"]?.stringValue ?? ""
    if word == "fail" { throw ToolFailure("The word \"fail\" cannot be echoed.") }
    return .data("Echoed.", ["word": .string(word)])
}

/// Sleeps until cancelled (for the cancellation test).
private let slow = MCPTool(
    name: "slow", title: "Slow", description: "Waits.", inputSchema: Schema.object([:]), annotations: .reading
) { _, context in
    while true {
        try context.checkCancellation()
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// A tool that runs until cancelled, counting its starts and the cancellations it saw (one per test: tests run in
/// parallel).
private final class Stubborn: Sendable {
    let started = Mutex(0)
    let cancelled = Mutex(0)
    var tool: MCPTool {
        MCPTool(name: "stubborn", title: "Stubborn", description: "Works until cancelled.", inputSchema: Schema.object([:]),
                annotations: .reading) { [self] _, context in
            started.withLock { $0 += 1 }
            do {
                while true {
                    try context.checkCancellation()
                    try await Task.sleep(for: .milliseconds(10))
                }
            } catch {
                cancelled.withLock { $0 += 1 }
                throw error
            }
        }
    }
}

/// Reports "step 1 of 4" and then works until cancelled, holding the gate.
private let busy = MCPTool(
    name: "busy", title: "Busy", description: "Works.", inputSchema: Schema.object([:]), annotations: .reading
) { _, context in
    await context.progress(1, of: 4, "step 1 of 4")
    while true {
        try context.checkCancellation()
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Waits (the gate handed back) until `open` is set, then answers.
private final class Latch: Sendable {
    let open = Mutex(false)
    var tool: MCPTool {
        MCPTool(name: "waiter", title: "Waiter", description: "Waits for something else.", inputSchema: Schema.object([:]),
                annotations: .reading) { [self] _, context in
            try await context.whileGateReleased {
                while !open.withLock({ $0 }) {
                    try context.checkCancellation()
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            return .data("Waited.", ["ok": true])
        }
    }
}

/// Answers at once, also while a serial call holds the gate (like `session_status`).
private let status = MCPTool(
    name: "status", title: "Status", description: "Reports.", inputSchema: Schema.object([:]), annotations: .reading,
    scheduling: .concurrent
) { _, _ in
    .data("Fine.", ["ok": true])
}

@Suite("MCP session", .timeLimit(.minutes(1)))
struct SessionTests {
    @Test func initializeListAndCall() async throws {
        let h = Harness(tools: [echo])
        let r = try await h.initialize()
        #expect(r["result"]?["protocolVersion"] == "2025-06-18")
        #expect(r["result"]?["serverInfo"]?["name"] == "test")
        #expect(r["result"]?["capabilities"]?["tools"] != nil)
        #expect(r["result"]?["instructions"] == "Use the tools.")

        h.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let (list, _) = try await h.response(to: 1)
        let tool = list["result"]?["tools"]?[0]
        #expect(tool?["name"] == "echo")
        #expect(tool?["inputSchema"]?["required"] == ["word"])
        #expect(tool?["outputSchema"] != nil)
        #expect(tool?["annotations"]?["readOnlyHint"] == true)

        h.call(2, "echo", ["word": "hail"], progressToken: "tok")
        let (call, notes) = try await h.response(to: 2)
        #expect(call["result"]?["structuredContent"] == ["word": "hail", "summary": "Echoed."])
        #expect(call["result"]?["isError"] == nil)
        #expect(call["result"]?["content"]?[0]?["type"] == "text")
        let progress = notes.filter { $0["method"] == "notifications/progress" }
        #expect(progress.count == 2)
        #expect(progress.first?["params"]?["progressToken"] == "tok")
        #expect(progress.last?["params"]?["progress"] == 2)
        try await h.finish()
    }

    @Test func olderProtocolOmitsStructuredContent() async throws {
        let h = Harness(tools: [echo])
        let r = try await h.initialize(version: "2024-11-05")
        #expect(r["result"]?["protocolVersion"] == "2024-11-05")
        h.call(1, "echo", ["word": "x"])
        let (call, notes) = try await h.response(to: 1)
        #expect(call["result"]?["structuredContent"] == nil)
        #expect(notes.isEmpty)  // no progress without a token
        try await h.finish()
    }

    @Test func toolFailuresAreResultsAndBadArgumentsAreExplained() async throws {
        let h = Harness(tools: [echo])
        _ = try await h.initialize()
        h.call(1, "echo", ["word": "fail"])
        let (failed, _) = try await h.response(to: 1)
        #expect(failed["result"]?["isError"] == true)
        #expect(failed["result"]?["content"]?[0]?["text"] == "The word \"fail\" cannot be echoed.")

        h.call(2, "echo", ["wrd": "x"])
        let (invalid, _) = try await h.response(to: 2)
        #expect(invalid["result"]?["isError"] == true)
        let text = invalid["result"]?["content"]?[0]?["text"]?.stringValue ?? ""
        #expect(text.contains("arguments.word is required"))
        #expect(text.contains("arguments.wrd is not a known argument"))

        h.call(3, "nope", [:])
        let (unknown, _) = try await h.response(to: 3)
        #expect(unknown["error"]?["code"] == .number(Double(JSONRPCErrorCode.invalidParams)))

        h.send(["jsonrpc": "2.0", "id": 4, "method": "resources/list"])
        let (missing, _) = try await h.response(to: 4)
        #expect(missing["error"]?["code"] == .number(Double(JSONRPCErrorCode.methodNotFound)))
        try await h.finish()
    }

    @Test func requestsBeforeInitializeAreRejected() async throws {
        let h = Harness(tools: [echo])
        h.send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let (r, _) = try await h.response(to: 1)
        #expect(r["error"]?["code"] == .number(Double(JSONRPCErrorCode.invalidRequest)))
        h.send(["jsonrpc": "2.0", "id": 2, "method": "ping"])
        let (pong, _) = try await h.response(to: 2)
        #expect(pong["result"] == [:])
        h.transport.deliver(raw: Data("{oops".utf8))
        let parseError = try await h.next()
        #expect(parseError["error"]?["code"] == .number(Double(JSONRPCErrorCode.parseError)))
        #expect(parseError["id"] == .null)
        try await h.finish()
    }

    @Test func cancellationStopsTheCallAndPingStillAnswers() async throws {
        let h = Harness(tools: [slow, echo])
        _ = try await h.initialize()
        h.call(1, "slow", [:])
        h.send(["jsonrpc": "2.0", "id": 2, "method": "ping"])
        let (pong, _) = try await h.response(to: 2)
        #expect(pong["result"] == [:])
        h.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1, "reason": "test"]])
        // The cancelled call gets no response; the next call runs once the gate is free.
        h.call(3, "echo", ["word": "after"])
        let (after, notes) = try await h.response(to: 3)
        #expect(after["result"]?["structuredContent"]?["word"] == "after")
        #expect(!notes.contains { $0["id"] == 1 })
        try await h.finish()
    }

    /// Regression: when the client went away, `run` waited for the calls in flight to end by themselves — a long tool
    /// kept driving the app for a client that was gone. They are cancelled now, and `run` returns once they stop.
    @Test func disconnectCancelsTheCallsInFlight() async throws {
        let stubborn = Stubborn()
        let h = Harness(tools: [stubborn.tool])
        _ = try await h.initialize()
        h.call(1, "stubborn", [:])
        try await bounded("the call to start") {
            while stubborn.started.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        // Before: finish() timed out, the server waiting for a call that only ends when cancelled.
        try await h.finish()
        #expect(stubborn.cancelled.withLock { $0 } == 1)
    }

    /// Turning Claude control off shuts the session down from the server's side: calls in flight are cancelled (and
    /// get no answer), the connection closes and `run` returns.
    @Test func shutdownCancelsTheCallsAndEndsTheSession() async throws {
        let stubborn = Stubborn()
        let h = Harness(tools: [stubborn.tool, echo])
        _ = try await h.initialize()
        h.call(1, "stubborn", [:])
        h.call(2, "echo", ["word": "queued"])
        let server = h.server
        try await bounded("the calls to start") {
            while await server.callsInFlight < 2 || stubborn.started.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        await server.shutdown(reason: "test")
        let run = h.runTask
        try await bounded("the session to end") { await run.value }
        #expect(await server.callsInFlight == 0)
        #expect(stubborn.cancelled.withLock { $0 } == 1)
        // Nothing was answered: the output ended without a response to either call.
        var answered: [JSONValue] = []
        while let m = try? await h.next() { answered.append(m) }
        #expect(!answered.contains { $0["id"] == 1 || $0["id"] == 2 })
    }

    /// A `.concurrent` tool answers while a serial call holds the gate; serial calls still wait their turn.
    @Test func concurrentToolsBypassTheGate() async throws {
        let h = Harness(tools: [slow, echo, status])
        _ = try await h.initialize()
        h.call(1, "slow", [:])
        h.call(2, "echo", ["word": "queued"])
        h.call(3, "status", [:])
        let (answer, notes) = try await h.response(to: 3)
        #expect(answer["result"]?["structuredContent"]?["ok"] == true)
        // The serial echo is still waiting behind slow.
        #expect(!notes.contains { $0["id"] == 2 })
        h.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1, "reason": "test"]])
        let (echoed, _) = try await h.response(to: 2)
        #expect(echoed["result"]?["structuredContent"]?["word"] == "queued")
        try await h.finish()
    }

    /// A serial call queued behind another longer than the queue limit returns (not run) saying what it waits for and
    /// what that call last reported, instead of waiting without end (the waterspout case: calls blocked for minutes).
    @Test func queuedCallSaysWhatItWaitsFor() async throws {
        let h = Harness(tools: [busy, echo], queueLimit: .milliseconds(500))
        _ = try await h.initialize()
        // Events, not time: busy holds the gate once its progress note is out, and it never ends on its own, so an
        // answer to the queued call before busy's own answer shows the call gave up at the limit.
        h.call(1, "busy", [:], progressToken: "busy")
        while try await h.next()["params"]?["message"] != "step 1 of 4" {}
        h.call(2, "echo", ["word": "queued"])
        let (answer, notes) = try await h.response(to: 2)
        #expect(!notes.contains { $0["id"] == 1 }, "busy is still running")
        #expect(answer["result"]?["isError"] == true)
        let text = answer["result"]?["content"]?[0]?["text"]?.stringValue ?? ""
        #expect(text.contains("queued") && text.contains("busy") && text.contains("step 1 of 4"), "\(text)")
        #expect(answer["result"]?["structuredContent"]?["queued_behind"] == "busy")
        h.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1, "reason": "test"]])
        // The gate is free again: the next call runs.
        h.call(3, "echo", ["word": "after"])
        let (after, _) = try await h.response(to: 3)
        #expect(after["result"]?["structuredContent"]?["word"] == "after")
        try await h.finish()
    }

    /// A call that hands the gate back while it waits on something else lets other calls run meanwhile, then takes
    /// the gate again and finishes.
    @Test func handedBackGateLetsOtherCallsRun() async throws {
        let latch = Latch()
        let h = Harness(tools: [latch.tool, echo], queueLimit: .seconds(2))
        _ = try await h.initialize()
        h.call(1, "waiter", [:])
        h.call(2, "echo", ["word": "meanwhile"])
        let (echoed, notes) = try await h.response(to: 2)
        #expect(echoed["result"]?["structuredContent"]?["word"] == "meanwhile")
        #expect(!notes.contains { $0["id"] == 1 }, "the waiter is still waiting")
        latch.open.withLock { $0 = true }
        let (waited, _) = try await h.response(to: 1)
        #expect(waited["result"]?["structuredContent"]?["ok"] == true)
        try await h.finish()
    }

    /// One server serves one connection: a second run while the first serves is refused, not mixed in.
    @Test func secondConcurrentRunIsRefused() async throws {
        let h = Harness(tools: [echo])
        _ = try await h.initialize()
        let other = MemoryTransport()
        let server = h.server
        try await bounded("the refused run to return") { await server.run(other) }
        h.call(1, "echo", ["word": "still"])
        let (r, _) = try await h.response(to: 1)
        #expect(r["result"]?["structuredContent"]?["word"] == "still")
        try await h.finish()
    }

    @Test func prompts() async throws {
        let prompt = MCPPrompt(name: "investigate", title: "Investigate", description: "Look into an event.",
                               arguments: [.init(name: "place", description: "Where", required: true)]) { args in
            "Investigate \(args["place"] ?? "")."
        }
        let h = Harness(tools: [echo], prompts: [prompt])
        _ = try await h.initialize()
        h.send(["jsonrpc": "2.0", "id": 1, "method": "prompts/list"])
        let (list, _) = try await h.response(to: 1)
        #expect(list["result"]?["prompts"]?[0]?["name"] == "investigate")
        h.send(["jsonrpc": "2.0", "id": 2, "method": "prompts/get", "params": ["name": "investigate", "arguments": ["place": "Leppävirta"]]])
        let (got, _) = try await h.response(to: 2)
        #expect(got["result"]?["messages"]?[0]?["content"]?["text"] == "Investigate Leppävirta.")
        h.send(["jsonrpc": "2.0", "id": 3, "method": "prompts/get", "params": ["name": "investigate"]])
        let (missing, _) = try await h.response(to: 3)
        #expect(missing["error"]?["code"] == .number(Double(JSONRPCErrorCode.invalidParams)))
        try await h.finish()
    }

    /// 2026-07-28: no handshake; every request names its version in `_meta`; results carry `resultType`.
    @Test func modernStatelessRequests() async throws {
        let h = Harness(tools: [echo])
        let meta: JSONValue = ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                               "io.modelcontextprotocol/clientCapabilities": [:],
                               "io.modelcontextprotocol/clientInfo": ["name": "modern", "version": "2"]]
        h.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": ["_meta": meta]])
        let (discover, _) = try await h.response(to: 1)
        #expect(discover["result"]?["resultType"] == "complete")
        #expect(discover["result"]?["supportedVersions"] == ["2026-07-28"])
        #expect(discover["result"]?["instructions"] == "Use the tools.")
        #expect(discover["result"]?["ttlMs"]?.intValue != nil)
        #expect(discover["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "test")

        h.send(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": ["_meta": meta]])
        let (list, _) = try await h.response(to: 2)
        #expect(list["result"]?["tools"]?[0]?["name"] == "echo")
        #expect(list["result"]?["cacheScope"] == "public")

        h.send(["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": "echo", "arguments": ["word": "now"], "_meta": meta]])
        let (call, _) = try await h.response(to: 3)
        #expect(call["result"]?["resultType"] == "complete")
        #expect(call["result"]?["structuredContent"] == ["word": "now", "summary": "Echoed."])

        // An unsupported modern version is a recognisable error naming the supported ones.
        h.send(["jsonrpc": "2.0", "id": 4, "method": "tools/list",
                "params": ["_meta": ["io.modelcontextprotocol/protocolVersion": "2099-01-01"]]])
        let (unsupported, _) = try await h.response(to: 4)
        #expect(unsupported["error"]?["code"] == -32022)
        #expect(unsupported["error"]?["data"]?["supported"] == ["2026-07-28"])
        try await h.finish()
    }

    /// A legacy client's `server/discover` probe gets an error, after which it falls back to `initialize`.
    @Test func legacyProbeFallsBack() async throws {
        let h = Harness(tools: [echo])
        h.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover"])
        let (probe, _) = try await h.response(to: 1)
        #expect(probe["error"] != nil)
        let r = try await h.initialize(version: "2025-11-25")
        #expect(r["result"]?["protocolVersion"] == "2025-11-25")
        try await h.finish()
    }
}

/// The waits for the listener and the reader to stop are for the event itself (a semaphore); their 50 s only guards
/// against a hang, inside the suite's one-minute limit (5 s could run out on a slow runner).
@Suite("Unix socket transport", .timeLimit(.minutes(1)))
struct SocketTests {
    /// A server per connection (as the app does), on a socket in a fresh temporary directory.
    @Test func serverAcceptsSameUserAndRunsASession() async throws {
        let dir = try temporarySocketDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path
        let sessions = Mutex<[FileDescriptorTransport]>([])
        let listener = try UnixSocketServer(path: path) { fd in
            let transport = FileDescriptorTransport(readFD: fd, writeFD: fd, closesDescriptors: true)
            sessions.withLock { $0.append(transport) }
            let server = MCPServer(info: ServerInfo(name: "sock", title: "Sock", version: "0"), instructions: "", tools: [echo])
            Task { await server.run(transport) }
        }
        defer {
            listener.stop()
            for t in sessions.withLock({ $0 }) { t.close() }
        }
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(throws: UnixSocket.SocketError.inUse(path)) { _ = try UnixSocketServer(path: path) { _ in } }

        let fd = try #require(try UnixSocket.connect(path))
        let client = FileDescriptorTransport(readFD: fd, writeFD: fd, closesDescriptors: true)
        defer { client.close() }
        let lines = LineBox(client.incoming.makeAsyncIterator())
        await client.send(try (["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "clientInfo": ["name": "socket-test", "version": "1"],
        ]] as JSONValue).encoded())
        guard case .line(let first)? = try await bounded("the initialize reply", { await lines.next() }) else {
            Issue.record("no reply"); return
        }
        #expect(try JSONValue.parse(first)["result"]?["serverInfo"]?["name"] == "sock")
        await client.send(try (["jsonrpc": "2.0", "method": "notifications/initialized"] as JSONValue).encoded())
        await client.send(try (["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                         "params": ["name": "echo", "arguments": ["word": "sock"]]] as JSONValue).encoded())
        guard case .line(let second)? = try await bounded("the tools/call reply", { await lines.next() }) else {
            Issue.record("no reply"); return
        }
        #expect(try JSONValue.parse(second)["result"]?["structuredContent"]?["word"] == "sock")
    }

    /// `stop()` ends the accept loop (which closes the listening socket) and removes the socket file.
    @Test func stopEndsTheAcceptLoop() throws {
        let dir = try temporarySocketDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path
        let listener = try UnixSocketServer(path: path) { fd in Darwin.close(fd) }
        listener.stop()
        #expect(listener.waitUntilStopped(timeout: 50))
        var info = stat()
        #expect(lstat(path, &info) != 0)
        #expect(try UnixSocket.connect(path) == nil)
        // The path can be served again at once.
        let again = try UnixSocketServer(path: path) { fd in Darwin.close(fd) }
        again.stop()
        #expect(again.waitUntilStopped(timeout: 50))
    }

    /// `close()` ends the reader also on a pipe (no shutdown(2) there) and on stdio-like descriptors it leaves open.
    @Test func closeEndsTheReaderOnAPipe() async throws {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
        let transport = FileDescriptorTransport(readFD: fds[0], writeFD: fds[1], closesDescriptors: false)
        transport.close()
        #expect(transport.waitUntilReaderEnded(timeout: 50))
        let stream = transport.incoming
        let count = try await bounded("the stream to finish") {
            var n = 0
            for await _ in stream { n += 1 }
            return n
        }
        #expect(count == 0)
    }

    /// End of file from the peer ends the reader too.
    @Test func peerCloseEndsTheReader() async throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let transport = FileDescriptorTransport(readFD: fds[0], writeFD: fds[0], closesDescriptors: true)
        defer { transport.close() }
        _ = FileDescriptorTransport.writeAll(fds[1], Data("{\"a\":1}\n".utf8))
        Darwin.close(fds[1])
        let stream = transport.incoming
        let count = try await bounded("the stream to finish") {
            var n = 0
            for await _ in stream { n += 1 }
            return n
        }
        #expect(count == 1)
        #expect(transport.waitUntilReaderEnded(timeout: 50))
    }

    @Test func connectToMissingSocketIsNil() throws {
        #expect(try UnixSocket.connect("/tmp/rmcp-does-not-exist-\(getpid()).sock") == nil)
    }

    @Test func socketPathOverride() throws {
        #expect(try UnixSocket.defaultPath(environment: ["RADARVIEW_MCP_SOCKET": "/tmp/x.sock"]) == "/tmp/x.sock")
        #expect(throws: UnixSocket.SocketError.self) {
            _ = try UnixSocketServer(path: "/tmp/" + String(repeating: "x", count: 120) + ".sock") { _ in }
        }
    }
}

/// Moves a line iterator into a child task and back.
private final class LineBox: @unchecked Sendable {
    var iterator: AsyncStream<LineSplitter.Item>.AsyncIterator
    init(_ iterator: AsyncStream<LineSplitter.Item>.AsyncIterator) { self.iterator = iterator }
    func next() async -> LineSplitter.Item? { await iterator.next() }
}
