import Foundation
import Testing
@testable import RadarMCP

@Suite("JSON values and JSON-RPC framing", .timeLimit(.minutes(1)))
struct FramingTests {
    @Test func jsonRoundTripAndNonFiniteNumbers() throws {
        let value: JSONValue = ["a": 1, "b": [true, nil, "x"], "c": 2.5, "d": .number(.nan), "e": .number(.infinity)]
        let text = String(decoding: try value.encoded(), as: UTF8.self)
        #expect(text == #"{"a":1,"b":[true,null,"x"],"c":2.5,"d":null,"e":null}"#)
        let back = try JSONValue.parse(text)
        #expect(back["a"]?.intValue == 1)
        #expect(back["c"]?.doubleValue == 2.5)
        #expect(back["d"] == .null)
    }

    @Test func encodedMessagesHaveNoRawNewlines() throws {
        let value: JSONValue = ["text": "line one\nline two\r\n", "path": "/a/b"]
        let data = try value.encoded()
        #expect(!data.contains(0x0A))
        #expect(!data.contains(0x0D))
        #expect(String(decoding: data, as: UTF8.self).contains("/a/b"))  // slashes not escaped
    }

    @Test func lineSplitterHandlesPartialAndMultipleLines() {
        var splitter = LineSplitter()
        #expect(splitter.feed(Data("{\"a\":".utf8)).isEmpty)
        let items = splitter.feed(Data("1}\r\n\n  \n{\"b\":2}\n{\"c\"".utf8))
        #expect(items == [.line(Data("{\"a\":1}".utf8)), .line(Data("{\"b\":2}".utf8))])
        #expect(splitter.pendingByteCount == 4)
        #expect(splitter.feed(Data(":3}\n".utf8)) == [.line(Data("{\"c\":3}".utf8))])
    }

    @Test func lineSplitterBoundsOversizedLines() {
        var splitter = LineSplitter(maximumLineLength: 8)
        #expect(splitter.feed(Data("0123456789".utf8)).isEmpty)
        #expect(splitter.pendingByteCount == 0)
        let items = splitter.feed(Data("abc\n{}\n".utf8))
        #expect(items == [.oversized(13), .line(Data("{}".utf8))])
    }

    @Test func parsesRequestsNotificationsAndErrors() throws {
        let request = JSONRPCMessage.parse(Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#.utf8))
        #expect(try request.get() == .request(id: .int(7), method: "tools/list", params: nil))
        let stringID = JSONRPCMessage.parse(Data(#"{"jsonrpc":"2.0","id":"x-1","method":"ping","params":{}}"#.utf8))
        #expect(try stringID.get() == .request(id: .string("x-1"), method: "ping", params: [:]))
        let note = JSONRPCMessage.parse(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        #expect(try note.get() == .notification(method: "notifications/initialized", params: nil))

        func failure(_ text: String) -> JSONRPCMessage.ParseFailure? {
            if case .failure(let f) = JSONRPCMessage.parse(Data(text.utf8)) { return f }
            return nil
        }
        #expect(failure("{not json")?.error.code == JSONRPCErrorCode.parseError)
        #expect(failure("[1,2]")?.error.code == JSONRPCErrorCode.invalidRequest)
        #expect(failure(#"{"id":1,"method":"x"}"#)?.id == .int(1))
        #expect(failure(#"{"jsonrpc":"2.0","id":1.5,"method":"x"}"#)?.error.code == JSONRPCErrorCode.invalidRequest)
        #expect(failure(#"{"jsonrpc":"2.0","id":2,"method":"x","params":3}"#)?.id == .int(2))
    }

    @Test func versionNegotiation() {
        #expect(ProtocolVersion.negotiate("2025-06-18") == "2025-06-18")
        #expect(ProtocolVersion.negotiate("2024-11-05") == "2024-11-05")
        #expect(ProtocolVersion.negotiate("1999-01-01") == ProtocolVersion.latestLegacy)
        #expect(ProtocolVersion.negotiate(nil) == ProtocolVersion.latestLegacy)
        #expect(ProtocolVersion.supportsStructuredContent("2025-06-18"))
        #expect(!ProtocolVersion.supportsStructuredContent("2025-03-26"))
    }
}

@Suite("Schemas and argument validation", .timeLimit(.minutes(1)))
struct SchemaTests {
    static let schema = Schema.object([
        "lat": Schema.latitude(),
        "lon": Schema.longitude(),
        "radius_km": Schema.number("Search radius", minimum: 1, maximum: 300),
        "sweep": Schema.integer("Sweep index", minimum: 0, maximum: 30),
        "format": Schema.string("Image format", enum: ["png", "jpeg"]),
        "name": Schema.string("File name", pattern: "^[a-z]+$", maxLength: 10),
        "sites": Schema.array(Schema.string("Site id"), "Sites", minItems: 1, maxItems: 3),
        "sweep_or_elevation": Schema.anyOf([Schema.integer("index"), Schema.string("elevation")], "either"),
    ], required: ["lat", "lon"])

    @Test func acceptsValidArguments() {
        let ok: JSONValue = ["lat": 62.5, "lon": 27.8, "radius_km": 40, "sweep": 0, "format": "png", "name": "abc",
                             "sites": ["fikuo"], "sweep_or_elevation": "0.3"]
        #expect(SchemaValidator.validate(ok, against: Self.schema).isEmpty)
        // An explicit null for an optional argument means "not given".
        #expect(SchemaValidator.validate(["lat": 1, "lon": 2, "format": nil], against: Self.schema).isEmpty)
    }

    @Test func reportsEachProblemAsASentence() {
        let bad: JSONValue = ["lat": 95, "radius_km": "far", "sweep": 1.5, "format": "gif", "name": "ABCDEFGHIJKL",
                              "sites": [], "colour": "red", "sweep_or_elevation": true]
        let problems = SchemaValidator.validate(bad, against: Self.schema)
        #expect(problems.contains("arguments.lon is required"))
        #expect(problems.contains("arguments.lat must be ≤ 90"))
        #expect(problems.contains("arguments.radius_km must be a number, not a string"))
        #expect(problems.contains("arguments.sweep must be an integer, not a number"))
        #expect(problems.contains(#"arguments.format must be one of "png", "jpeg""#))
        #expect(problems.contains { $0.hasPrefix("arguments.name must have at most 10") })
        #expect(problems.contains { $0.hasPrefix("arguments.name has an invalid format") })
        #expect(problems.contains("arguments.sites needs at least 1 item"))
        #expect(problems.contains { $0.hasPrefix("arguments.colour is not a known argument") })
        #expect(problems.contains("arguments.sweep_or_elevation must be integer or string"))
    }

    @Test func nestedArraysAndObjects() {
        let schema = Schema.object(["points": Schema.array(Schema.point("a point"), "points", maxItems: 2)])
        let problems = SchemaValidator.validate(["points": [["lat": 1, "lon": 2], ["lat": 1], ["lat": 1, "lon": 2]]],
                                                against: schema)
        #expect(problems.contains("arguments.points allows at most 2 items"))
        #expect(problems.contains("arguments.points[1].lon is required"))
    }

    @Test func toolNames() {
        #expect(MCPTool.isValidName("render_image"))
        #expect(!MCPTool.isValidName("render image"))
        #expect(!MCPTool.isValidName(""))
        #expect(!MCPTool.isValidName(String(repeating: "a", count: 65)))
    }
}

@Suite("Output folder path safety", .timeLimit(.minutes(1)))
struct OutputDirectoryTests {
    /// A fresh folder under `TMPDIR` when set (sandboxed runners allow only their own temporary folder), else
    /// the user's temporary directory.
    func makeRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("radarmcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func acceptsPlainNamesOnly() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = OutputDirectory(root: root)
        let url = try dir.file(named: "kuopio-1445_dbzh.png", extensions: ["png", "jpg"])
        #expect(url.deletingLastPathComponent().path == dir.root.path)

        for name in ["../x.png", "a/b.png", "/etc/x.png", ".hidden.png", "x..png", "", "a b.png", "~x.png",
                     "x.png\u{0}", "é.png", String(repeating: "a", count: 121) + ".png"] {
            #expect(throws: OutputDirectory.PathError.self) { try dir.file(named: name, extensions: ["png"]) }
        }
        #expect(throws: OutputDirectory.PathError.wrongExtension("x.sh", allowed: ["png"])) {
            try dir.file(named: "x.sh", extensions: ["png"])
        }
    }

    @Test func refusesSymlinkThatLeadsOutside() throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("evil.png"),
                                                   withDestinationURL: outside.appendingPathComponent("target.png"))
        let dir = OutputDirectory(root: root)
        #expect(throws: OutputDirectory.PathError.outside("evil.png")) {
            try dir.file(named: "evil.png", extensions: ["png"])
        }
    }

    @Test func uniqueNamesAndStems() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = OutputDirectory(root: root)
        let first = try dir.uniqueFile(stem: "fikuo 2009-06-28T14:45Z DBZH/VRAD", extension: "png")
        #expect(first.lastPathComponent == "fikuo-2009-06-28T14-45Z-DBZH-VRAD.png")
        try Data().write(to: first)
        let second = try dir.uniqueFile(stem: "fikuo 2009-06-28T14:45Z DBZH/VRAD", extension: "png")
        #expect(second.lastPathComponent == "fikuo-2009-06-28T14-45Z-DBZH-VRAD-2.png")
        #expect(OutputDirectory.safeStem("../../etc/passwd") == "etc-passwd")
        #expect(OutputDirectory.safeStem("///") == "radarview")
    }
}
