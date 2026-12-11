import Foundation
import RadarCore
import RadarData
import RadarMCP

/// Water temperature for `environment` (the nearest reading and ΔT(water − T850)) and `surface_obs`
/// (`water_temperature`: the buoys and tide gauges in the area). Fetched only within a call that asked for data
/// (environment with fetch true, surface_obs): never in the background.
extension MCPToolbox {
    nonisolated static let noWaterSource = "no water temperature source here (FMI buoys and tide gauges: Finnish waters; "
        + "ERA5 sea-surface temperature: sea within 60 km, until about 6 days ago)"

    /// The nearest water temperature to `point` at `time`: an FMI buoy or tide gauge within 150 km and 3 h, else ERA5's
    /// sea-surface temperature within 60 km. With the profile's T850: ΔT(water − T850). The JSON and a summary sentence.
    func waterTemperatureJSON(at point: LatLon, time: Date, profile: AtmosphericProfile?, context: ToolContext) async -> (json: JSONValue, text: String) {
        await context.progress(0, of: nil, "Fetching the nearest water temperature")
        var notes: [String] = []
        var reading: WaterTemperature.Reading?
        var attribution: String?
        let fmi = FMIWaterTemperatureSource.shared
        if FMIWaterTemperatureSource.mayCover(point) {
            var fetched = false
            do {
                let found = try await context.whileGateReleased { try await fmi.nearest(to: point, at: time) }
                reading = found.reading
                notes += found.notes
                fetched = true
                if reading != nil { attribution = fmi.attribution }
            } catch is CancellationError {
                return (["note": "cancelled"], "")
            } catch {
                notes.append("FMI water temperature could not be fetched (" + RadarErrorText.describe(error) + ")")
            }
            if reading == nil, fetched {
                notes.append(String(format: "no FMI buoy or tide gauge within %.0f km and ±%.0f h", WaterTemperature.maximumDistance / 1000,
                                    WaterTemperature.maximumAge / 3600))
            }
        }
        if reading == nil {
            let era5 = ERA5Source.shared
            let coverage = era5.coverage(at: point, time: time, now: Date())
            if !coverage.isCovered {
                notes.append(coverage.reason)
            } else {
                do {
                    if let found = try await context.whileGateReleased({ try await era5.seaSurfaceTemperature(near: point, time: time) }) {
                        reading = found.reading
                        attribution = ERA5Source.attributionText
                    } else {
                        notes.append("no ERA5 sea point within 60 km (lakes have no sea-surface temperature in ERA5)")
                    }
                } catch is CancellationError {
                    return (["note": "cancelled"], "")
                } catch {
                    notes.append("ERA5 sea-surface temperature could not be fetched (" + EnvironmentStore.describe(error) + ")")
                }
            }
        }
        guard let reading else {
            let text = Self.noWaterSource + (notes.isEmpty ? "" : ": " + notes.joined(separator: "; "))
            return (["value_c": .null, "note": .string(text)], "Water temperature: " + text + ".")
        }
        let o = reading.observation
        let (grade, reasons) = WaterTemperature.reliability(reading)
        let t850 = profile.flatMap { WaterTemperature.temperature($0, atPressure: 850) }
        var json: [String: JSONValue] = [
            "value_c": .rounded(o.celsius, 1), "source": .string(o.kind.rawValue), "at": LatLon(latitude: o.latitude, longitude: o.longitude).json,
            "station": o.name.map { .string($0) } ?? .null, "fmisid": o.station.map { .string($0) } ?? .null,
            "distance_km": .rounded(reading.distance / 1000, 1), "bearing_deg": .rounded(reading.bearing, 0), "time": Self.iso(o.time),
            "age_min": .rounded(-reading.offset / 60, 0), "reliability": .string(grade), "reliability_reasons": .array(reasons.map { .string($0) }),
            "attribution": attribution.map { .string($0) } ?? .null, "rule": .string(WaterTemperature.choiceRule),
        ]
        if !notes.isEmpty { json["notes"] = .array(notes.map { .string($0) }) }
        var text = String(format: "Water %.1f °C (%@%@ %.0f km %@, %@)", o.celsius, o.kind.text, o.name.map { " " + $0 + "," } ?? "",
                          reading.distance / 1000, Self.compass(reading.bearing), ISOTime.string(o.time))
        if let t850 {
            let delta = o.celsius - t850
            json["t850_c"] = .rounded(t850, 1)
            json["delta_t_water_minus_t850_k"] = .rounded(delta, 1)
            json["delta_t_note"] = .string(WaterTemperature.differenceNote)
            text += String(format: "; ΔT(water − T850) %.1f K", delta)
                + (delta >= WaterTemperature.convectiveDifference ? " (≥ 13 K: the water can drive convection)" : "")
        } else {
            json["delta_t_water_minus_t850_k"] = .null
            json["delta_t_note"] = "no model profile with an 850 hPa level here"
        }
        text += "; reliability " + grade + ". " + (attribution ?? "") + "."
        return (.object(json), text)
    }

    /// "N", "NE", … for a bearing.
    nonisolated static func compass(_ bearing: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let b = (bearing.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return names[Int((b / 45).rounded()) % 8]
    }

    /// surface_obs `water_temperature`: FMI's buoys and tide gauges in the area over the window, nearest first, each
    /// with its readings.
    func waterStationsJSON(area: LatLonArea, centre: LatLon?, interval: DateInterval, maximum: Int,
                           context: ToolContext) async throws -> (json: JSONValue, text: String) {
        let fmi = FMIWaterTemperatureSource.shared
        await context.progress(0, of: nil, "Fetching FMI buoy and tide-gauge water temperatures")
        let found: FMIWaterTemperatureSource.Found
        do {
            found = try await context.whileGateReleased { try await fmi.observations(in: area.boundingBox, during: interval) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolFailure("Water temperatures could not be fetched: " + RadarErrorText.describe(error))
        }
        let inside = found.observations.filter { area.contains(latitude: $0.latitude, longitude: $0.longitude) }
        struct Place: Hashable { var lat: Double, lon: Double, kind: WaterTemperature.Kind, name: String?, id: String? }
        let places = Dictionary(grouping: inside) { Place(lat: $0.latitude, lon: $0.longitude, kind: $0.kind, name: $0.name, id: $0.station) }
        func distance(_ p: Place) -> Double {
            centre.map { $0.distanceAndAzimuth(to: LatLon(latitude: p.lat, longitude: p.lon)).distance } ?? 0
        }
        let ordered = places.keys.sorted { distance($0) < distance($1) }
        let stations: [JSONValue] = ordered.prefix(maximum).map { p in
            let readings = (places[p] ?? []).sorted { $0.time < $1.time }
            var o: [String: JSONValue] = [
                "kind": .string(p.kind.rawValue), "name": p.name.map { .string($0) } ?? .null, "fmisid": p.id.map { .string($0) } ?? .null,
                "lat": .rounded(p.lat, 4), "lon": .rounded(p.lon, 4),
                "times": .array(readings.map { Self.iso($0.time) }), "values_c": .array(readings.map { .rounded($0.celsius, 1) }),
            ]
            if centre != nil { o["distance_km"] = .rounded(distance(p) / 1000, 1) }
            return .object(o)
        }
        var text = "\(places.count) water-temperature station(s) in the area"
        if let p = ordered.first, let last = places[p]?.max(by: { $0.time < $1.time }) {
            text += String(format: ", nearest the %@%@%@: %.1f °C at %@", p.kind.text, p.name.map { " " + $0 } ?? "",
                           centre != nil ? String(format: " %.0f km away", distance(p) / 1000) : "", last.celsius, ISOTime.string(last.time))
        }
        var json: [String: JSONValue] = [
            "stations": .array(stations), "stations_found": .int(places.count),
            "note": .string("FMI buoys (open water) and tide gauges (harbour water at the shore; hourly means), not the weather stations."),
            "attribution": .string(fmi.attribution),
        ]
        if !found.notes.isEmpty { json["notes"] = .array(found.notes.map { .string($0) }) }
        return (.object(json), text + ". " + fmi.attribution + ".")
    }
}
