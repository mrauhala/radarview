import Foundation
import RadarCore
import RadarMCP
import Testing
@testable import RadarData
@testable import RadarView

/// column_history's nearest stroke (`nearest_echo_dbz` with the lightning overlay's strokes loaded): per volume the
/// stroke nearest the point within the overlay's window, its distance, bearing, kind and accuracy, and the flags for
/// a time outside the loaded span, no stroke, and a stroke beyond the loaded area's edge.
@MainActor struct NearestStrokeTests {
    static let t0 = Date(timeIntervalSince1970: 1_786_887_600)   // 2026-08-16 13:40Z
    static let point = LatLon(latitude: 61.5, longitude: 23.7)

    static func stroke(_ minutes: Double, azimuth: Double, km: Double, ground: Bool, accuracy: Double? = nil) -> LightningStroke {
        let p = point.destination(azimuth: azimuth, distance: km * 1000)
        return LightningStroke(time: t0.addingTimeInterval(minutes * 60), latitude: p.latitude, longitude: p.longitude, peakCurrent: nil,
                               isCloudToGround: ground, locationAccuracyKm: accuracy)
    }

    @Test func nearestStrokePerVolume() throws {
        let strokes = [
            Self.stroke(-1, azimuth: 90, km: 3, ground: false, accuracy: 0.43),   // 13:39, the 13:40 volume's nearest
            Self.stroke(1, azimuth: 0, km: 5, ground: true),                       // 13:41, farther
            Self.stroke(2.5, azimuth: 270, km: 2, ground: true),                   // 13:42:30: after 13:40's window (half-open), in 13:45's
            Self.stroke(4, azimuth: 180, km: 1, ground: true, accuracy: 0.2),      // 13:44, the 13:45 volume's nearest
            Self.stroke(15, azimuth: 45, km: 63, ground: true),                    // 13:55, in the box's corner: past its edge (50 km)
        ]
        let box = LatLonBox(centre: Self.point, radiusKm: 50)
        let data = LightningData(sourceID: "test", attribution: "Lightning: test", box: box,
                                 interval: DateInterval(start: Self.t0.addingTimeInterval(-600), end: Self.t0.addingTimeInterval(1200)),
                                 coverage: .covered, strokes: strokes)
        #expect(data.strokes.count == 5, "every stroke inside the box and the span")
        let times = [0.0, 5, 10, 15, 30].map { Self.t0.addingTimeInterval($0 * 60) }
        let (json, text) = MCPToolbox.nearestStrokeJSON(data, times: times, point: Self.point, minutes: 2.5)
        #expect(json["window_minutes"]?.doubleValue == 2.5 && json["attribution"]?.stringValue == "Lightning: test")
        let rows = try #require(json["volumes"]?.arrayValue)
        #expect(rows.count == 5)

        #expect(rows[0]["time"]?.stringValue == "2026-08-16T13:40:00Z" && rows[0]["stroke_time"]?.stringValue == "2026-08-16T13:39:00Z")
        #expect(rows[0]["distance_km"]?.doubleValue == 3 && rows[0]["bearing_deg"]?.doubleValue == 90)
        #expect(rows[0]["type"]?.stringValue == "cloud" && rows[0]["location_accuracy_km"]?.doubleValue == 0.4)
        #expect(rows[0]["beyond_loaded_area"] == nil)

        #expect(rows[1]["stroke_time"]?.stringValue == "2026-08-16T13:44:00Z")
        #expect(rows[1]["distance_km"]?.doubleValue == 1 && rows[1]["bearing_deg"]?.doubleValue == 180)
        #expect(rows[1]["type"]?.stringValue == "ground" && rows[1]["location_accuracy_km"]?.doubleValue == 0.2)

        #expect(rows[2]["distance_km"] == .null && rows[2]["note"]?.stringValue == "no stroke within ±2.5 min in the loaded area")

        #expect(rows[3]["distance_km"]?.doubleValue == 63 && rows[3]["bearing_deg"]?.doubleValue == 45)
        #expect(rows[3]["beyond_loaded_area"]?.boolValue == true, "a nearer stroke outside the loaded box would not be seen")
        #expect(rows[3]["location_accuracy_km"] == .null)

        #expect(rows[4]["distance_km"] == .null && rows[4]["note"]?.stringValue == "lightning not loaded for this time")
        #expect(text == "\nNearest stroke within ±2.5 min: 13:40 3.0 km 90° cloud, 13:45 1.0 km 180° ground, 13:50 none, "
                + "13:55 63.0 km 45° ground, 14:10 not loaded. Lightning: test.")
        #expect(json["rule"]?.stringValue?.contains("±2.5 min") == true)
    }
}
