import Foundation

/// The map credit for what a view actually names: OpenStreetMap / Overture and Natural Earth always (the lines and
/// the larger places), GeoNames and the National Land Survey of Finland only when names of theirs can be drawn.
extension Basemap {
    /// Credited sources of place names.
    public struct NameSources: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// GeoNames towns (ranks 8 and past outside Finland and Åland; ranks 8–10 may also be Natural Earth's:
        /// credited all the same).
        public static let geoNames = NameSources(rawValue: 1)
        /// The National Land Survey's names: every name in Finland and Åland (they replace the others there).
        public static let landSurvey = NameSources(rawValue: 2)
    }

    /// A plan view with place names on: its centre, half width and half height (metres) and the highest rank its
    /// labels may reach (the renderer's `PlaceLabelPolicy.fillRank`).
    public struct LabelledView: Sendable {
        public var latitude: Double
        public var longitude: Double
        public var halfWidth: Double
        public var halfHeight: Double
        public var maxRank: Int
        public init(latitude: Double, longitude: Double, halfWidth: Double, halfHeight: Double, maxRank: Int) {
            self.latitude = latitude
            self.longitude = longitude
            self.halfWidth = halfWidth
            self.halfHeight = halfHeight
            self.maxRank = maxRank
        }
    }

    /// The credited name sources with a place the views may label (inside a view, within its rank). A geographic
    /// test, not the labels drawn: a name that loses its room to another still counts.
    public static func nameSources(of views: [LabelledView], places: [BasemapPlace] = bundledPlaces) -> NameSources {
        guard let deepest = views.map(\.maxRank).max() else { return [] }
        var found: NameSources = []
        let metresPerDegree = 111_195.0
        for place in places {
            if place.rank > deepest { break }   // most important first
            let finnish = place.countryCode == "FI" || place.countryCode == "AX"
            let source: NameSources = finnish ? .landSurvey : place.rank >= 8 ? .geoNames : []
            guard !source.isEmpty, !found.contains(source) else { continue }
            for v in views where place.rank <= v.maxRank {
                let dy = (Double(place.latitude) - v.latitude) * metresPerDegree
                var dLon = Double(place.longitude) - v.longitude
                dLon -= 360 * (dLon / 360).rounded()
                let dx = dLon * metresPerDegree * cos(v.latitude * .pi / 180)
                if abs(dx) <= v.halfWidth, abs(dy) <= v.halfHeight {
                    found.insert(source)
                    break
                }
            }
            if found == [.geoNames, .landSurvey] { break }
        }
        return found
    }

    /// The map credit for `names`: `attribution` when both are named.
    public static func credit(names: NameSources) -> String {
        let parts = [names.contains(.geoNames) ? "GeoNames" : nil, names.contains(.landSurvey) ? "Nimistö © Maanmittauslaitos" : nil]
            .compactMap { $0 }
        return "© OpenStreetMap contributors, Overture Maps Foundation · Natural Earth"
            + (parts.isEmpty ? "" : " · " + parts.joined(separator: ", ") + " (CC BY 4.0)")
    }
}
