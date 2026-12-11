import Foundation
import RadarMCP
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// B − A over a point (`GateDifference`): the probe panel's difference line and the MCP `probe` tool's `difference`.
struct GateDifferenceTests {
    /// KTLX 20 May 2013 20:08, 26 km west of the radar (Figure 3.7): dealiased velocity at 0.5° and 0.9°.
    static let t0 = ISO8601DateFormatter().date(from: "2013-05-20T20:08:28Z")!

    static func side(_ q: Quantity = .dealiasedVelocity, _ value: Double? = -4.0, state: GateState? = .value,
                     elevation: Double = 0.48, centre: Double = 650, half: Double = 200, after: TimeInterval = 0,
                     site: String = "ktlx") -> GateDifference.Side {
        GateDifference.Side(quantity: q, state: state, value: value, elevation: elevation, beamCentre: centre,
                            beamBottom: centre - half, beamTop: centre + half, time: t0.addingTimeInterval(after), site: site)
    }

    @Test func twoSweepsInOneUnitGiveTheDifferenceAndThePanelLine() throws {
        let d = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 4.5, elevation: 0.88, centre: 830, after: 32))
        #expect(d.notComparable == nil)
        #expect(d.units == "m/s")
        #expect(try #require(d.raw) == 8.5)
        #expect(d.parts?.joined(separator: " · ")
                == "+8.5 m/s · VRADDH 0.9° − 0.5° · beam centres 0.83 and 0.65 km ASL · scanned 20:09:00Z and 20:08:28Z")
    }

    /// Two moments of one sweep: both names, no heights or times (the same gate).
    @Test func twoMomentsOfOneSweep() {
        let d = GateDifference(a: Self.side(.dbzh, 41.2), b: Self.side(Quantity("TH"), 47.7))
        #expect(d.notComparable == nil)
        #expect(d.parts?.joined(separator: " · ") == "+6.5 dBZ · TH 0.5° − DBZH 0.5°")
    }

    @Test func differentUnitsAndCategoriesHaveNone() {
        let units = GateDifference(a: Self.side(), b: Self.side(.dbzh, 49))
        #expect(units.raw == nil && units.parts == nil)
        #expect(units.notComparable == "different units (VRADDH m/s, DBZH dBZ)")
        for category in [Quantity.hclass, Quantity("VFOLD")] {
            let d = GateDifference(a: Self.side(category, 2), b: Self.side(category, 3, elevation: 0.88, centre: 830))
            #expect(d.raw == nil && d.units == nil)
            #expect(d.notComparable?.contains("is a category") == true, "\(category.name): \(d.notComparable ?? "nil")")
        }
    }

    @Test func aMissingValueIsSaid() {
        let noEcho = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, nil, state: .undetect, elevation: 0.88))
        #expect(noEcho.raw == nil)
        #expect(noEcho.notComparable == "B (VRADDH 0.9°) has no value here: no echo")
        let notCarried = GateDifference(a: Self.side(.dealiasedVelocity, nil, state: nil), b: Self.side(.dealiasedVelocity, 4.5))
        #expect(notCarried.notComparable == "A (VRADDH 0.5°) has no value here: the sweep does not carry it")
    }

    /// Beams that do not overlap or touch over the point compare two layers: the panel still shows the number (it shows
    /// the heights beside it), the MCP difference does not.
    @Test func beamsApartAreNotComparable() throws {
        let apart = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 31.2, elevation: 3.12, centre: 1850, after: 109))
        #expect(apart.raw != nil && apart.parts != nil)
        let reason = try #require(apart.notComparable)
        #expect(reason.hasPrefix("the half-power beams do not overlap over the point (A 0.45–0.85, B 1.65–2.05 km ASL)"))
        // Touching (the edges 20 m apart, within the tolerance) and overlapping beams are comparable.
        let touching = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 2, centre: 650 + 400 + 20))
        #expect(touching.notComparable == nil)
        let beyond = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 2, centre: 650 + 400 + 30))
        #expect(beyond.notComparable != nil)
    }

    @Test func scansMoreThanFiveMinutesApartAreNotComparable() throws {
        let late = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 3, elevation: 0.88, centre: 830, after: 360))
        #expect(try #require(late.notComparable) == "scanned 6.0 min apart (more than 5 min: a storm at 15 m/s moves 5.4 km in that time)")
        let inTime = GateDifference(a: Self.side(), b: Self.side(.dealiasedVelocity, 3, elevation: 0.88, centre: 830, after: 300))
        #expect(inTime.notComparable == nil)
    }

    /// The schema takes `difference` with B's quantity, sweep or elevation, and nothing else.
    @Test(.requiresMetal)
    func probeDifferenceIsInTheSchema() throws {
        let (box, _) = try #require(try MCPFollowUpTests.makeBox())
        let schema = try #require(box.tools().first { $0.name == "probe" }?.inputSchema)
        func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        let good = try json(#"{"lat": 35.3183, "lon": -97.5645, "elevation": 0.5, "quantities": ["VRADDH"], "difference": {"elevation": 0.9}}"#)
        #expect(SchemaValidator.validate(good, against: schema, path: "arguments").isEmpty)
        let moments = try json(#"{"lat": 35.3, "lon": -97.5, "difference": {"quantity": "TH", "sweep": 0}}"#)
        #expect(SchemaValidator.validate(moments, against: schema, path: "arguments").isEmpty)
        for bad in [#"{"lat": 35.3, "lon": -97.5, "difference": {"elevation": "0.9"}}"#,
                    #"{"lat": 35.3, "lon": -97.5, "difference": {"sweep": -1}}"#,
                    #"{"lat": 35.3, "lon": -97.5, "difference": {"time": "2013-05-20T20:08Z"}}"#,
                    #"{"lat": 35.3, "lon": -97.5, "difference": 0.9}"#] {
            #expect(!SchemaValidator.validate(try json(bad), against: schema, path: "arguments").isEmpty, "\(bad)")
        }
    }
}
