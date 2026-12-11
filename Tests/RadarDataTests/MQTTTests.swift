import Foundation
import Synchronization
import Testing
@testable import RadarData

/// A scripted broker: answers CONNECT and SUBSCRIBE, then delivers queued frames.
private final class FakeBroker: MQTTTransport, @unchecked Sendable {
    struct State {
        var sent: [[UInt8]] = []
        var inbox: [[UInt8]] = []
        var waiters: [CheckedContinuation<[UInt8], any Error>] = []
        var closed = false
    }
    let state = Mutex(State())
    let connectReturnCode: UInt8
    let endpoint: URL

    init(endpoint: URL, connectReturnCode: UInt8 = 0) {
        self.endpoint = endpoint
        self.connectReturnCode = connectReturnCode
    }

    func send(_ bytes: [UInt8]) async throws {
        let reply: [UInt8]? = state.withLock { state in
            state.sent.append(bytes)
            switch bytes.first.map({ $0 >> 4 }) {
            case 1: return [0x20, 0x02, 0x00, connectReturnCode]
            case 8: return [0x90, 0x03, bytes[2], bytes[3], 0x00]
            default: return nil
            }
        }
        if let reply { deliver(reply) }
    }

    func deliver(_ frame: [UInt8]) {
        let waiter: CheckedContinuation<[UInt8], any Error>? = state.withLock { state in
            if state.waiters.isEmpty { state.inbox.append(frame); return nil }
            return state.waiters.removeFirst()
        }
        waiter?.resume(returning: frame)
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<[UInt8], any Error>? = state.withLock { state in
                if state.closed { return .failure(MQTTError.closed) }
                if !state.inbox.isEmpty { return .success(state.inbox.removeFirst()) }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func close() {
        let waiters = state.withLock { state -> [CheckedContinuation<[UInt8], any Error>] in
            state.closed = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(throwing: MQTTError.closed) }
    }

    var sent: [[UInt8]] { state.withLock { $0.sent } }
}

@Suite struct MQTTPacketTests {
    @Test func remainingLengthEncoding() {
        #expect(MQTTPacket.encodeLength(0) == [0x00])
        #expect(MQTTPacket.encodeLength(127) == [0x7F])
        #expect(MQTTPacket.encodeLength(128) == [0x80, 0x01])
        #expect(MQTTPacket.encodeLength(16_383) == [0xFF, 0x7F])
        #expect(MQTTPacket.encodeLength(16_384) == [0x80, 0x80, 0x01])
        #expect(MQTTPacket.encodeLength(2_097_151) == [0xFF, 0xFF, 0x7F])
        #expect(MQTTPacket.encodeLength(2_097_152) == [0x80, 0x80, 0x80, 0x01])
        #expect(MQTTPacket.encodeLength(268_435_455) == [0xFF, 0xFF, 0xFF, 0x7F])
    }

    @Test func connectAndSubscribeBytes() {
        let connect = MQTTPacket.connect(clientID: "c", username: "everyone", password: "everyone", keepAlive: 30)
        let expected: [UInt8] = [0x10, 33, 0, 4] + Array("MQTT".utf8) + [4, 0xC2, 0, 30, 0, 1] + Array("c".utf8)
            + [0, 8] + Array("everyone".utf8) + [0, 8] + Array("everyone".utf8)
        #expect(connect == expected)
        let anonymous = MQTTPacket.connect(clientID: "c", username: nil, password: nil, keepAlive: 60)
        #expect(anonymous[9] == 0x02)
        let subscribe = MQTTPacket.subscribe(packetID: 1, topics: ["ORD/+/0-246-0-fivih/#"])
        #expect(subscribe == [0x82, 2 + 2 + 21 + 1, 0, 1, 0, 21] + Array("ORD/+/0-246-0-fivih/#".utf8) + [0])
        #expect(MQTTPacket.pubAck(packetID: 0x1234) == [0x40, 2, 0x12, 0x34])
    }

    @Test func decodesPacketsSplitAcrossFrames() throws {
        let payload = Array(repeating: UInt8(ascii: "x"), count: 20_000)
        let packet = MQTTPacket.publish(topic: "ORD/fi.fmi/0-246-0-fivih/DBZH", payload: payload)
        #expect(packet[1] & 0x80 != 0 && packet[2] & 0x80 != 0)   // three-byte remaining length
        var decoder = MQTTDecoder()
        var decoded: [MQTTInbound] = []
        for byte in packet {
            decoder.append([byte])
            while let next = try decoder.next() { decoded.append(next) }
        }
        #expect(decoded.count == 1)
        guard case let .publish(topic, data, qos, id, retain, dup) = decoded.first else { Issue.record("not a PUBLISH"); return }
        #expect(topic == "ORD/fi.fmi/0-246-0-fivih/DBZH" && data.count == 20_000 && qos == 0 && id == nil && !retain && !dup)
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test func decodesPacketsCoalescedInOneFrame() throws {
        let frame = [0x20, 0x02, 0x00, 0x00] + [0x90, 0x03, 0x00, 0x01, 0x00]
            + MQTTPacket.publish(topic: "a/b", payload: Array("hi".utf8), qos: 1, packetID: 7, retain: true)
            + [0xD0, 0x00] + [0x30, 0x05, 0x00]   // and the start of the next packet
        var decoder = MQTTDecoder()
        decoder.append(frame)
        var decoded: [MQTTInbound] = []
        while let next = try decoder.next() { decoded.append(next) }
        #expect(decoded == [.connAck(sessionPresent: false, returnCode: 0), .subAck(packetID: 1, returnCodes: [0]),
                            .publish(topic: "a/b", payload: Data("hi".utf8), qos: 1, packetID: 7, retain: true, duplicate: false),
                            .pingResp])
        #expect(decoder.bufferedByteCount == 3)
        decoder.append([0x01, 0x61, 0x7A, 0x7A])
        #expect(try decoder.next() == .publish(topic: "a", payload: Data("zz".utf8), qos: 0, packetID: nil, retain: false, duplicate: false))
    }

    @Test func rejectsMalformedPackets() {
        var long = MQTTDecoder()
        long.append([0x30, 0xFF, 0xFF, 0xFF, 0xFF, 0x01])
        #expect(throws: MQTTError.self) { _ = try long.next() }
        var large = MQTTDecoder()
        large.maximumPacketSize = 100
        large.append([0x30, 0xE8, 0x07])
        #expect(throws: MQTTError.packetTooLarge(1000)) { _ = try large.next() }
        var overrun = MQTTDecoder()
        overrun.append([0x30, 0x03, 0x00, 0x09, 0x61])
        #expect(throws: MQTTError.self) { _ = try overrun.next() }
        var badUTF8 = MQTTDecoder()
        badUTF8.append([0x30, 0x04, 0x00, 0x02, 0xC3, 0x28])
        #expect(throws: MQTTError.self) { _ = try badUTF8.next() }
        var zero = MQTTDecoder()
        zero.append([0x00, 0x00])
        #expect(throws: MQTTError.self) { _ = try zero.next() }
    }
}

@Suite struct MQTTClientTests {
    private let primary = URL(string: "wss://primary.test/ordmqtt") ?? URL(fileURLWithPath: "/")
    private let backup = URL(string: "wss://backup.test/ordmqtt") ?? URL(fileURLWithPath: "/")

    @Test(.timeLimit(.minutes(2))) func connectsSubscribesAndDeliversMessages() async throws {
        let broker = Box<FakeBroker?>(nil)
        let client = MQTTClient(configuration: MQTTConfiguration(endpoints: [primary], username: "everyone", password: "everyone",
                                                                 clientID: "test", keepAlive: 30),
                                transport: { url in
                                    let fake = FakeBroker(endpoint: url)
                                    broker.update { $0 = fake }
                                    return fake
                                },
                                sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let stream = client.events(subscribing: ["ORD/+/0-246-0-fivih/#"])
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .connected(endpoint: primary))
        let fake = try #require(broker.value)
        #expect(fake.sent.count == 2)
        #expect(fake.sent[0].first == 0x10 && fake.sent[1].first == 0x82)
        // Two packets in one frame, then one split over two frames, one at QoS 1.
        fake.deliver(MQTTPacket.publish(topic: "ORD/x/0-246-0-fivih/DBZH", payload: [1]) + MQTTPacket.publish(topic: "ORD/x/0-246-0-fivih/TH", payload: [2]))
        let split = MQTTPacket.publish(topic: "ORD/x/0-246-0-fivih/VRADH", payload: [3], qos: 1, packetID: 9)
        fake.deliver(Array(split.prefix(3)))
        fake.deliver(Array(split.dropFirst(3)))
        var topics: [String] = []
        for _ in 0..<3 {
            if case .message(let message)? = await iterator.next() { topics.append(message.topic) }
        }
        #expect(topics == ["ORD/x/0-246-0-fivih/DBZH", "ORD/x/0-246-0-fivih/TH", "ORD/x/0-246-0-fivih/VRADH"])
        await until { fake.sent.contains([0x40, 2, 0, 9]) }   // PUBACK for QoS 1: certain once the message is delivered
        #expect(fake.sent.contains([0x40, 2, 0, 9]))
    }

    @Test func refusedConnectionFailsOverToTheBackup() async throws {
        let attempts = Box<[URL]>([])
        let sleeps = Box<[TimeInterval]>([])
        let client = MQTTClient(configuration: MQTTConfiguration(endpoints: [primary, backup], keepAlive: 30),
                                transport: { url in
                                    attempts.update { $0.append(url) }
                                    return FakeBroker(endpoint: url, connectReturnCode: url == self.primary ? 5 : 0)
                                },
                                sleep: { seconds in
                                    sleeps.update { $0.append(seconds) }
                                    if seconds >= 10 { try await Task.sleep(for: .seconds(3600)) }
                                })
        var iterator = client.events(subscribing: ["ORD/+/x/#"]).makeAsyncIterator()
        #expect(await iterator.next() == .disconnected(endpoint: primary, reason: MQTTError.connectionRefused(returnCode: 5).description))
        #expect(await iterator.next() == .connected(endpoint: backup))
        #expect(attempts.value == [primary, backup])
    }

    /// The fake broker never answers PINGREQ: after 1.5 × keepAlive without any packet from it the client drops the
    /// connection as dead (a timeout waiting for PINGRESP), says so, and connects again. The silence is measured on
    /// the wall clock (the client's `ActivityClock`), so this takes 7.5 s, the shortest allowed (keepAlive is at least
    /// 5 s); the injected sleep only makes the pings and the reconnection's backoff quick. Each step is awaited as an
    /// event; the time limit is the hang guard.
    @Test(.timeLimit(.minutes(2))) func keepAlivePingsAndDetectsADeadConnection() async throws {
        let brokers = Box<[FakeBroker]>([])
        let client = MQTTClient(configuration: MQTTConfiguration(endpoints: [primary], keepAlive: 5),
                                transport: { url in
                                    let fake = FakeBroker(endpoint: url)
                                    brokers.update { $0.append(fake) }
                                    return fake
                                },
                                sleep: { seconds in try await Task.sleep(for: .milliseconds(seconds < 5 ? 20 : 3_600_000)) })
        var iterator = client.events(subscribing: ["t/#"]).makeAsyncIterator()
        #expect(await iterator.next() == .connected(endpoint: primary))
        let fake = try #require(brokers.value.first)
        await until { fake.sent.contains(MQTTPacket.pingRequest) }   // the keep-alive sleep is 20 ms here
        #expect(fake.sent.contains(MQTTPacket.pingRequest))
        // No PINGRESP (nor anything else) comes back: the connection is declared dead and closed.
        #expect(await iterator.next() == .disconnected(endpoint: primary, reason: MQTTError.timeout("PINGRESP").description))
        #expect(fake.state.withLock { $0.closed })
        // Then it reconnects (one endpoint, a short backoff) on a new connection, and subscribes again.
        #expect(await iterator.next() == .connected(endpoint: primary))
        #expect(brokers.value.count == 2)
        let second = try #require(brokers.value.last)
        #expect(second !== fake && second.sent.count >= 2 && second.sent[0].first == 0x10 && second.sent[1].first == 0x82,
                "CONNECT and SUBSCRIBE again")
    }

    @Test(.timeLimit(.minutes(2))) func stopsWhenTheConsumerGoesAway() async throws {
        let brokers = Box<[FakeBroker]>([])
        let client = MQTTClient(configuration: MQTTConfiguration(endpoints: [primary], keepAlive: 30),
                                transport: { url in
                                    let fake = FakeBroker(endpoint: url)
                                    brokers.update { $0.append(fake) }
                                    return fake
                                },
                                sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        do {
            var iterator = client.events(subscribing: ["t/#"]).makeAsyncIterator()
            #expect(await iterator.next() == .connected(endpoint: primary))
        }
        let fake = try #require(brokers.value.first)
        await until { fake.state.withLock { $0.closed } }   // certain once the iterator is gone
        #expect(fake.state.withLock { $0.closed })
        #expect(brokers.value.count == 1)
    }
}

@Suite struct ORDNotificationTests {
    private func fixture(_ name: String) throws -> (Data, String) {
        let data = try DataFixtures.data("mqtt/\(name)")
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (data, object["topic"] as? String ?? "")
    }

    @Test func parsesTheORDAnnouncement() throws {
        let (data, topic) = try fixture("example_ord_fi_message.json")
        let note = try #require(ORDNotification(payload: data, topic: topic))
        #expect(note.siteID == "fivih" && note.platform == "0-246-0-fivih")
        #expect(note.key == "2026/12/08/FI/fivih/SCAN/fivih@20261208T1825@0.7@DBZH_TH_VRADH.h5")
        #expect(note.href.host() == "s3.r1.cloud.eumetsat.int")
        #expect(note.quantity == "VRADH" && note.elevation == 0.7 && note.object == "SCAN")
        #expect(note.nbins == 748 && note.nrays == 360 && note.rscale == 250 && note.length == 293_025)
        #expect(note.dataTime == utcDate(2026, 12, 8, 18, 27, 22))
        #expect(note.publishedAt == utcDate(2026, 12, 8, 18, 28, 35))
        #expect(abs((note.latitude ?? 0) - 60.556) < 0.001 && abs((note.longitude ?? 0) - 24.496) < 0.001)
        #expect(ORDKey(key: note.key) != nil)
        #expect(note.revision == "2026-12-08T18:27:22Z-250m")
    }

    @Test func parsesTheWIS2Variant() throws {
        let (data, topic) = try fixture("example_wis2_message.json")
        let note = try #require(ORDNotification(payload: data, topic: topic))
        #expect(note.siteID == "norsg" && note.object == "PVOL" && note.quantity == "DBZH")
        #expect(note.href.host() == "object-store.os-api.cci1.ecmwf.int")
        #expect(abs((note.latitude ?? 0) - 69.2186) < 0.001 && abs((note.longitude ?? 0) - 23.4398) < 0.001)
        #expect(note.revision == nil)
    }

    @Test func deduplication() throws {
        let (data, topic) = try fixture("example_ord_fi_message.json")
        let note = try #require(ORDNotification(payload: data, topic: topic))
        // The same file announced for another quantity: same key.
        var other = note
        other.quantity = "DBZH"
        #expect(other.deduplicationKey == note.deduplicationKey)
        // The FMI 0.7° key rewritten with the 500 m sweep (another time and geometry): a new key.
        var rewritten = note
        rewritten.dataTime = utcDate(2026, 12, 8, 18, 26, 50)
        rewritten.rscale = 500
        rewritten.nbins = 500
        #expect(rewritten.deduplicationKey != note.deduplicationKey)
        // PVOL: every sweep announced; one key per file.
        var pvol = note
        pvol.object = "PVOL"
        var pvolOtherSweep = pvol
        pvolOtherSweep.dataTime = utcDate(2026, 12, 8, 18, 28, 0)
        pvolOtherSweep.elevation = 25
        #expect(pvol.deduplicationKey == pvolOtherSweep.deduplicationKey)

        var recent = RecentKeys(capacity: 2)
        #expect(recent.insert("a") && !recent.insert("a") && recent.insert("b") && recent.insert("c"))
        #expect(recent.count == 2 && recent.insert("a"))
    }

    /// Regression: the DWD and MeteoGate live feeds kept every emitted file and volume key in plain sets for the life
    /// of a live session. They use the bounded `RecentKeys` now, which forgets the oldest keys.
    @Test func recentKeysForgetTheOldest() {
        var recent = RecentKeys(capacity: 3)
        var inserted = 0
        for i in 0..<10 where recent.insert("k\(i)") { inserted += 1 }
        #expect(inserted == 10 && recent.count == 3)
        #expect(!recent.contains("k6") && recent.contains("k7") && recent.contains("k9"))
        let again = recent.insert("k8"), back = recent.insert("k0")
        #expect(!again && back)
        #expect(!recent.contains("k7") && recent.count == 3)
    }

    @Test func rejectsUnusablePayloads() {
        let bad: [String] = [
            "", "[]", "{}", #"{"links":[]}"#,
            #"{"links":[{"type":"text/html","href":"https://x/b/2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5"}]}"#,
            #"{"links":[{"type":"application/x-odim","href":"http://x/b/2026/12/08/FI/fivih/SCAN/a.h5"}]}"#,
            #"{"links":[{"type":"application/x-odim","href":"https://x/short.h5"}]}"#,
            #"{"properties":{"platform":"0-246-0-FI VIH"},"links":[{"type":"application/x-odim","href":"https://x/b/2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5"}]}"#,
        ]
        for text in bad { #expect(ORDNotification(payload: Data(text.utf8), topic: "t") == nil, "\(text)") }
        let minimal = #"{"links":[{"type":"application/x-odim","href":"https://x/b/2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5","length":"12"}],"properties":{"radar_meta":{"nbins":"NaN"}}}"#
        let note = ORDNotification(payload: Data(minimal.utf8), topic: "t")
        #expect(note?.siteID == "fivih" && note?.length == 12 && note?.nbins == nil)
    }

    /// Regression: `Int(_:)` of an announced nbins/nrays of 1e20 or an rscale of 1e300 (in `revision`) trapped.
    /// Out-of-range numbers are missing now.
    @Test func outOfRangeNumbersAreMissing() throws {
        func note(nbins: String, nrays: String, rscale: String) throws -> ORDNotification {
            let json = """
            {"type":"Feature","properties":{"platform":"0-246-0-fivih","datetime":"2026-12-08T18:10:00Z",
             "pubtime":"2026-12-08T18:11:00Z","radar_meta":{"object":"SCAN","nbins":\(nbins),"nrays":\(nrays),"rscale":\(rscale)}},
             "links":[{"type":"application/x-odim","length":1000,
               "href":"https://s3.r1.cloud.eumetsat.int/openradar-24h/2026/12/08/FI/fivih/SCAN/fivih@20261208T1810@0.3@DBZH.h5"}]}
            """
            return try #require(ORDNotification(payload: Data(json.utf8), topic: "ORD/FI/0-246-0-fivih/DBZH"))
        }
        let huge = try note(nbins: "1e20", nrays: "-1e20", rscale: "1e300")
        #expect(huge.nbins == nil && huge.nrays == nil && huge.rscale == nil)
        #expect(huge.revision == "2026-12-08T18:10:00Z")
        let fraction = try note(nbins: "500.5", nrays: "360", rscale: "-500")
        #expect(fraction.nbins == nil && fraction.nrays == 360 && fraction.rscale == nil)
        let sane = try note(nbins: "500", nrays: "360", rscale: "500")
        #expect(sane.nbins == 500 && sane.rscale == 500 && sane.revision == "2026-12-08T18:10:00Z-500m")
    }
}
