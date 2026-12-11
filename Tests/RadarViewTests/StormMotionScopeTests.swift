import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// A storm motion set by hand belongs to its event: opening another event (no radar in common, or a span that does not
/// overlap) clears it back to automatic and says so; the same event keeps it; a saved event's own motion comes back
/// with its view. Before, a motion set for one event (229°/19 m/s at Ahti, 2021) silently moved the high-Nyquist
/// reference gates of the next one (Utö, 2017: moved_km 1.3–4.5 km instead of 0), and find_couplets did not say which
/// motion it used.
@MainActor
struct StormMotionScopeTests {
    static func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test func sameEventNeedsARadarInCommonAndOverlappingSpans() {
        let ahti = EventScope(sites: ["FIUTA"], start: Self.at("2021-06-21T11:20:00Z"), end: Self.at("2021-06-21T11:55:00Z"))
        #expect(ahti.sites == ["fiuta"])
        #expect(ahti.sameEvent(as: EventScope(sites: ["fiuta", "finur"], start: Self.at("2021-06-21T11:50:00Z"), end: Self.at("2021-06-21T12:30:00Z"))))
        #expect(ahti.sameEvent(as: EventScope(sites: ["fiuta"], start: Self.at("2021-06-21T11:55:00Z"), end: Self.at("2021-06-21T12:30:00Z"))),
                "touching spans")
        #expect(!ahti.sameEvent(as: EventScope(sites: ["fikor"], start: Self.at("2021-06-21T11:20:00Z"), end: Self.at("2021-06-21T11:55:00Z"))),
                "no radar in common")
        #expect(!ahti.sameEvent(as: EventScope(sites: ["fiuta"], start: Self.at("2021-06-22T11:20:00Z"), end: Self.at("2021-06-22T11:55:00Z"))),
                "another day")
        // Local files (radars unknown): the span decides.
        #expect(ahti.sameEvent(as: EventScope(sites: [String](), start: Self.at("2021-06-21T11:30:00Z"), end: Self.at("2021-06-21T11:40:00Z"))))
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-supercell-2009/200906281455_fikuo_PVOL.h5"))
    func aMotionSetForOneEventIsClearedForAnother() throws {
        let url = AnalysisCancellationTests.fixture
        let context = try RenderContext()
        let volume = try ODIMReader.read(url: url)
        let site = AnalysisStore.siteID(volume)
        let model = ViewerModel(context: context, persists: false)
        model.add(try AnalysisCancellationTests.loaded("k", volume, context: context), select: true)
        let ahti = WindVector(speed: 19, directionFrom: 229)
        model.setStormMotion(.fixed(u: ahti.u, v: ahti.v, label: "set by Claude"))
        #expect(model.analysis.motionScope == EventScope(sites: [site], start: volume.nominalTime, end: volume.nominalTime))

        // The same event (its radar, an overlapping span) keeps it, and joins its scope.
        let later = EventScope(sites: [site], start: volume.nominalTime.addingTimeInterval(-1800), end: volume.nominalTime.addingTimeInterval(3600))
        #expect(model.stormMotionForEvent(later) == nil)
        #expect(model.analysis.settings.motion.vector != nil && model.analysis.motionScope?.end == later.end)

        // Another radar at the same time: cleared, and said so.
        let other = EventScope(sites: ["fikor"], start: volume.nominalTime, end: volume.nominalTime.addingTimeInterval(3600))
        #expect(model.stormMotionForEvent(other) == "storm motion 229°/19 m/s (set by Claude) from the previous event cleared")
        #expect(model.analysis.settings.motion == .vad && model.analysis.motionScope == nil)
        #expect(model.stormMotionForEvent(other) == nil, "nothing more to clear")

        // The same radar on another day: cleared.
        model.setStormMotion(.fixed(u: ahti.u, v: ahti.v, label: "entered"))
        let nextDay = EventScope(sites: [site], start: volume.nominalTime.addingTimeInterval(86_400), end: volume.nominalTime.addingTimeInterval(90_000))
        #expect(model.stormMotionForEvent(nextDay)?.hasSuffix("(entered) from the previous event cleared") == true)

        // A saved event's own motion, restored with its view once its volumes are in, belongs to that event.
        model.setStormMotion(.fixed(u: ahti.u, v: ahti.v, label: "saved event"))
        #expect(model.stormMotionForEvent(later) == nil)

        // A model motion (Bunkers) is a rule, not one event's vector: it stays.
        model.setStormMotion(.model(.bunkersRight))
        #expect(model.stormMotionForEvent(nextDay) == nil && model.analysis.settings.motion == .model(.bunkersRight))
    }

    /// A motion with no event of its own (set with nothing loaded, or back from an earlier session's settings) is
    /// cleared by the first event opened.
    @Test(.requiresMetal)
    func aMotionWithoutAnEventIsClearedByTheNextOne() throws {
        let context = try RenderContext()
        let model = ViewerModel(context: context, persists: false)
        let w = WindVector(speed: 12, directionFrom: 250)
        model.setStormMotion(.fixed(u: w.u, v: w.v, label: ""))
        #expect(model.analysis.motionScope == nil)
        let text = model.stormMotionForEvent(EventScope(sites: ["fiuta"], start: Self.at("2021-06-21T11:20:00Z"), end: Self.at("2021-06-21T11:55:00Z")))
        #expect(text == "storm motion 250°/12 m/s from the previous event cleared")
    }

    /// find_couplets names the motion that moved its high-Nyquist reference gates.
    @Test func findCoupletsNamesTheMotionItUsed() {
        let w = WindVector(speed: 19, directionFrom: 229)
        let fixed = (vector: w, title: StormMotion.fixed(u: w.u, v: w.v, label: "set by Claude").title)
        let one = MCPToolbox.motionsUsed([fixed, fixed, nil])
        #expect(one.text == "Storm motion for the high-Nyquist cross-check (moved_km): from 229° at 19.0 m/s (set by Claude) (1 volume(s) without one).")
        #expect(one.json["motions"]?.arrayValue?.first?["volumes"]?.intValue == 2)
        #expect(one.json["motions"]?.arrayValue?.first?["from_deg"]?.doubleValue == 229)
        #expect(one.json["volumes_without"]?.intValue == 1)
        let none = MCPToolbox.motionsUsed([nil, nil])
        #expect(none.text.hasPrefix("No storm motion") && none.json["motions"]?.arrayValue?.isEmpty == true)
        let vad = (0..<6).map { k in (vector: WindVector(speed: 10 + Double(k), directionFrom: 240), title: "VAD mean wind \(k)") }
        let each = MCPToolbox.motionsUsed(vad)
        #expect(each.text.contains("each volume's own, 6 different"))
        #expect(each.json["motions"]?.arrayValue?.count == 4 && each.json["other_motions"]?.intValue == 2)
    }
}
