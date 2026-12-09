import Foundation
import Synchronization

// A minimal subscribe-only MQTT 3.1.1 client over WebSocket (subprotocol "mqtt"), enough for MeteoGate's
// announcement broker: CONNECT with user name and password, SUBSCRIBE at QoS 0, PINGREQ keep-alive, PUBLISH
// parsing (QoS 0, and QoS 1/2 acknowledged), reconnection with backoff and failover across endpoints.
// Written on URLSessionWebSocketTask rather than pulling in SwiftNIO (mqtt-nio): the protocol subset is
// small and this keeps RadarData free of third-party dependencies.

// MARK: - Packets

public enum MQTTError: Error, Sendable, Equatable, CustomStringConvertible {
    case malformed(String)
    case packetTooLarge(Int)
    case connectionRefused(returnCode: UInt8)
    case subscriptionRefused(topics: [String])
    case timeout(String)
    case closed

    public var description: String {
        switch self {
        case .malformed(let what): "malformed MQTT packet: \(what)"
        case .packetTooLarge(let size): "MQTT packet of \(size) bytes exceeds the limit"
        case .connectionRefused(let code): "MQTT connection refused (return code \(code))"
        case .subscriptionRefused(let topics): "MQTT subscription refused for \(topics.joined(separator: ", "))"
        case .timeout(let what): "MQTT timeout waiting for \(what)"
        case .closed: "MQTT connection closed"
        }
    }
}

/// Packets the client receives.
enum MQTTInbound: Sendable, Equatable {
    case connAck(sessionPresent: Bool, returnCode: UInt8)
    case subAck(packetID: UInt16, returnCodes: [UInt8])
    case unsubAck(packetID: UInt16)
    case publish(topic: String, payload: Data, qos: UInt8, packetID: UInt16?, retain: Bool, duplicate: Bool)
    case pubRel(packetID: UInt16)
    case pingResp
    /// Any other control packet (type 1…15), ignored by the client.
    case other(type: UInt8)
}

/// Encoding of the packets the client sends.
enum MQTTPacket {
    static let pingRequest: [UInt8] = [0xC0, 0x00]
    static let disconnect: [UInt8] = [0xE0, 0x00]

    /// Variable-length "remaining length" (1–4 bytes, 7 bits each, least significant first).
    static func encodeLength(_ length: Int) -> [UInt8] {
        precondition(length >= 0 && length <= 268_435_455)
        var value = length
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value % 128)
            value /= 128
            if value > 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value > 0
        return bytes
    }

    static func string(_ text: String) -> [UInt8] {
        let utf8 = Array(text.utf8.prefix(65_535))
        return [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
    }

    static func packet(_ header: UInt8, _ body: [UInt8]) -> [UInt8] {
        [header] + encodeLength(body.count) + body
    }

    static func connect(clientID: String, username: String?, password: String?, keepAlive: UInt16,
                        cleanSession: Bool = true) -> [UInt8] {
        var flags: UInt8 = cleanSession ? 0x02 : 0
        if username != nil { flags |= 0x80 }
        if username != nil, password != nil { flags |= 0x40 }
        var body = string("MQTT") + [0x04, flags, UInt8(keepAlive >> 8), UInt8(keepAlive & 0xFF)]
        body += string(clientID)
        if let username {
            body += string(username)
            if let password { body += string(password) }
        }
        return packet(0x10, body)
    }

    /// SUBSCRIBE at QoS 0 for every topic filter.
    static func subscribe(packetID: UInt16, topics: [String]) -> [UInt8] {
        var body: [UInt8] = [UInt8(packetID >> 8), UInt8(packetID & 0xFF)]
        for topic in topics { body += string(topic) + [0x00] }
        return packet(0x82, body)
    }

    static func unsubscribe(packetID: UInt16, topics: [String]) -> [UInt8] {
        var body: [UInt8] = [UInt8(packetID >> 8), UInt8(packetID & 0xFF)]
        for topic in topics { body += string(topic) }
        return packet(0xA2, body)
    }

    static func pubAck(packetID: UInt16) -> [UInt8] { [0x40, 0x02, UInt8(packetID >> 8), UInt8(packetID & 0xFF)] }
    /// QoS 2 receive: PUBREC, then PUBCOMP when the server's PUBREL arrives.
    static func pubRec(packetID: UInt16) -> [UInt8] { [0x50, 0x02, UInt8(packetID >> 8), UInt8(packetID & 0xFF)] }
    static func pubComp(packetID: UInt16) -> [UInt8] { [0x70, 0x02, UInt8(packetID >> 8), UInt8(packetID & 0xFF)] }

    /// Encodes a PUBLISH (used by tests to play the broker).
    static func publish(topic: String, payload: [UInt8], qos: UInt8 = 0, packetID: UInt16 = 0, retain: Bool = false) -> [UInt8] {
        var body = string(topic)
        if qos > 0 { body += [UInt8(packetID >> 8), UInt8(packetID & 0xFF)] }
        body += payload
        return packet(0x30 | (qos << 1) | (retain ? 1 : 0), body)
    }
}

/// Splits a byte stream into MQTT packets. WebSocket frames need not align with packets: one frame may hold
/// several packets, and a packet may span frames.
struct MQTTDecoder: Sendable {
    /// Largest packet accepted (ORD announcements are ~2.5 kB).
    var maximumPacketSize = 1 << 20
    private var buffer: [UInt8] = []
    private var offset = 0

    var bufferedByteCount: Int { buffer.count - offset }

    mutating func append(_ data: some Sequence<UInt8>) {
        if offset > 65_536, offset * 2 > buffer.count {
            buffer.removeFirst(offset)
            offset = 0
        }
        buffer.append(contentsOf: data)
    }

    /// The next complete packet, or nil if more bytes are needed.
    mutating func next() throws -> MQTTInbound? {
        let available = buffer.count - offset
        guard available >= 2 else { return nil }
        let header = buffer[offset]
        var length = 0
        var multiplier = 1
        var index = offset + 1
        while true {
            guard index < buffer.count else { return nil }
            let byte = buffer[index]
            length += Int(byte & 0x7F) * multiplier
            index += 1
            if byte & 0x80 == 0 { break }
            multiplier *= 128
            guard multiplier <= 128 * 128 * 128 else { throw MQTTError.malformed("remaining length longer than 4 bytes") }
        }
        guard length <= maximumPacketSize else { throw MQTTError.packetTooLarge(length) }
        guard buffer.count - index >= length else { return nil }
        let body = Array(buffer[index..<(index + length)])
        offset = index + length
        if offset == buffer.count { buffer.removeAll(keepingCapacity: true); offset = 0 }
        return try Self.parse(header: header, body: body)
    }

    static func parse(header: UInt8, body: [UInt8]) throws -> MQTTInbound {
        let type = header >> 4
        func u16(_ i: Int) -> UInt16 { UInt16(body[i]) << 8 | UInt16(body[i + 1]) }
        switch type {
        case 2:
            guard body.count == 2 else { throw MQTTError.malformed("CONNACK of \(body.count) bytes") }
            return .connAck(sessionPresent: body[0] & 1 == 1, returnCode: body[1])
        case 3:
            let qos = (header >> 1) & 0x03
            guard qos < 3 else { throw MQTTError.malformed("PUBLISH with QoS 3") }
            guard body.count >= 2 else { throw MQTTError.malformed("PUBLISH without topic") }
            let topicLength = Int(u16(0))
            var position = 2 + topicLength
            guard body.count >= position else { throw MQTTError.malformed("PUBLISH topic overruns the packet") }
            guard let topic = String(validating: body[2..<position], as: UTF8.self) else {
                throw MQTTError.malformed("PUBLISH topic is not UTF-8")
            }
            var packetID: UInt16?
            if qos > 0 {
                guard body.count >= position + 2 else { throw MQTTError.malformed("PUBLISH without packet id") }
                packetID = u16(position)
                position += 2
            }
            return .publish(topic: topic, payload: Data(body[position...]), qos: qos, packetID: packetID,
                            retain: header & 1 == 1, duplicate: header & 0x08 != 0)
        case 9:
            guard body.count >= 3 else { throw MQTTError.malformed("SUBACK of \(body.count) bytes") }
            return .subAck(packetID: u16(0), returnCodes: Array(body[2...]))
        case 11:
            guard body.count == 2 else { throw MQTTError.malformed("UNSUBACK of \(body.count) bytes") }
            return .unsubAck(packetID: u16(0))
        case 6:
            guard body.count == 2 else { throw MQTTError.malformed("PUBREL of \(body.count) bytes") }
            return .pubRel(packetID: u16(0))
        case 13:
            return .pingResp
        case 1...15:
            return .other(type: type)
        default:
            throw MQTTError.malformed("packet type 0")
        }
    }
}

// MARK: - Transport

/// One bidirectional message connection (a WebSocket). Abstracted so tests can play the broker.
protocol MQTTTransport: Sendable {
    func send(_ bytes: [UInt8]) async throws
    /// The next message's bytes; throws when the connection ends.
    func receive() async throws -> [UInt8]
    func close()
}

final class WebSocketTransport: MQTTTransport {
    private let task: URLSessionWebSocketTask

    /// `session` should send the generic User-Agent (RadarHTTP.session does).
    init(url: URL, session: URLSession) {
        task = session.webSocketTask(with: url, protocols: ["mqtt"])
        task.maximumMessageSize = 4 << 20
        task.resume()
    }

    func send(_ bytes: [UInt8]) async throws {
        try await task.send(.data(Data(bytes)))
    }

    func receive() async throws -> [UInt8] {
        let task = self.task
        return try await withTaskCancellationHandler {
            switch try await task.receive() {
            case .data(let data): return Array(data)
            case .string(let text): return Array(text.utf8)
            @unknown default: return []
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Client

public struct MQTTConfiguration: Sendable, Hashable {
    /// `wss://` endpoints tried in order; after a failure the next one is used (primary → backup → primary …).
    public var endpoints: [URL]
    public var username: String?
    public var password: String?
    /// A random client id per connection unless set; it carries no user information.
    public var clientID: String?
    /// Seconds; PINGREQ goes out after `keepAlive / 2` of silence, and the connection is dropped when nothing
    /// arrives for `1.5 × keepAlive`.
    public var keepAlive: UInt16
    public var connectTimeout: TimeInterval
    /// Backoff after every endpoint failed once: 1, 2, 4 … seconds up to this.
    public var maximumBackoff: TimeInterval

    public init(endpoints: [URL], username: String? = nil, password: String? = nil, clientID: String? = nil,
                keepAlive: UInt16 = 30, connectTimeout: TimeInterval = 15, maximumBackoff: TimeInterval = 60) {
        self.endpoints = endpoints; self.username = username; self.password = password; self.clientID = clientID
        self.keepAlive = max(5, keepAlive); self.connectTimeout = connectTimeout; self.maximumBackoff = maximumBackoff
    }

    /// MeteoGate's ORD broker and its backup, anonymous (`everyone` / `everyone`).
    public static let meteoGate = MQTTConfiguration(
        endpoints: [URL(string: "wss://radar-mqtt.meteogate.eu:443/ordmqtt"),
                    URL(string: "wss://radar-backup.meteogate.eu:443/ordmqtt")].compactMap { $0 },
        username: "everyone", password: "everyone")
}

public struct MQTTMessage: Sendable, Hashable {
    public var topic: String
    public var payload: Data
    public var receivedAt: Date
}

public enum MQTTEvent: Sendable, Hashable {
    /// Connected and subscribed.
    case connected(endpoint: URL)
    case message(MQTTMessage)
    /// The connection ended or could not be made; the client retries.
    case disconnected(endpoint: URL, reason: String)
}

/// Subscribe-only MQTT client. Nothing happens until `events(subscribing:)` is iterated, and everything stops
/// when the stream's consumer goes away (the WebSocket is closed).
public final class MQTTClient: Sendable {
    typealias TransportFactory = @Sendable (URL) -> any MQTTTransport
    typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    public let configuration: MQTTConfiguration
    private let makeTransport: TransportFactory
    private let sleep: Sleep

    public convenience init(configuration: MQTTConfiguration = .meteoGate, session: URLSession? = nil) {
        let session = session ?? RadarHTTP.session
        self.init(configuration: configuration, transport: { WebSocketTransport(url: $0, session: session) },
                  sleep: { try await Task.sleep(for: .seconds($0)) })
    }

    init(configuration: MQTTConfiguration, transport: @escaping TransportFactory, sleep: @escaping Sleep) {
        self.configuration = configuration
        self.makeTransport = transport
        self.sleep = sleep
    }

    /// Connects, subscribes to `topics` (QoS 0) and yields messages until the consumer stops; reconnects (and
    /// re-subscribes) after any failure. Never finishes on its own while being iterated.
    public func events(subscribing topics: [String]) -> AsyncStream<MQTTEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: MQTTEvent.self, bufferingPolicy: .bufferingNewest(10_000))
        let task = Task { [self] in
            await run(topics: topics, continuation: continuation)
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func run(topics: [String], continuation: AsyncStream<MQTTEvent>.Continuation) async {
        let endpoints = configuration.endpoints
        guard !endpoints.isEmpty, !topics.isEmpty else { return }
        var index = 0
        var round = 0
        while !Task.isCancelled {
            let endpoint = endpoints[index % endpoints.count]
            let started = Date()
            do {
                try await session(endpoint: endpoint, topics: topics, continuation: continuation)
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                continuation.yield(.disconnected(endpoint: endpoint, reason: String(describing: error)))
            }
            if Task.isCancelled { return }
            // A connection that lived a while resets the backoff and returns to the primary endpoint.
            if Date().timeIntervalSince(started) > 120 {
                index = 0
                round = 0
                continue
            }
            index += 1
            if index % endpoints.count == 0 {
                let delay = min(configuration.maximumBackoff, pow(2, Double(round)))
                round += 1
                do { try await sleep(delay) } catch { return }
            }
        }
    }

    /// One connection: CONNECT, SUBSCRIBE, then messages until it fails. Throws when it ends.
    private func session(endpoint: URL, topics: [String], continuation: AsyncStream<MQTTEvent>.Continuation) async throws {
        let transport = makeTransport(endpoint)
        defer { transport.close() }
        // Closing the transport is what unblocks a pending receive: on cancellation, on a timeout, and when
        // one of the two loops below fails.
        try await withTaskCancellationHandler {
            try await connectAndListen(transport: transport, endpoint: endpoint, topics: topics, continuation: continuation)
        } onCancel: {
            transport.close()
        }
    }

    private func connectAndListen(transport: any MQTTTransport, endpoint: URL, topics: [String],
                                  continuation: AsyncStream<MQTTEvent>.Continuation) async throws {
        let reader = PacketReader(transport: transport)
        let keepAlive = TimeInterval(configuration.keepAlive)
        let clientID = configuration.clientID ?? "radarview-" + UUID().uuidString.prefix(12).lowercased()
        try await transport.send(MQTTPacket.connect(clientID: clientID, username: configuration.username,
                                                    password: configuration.password, keepAlive: configuration.keepAlive))
        let ack = try await withTimeout(configuration.connectTimeout, "CONNACK", onTimeout: transport.close) {
            try await reader.next()
        }
        guard case .connAck(_, let code) = ack else { throw MQTTError.malformed("expected CONNACK, got \(ack)") }
        guard code == 0 else { throw MQTTError.connectionRefused(returnCode: code) }

        try await transport.send(MQTTPacket.subscribe(packetID: 1, topics: topics))
        let activity = ActivityClock()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [sleep] in
                // Keep-alive: a PINGREQ every keepAlive/2; the connection counts as dead after 1.5 × keepAlive
                // without any packet from the broker.
                while true {
                    try await sleep(keepAlive / 2)
                    let silence = Date().timeIntervalSince(activity.lastInbound)
                    if silence > keepAlive * 1.5 { throw MQTTError.timeout("PINGRESP") }
                    try await transport.send(MQTTPacket.pingRequest)
                }
            }
            group.addTask {
                var subscribed = false
                while true {
                    let packet = try await reader.next()
                    activity.touch()
                    switch packet {
                    case .subAck(_, let codes):
                        let refused = zip(topics, codes).filter { $0.1 == 0x80 }.map(\.0)
                        guard refused.isEmpty else { throw MQTTError.subscriptionRefused(topics: refused) }
                        if !subscribed { continuation.yield(.connected(endpoint: endpoint)) }
                        subscribed = true
                    case let .publish(topic, payload, qos, packetID, _, _):
                        if qos == 1, let packetID { try await transport.send(MQTTPacket.pubAck(packetID: packetID)) }
                        if qos == 2, let packetID { try await transport.send(MQTTPacket.pubRec(packetID: packetID)) }
                        continuation.yield(.message(MQTTMessage(topic: topic, payload: payload, receivedAt: Date())))
                    case .pubRel(let packetID):
                        // QoS 2 handshake (we subscribe at QoS 0, so brokers should not use it; defensive).
                        try await transport.send(MQTTPacket.pubComp(packetID: packetID))
                    default:
                        break
                    }
                }
            }
            defer {
                transport.close()
                group.cancelAll()
            }
            try await group.next()
        }
    }

    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ what: String, onTimeout: @escaping @Sendable () -> Void,
                                          _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask { [sleep] in
                try await sleep(seconds)
                onTimeout()
                throw MQTTError.timeout(what)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw MQTTError.timeout(what) }
            return first
        }
    }
}

/// Reads packets from a transport, buffering partial ones.
private final class PacketReader: Sendable {
    private let transport: any MQTTTransport
    private let decoder = Mutex(MQTTDecoder())

    init(transport: any MQTTTransport) { self.transport = transport }

    func next() async throws -> MQTTInbound {
        while true {
            if let packet = try decoder.withLock({ try $0.next() }) { return packet }
            try Task.checkCancellation()
            let bytes = try await transport.receive()
            decoder.withLock { $0.append(bytes) }
        }
    }
}

private final class ActivityClock: Sendable {
    private let state = Mutex(Date())
    var lastInbound: Date { state.withLock { $0 } }
    func touch() { state.withLock { $0 = Date() } }
}
