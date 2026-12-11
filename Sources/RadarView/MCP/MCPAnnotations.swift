import Foundation
import RadarCore
import RadarMCP
import RadarModel
import RadarRender

// MARK: MCP (M7)

/// The caller's own marks on the map (`set_view_state` "annotations"): labelled points, rays from a point (an
/// observer's lines of sight), rings around any point and short texts. Part of the view state: they stay until
/// removed or cleared (also across loads) and every plan view draws them, so images and animations include them.
///
/// Drawn by `AnnotationDrawing.mapAnnotations` (ViewerModel+Annotations) through the scene's `MapAnnotation` lists,
/// the same path for the window, `--render-png` and the MCP images: lines as great-circle polylines, points as
/// square markers, labels placed where their line is in view.
struct MCPAnnotation: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable {
        case point, rays, rings, text
    }

    var id: String
    var kind: Kind
    var lat: Double
    var lon: Double
    var label: String?
    /// rays: bearings (degrees from north) and length (m).
    var bearings: [Double] = []
    var length: Double = 50_000
    /// rings: radii (m).
    var radii: [Double] = []
    var colour: String = "white"

    static let colours: [String: UInt32] = [
        "white": 0xffffff, "yellow": 0xffe14a, "orange": 0xff9a3c, "red": 0xff4a4a, "magenta": 0xff5fd7,
        "cyan": 0x5fd0ff, "green": 0x6ee26e, "black": 0x101010,
    ]
    static let maximumCount = 60

    var colourValue: RGBA8 { RGBA8(hex: Self.colours[colour] ?? 0xffffff) }
    var centre: LatLon { LatLon(latitude: lat, longitude: lon) }

    static func kilometres(_ m: Double) -> String {
        m.truncatingRemainder(dividingBy: 1000) == 0 ? String(format: "%.0f km", m / 1000) : String(format: "%.1f km", m / 1000)
    }

    var json: JSONValue {
        var o: [String: JSONValue] = ["id": .string(id), "type": .string(kind.rawValue), "lat": .rounded(lat, 5), "lon": .rounded(lon, 5),
                                      "colour": .string(colour)]
        if let label { o["label"] = .string(label) }
        if kind == .rays {
            o["bearings_deg"] = .array(bearings.map { .rounded($0, 1) })
            o["length_km"] = .rounded(length / 1000, 2)
        }
        if kind == .rings { o["radii_km"] = .array(radii.map { .rounded($0 / 1000, 2) }) }
        return .object(o)
    }

    /// The JSON Schema of one annotation.
    static var schema: JSONValue {
        Schema.object([
            "type": Schema.string("point: a marker; rays: lines along bearings_deg; rings: circles of radii_km around the point; "
                                  + "text: a note", enum: Kind.allCases.map(\.rawValue)),
            "id": Schema.string("For remove (default: type-number)", pattern: "^[A-Za-z0-9._-]{1,40}$"),
            "lat": Schema.latitude(), "lon": Schema.longitude(),
            "label": Schema.string("Label, or the text of a text", maxLength: 80),
            "bearings_deg": Schema.array(Schema.number("From north", minimum: 0, maximum: 360), "rays", minItems: 1, maxItems: 36),
            "length_km": Schema.number("rays", minimum: 0.1, maximum: 500, default: 50),
            "radii_km": Schema.array(Schema.number("km", minimum: 0.1, maximum: 500), "rings", minItems: 1, maxItems: 20),
            "colour": Schema.string("Colour", enum: colours.keys.sorted(), default: "white"),
        ], required: ["type", "lat", "lon"], description: "One annotation.")
    }

    /// Parses one item of `annotations.add`; `number` makes the default id.
    static func parse(_ item: JSONValue, number: Int) throws -> MCPAnnotation {
        guard let type = item["type"]?.stringValue, let kind = Kind(rawValue: type),
              let lat = item["lat"]?.doubleValue, let lon = item["lon"]?.doubleValue else {
            throw ToolFailure("Each annotation needs type (point, rays, rings, text), lat and lon.")
        }
        guard abs(lat) <= 90, abs(lon) <= 180 else { throw ToolFailure("Annotation lat/lon out of range (\(lat), \(lon)).") }
        var a = MCPAnnotation(id: item["id"]?.stringValue ?? "\(type)-\(number)", kind: kind, lat: lat, lon: lon,
                              label: item["label"]?.stringValue)
        if let c = item["colour"]?.stringValue {
            guard colours[c.lowercased()] != nil else {
                throw ToolFailure("Annotation colour \"\(c)\" is not one of " + colours.keys.sorted().joined(separator: ", ") + ".")
            }
            a.colour = c.lowercased()
        }
        switch kind {
        case .rays:
            a.bearings = item["bearings_deg"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            guard !a.bearings.isEmpty, a.bearings.count <= 36, a.bearings.allSatisfy({ (0...360).contains($0) }) else {
                throw ToolFailure("Annotation \(a.id): rays need 1–36 bearings_deg, each 0–360.")
            }
            let km = item["length_km"]?.doubleValue ?? 50
            guard km > 0, km <= 500 else { throw ToolFailure("Annotation \(a.id): length_km must be 0.1–500.") }
            a.length = km * 1000
        case .rings:
            let radii = item["radii_km"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            guard !radii.isEmpty, radii.count <= 20, radii.allSatisfy({ $0 > 0 && $0 <= 500 }) else {
                throw ToolFailure("Annotation \(a.id): rings need 1–20 radii_km, each 0.1–500.")
            }
            a.radii = radii.map { $0 * 1000 }
        case .text:
            guard let text = a.label, !text.isEmpty else { throw ToolFailure("Annotation \(a.id): text needs label (the text).") }
        case .point:
            break
        }
        return a
    }
}

/// How densely the map names places (`set_view_state` overlays.labels). `off` hides them; `dense` and `normal` are
/// passed to the renderer, which decides how many fit (its place-rank cut-off per scale).
enum MCPPlaceLabels: String, Sendable, CaseIterable {
    case dense, normal, off
}

extension MCPToolbox {
    /// Applies `annotations {clear, remove, add}`; returns notes.
    func applyAnnotations(_ given: JSONValue) throws -> [String] {
        // A list (as get_view_state gives them): all of them, replacing those there. Its items are checked here.
        var doc = given
        if let items = given.arrayValue {
            for (n, item) in items.enumerated() {
                let problems = SchemaValidator.validate(item, against: MCPAnnotation.schema, path: "annotations[\(n)]")
                if !problems.isEmpty { throw ToolFailure(problems.joined(separator: "; ") + ".") }
            }
            doc = ["clear": true, "add": .array(items)]
        }
        var notes: [String] = []
        var list = model.userAnnotations
        if doc["clear"]?.boolValue == true { list.removeAll() }
        for id in doc["remove"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
            let before = list.count
            list.removeAll { $0.id == id }
            if list.count == before { notes.append("No annotation \"\(id)\" to remove.") }
        }
        var number = list.count
        for item in doc["add"]?.arrayValue ?? [] {
            number += 1
            let a = try MCPAnnotation.parse(item, number: number)
            if let i = list.firstIndex(where: { $0.id == a.id }) {
                list[i] = a
                notes.append("Annotation \"\(a.id)\" replaced.")
            } else {
                list.append(a)
            }
        }
        guard list.count <= MCPAnnotation.maximumCount else {
            throw ToolFailure("At most \(MCPAnnotation.maximumCount) annotations; remove some (annotations.remove or clear).")
        }
        if list != model.userAnnotations {
            model.userAnnotations = list
            model.notify(.scene)
        }
        return notes
    }
}
