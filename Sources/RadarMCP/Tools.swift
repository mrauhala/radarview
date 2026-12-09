import Foundation

/// Behaviour hints for clients (not security boundaries).
public struct ToolAnnotations: Sendable, Hashable {
    public var readOnly: Bool
    public var destructive: Bool
    public var idempotent: Bool
    /// True when the tool reaches outside the app (here: public radar data servers).
    public var openWorld: Bool

    public init(readOnly: Bool, destructive: Bool = false, idempotent: Bool = false, openWorld: Bool = false) {
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.openWorld = openWorld
    }

    public static let reading = ToolAnnotations(readOnly: true, idempotent: true)
    public static let viewing = ToolAnnotations(readOnly: false, idempotent: true)

    func json(title: String?) -> JSONValue {
        var o: [String: JSONValue] = ["readOnlyHint": .bool(readOnly), "openWorldHint": .bool(openWorld)]
        if !readOnly {
            o["destructiveHint"] = .bool(destructive)
            o["idempotentHint"] = .bool(idempotent)
        }
        if let title { o["title"] = .string(title) }
        return .object(o)
    }
}

/// One block of a tool result.
public enum ContentBlock: Sendable, Hashable {
    case text(String)
    case image(Data, mimeType: String)
    /// A file the tool wrote (a `file://` URI), so a client can offer to open it.
    case resourceLink(uri: String, name: String, description: String?, mimeType: String?)

    func json(protocolVersion: String) -> JSONValue? {
        switch self {
        case .text(let text):
            return ["type": "text", "text": .string(text)]
        case let .image(data, mimeType):
            return ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
        case let .resourceLink(uri, name, description, mimeType):
            // Content type added in 2025-06-18; older clients get the path in the text instead.
            guard ProtocolVersion.supportsResourceLinks(protocolVersion) else { return nil }
            var o: [String: JSONValue] = ["type": "resource_link", "uri": .string(uri), "name": .string(name)]
            if let description { o["description"] = .string(description) }
            if let mimeType { o["mimeType"] = .string(mimeType) }
            return .object(o)
        }
    }
}

/// What a tool returns: content for the model (text and images), structured data matching the tool's output
/// schema, and whether it failed. Failures are results, not protocol errors, so the model reads the sentence.
public struct ToolResult: Sendable, Hashable {
    public var content: [ContentBlock]
    public var structured: JSONValue?
    public var isError: Bool

    public init(content: [ContentBlock], structured: JSONValue? = nil, isError: Bool = false) {
        self.content = content
        self.structured = structured
        self.isError = isError
    }

    /// A summary line plus the structured data as JSON text (clients without structured output read that).
    /// A summary sentence plus data: the text block carries both (older clients), `structuredContent` the data with
    /// the summary under "summary" (clients that show only the structured content still get the sentence).
    public static func data(_ summary: String, _ structured: JSONValue, images: [ContentBlock] = []) -> ToolResult {
        ToolResult(content: [.text(summary + "\n\n" + structured.prettyText)] + images, structured: withSummary(summary, structured))
    }

    /// `structured` with `"summary": summary` added (objects without one only).
    public static func withSummary(_ summary: String, _ structured: JSONValue) -> JSONValue {
        guard case .object(var o) = structured, o["summary"] == nil else { return structured }
        o["summary"] = .string(summary)
        return .object(o)
    }

    public static func failure(_ message: String, data: JSONValue? = nil) -> ToolResult {
        ToolResult(content: [.text(message)], structured: data.map { withSummary(message, $0) }, isError: true)
    }

    func json(protocolVersion: String) -> JSONValue {
        var o: [String: JSONValue] = ["content": .array(content.compactMap { $0.json(protocolVersion: protocolVersion) })]
        if let structured, ProtocolVersion.supportsStructuredContent(protocolVersion) { o["structuredContent"] = structured }
        if isError { o["isError"] = true }
        return .object(o)
    }
}

/// A tool's own failure, reported to the model as an `isError` result with this sentence.
public struct ToolFailure: Error, LocalizedError, Sendable, Hashable {
    public var message: String
    /// Data to go with the message (`structuredContent` of the error result), e.g. the places a name could mean.
    public var data: JSONValue?
    public init(_ message: String, data: JSONValue? = nil) {
        self.message = message
        self.data = data
    }
    public var errorDescription: String? { message }
}

/// Progress and logging for a running tool call.
public struct ToolContext: Sendable {
    public let requestID: RequestID
    let progressSink: @Sendable (Double, Double?, String?) async -> Void
    let logSink: @Sendable (LogLevel, String) async -> Void

    public init(requestID: RequestID, progress: @escaping @Sendable (Double, Double?, String?) async -> Void,
                log: @escaping @Sendable (LogLevel, String) async -> Void) {
        self.requestID = requestID
        progressSink = progress
        logSink = log
    }

    /// Reports progress (`completed` of `total`, increasing) when the client asked for it; otherwise nothing.
    public func progress(_ completed: Double, of total: Double? = nil, _ message: String? = nil) async {
        await progressSink(completed, total, message)
    }

    public func log(_ level: LogLevel, _ message: String) async {
        await logSink(level, message)
    }

    /// Throws `CancellationError` when the client cancelled the call.
    public func checkCancellation() throws {
        try Task.checkCancellation()
    }

    /// A context that discards progress and logs (tests, internal calls).
    public static func detached(_ id: RequestID = .int(0)) -> ToolContext {
        ToolContext(requestID: id, progress: { _, _, _ in }, log: { _, _ in })
    }
}

public enum LogLevel: String, Sendable, CaseIterable, Comparable {
    case debug, info, notice, warning, error, critical, alert, emergency

    public static func < (a: LogLevel, b: LogLevel) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// A tool: its definition (what `tools/list` shows) and its handler. Arguments are validated against
/// `inputSchema` before the handler runs.
public struct MCPTool: Sendable {
    /// How a call is scheduled against the others.
    public enum Scheduling: Sendable, Hashable {
        /// One at a time through the server's `SerialGate` (the default: tools share one viewer state).
        case serial
        /// Runs at once, even while a serial call holds the gate (e.g. `session_status` during a long load). Only
        /// for tools that change nothing and read state that is consistent between suspension points (the handler
        /// still runs on its own actor, e.g. the main actor, interleaved with the long call at its awaits).
        case concurrent
    }

    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    public var outputSchema: JSONValue?
    public var annotations: ToolAnnotations
    public var scheduling: Scheduling
    public var handler: @Sendable (JSONValue, ToolContext) async throws -> ToolResult

    public init(name: String, title: String, description: String, inputSchema: JSONValue, outputSchema: JSONValue? = nil,
                annotations: ToolAnnotations, scheduling: Scheduling = .serial,
                handler: @escaping @Sendable (JSONValue, ToolContext) async throws -> ToolResult) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
        self.scheduling = scheduling
        self.handler = handler
    }

    /// Tool names: 1–64 characters of `[A-Za-z0-9_.-]` (the conservative intersection of what clients accept).
    public static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.count) && name.unicodeScalars.allSatisfy { s in
            switch s {
            case "a"..."z", "A"..."Z", "0"..."9", "_", "-", ".": true
            default: false
            }
        }
    }

    func definition(protocolVersion: String) -> JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(name), "description": .string(description), "inputSchema": inputSchema,
            "annotations": annotations.json(title: title),
        ]
        if ProtocolVersion.supportsStructuredContent(protocolVersion) {
            o["title"] = .string(title)
            if let outputSchema { o["outputSchema"] = outputSchema }
        }
        return .object(o)
    }
}

/// A prompt template (`prompts/list`, `prompts/get`).
public struct MCPPrompt: Sendable {
    public struct Argument: Sendable, Hashable {
        public var name: String
        public var description: String
        public var required: Bool
        public init(name: String, description: String, required: Bool) {
            self.name = name
            self.description = description
            self.required = required
        }
    }

    public var name: String
    public var title: String
    public var description: String
    public var arguments: [Argument]
    /// The user message(s) of the prompt, from the arguments given.
    public var render: @Sendable ([String: String]) -> String

    public init(name: String, title: String, description: String, arguments: [Argument],
                render: @escaping @Sendable ([String: String]) -> String) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
        self.render = render
    }

    func definition(protocolVersion: String) -> JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(name), "description": .string(description),
            "arguments": .array(arguments.map {
                ["name": .string($0.name), "description": .string($0.description), "required": .bool($0.required)]
            }),
        ]
        if ProtocolVersion.supportsStructuredContent(protocolVersion) { o["title"] = .string(title) }
        return .object(o)
    }
}

/// A FIFO lock for async code: tool calls run one at a time (they share one viewer state), from every session.
public actor SerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Runs `body` holding the gate.
    public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }
}
