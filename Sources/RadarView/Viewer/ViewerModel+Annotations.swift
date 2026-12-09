import Foundation
import RadarCore
import RadarModel
import RadarRender

/// An observer's geometry typed into the "Observer at the cursor" form: lines of sight and distances around them.
struct ObserverSpec: Equatable {
    var label = "Observer"
    /// Degrees from north.
    var bearings: [Double] = []
    /// Ray length (m).
    var length = 50_000.0
    /// Ring radii (m).
    var radii: [Double] = []

    /// Numbers in `text` separated by spaces, commas or semicolons ("215, 229 248").
    static func numbers(_ text: String) -> [Double]? {
        let parts = text.split(whereSeparator: { " ,;/".contains($0) }).map(String.init)
        let values = parts.compactMap { Double($0.replacingOccurrences(of: "°", with: "")) }
        return values.count == parts.count ? values : nil
    }

    /// The form's fields; nil (with the reason) when a field does not parse or is out of range.
    static func parse(label: String, bearings: String, length: String, rings: String) -> Result<ObserverSpec, ObserverSpecError> {
        var spec = ObserverSpec()
        let name = label.trimmingCharacters(in: .whitespaces)
        spec.label = name.isEmpty ? "Observer" : String(name.prefix(40))
        guard let b = numbers(bearings), b.allSatisfy({ (0...360).contains($0) }), b.count <= 36 else {
            return .failure(ObserverSpecError("Bearings: up to 36 numbers 0…360, e.g. 215 229 248"))
        }
        spec.bearings = b.map { $0 == 360 ? 0 : $0 }
        let lengthText = length.trimmingCharacters(in: .whitespaces)
        if !lengthText.isEmpty {
            guard let km = Double(lengthText.replacingOccurrences(of: "km", with: "").trimmingCharacters(in: .whitespaces)),
                  km > 0, km <= 500 else {
                return .failure(ObserverSpecError("Ray length: kilometres, 0…500"))
            }
            spec.length = km * 1000
        }
        guard let r = numbers(rings), r.allSatisfy({ $0 > 0 && $0 <= 500 }), r.count <= 20 else {
            return .failure(ObserverSpecError("Rings: up to 20 radii in km, e.g. 10 20 30"))
        }
        spec.radii = r.map { $0 * 1000 }
        return .success(spec)
    }

    /// The annotations it makes at `point`: the labelled observer with its rays, and the rings (ids "observer",
    /// "observer-rings", so a new observer replaces the last one and the MCP tools can remove them by name).
    func annotations(at point: GeoPoint, colour: String = "white") -> [MCPAnnotation] {
        var result: [MCPAnnotation] = []
        if bearings.isEmpty {
            result.append(MCPAnnotation(id: "observer", kind: .point, lat: point.latitude, lon: point.longitude, label: label, colour: colour))
        } else {
            result.append(MCPAnnotation(id: "observer", kind: .rays, lat: point.latitude, lon: point.longitude, label: label,
                                        bearings: bearings, length: length, colour: colour))
        }
        if !radii.isEmpty {
            result.append(MCPAnnotation(id: "observer-rings", kind: .rings, lat: point.latitude, lon: point.longitude, label: nil,
                                        radii: radii, colour: colour))
        }
        return result
    }

    /// The fields' text for the form (the last observer's values).
    var fields: (bearings: String, length: String, rings: String) {
        func list(_ v: [Double]) -> String { v.map { String(format: "%g", $0) }.joined(separator: " ") }
        return (list(bearings), String(format: "%g", length / 1000), list(radii.map { $0 / 1000 }))
    }
}

struct ObserverSpecError: Error, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
}

/// How the caller's annotations (`MCPAnnotation`, the view state's points, rays, rings and texts) are drawn: through
/// the scene's map annotations, as great-circle lines on the sphere the map projects (`Sphere`, R = 6371 km), so a ray
/// of 50 km ends 50 km from its point along its bearing and a ring of 10 km is 10 km from its centre all round.
/// Labels that name a line (a ray's bearing, a ring's radius) go where the line is in view: the ray's far end, or
/// where it leaves the view; the ring's north-east, or the nearest part of it that is shown.
enum AnnotationDrawing {
    /// Ray vertices: one per kilometre (at most 200 segments, at least 2).
    static func rayPoints(from centre: GeoPoint, bearing: Double, length: Double) -> [GeoPoint] {
        let steps = max(2, min(200, Int((length / 1000).rounded(.up))))
        return (0...steps).map { Sphere.destination(from: centre, bearing: bearing, distance: length * Double($0) / Double(steps)) }
    }

    /// Ring vertices every 2°.
    static func ringPoints(around centre: GeoPoint, radius: Double) -> [GeoPoint] {
        stride(from: 0.0, to: 360, by: 2).map { Sphere.destination(from: centre, bearing: $0, distance: radius) }
    }

    /// Azimuths tried for a ring's label, nearest to north-east first (clear of rays drawn to the south-west).
    static let ringLabelAzimuths: [Double] = [40] + stride(from: 10.0, through: 180, by: 10).flatMap { [40 + $0, 40 - $0] }

    static func mapAnnotations(_ a: MCPAnnotation) -> [MapAnnotation] {
        let c = a.colourValue
        let here = GeoPoint(latitude: a.lat, longitude: a.lon)
        let label = a.label.map { [$0] } ?? []
        switch a.kind {
        case .point:
            return [MapAnnotation(color: c, width: 0, markers: [here], markerSize: 4, label: label, labelPoint: label.isEmpty ? nil : here)]
        case .text:
            return [MapAnnotation(color: c, width: 0, label: [a.label ?? ""], labelPoint: here, labelPanel: true)]
        case .rays:
            var result = [MapAnnotation(color: c, width: 0, markers: [here], markerSize: 4, label: label,
                                        labelPoint: label.isEmpty ? nil : here, labelAbove: true)]
            for b in a.bearings {
                let points = rayPoints(from: here, bearing: b, length: a.length)
                result.append(MapAnnotation(points: points, color: c, width: 1.4))
                // The bearing at the far end, else where the ray leaves the view (not in the first quarter).
                let candidates = Array(points[(points.count / 4)...].reversed())
                result.append(MapAnnotation(color: c, width: 0, label: [String(format: "%.0f°", b)], labelPoint: points.last,
                                            labelCandidates: candidates))
            }
            return result
        case .rings:
            var result: [MapAnnotation] = []
            if !label.isEmpty { result.append(MapAnnotation(color: c, width: 0, markers: [here], markerSize: 4, label: label, labelPoint: here)) }
            for r in a.radii {
                result.append(MapAnnotation(points: ringPoints(around: here, radius: r), closed: true, color: c, width: 1.1))
                let candidates = ringLabelAzimuths.map { Sphere.destination(from: here, bearing: $0, distance: r) }
                result.append(MapAnnotation(color: c, width: 0, label: [MCPAnnotation.kilometres(r)], labelPoint: candidates.first,
                                            labelCandidates: candidates))
            }
            return result
        }
    }
}

extension ViewerModel {
    // MARK: Map annotations

    /// `userAnnotations` as map lines and labels (`AnnotationDrawing`); rebuilt only when the list changes.
    var userMapAnnotations: [MapAnnotation] {
        if let cache = userAnnotationCache, cache.annotations == userAnnotations { return cache.lines }
        let lines = userAnnotations.flatMap(AnnotationDrawing.mapAnnotations)
        userAnnotationCache = (userAnnotations, lines)
        return lines
    }

    /// Where an annotation made from the keyboard goes: the pinned cursor, else the cursor under the pointer.
    var annotationPoint: GeoPoint? { (pinned ?? hover)?.cursor.point }

    /// Puts the observer of `spec` at `point`, replacing an earlier one (other annotations stay).
    func placeObserver(_ spec: ObserverSpec, at point: GeoPoint) {
        let ids: Set<String> = ["observer", "observer-rings"]
        var list = userAnnotations.filter { !ids.contains($0.id) }
        list += spec.annotations(at: point)
        guard list.count <= MCPAnnotation.maximumCount else {
            note("Too many annotations (at most \(MCPAnnotation.maximumCount)); clear some first (⌥⇧O)", isError: true)
            return
        }
        userAnnotations = list
        lastObserver = spec
        var parts: [String] = []
        if !spec.bearings.isEmpty { parts.append("rays " + spec.fields.bearings + "° to " + spec.fields.length + " km") }
        if !spec.radii.isEmpty { parts.append("rings " + spec.fields.rings + " km") }
        note("\(spec.label) at " + Presentation.coordinate(point) + (parts.isEmpty ? "" : ": " + parts.joined(separator: ", "))
             + " (⌥⇧O clears)", duration: 5)
        notify(.scene)
    }

    func clearAnnotations() {
        guard !userAnnotations.isEmpty else {
            note("No map annotations")
            return
        }
        let n = userAnnotations.count
        userAnnotations.removeAll()
        note("Removed \(n) map annotation\(n == 1 ? "" : "s")")
        notify(.scene)
    }

    /// ⌥P: place names normal → dense → off.
    func cyclePlaceLabels() {
        switch placeLabels {
        case .normal: placeLabels = .dense
        case .dense: placeLabels = .off
        case .off: placeLabels = .normal
        }
        note(placeLabels == .off ? "Place names off" : placeLabels == .dense ? "Place names: dense (villages sooner as you zoom in)"
             : "Place names: normal")
        notify(.scene)
    }
}
