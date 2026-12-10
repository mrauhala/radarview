import Foundation

/// Protocol revisions this server speaks.
///
/// The server is "dual-era": the 2026-07-28 revision is stateless (every request carries its protocol version
/// in `_meta`, `server/discover` replaces the handshake), the older ("legacy") revisions open with `initialize`.
/// Clients probe with `server/discover` and fall back to `initialize`, so both must work.
public enum ProtocolVersion {
    public static let modern = ["2026-07-28"]
    public static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static var latestLegacy: String { legacy[0] }

    /// The legacy version to answer `initialize` with: the client's when we support it, else our latest
    /// legacy one (the client then decides whether to continue).
    public static func negotiate(_ requested: String?) -> String {
        guard let requested, legacy.contains(requested) else { return latestLegacy }
        return requested
    }

    /// `structuredContent`, `outputSchema`, `title` and `resource_link` arrived in 2025-06-18.
    public static func supportsStructuredContent(_ version: String) -> Bool { version >= "2025-06-18" }
    public static func supportsResourceLinks(_ version: String) -> Bool { version >= "2025-06-18" }
}

public struct ServerInfo: Sendable, Hashable {
    public var name: String
    public var title: String
    public var version: String
    public init(name: String, title: String, version: String) {
        self.name = name
        self.title = title
        self.version = version
    }
}

/// How one request is served: under the legacy session negotiated by `initialize`, or statelessly under the
/// version its own `_meta` names.
struct Dialect: Sendable, Hashable {
    var version: String
    var modern: Bool
    /// Modern requests: the log level the client asked for (no log notifications when nil).
    var logLevel: LogLevel?
}

/// One MCP connection over one transport: `server/discover` and per-request metadata (2026-07-28), the
/// `initialize` handshake (2024-11-05 … 2025-11-25), `tools/*`, `prompts/*`, `ping`, logging, progress
/// notifications and cancellation. Tool calls run as tasks (one at a time through `gate`, shared by every
/// connection because they drive one viewer; tools marked `.concurrent` skip the gate), so `ping`,
/// `notifications/cancelled` and status calls are handled while a long call runs.
public actor MCPServer {
    public let info: ServerInfo
    public let instructions: String
    private let tools: [String: MCPTool]
    private let toolOrder: [String]
    private let prompts: [String: MCPPrompt]
    private let promptOrder: [String]
    private let gate: SerialGate
    /// How long a serial call waits behind another before it returns "queued behind …" instead of running.
    private let queueLimit: Duration
    private let logger: @Sendable (String) -> Void

    private var transport: (any MCPTransport)?
    /// The legacy session, once `initialize` has been answered.
    public private(set) var legacyVersion: String?
    public private(set) var clientName: String?
    private var legacyLogLevel: LogLevel = .info
    private var inFlight: [RequestID: Task<Void, Never>] = [:]
    private var cancelled: Set<RequestID> = []
    private var lastProgress: [RequestID: Double] = [:]

    /// List results may be cached this long by modern clients (the tool set never changes while running).
    static let listTTL = 3_600_000

    public init(info: ServerInfo, instructions: String, tools: [MCPTool], prompts: [MCPPrompt] = [],
                gate: SerialGate = SerialGate(), queueLimit: Duration = .seconds(60),
                logger: @escaping @Sendable (String) -> Void = { _ in }) {
        precondition(tools.allSatisfy { MCPTool.isValidName($0.name) }, "invalid tool name")
        self.info = info
        self.instructions = instructions
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        toolOrder = tools.map(\.name)
        self.prompts = Dictionary(prompts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        promptOrder = prompts.map(\.name)
        self.gate = gate
        self.queueLimit = queueLimit
        self.logger = logger
    }

    /// Serves until the client closes its side (or `shutdown` closes the connection), then cancels the calls still
    /// in flight — nobody is left to read their answers, and a revoked session must not keep driving the app —,
    /// waits until they have stopped and closes the transport.
    ///
    /// One server serves one connection at a time (its protocol state, calls in flight and output belong to that
    /// connection): make a server per connection, sharing a `SerialGate`. A second `run` while one is serving is
    /// refused (its transport is closed at once) rather than letting the two sessions share state.
    public func run(_ transport: any MCPTransport) async {
        guard self.transport == nil else {
            logger("refused a second connection on a server that is already serving one")
            transport.close()
            return
        }
        self.transport = transport
        for await item in transport.incoming {
            switch item {
            case .line(let data):
                await handle(data)
            case .oversized(let count):
                logger("dropped a \(count)-byte message without a newline")
                await send(JSONRPCMessage.errorLine(id: nil, error: JSONRPCError(
                    code: JSONRPCErrorCode.invalidRequest, message: "Message too large (\(count) bytes)")))
            }
        }
        cancelAllCalls(reason: "the connection ended")
        for task in inFlight.values { await task.value }
        transport.close()
        self.transport = nil
    }

    /// Cancels every call in flight; they get no response. Tools see it as task cancellation
    /// (`ToolContext.checkCancellation`).
    public func cancelAllCalls(reason: String) {
        guard !inFlight.isEmpty else { return }
        for (id, task) in inFlight {
            cancelled.insert(id)
            task.cancel()
        }
        logger("cancelled \(inFlight.count) call(s) in flight: \(reason)")
    }

    /// Ends the session from the server's side (the user revoked control): cancels the calls in flight and closes
    /// the connection, so `run` returns once they have stopped.
    public func shutdown(reason: String) {
        cancelAllCalls(reason: reason)
        transport?.close()
    }

    /// Calls in flight (tests).
    var callsInFlight: Int { inFlight.count }

    // MARK: Dispatch

    func handle(_ data: Data) async {
        switch JSONRPCMessage.parse(data) {
        case .failure(let failure):
            await send(JSONRPCMessage.errorLine(id: failure.id, error: failure.error))
        case .success(.notification(let method, let params)):
            notification(method, params)
        case .success(.response):
            break  // this server sends no requests
        case .success(.request(let id, let method, let params)):
            await request(id, method, params)
        }
    }

    private func notification(_ method: String, _ params: JSONValue?) {
        switch method {
        case "notifications/cancelled":
            guard let raw = params?["requestId"], let id = RequestID(raw), let task = inFlight[id] else { return }
            cancelled.insert(id)
            task.cancel()
            logger("request \(id) cancelled" + (params?["reason"]?.stringValue.map { ": \($0)" } ?? ""))
        default:
            break  // notifications/initialized and anything unknown need no action
        }
    }

    private func request(_ id: RequestID, _ method: String, _ params: JSONValue?) async {
        let meta = params?["_meta"]
        let dialect: Dialect
        if let requested = meta?["io.modelcontextprotocol/protocolVersion"] {
            guard let version = requested.stringValue, ProtocolVersion.modern.contains(version) else {
                await send(JSONRPCMessage.errorLine(id: id, error: JSONRPCError(
                    code: -32022, message: "Unsupported protocol version",
                    data: ["supported": .array(ProtocolVersion.modern.map { .string($0) }), "requested": requested])))
                return
            }
            dialect = Dialect(version: version, modern: true,
                              logLevel: meta?["io.modelcontextprotocol/logLevel"]?.stringValue.flatMap(LogLevel.init))
            if clientName == nil, let name = meta?["io.modelcontextprotocol/clientInfo"]?["name"]?.stringValue {
                clientName = name
                logger("modern client \(name), protocol \(version)")
            }
        } else if method == "initialize" {
            await send(JSONRPCMessage.resultLine(id: id, result: initialize(params)))
            return
        } else if method == "ping" {
            await send(JSONRPCMessage.resultLine(id: id, result: [:]))
            return
        } else if let legacyVersion {
            dialect = Dialect(version: legacyVersion, modern: false, logLevel: nil)
        } else {
            await send(JSONRPCMessage.errorLine(id: id, error: JSONRPCError(
                code: JSONRPCErrorCode.invalidRequest,
                message: "The session is not initialized: send initialize first, or name a protocol version in "
                    + "_meta[\"io.modelcontextprotocol/protocolVersion\"] (supported: "
                    + (ProtocolVersion.modern + ProtocolVersion.legacy).joined(separator: ", ") + ")")))
            return
        }
        guard inFlight[id] == nil else {
            await send(JSONRPCMessage.errorLine(id: id, error: JSONRPCError(
                code: JSONRPCErrorCode.invalidRequest, message: "Request id \(id) is already in use")))
            return
        }
        switch method {
        case "server/discover":
            await send(JSONRPCMessage.resultLine(id: id, result: complete(dialect, [
                "supportedVersions": .array(ProtocolVersion.modern.map { .string($0) }),
                "capabilities": ["tools": [:], "prompts": [:]],
                "instructions": .string(instructions),
                "ttlMs": .number(Double(Self.listTTL)), "cacheScope": "public",
            ])))
        case "ping":
            await send(JSONRPCMessage.resultLine(id: id, result: complete(dialect, [:])))
        case "tools/list":
            let list = toolOrder.compactMap { tools[$0]?.definition(protocolVersion: dialect.version) }
            await send(JSONRPCMessage.resultLine(id: id, result: complete(dialect, listResult("tools", list, dialect))))
        case "tools/call":
            await callTool(id, params, dialect)
        case "prompts/list":
            let list = promptOrder.compactMap { prompts[$0]?.definition(protocolVersion: dialect.version) }
            await send(JSONRPCMessage.resultLine(id: id, result: complete(dialect, listResult("prompts", list, dialect))))
        case "prompts/get":
            await send(getPrompt(id, params, dialect))
        case "logging/setLevel" where !dialect.modern:
            if let raw = params?["level"]?.stringValue, let level = LogLevel(rawValue: raw) {
                legacyLogLevel = level
                await send(JSONRPCMessage.resultLine(id: id, result: [:]))
            } else {
                await send(JSONRPCMessage.errorLine(id: id, error: .invalidParams("level must be one of "
                    + LogLevel.allCases.map(\.rawValue).joined(separator: ", "))))
            }
        default:
            await send(JSONRPCMessage.errorLine(id: id, error: .methodNotFound(method)))
        }
    }

    private func listResult(_ key: String, _ items: [JSONValue], _ dialect: Dialect) -> JSONValue {
        var result: [String: JSONValue] = [key: .array(items)]
        if dialect.modern {
            result["ttlMs"] = .number(Double(Self.listTTL))
            result["cacheScope"] = "public"
        }
        return .object(result)
    }

    /// Adds what a modern result carries (`resultType`, server identity); legacy results pass through.
    private func complete(_ dialect: Dialect, _ result: JSONValue) -> JSONValue {
        guard dialect.modern, case .object(var o) = result else { return result }
        o["resultType"] = "complete"
        var meta = o["_meta"]?.objectValue ?? [:]
        meta["io.modelcontextprotocol/serverInfo"] = ["name": .string(info.name), "version": .string(info.version)]
        o["_meta"] = .object(meta)
        return .object(o)
    }

    private func initialize(_ params: JSONValue?) -> JSONValue {
        let version = ProtocolVersion.negotiate(params?["protocolVersion"]?.stringValue)
        legacyVersion = version
        clientName = params?["clientInfo"]?["name"]?.stringValue ?? "client"
        logger("initialize from \(clientName ?? "?") (\(params?["clientInfo"]?["version"]?.stringValue ?? "?")), protocol \(version)")
        var serverInfo: [String: JSONValue] = ["name": .string(info.name), "version": .string(info.version)]
        if ProtocolVersion.supportsStructuredContent(version) { serverInfo["title"] = .string(info.title) }
        return [
            "protocolVersion": .string(version),
            "capabilities": [
                "tools": ["listChanged": false],
                "prompts": ["listChanged": false],
                "logging": [:],
            ],
            "serverInfo": .object(serverInfo),
            "instructions": .string(instructions),
        ]
    }

    private func getPrompt(_ id: RequestID, _ params: JSONValue?, _ dialect: Dialect) -> JSONValue {
        guard let name = params?["name"]?.stringValue, let prompt = prompts[name] else {
            return JSONRPCMessage.errorLine(id: id, error: .invalidParams(
                "Unknown prompt \(params?["name"]?.stringValue.map { "\"\($0)\"" } ?? "(no name)"); prompts: "
                    + promptOrder.joined(separator: ", ")))
        }
        var arguments: [String: String] = [:]
        for (key, value) in params?["arguments"]?.objectValue ?? [:] {
            arguments[key] = value.stringValue ?? value.compactText
        }
        let missing = prompt.arguments.filter { $0.required && (arguments[$0.name] ?? "").isEmpty }.map(\.name)
        guard missing.isEmpty else {
            return JSONRPCMessage.errorLine(id: id, error: .invalidParams("Missing prompt argument(s): " + missing.joined(separator: ", ")))
        }
        let text = prompt.render(arguments)
        return JSONRPCMessage.resultLine(id: id, result: complete(dialect, [
            "description": .string(prompt.description),
            "messages": [["role": "user", "content": ["type": "text", "text": .string(text)]]],
        ]))
    }

    // MARK: Tool calls

    private func callTool(_ id: RequestID, _ params: JSONValue?, _ dialect: Dialect) async {
        guard let name = params?["name"]?.stringValue else {
            await send(JSONRPCMessage.errorLine(id: id, error: .invalidParams("tools/call needs a tool name")))
            return
        }
        guard let tool = tools[name] else {
            await send(JSONRPCMessage.errorLine(id: id, error: .invalidParams(
                "Unknown tool \"\(name)\"; tools: " + toolOrder.joined(separator: ", "))))
            return
        }
        let arguments = params?["arguments"] ?? [:]
        let token = params?["_meta"]?["progressToken"]
        let gate = self.gate
        let logger = self.logger
        let queueLimit = self.queueLimit
        let serial = tool.scheduling == .serial
        let call = serial ? await gate.register(name) : nil
        let context = ToolContext(requestID: id, progress: { [weak self] completed, total, message in
            if let call { await gate.report(call, message: message, fraction: total.map { $0 > 0 ? completed / $0 : 0 }) }
            guard let token, let self else { return }
            await self.progress(token: token, id: id, completed: completed, total: total, message: message)
        }, log: { [weak self] level, message in
            await self?.log(level, message, dialect)
        }, gate: serial ? (release: { await gate.release() }, take: { _ = await gate.acquire(token: call, timeout: nil, cancellable: false) }) : nil)
        let task = Task {
            let started = ContinuousClock.now
            let problems = SchemaValidator.validate(arguments, against: tool.inputSchema)
            let result: ToolResult
            if !problems.isEmpty {
                result = .failure("Invalid arguments for \(name): " + problems.joined(separator: "; ") + ".")
            } else {
                // Concurrent tools (read-only status) do not wait for the gate: they answer during a long call. A
                // serial call waits at most `queueLimit` behind another, then says what it was queued behind.
                let busy = serial ? await gate.holderCall : nil
                let acquired = serial ? await gate.acquire(token: call, timeout: queueLimit) : true
                if Task.isCancelled {
                    if serial, acquired { await gate.release() }
                    result = .failure("Cancelled before it started.")
                } else if !acquired {
                    let holder = await gate.holderCall ?? busy
                    let what = holder?.text() ?? "another call"
                    let eta = holder?.eta()
                    result = .failure("Not run: queued \(Int(queueLimit.components.seconds)) s behind \(what). Nothing was changed; "
                                      + "call \(name) again " + (eta.map { String(format: "in about %.0f s", $0) } ?? "when it is done")
                                      + " (session_status shows progress).",
                                      data: ["queued_behind": .string(holder?.name ?? "another call"),
                                             "running_s": holder.map { .number(Date().timeIntervalSince($0.started).rounded()) } ?? .null,
                                             "status": holder?.message.map { .string($0) } ?? .null,
                                             "eta_s": eta.map { .number($0.rounded()) } ?? .null])
                } else {
                    do {
                        result = try await tool.handler(arguments, context)
                    } catch is CancellationError {
                        result = .failure("Cancelled before it finished.")
                    } catch let failure as ToolFailure {
                        result = .failure(failure.message, data: failure.data)
                    } catch {
                        result = .failure((error as? LocalizedError)?.errorDescription ?? String(describing: error))
                    }
                    if serial { await gate.release() }
                }
            }
            if let call { await gate.unregister(call) }
            let elapsed = started.duration(to: .now)
            let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            logger("\(name) \(result.isError ? "failed" : "ok") in \(ms) ms")
            await self.finish(id, result, dialect)
        }
        inFlight[id] = task
    }

    private func finish(_ id: RequestID, _ result: ToolResult, _ dialect: Dialect) async {
        inFlight[id] = nil
        lastProgress[id] = nil
        // A cancelled request gets no response (the client has stopped waiting for it).
        if cancelled.remove(id) != nil { return }
        await send(JSONRPCMessage.resultLine(id: id, result: complete(dialect, result.json(protocolVersion: dialect.version))))
    }

    private func progress(token: JSONValue, id: RequestID, completed: Double, total: Double?, message: String?) async {
        guard inFlight[id] != nil, !cancelled.contains(id) else { return }
        // Progress must increase with every notification.
        let value = max(completed, (lastProgress[id] ?? -1) + 1e-6)
        lastProgress[id] = value
        var params: [String: JSONValue] = ["progressToken": token, "progress": .finite(value)]
        if let total { params["total"] = .finite(max(total, value)) }
        if let message { params["message"] = .string(message) }
        await send(JSONRPCMessage.notificationLine(method: "notifications/progress", params: .object(params)))
    }

    private func log(_ level: LogLevel, _ message: String, _ dialect: Dialect) async {
        logger("[\(level.rawValue)] \(message)")
        // Modern requests get log notifications only when they asked for a level.
        let threshold = dialect.modern ? dialect.logLevel : legacyLogLevel
        guard let threshold, level >= threshold else { return }
        await send(JSONRPCMessage.notificationLine(method: "notifications/message", params: [
            "level": .string(level.rawValue), "logger": .string(info.name), "data": .string(message),
        ]))
    }

    private func send(_ message: JSONValue) async {
        guard let transport, let data = try? message.encoded() else { return }
        await transport.send(data)
    }
}
