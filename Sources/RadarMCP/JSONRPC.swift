import Foundation

/// A JSON-RPC request id: MCP allows strings and integers (never null). Echoed back exactly.
public enum RequestID: Sendable, Hashable, CustomStringConvertible {
    case int(Int)
    case string(String)

    init?(_ value: JSONValue) {
        switch value {
        case .string(let s): self = .string(s)
        case .number: if let i = value.intValue { self = .int(i) } else { return nil }
        default: return nil
        }
    }

    public var json: JSONValue {
        switch self {
        case .int(let i): .number(Double(i))
        case .string(let s): .string(s)
        }
    }

    public var description: String {
        switch self {
        case .int(let i): String(i)
        case .string(let s): s
        }
    }
}

/// JSON-RPC 2.0 error codes used here.
public enum JSONRPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

/// A protocol-level error (as opposed to a tool's own failure, which is a successful response with `isError`).
public struct JSONRPCError: Error, Sendable, Hashable {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { o["data"] = data }
        return .object(o)
    }

    public static func invalidParams(_ message: String) -> JSONRPCError {
        JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: message)
    }

    public static func methodNotFound(_ method: String) -> JSONRPCError {
        JSONRPCError(code: JSONRPCErrorCode.methodNotFound, message: "Method not found: \(method)")
    }
}

/// One incoming JSON-RPC message.
public enum JSONRPCMessage: Sendable, Hashable {
    case request(id: RequestID, method: String, params: JSONValue?)
    case notification(method: String, params: JSONValue?)
    /// A response to a request this side sent (the server sends none, so these are ignored).
    case response(id: RequestID?, result: JSONValue?, error: JSONValue?)

    /// Parses one line of the stream. Errors carry the id when it could be read (so the error response can
    /// name it) and the JSON-RPC code to answer with.
    public static func parse(_ data: Data) -> Result<JSONRPCMessage, ParseFailure> {
        let value: JSONValue
        do {
            value = try JSONValue.parse(data)
        } catch {
            return .failure(ParseFailure(id: nil, error: JSONRPCError(code: JSONRPCErrorCode.parseError,
                                                                      message: "Parse error: the line is not valid JSON")))
        }
        return parse(value)
    }

    public static func parse(_ value: JSONValue) -> Result<JSONRPCMessage, ParseFailure> {
        guard case .object(let o) = value else {
            let what = value.arrayValue != nil ? "JSON-RPC batches are not supported; send one message per line"
                : "a JSON-RPC message must be an object"
            return .failure(ParseFailure(id: nil, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: what)))
        }
        let rawID = o["id"]
        let id = rawID.flatMap(RequestID.init)
        guard o["jsonrpc"]?.stringValue == "2.0" else {
            return .failure(ParseFailure(id: id, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest,
                                                                     message: "Invalid request: \"jsonrpc\" must be \"2.0\"")))
        }
        if let methodValue = o["method"] {
            guard let method = methodValue.stringValue else {
                return .failure(ParseFailure(id: id, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest,
                                                                         message: "Invalid request: \"method\" must be a string")))
            }
            let params = o["params"]
            if let params, params.objectValue == nil, params.arrayValue == nil {
                return .failure(ParseFailure(id: id, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest,
                                                                         message: "Invalid request: \"params\" must be an object")))
            }
            guard rawID != nil else { return .success(.notification(method: method, params: params)) }
            guard let id else {
                return .failure(ParseFailure(id: nil, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest,
                                                                          message: "Invalid request: \"id\" must be a string or an integer")))
            }
            return .success(.request(id: id, method: method, params: params))
        }
        if o["result"] != nil || o["error"] != nil {
            return .success(.response(id: id, result: o["result"], error: o["error"]))
        }
        return .failure(ParseFailure(id: id, error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest,
                                                                 message: "Invalid request: no \"method\"")))
    }

    public struct ParseFailure: Error, Sendable, Hashable {
        public var id: RequestID?
        public var error: JSONRPCError
    }

    // MARK: Outgoing

    public static func resultLine(id: RequestID, result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id.json, "result": result]
    }

    /// An error response; `id` is null when the request's id could not be read.
    public static func errorLine(id: RequestID?, error: JSONRPCError) -> JSONValue {
        ["jsonrpc": "2.0", "id": id?.json ?? .null, "error": error.json]
    }

    public static func notificationLine(method: String, params: JSONValue?) -> JSONValue {
        var o: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { o["params"] = params }
        return .object(o)
    }
}

/// Splits a byte stream into newline-delimited messages (stdio and socket transports). A message may not
/// contain a raw newline; `\r\n` endings are accepted. Lines longer than `maximumLineLength` are dropped and
/// reported (a client sending megabytes without a newline is broken, and the buffer must stay bounded).
public struct LineSplitter: Sendable {
    public enum Item: Sendable, Hashable {
        case line(Data)
        case oversized(Int)
    }

    public let maximumLineLength: Int
    private var buffer = Data()
    private var discarding = false
    private var discarded = 0

    public init(maximumLineLength: Int = 16 << 20) {
        self.maximumLineLength = maximumLineLength
    }

    /// Feeds bytes; returns the complete lines (without their terminator; blank lines skipped).
    public mutating func feed(_ bytes: Data) -> [Item] {
        var out: [Item] = []
        var rest = bytes[...]
        while let newline = rest.firstIndex(of: 0x0A) {
            let piece = rest[rest.startIndex..<newline]
            rest = rest[rest.index(after: newline)...]
            if discarding {
                out.append(.oversized(discarded + piece.count))
                discarding = false
                discarded = 0
                buffer.removeAll(keepingCapacity: true)
                continue
            }
            buffer.append(piece)
            var line = buffer
            buffer = Data()
            if line.last == 0x0D { line.removeLast() }
            if line.contains(where: { $0 != 0x20 && $0 != 0x09 }) { out.append(.line(line)) }
        }
        if discarding {
            discarded += rest.count
        } else {
            buffer.append(rest)
            if buffer.count > maximumLineLength {
                discarding = true
                discarded = buffer.count
                buffer = Data()
            }
        }
        return out
    }

    /// Bytes held for an unfinished line.
    public var pendingByteCount: Int { buffer.count }
}
