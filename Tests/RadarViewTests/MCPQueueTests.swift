import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender
import Synchronization
import Testing
@testable import RadarView

// MARK: MCP (M7)

/// Calls while `open_event` loads in the background (the waterspout case, 24 Aug 2023: `set_view_state` and
/// `vad_profile` on a loaded volume did not return for minutes while a 36-volume load and an ERA5 fetch ran), and
/// find_couplets' continuity outside the window asked for.
@MainActor @Suite(.serialized, .timeLimit(.minutes(8)))
struct MCPQueueTests {
    /// Answers by request id, written by the reader task.
    final class Inbox: Sendable {
        let answers = Mutex<[Int: JSONValue]>([:])
    }

    /// A flag shared with a fake fetcher.
    final class Flag: Sendable {
        private let value = Mutex(false)
        nonisolated var isSet: Bool { value.withLock { $0 } }
        nonisolated func set() { value.withLock { $0 = true } }
    }

    /// The MCP server over a toolbox's tools, driven through a memory transport.
    final class Client {
        let transport = MemoryTransport()
        let server: MCPServer
        let inbox = Inbox()
        var tasks: [Task<Void, Never>] = []

        init(_ box: MCPToolbox) {
            server = MCPServer(info: ServerInfo(name: "test", title: "Test", version: "0"), instructions: "", tools: box.tools())
            let server = self.server, transport = self.transport, inbox = self.inbox
            tasks.append(Task { await server.run(transport) })
            tasks.append(Task.detached {
                for await data in transport.outgoing {
                    if let m = try? JSONValue.parse(data), let id = m["id"]?.intValue { inbox.answers.withLock { $0[id] = m } }
                }
            })
            transport.deliver(["jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [
                "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "tests", "version": "1"],
            ]])
        }

        func call(_ id: Int, _ name: String, _ arguments: JSONValue) {
            transport.deliver(["jsonrpc": "2.0", "id": .number(Double(id)), "method": "tools/call",
                               "params": ["name": .string(name), "arguments": arguments]])
        }

        /// The answer to `id`, or nil when none came within `seconds`.
        func answer(_ id: Int, within seconds: Double) async -> JSONValue? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let m = inbox.answers.withLock({ $0[id] }) { return m }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }

        func close() {
            transport.finishInput()
        }
    }

    static func load(_ url: URL, into model: ViewerModel, select: Bool = true) throws -> RadarVolume {
        let volume = try ODIMReader.read(url: url)
        model.add(LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(volume, context: model.context),
                               timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil), select: select)
        return volume
    }

    /// A slow background load (36 volumes, the first in, one more every 3 s) and an environment fetch held until the
    /// test lets it go: a set_view_state on the loaded volume answers while the fetch is held; a column_history over
    /// volumes not loaded yet returns while the load runs, saying it waits for that load, with an ETA; the
    /// environment does not wait for the load and holds nothing while it fetches. Before, column_history and
    /// environment waited for the whole load holding the one-at-a-time gate, and every other call queued behind them.
    /// No wall-clock bounds: the target runs on the main actor, which the full parallel suite can block for a minute.
    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5"), .timeLimit(.minutes(6)))
    func singleVolumeCallsRunWhileALoadRuns() async throws {
        let fixture = LightningOverlayModelTests.fixture
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        let volume = try Self.load(fixture, into: model)
        let t0 = volume.nominalTime
        let site = AnalysisStore.siteID(volume)
        let job = MCPLoadJob(id: "load-7", start: t0, end: t0.addingTimeInterval(35 * 300), sites: [site])
        job.total = 36
        job.planned = (0..<36).map { (site: site, time: t0.addingTimeInterval(Double($0) * 300)) }
        job.finish(site: site, time: t0)
        job.loaded = 1
        box.loadJob = job
        box.waitLimit = 2
        let ticker = Task { @MainActor in
            for k in 1..<36 where job.isRunning {
                try? await Task.sleep(for: .seconds(3))
                job.finish(site: site, time: t0.addingTimeInterval(Double(k) * 300))
                job.failed += 1
            }
        }
        defer {
            job.state = .cancelled
            ticker.cancel()
        }
        // The ERA5 fetch that sat at "metadata 0/1": held until released, then a timeout.
        model.environment.planner = { request in
            var plan = EnvironmentPlan.none(request, reason: "test")
            plan.sourceID = ERA5Source.sourceID
            plan.sourceName = "ERA5 (test)"
            return plan
        }
        let fetching = Flag(), released = Flag()
        defer { released.set() }
        model.environment.fetcher = { _, _, _ in
            fetching.set()
            let deadline = Date().addingTimeInterval(300)
            while !released.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            throw URLError(.timedOut)
        }
        let client = Client(box)
        defer { client.close() }
        let point = LatLon(latitude: volume.site.latitude + 0.3, longitude: volume.site.longitude)
        client.call(1, "column_history", ["lat": .number(point.latitude), "lon": .number(point.longitude),
                                          "start": .string(ISOTime.string(t0.addingTimeInterval(3600))),
                                          "end": .string(ISOTime.string(t0.addingTimeInterval(7200)))])
        client.call(2, "environment", [:])
        client.call(3, "set_view_state", ["time": .string(ISOTime.string(t0))])
        let view = await client.answer(3, within: 120)
        #expect(view != nil, "set_view_state answered while the environment fetch is held")
        #expect(view?["result"]?["isError"] == nil, "\(String(describing: view))")
        client.call(4, "get_view_state", [:])
        #expect(await client.answer(4, within: 60) != nil, "get_view_state answers while the load and the fetch run")

        let column = await client.answer(1, within: 120)
        let result = column?["result"]
        #expect(column != nil && job.isRunning, "column_history returned within the wait limit, not after the load")
        #expect(result?["isError"] == true)
        #expect(result?["structuredContent"]?["queued_behind"] == "open_event load-7", "\(String(describing: result))")
        #expect(result?["structuredContent"]?["eta_s"]?.doubleValue != nil)
        let text = result?["content"]?[0]?["text"]?.stringValue ?? ""
        #expect(text.contains("load-7") && text.contains("Call again in about"), "\(text)")

        released.set()
        let environment = await client.answer(2, within: 120)
        #expect(environment?["result"]?["isError"] == true, "the fake fetch fails once released")
        #expect(fetching.isSet, "the environment fetched beside the load")
        #expect(job.isRunning, "the load was still running throughout")
    }

    /// The continuity check of find_couplets looks at every loaded volume within ±15 min, also outside start/end: a
    /// one-volume window no longer makes its couplets "isolated". With no other volume loaded it says so and does
    /// not count it against the reliability.
    /// Two volumes analysed in a debug build: about 30 s alone, minutes beside a full parallel suite.
    @Test(.requiresMetal,
          .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5", "fmi-supercell-2009/200906281500_fikuo_PVOL.h5"))
    func coupletContinuityLooksOutsideTheWindow() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-supercell-2009")
        let urls = ["200906281455", "200906281500"].map { directory.appendingPathComponent("\($0)_fikuo_PVOL.h5") }
        let (box, model) = try #require(try MCPFollowUpTests.makeBox())
        box.waitLimit = 900   // the analysis in a debug build
        let arguments: JSONValue = ["lat": 63.351, "lon": 27.336, "radius_km": 30, "min_vrot_ms": 5, "group_by": "none", "max_results": 40,
                                    "start": "2009-06-28T14:55Z", "end": "2009-06-28T14:55Z"]
        func couplets(_ r: ToolResult) -> [JSONValue] { r.structured?["couplets"]?.arrayValue ?? [] }

        // Only 14:55 loaded: continuity not checked, not "isolated", and not counted against the reliability.
        _ = try Self.load(urls[0], into: model)
        let alone = couplets(try await box.findCouplets(MCPArguments(arguments), .detached()))
        #expect(!alone.isEmpty)
        for c in alone {
            let flags = c["flags"]?.arrayValue?.compactMap(\.stringValue) ?? []
            #expect(flags.contains { $0.hasPrefix("continuity not checked") }, "\(flags)")
            #expect(!flags.contains { $0.hasPrefix("isolated") })
            if flags.allSatisfy({ $0.hasPrefix("continuity not checked") }) { #expect(c["reliability"] == "higher") }
        }

        // 15:00 loaded too, outside the window asked for: its couplets count.
        _ = try Self.load(urls[1], into: model, select: false)
        let window = try await box.findCouplets(MCPArguments(arguments), .detached())
        #expect(window.structured?["volumes_searched"]?.intValue == 1)
        #expect(window.structured?["continuity_volumes_outside_window"]?.intValue == 1)
        let listed = couplets(window)
        #expect(!listed.isEmpty)
        #expect(listed.allSatisfy { $0["other_volumes_loaded_15min"]?.intValue == 1 })
        #expect(listed.contains { ($0["other_volumes_with_couplet"]?.intValue ?? 0) > 0 }, "a same-sense couplet at 15:00")
        // The same couplets over both volumes get the same continuity.
        var both = arguments
        if case .object(var o) = both {
            o["end"] = "2009-06-28T15:00Z"
            both = .object(o)
        }
        let span = couplets(try await box.findCouplets(MCPArguments(both), .detached())).filter { $0["time"] == "2009-06-28T14:55:00Z" }
        for c in listed {
            let twin = span.first { $0["sweep"] == c["sweep"] && $0["at"] == c["at"] }
            #expect(twin == nil || twin?["other_volumes_with_couplet"] == c["other_volumes_with_couplet"], "\(c["at"] ?? .null)")
        }
    }
}
