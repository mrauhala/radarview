import Foundation
import RadarModel
import simd

/// One located lightning discharge to draw: a ground stroke as ×, a cloud pulse as +.
public struct LightningMark: Sendable, Hashable {
    /// `Sphere.unitVector` of the stroke's position.
    public var unitVector: SIMD3<Double>
    public var cloudToGround: Bool
    /// Where the stroke falls in the time window: 0 at its start (oldest) … 1 at its end (newest).
    public var age: Float

    public init(latitude: Double, longitude: Double, cloudToGround: Bool, age: Float) {
        unitVector = Sphere.unitVector(GeoPoint(latitude: latitude, longitude: longitude))
        self.cloudToGround = cloudToGround
        self.age = min(1, max(0, age))
    }
}

/// The lightning of a plan view: the strokes of its time window and a legend line (the window and counts, or why
/// nothing is drawn: "No lightning coverage", loading, a failed fetch).
public struct LightningLayer: Sendable {
    /// Grouped by kind and age class (`groups` index runs of it), so each group is one draw.
    public let marks: [LightningMark]
    public let groups: [(cloudToGround: Bool, ageClass: Int, range: Range<Int>)]
    public let ageColours: Bool
    public var legend: String
    /// Shorter legends for small maps, most compact last (`Renderer.legendPanel(forms:)` takes the first that fits).
    public var compactLegends: [String] = []

    /// Colours by age class, oldest first (dark red → white); without age colours every stroke is white.
    public static let agePalette: [RGBA8] = [
        RGBA8(hex: 0x9a1010), RGBA8(hex: 0xe8321e), RGBA8(hex: 0xff8a1c), RGBA8(hex: 0xffd84a), RGBA8(hex: 0xffffff),
    ]
    public static let plainColor = RGBA8(hex: 0xffffff)

    public static func ageClass(_ age: Float) -> Int {
        min(agePalette.count - 1, max(0, Int(age * Float(agePalette.count))))
    }

    public init(marks: [LightningMark], ageColours: Bool, legend: String) {
        self.ageColours = ageColours
        self.legend = legend
        // Ground strokes last (drawn over the cloud pulses), newest last within each kind.
        func key(_ m: LightningMark) -> Int { (m.cloudToGround ? 100 : 0) + (ageColours ? Self.ageClass(m.age) : 0) }
        let sorted = marks.sorted { key($0) < key($1) }
        var groups: [(Bool, Int, Range<Int>)] = []
        var start = 0
        while start < sorted.count {
            let k = key(sorted[start])
            var end = start + 1
            while end < sorted.count, key(sorted[end]) == k { end += 1 }
            groups.append((sorted[start].cloudToGround, ageColours ? Self.ageClass(sorted[start].age) : Self.agePalette.count - 1,
                           start..<end))
            start = end
        }
        self.marks = sorted
        self.groups = groups.map { (cloudToGround: $0.0, ageClass: $0.1, range: $0.2) }
    }

    public func color(ageClass: Int) -> RGBA8 {
        ageColours ? Self.agePalette[max(0, min(Self.agePalette.count - 1, ageClass))] : Self.plainColor
    }

    public var groundCount: Int { marks.count { $0.cloudToGround } }
    public var cloudCount: Int { marks.count - groundCount }
}
