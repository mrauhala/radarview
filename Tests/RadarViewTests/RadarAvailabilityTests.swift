import Foundation
@testable import RadarData
import RadarMCP
@testable import RadarModel
import Synchronization
import Testing
@testable import RadarView

/// find_radars at a past time: Moore, Oklahoma, 20 May 2013 20:15Z. Every radar within 150 km was "available" by its
/// source's archive window and the Norman TDWR (tokc, 7 km) was recommended, but only KTLX holds volumes then. The
/// nearest radars' archives are now listed (a fake lister here: no network), and the open_event memory warning.
@Suite struct RadarAvailabilityTests {
    static let time = ISO8601DateFormatter().date(from: "2013-05-20T20:15:00Z")!

    /// A lister that holds volumes only for `with`, fails for `failing` and never answers for `silent` (it ignores
    /// cancellation); counts its calls.
    nonisolated final class FakeLister: Sendable {
        let with: Set<String>, failing: Set<String>, silent: Set<String>
        let calls = Mutex<[String]>([])
        init(with: Set<String>, failing: Set<String> = [], silent: Set<String> = []) {
            self.with = with
            self.failing = failing
            self.silent = silent
        }
        func list(_ source: any RadarSource, _ site: RadarSite, _ interval: DateInterval) async throws -> [VolumeReference] {
            let id = site.id.lowercased()
            calls.withLock { $0.append(id) }
            if silent.contains(id) { await Task.detached { try? await Task.sleep(for: .seconds(120)) }.value }
            if failing.contains(id) { throw URLError(.timedOut) }
            guard with.contains(id) else { return [] }
            let t = interval.start.addingTimeInterval(1800)
            return [VolumeReference(sourceID: source.id, siteID: id, nominalTime: t,
                                    url: URL(string: "https://example.invalid/\(id)/\(Int(t.timeIntervalSince1970))")!)]
        }
    }

    static func site(_ id: String) -> RadarSite { RadarSite(id: id, name: id, latitude: 35.3, longitude: -97.5, height: 370) }

    @Test(.timeLimit(.minutes(10))) func eachRadarIsListedOnceAndASilentListingIsNotWaitedFor() async {
        let fake = FakeLister(with: ["ktlx"], failing: ["kinx"], silent: ["kvnx"])
        // 10 s: the fakes that answer do so at once, also on a busy runner (with 0.3 s they could lose the race to the
        // timer); the silent one sleeps 120 s, so the time below still shows it is not waited for.
        let checker = VolumePresenceChecker(timeout: .seconds(10)) { try await fake.list($0, $1, $2) }
        let source = NEXRADSource()
        let targets: [(source: any RadarSource, site: RadarSite)] = ["tokc", "ktlx", "kinx", "kvnx"].map { (source, Self.site($0)) }
        let window = VolumePresenceChecker.window(around: Self.time)
        // Off the main actor, so the time measured is the checker's.
        let (answers, seconds) = await Task.detached {
            let start = ContinuousClock.now
            let answers = await checker.check(targets, in: window)
            return (answers, start.duration(to: .now) / .seconds(1))
        }.value
        #expect(answers[0] == .noVolumes && answers[1] == .volumes(1))
        #expect(answers[2] == .notChecked("the listing failed: " + RadarErrorText.describe(URLError(.timedOut))), "\(answers[2])")
        #expect(answers[3] == .notChecked("the listing took longer than 10 s"), "\(answers[3])")
        #expect(seconds < 60, "the silent listing (120 s) was waited for: \(seconds) s")
        // A past hour is kept: listed again, only the ones that did not answer are asked.
        _ = await checker.check(targets, in: window)
        #expect(fake.calls.withLock { $0.sorted() } == ["kinx", "kinx", "ktlx", "kvnx", "kvnx", "tokc"])
    }

    @Test(.requiresMetal)
    func findRadarsRecommendsTheNearestRadarWithVolumes() async throws {
        let (box, _) = try #require(try MCPFollowUpTests.makeBox())
        let fake = FakeLister(with: ["ktlx"])
        box.presence = VolumePresenceChecker(timeout: .seconds(20)) { try await fake.list($0, $1, $2) }
        let result = try await box.findRadars(MCPArguments(["lat": 35.339, "lon": -97.487, "time": "2013-05-20T20:15Z",
                                                            "radius_km": 150, "source": "nexrad"]))
        let data = try #require(result.structured)
        let summary = data["summary"]?.stringValue ?? ""
        #expect(data["recommended"]?["site"]?.stringValue?.lowercased() == "ktlx", "\(summary)")
        let radars = data["radars"]?.arrayValue ?? []
        let ktlx = try #require(radars.firstIndex { $0["site"]?.stringValue?.lowercased() == "ktlx" })
        #expect(ktlx == 5, "tokc, tok2, fop1, kcri and koun are nearer")
        for (i, r) in radars.enumerated() {
            let status = r["retention"]?["status"]?.stringValue
            if i < ktlx {
                #expect(status == "no volumes at this time", "\(r)")
            } else if i == ktlx {
                #expect(status == "available" && r["retention"]?["volumes_within_30_min"]?.intValue == 1)
            } else if i >= 2 * MCPToolbox.presenceCandidates {
                #expect(status == "not checked", "\(r)")
            }
        }
        #expect(summary.contains("Nearest with volumes at that time: ktlx (nexrad) at 18 km") && summary.contains("No volumes at that time: "), "\(summary)")
        // No listing answers: never "available"; the nearest is recommended as not verified.
        let silent = FakeLister(with: [], failing: Set(radars.compactMap { $0["site"]?.stringValue?.lowercased() }))
        box.presence = VolumePresenceChecker(timeout: .seconds(20)) { try await silent.list($0, $1, $2) }
        let unverified = try await box.findRadars(MCPArguments(["lat": 35.339, "lon": -97.487, "time": "2013-05-20T20:15Z",
                                                                "radius_km": 150, "source": "nexrad"]))
        let unchecked = try #require(unverified.structured)
        let text = unchecked["summary"]?.stringValue ?? ""
        #expect(unchecked["radars"]?.arrayValue?.allSatisfy { $0["retention"]?["status"]?.stringValue == "not checked" } == true)
        #expect(unchecked["recommended_note"] != nil && text.contains("volumes not verified"), "\(text)")
    }

    /// open_event by place lists the nearest archives the same way, 4 at a time, and passes over the radars with no
    /// volume in the range without planning them (the five radars nearer Moore than KTLX). Here none holds any, so
    /// nothing is planned (no network) and the failure names each radar passed over, nearest first.
    @Test(.requiresMetal, .timeLimit(.minutes(10)))
    func openEventPassesOverRadarsWithoutVolumes() async throws {
        let (box, _) = try #require(try MCPFollowUpTests.makeBox())
        let fake = FakeLister(with: [])
        box.presence = VolumePresenceChecker(timeout: .seconds(20)) { try await fake.list($0, $1, $2) }
        let context = ToolContext(requestID: .int(1), progress: { _, _, _ in }, log: { _, _ in })
        var text = ""
        do {
            let result = try await box.openEvent(MCPArguments(["lat": 35.339, "lon": -97.487, "source": "nexrad",
                                                               "start": "2013-05-20T20:03Z", "end": "2013-05-20T20:08Z"]), context)
            text = result.content.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
        } catch {
            text = "\(error)"
        }
        let calls = fake.calls.withLock { $0 }
        // Every radar within 250 km (11, up to 12) is listed once, the nearest four first.
        #expect(Set(calls.prefix(4)) == ["tokc", "tok2", "fop1", "kcri"] && Set(calls).count == calls.count
                && (6...3 * MCPToolbox.presenceCandidates).contains(calls.count), "\(calls)")
        #expect(text.contains("tokc: no volumes in the range") && text.contains("koun: no volumes in the range"), "\(text)")
        let order = ["tokc", "fop1", "koun", "ktlx"].compactMap { text.range(of: "\($0):")?.lowerBound }
        #expect(order.count == 4 && order == order.sorted(), "nearest first: \(text)")
    }

    /// The Moore report: 28 KTLX volumes came to 3943 MB of the 4096 MB cap without a word from open_event.
    @Test func openEventWarnsNearTheCap() throws {
        let job = MCPLoadJob(id: "load-1", start: Self.time, end: Self.time.addingTimeInterval(7200), sites: ["ktlx"])
        job.total = 28
        job.loaded = 1
        job.analysisGrowth = 1.7
        job.loadedBytes = 70 << 20                       // 28 × 70 × 1.7 = 3332 MB: 81 %
        #expect(job.memoryWarning == nil)
        job.loadedBytes = 80 << 20                       // 3808 MB: 93 %
        let warning = try #require(job.memoryWarning)
        #expect(warning == "about 3808 MB of planes, 93 % of the 4096 MB cap: one more radar like this needs about 3808 MB and has "
                + "288 MB left, so its load would stop after about 2 volumes; to add one, set max_volumes_per_radar to about 13 or "
                + "shorten the window", "\(warning)")
        job.loadedBytes = 100 << 20                      // 4760 MB: over
        #expect(job.memoryWarning == "about 4760 MB of planes for all 28 volumes, over the 4096 MB cap: loading stops after about 24 "
                + "(the later volumes are not loaded; nothing loaded is evicted); set max_volumes_per_radar to about 21 (10 to add a "
                + "radar) or shorten the window", "\(job.memoryWarning ?? "")")
    }
}
