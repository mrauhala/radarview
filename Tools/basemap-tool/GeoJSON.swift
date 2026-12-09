import Foundation

/// Minimal GeoJSON reader for what ogr2ogr writes from Natural Earth shapefiles.
/// The input is untrusted: anything unexpected is skipped, never trusted blindly.
struct GeoJSONFeature {
    var properties: [String: Any]
    /// Lines and polygon rings as polylines (rings closed: first point == last point).
    var lines: [Polyline]
    /// Point and MultiPoint coordinates.
    var points: [Point]

    /// A property looked up case-insensitively (Natural Earth mixes `NAME`/`name`, `SCALERANK`/`scalerank`).
    func property(_ name: String) -> Any? {
        if let value = properties[name] { return value }
        let lower = name.lowercased()
        return properties.first { $0.key.lowercased() == lower }?.value
    }

    func string(_ name: String) -> String? {
        property(name) as? String
    }

    func int(_ name: String) -> Int? {
        switch property(name) {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }
}

enum GeoJSON {
    enum Failure: Error, CustomStringConvertible {
        case notAFeatureCollection(String)
        var description: String {
            switch self {
            case .notAFeatureCollection(let path): "\(path) is not a GeoJSON FeatureCollection"
            }
        }
    }

    static func read(_ url: URL) throws -> [GeoJSONFeature] {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let features = root["features"] as? [Any] else {
            throw Failure.notAFeatureCollection(url.path)
        }
        var result: [GeoJSONFeature] = []
        result.reserveCapacity(features.count)
        for case let feature as [String: Any] in features {
            let properties = feature["properties"] as? [String: Any] ?? [:]
            var lines: [Polyline] = []
            var points: [Point] = []
            if let geometry = feature["geometry"] as? [String: Any] {
                collect(geometry, lines: &lines, points: &points, depth: 0)
            }
            result.append(GeoJSONFeature(properties: properties, lines: lines, points: points))
        }
        return result
    }

    private static func collect(_ geometry: [String: Any], lines: inout [Polyline], points: inout [Point], depth: Int) {
        guard depth < 8, let type = geometry["type"] as? String else { return }
        let coordinates = geometry["coordinates"]
        switch type {
        case "Point":
            if let p = point(coordinates) { points.append(p) }
        case "MultiPoint":
            for c in (coordinates as? [Any]) ?? [] { if let p = point(c) { points.append(p) } }
        case "LineString":
            if let l = line(coordinates) { lines.append(l) }
        case "MultiLineString", "Polygon":
            for c in (coordinates as? [Any]) ?? [] { if let l = line(c) { lines.append(l) } }
        case "MultiPolygon":
            for case let polygon as [Any] in (coordinates as? [Any]) ?? [] {
                for c in polygon { if let l = line(c) { lines.append(l) } }
            }
        case "GeometryCollection":
            for case let g as [String: Any] in (geometry["geometries"] as? [Any]) ?? [] {
                collect(g, lines: &lines, points: &points, depth: depth + 1)
            }
        default:
            break
        }
    }

    private static func point(_ value: Any?) -> Point? {
        guard let array = value as? [Any], array.count >= 2,
              let x = (array[0] as? NSNumber)?.doubleValue, let y = (array[1] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, abs(x) <= 360, abs(y) <= 90 else { return nil }
        return Point(x, y)
    }

    private static func line(_ value: Any?) -> Polyline? {
        guard let array = value as? [Any] else { return nil }
        var result: Polyline = []
        result.reserveCapacity(array.count)
        for c in array {
            guard let p = point(c) else { return nil }
            result.append(p)
        }
        return result.count >= 2 ? result : nil
    }
}
