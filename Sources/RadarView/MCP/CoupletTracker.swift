import Foundation
import RadarCore
import RadarMCP

/// `find_couplets`' group_by "track": couplets of one sense linked across the sweeps of a volume and across volumes.
///
/// The rules, from the cases (the manual's chapter 10 gives the numbers):
/// - **Within a volume**, couplets of one sense on different sweeps are one feature when their midpoints lie within
///   r₁ + r₂ + 1 km + half the height difference, r being half a couplet's separation up to 1.5 km: a wide pair's midpoint
///   is uncertain by about its half-width, and a vortex tilts (Moore, 20 May 2013 20:03: the 4.1 km wide 2.4° pair 1.8 km
///   from the 1.0 km wide 1.8° one). At most one couplet per sweep; the strongest first.
/// - **Between volumes** a feature continues a track when it lies within 10 m/s × Δt (3 km at 5 min; at least 1.5 km, at
///   most `maximumGate`) of where the track is expected: moved by the storm motion when one is known, or by the track's
///   own motion fitted to its positions (stationary before it has two volumes), whichever is nearer. Either alone fails:
///   Moore's default storm motion (the VAD mean, from 220° at 19.6 m/s) is 13 m/s off the tornado's own motion (towards
///   72° at 8.6 m/s), 3.4 km per 4.3-minute volume; a vortex moving 15 m/s goes 4.5 km in 5 minutes, beyond the gate:
///   without a storm motion (a VAD too shallow to give the default one) the VAD mean wind is tried for a track's first
///   link before giving up. Not later: tried for every link, it carried an anticyclonic track at Utö (18 Jul 2017, no
///   storm motion) from 10:05 to 10:15 at 13 m/s, off its own 4 m/s, and rated it moderate.
///   Consecutive volumes link before a gap; one missing volume is bridged.
/// - **Same sense only**, and couplets that share an extreme with an opposite-sense pair and are capped as likely one jet
///   (`MCPToolbox.jetNotes`), and broad shear, never link: they join the feature of their volume they lie by, or stand
///   alone. A jet seen as rotation both ways, volume after volume (Utö, 18 Jul 2017 10:00–10:15), thus makes no track.
///
/// Positions are plane coordinates around the radar, and every distance used is a few km at most (`maximumGate`): a
/// track whose couplets all lie in a search circle comes out the same for any such circle when the search reads
/// `contextMargin` around it (the links, and the continuity and jets of the couplets they could take).
nonisolated enum CoupletTracker {
    /// The farthest link (m): a 10-minute gap at 10 m/s.
    static let maximumGate = 6000.0
    /// What a track search reads around its circle (m): the farthest link plus the 6 km the continuity and jet checks
    /// read around a couplet.
    static let contextMargin = 12_000.0

    struct Member: Sendable {
        var couplet: MCPCouplet
        /// The midpoint lies in the search circle (false: in the margin around it).
        var inside = true
        /// 0 low, 1 moderate, 2 higher.
        var reliability = 1
        /// Capped as likely one jet (shares an extreme with an opposite-sense pair).
        var jet = false
        /// Capped at the echo edge (a stronger noise gate beside an extreme was left out).
        var edge = false
        var broad: Bool { couplet.broadShear }
        /// May link features and volumes.
        var links: Bool { !jet && !broad }
        var suspect: Bool { jet || edge || broad }
        /// Moderate or higher and not suspect.
        var supported: Bool { reliability >= 1 && !suspect }
    }

    /// One volume's part of a track.
    struct Feature: Sendable {
        var volume: Int
        var members: [Int]
        /// Mean of the linking members' midpoints (of all members when none links), m east and north of the radar.
        var x = 0.0, y = 0.0
        var links = true
        /// Linked to the track's previous feature by the VAD mean wind (a first link: no storm motion known, a stationary
        /// vortex not within the gate).
        var byMeanWind = false
    }

    struct Track: Sendable {
        var sense: CoupletCaliper.Sense
        var features: [Feature]
    }

    struct Motion: Sendable, Equatable {
        var velocity: WindVector
        /// RMS distance of the positions from the fitted line (m).
        var rms: Double
    }

    /// Tracks of `members` over `times` (the window's volumes in time order; a member's volume is the index whose key
    /// matches its couplet's). `motion`: each volume's storm motion (nil: none known). `meanWind`: each volume's VAD
    /// mean wind, tried only for a track's first link (before it has a motion of its own), where no storm motion is
    /// known and the stationary prediction is not within the gate (the VAD mean is the default storm motion only when
    /// its levels reach 4 km; a shallower one still says how a vortex may move faster than the gate allows). Tracks in
    /// order of their first volume, then of their first feature.
    static func tracks(_ members: [Member], keys: [String], times: [Date], site: LatLon, motion: [WindVector?],
                       meanWind: [WindVector?]? = nil) -> [Track] {
        let volumeOf = Dictionary(keys.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let xy = members.map { site.planeCoordinates(of: $0.couplet.midpoint) }
        // Strongest first; ties by sweep and gates, so the order does not depend on the input's.
        func before(_ i: Int, _ j: Int) -> Bool {
            let a = members[i].couplet.measurement, b = members[j].couplet.measurement
            if a.rotationalVelocity != b.rotationalVelocity { return a.rotationalVelocity > b.rotationalVelocity }
            if a.sweepIndex != b.sweepIndex { return a.sweepIndex < b.sweepIndex }
            return (a.outbound.ray, a.outbound.bin, a.inbound.ray, a.inbound.bin) < (b.outbound.ray, b.outbound.bin, b.inbound.ray, b.inbound.bin)
        }
        var features: [[Feature]] = Array(repeating: [], count: keys.count)
        var byVolume: [Int: [Int]] = [:]
        for i in members.indices { if let v = volumeOf[members[i].couplet.key] { byVolume[v, default: []].append(i) } }
        for (v, list) in byVolume {
            var here: [Feature] = []
            for i in list.filter({ members[$0].links }).sorted(by: before) + list.filter({ !members[$0].links }).sorted(by: before) {
                var best: (index: Int, excess: Double)?
                for (k, f) in here.enumerated() where members[f.members[0]].couplet.measurement.sense == members[i].couplet.measurement.sense
                    && (f.links || !members[i].links)
                    && !f.members.contains(where: { members[$0].couplet.measurement.sweepIndex == members[i].couplet.measurement.sweepIndex }) {
                    let excess = f.members.map { j in
                        hypot(xy[i].x - xy[j].x, xy[i].y - xy[j].y) - vertical(members[i].couplet.measurement, members[j].couplet.measurement)
                    }.min() ?? .infinity
                    if excess <= 0, excess < (best?.excess ?? .infinity) { best = (k, excess) }
                }
                if let best { here[best.index].members.append(i) } else { here.append(Feature(volume: v, members: [i], links: members[i].links)) }
            }
            for k in here.indices {
                let linking = here[k].members.filter { members[$0].links }
                let used = linking.isEmpty ? here[k].members : linking
                here[k].x = used.map { xy[$0].x }.reduce(0, +) / Double(used.count)
                here[k].y = used.map { xy[$0].y }.reduce(0, +) / Double(used.count)
            }
            features[v] = here
        }
        var tracks: [Track] = []
        for v in keys.indices {
            var candidates: [(gap: Bool, distance: Double, track: Int, feature: Int, byMeanWind: Bool)] = []
            for (k, f) in features[v].enumerated() where f.links {
                let sense = members[f.members[0]].couplet.measurement.sense
                for (t, track) in tracks.enumerated() {
                    guard let last = track.features.last, last.links, track.sense == sense, last.volume < v, last.volume >= v - 2 else { continue }
                    let dt = times[v].timeIntervalSince(times[last.volume])
                    guard dt > 0 else { continue }
                    var predictions: [(x: Double, y: Double)] = []
                    let storm = motion[v] ?? motion[last.volume]
                    if let m = storm { predictions.append((last.x + m.u * dt, last.y + m.v * dt)) }
                    let own = fit(track.features, times: times)
                    if let own {
                        predictions.append((last.x + own.velocity.u * dt, last.y + own.velocity.v * dt))
                    } else {
                        predictions.append((last.x, last.y))
                    }
                    var d = predictions.map { hypot(f.x - $0.x, f.y - $0.y) }.min() ?? .infinity
                    var byMeanWind = false
                    // A first link (no motion of the track's own yet), no storm motion and nothing within the gate: the
                    // VAD mean wind before giving up. Once the track has its own motion, a jump off it is not rescued.
                    if d > gate(dt), storm == nil, own == nil, let m = meanWind?[v] ?? meanWind?[last.volume] {
                        d = hypot(f.x - (last.x + m.u * dt), f.y - (last.y + m.v * dt))
                        byMeanWind = true
                    }
                    if d <= gate(dt) { candidates.append((last.volume < v - 1, d, t, k, byMeanWind)) }
                }
            }
            candidates.sort { ($0.gap ? 1 : 0, $0.distance, $0.track, $0.feature) < ($1.gap ? 1 : 0, $1.distance, $1.track, $1.feature) }
            var takenTracks = Set<Int>(), takenFeatures = Set<Int>()
            for c in candidates where !takenTracks.contains(c.track) && !takenFeatures.contains(c.feature) {
                var linked = features[v][c.feature]
                linked.byMeanWind = c.byMeanWind
                tracks[c.track].features.append(linked)
                takenTracks.insert(c.track)
                takenFeatures.insert(c.feature)
            }
            for (k, f) in features[v].enumerated() where !takenFeatures.contains(k) {
                tracks.append(Track(sense: members[f.members[0]].couplet.measurement.sense, features: [f]))
            }
        }
        return tracks
    }

    /// The farthest a feature may lie from where a track is expected after `dt` seconds (m).
    static func gate(_ dt: Double) -> Double { min(maximumGate, max(1500, 10 * dt)) }

    /// What set_view_state's settings.calipers takes to measure `couplet` again: its volume, sweep, the two gate
    /// centres (each snaps back to its gate: 1 m of rounding against gates of 125 m or more) and the velocity measured.
    static func caliper(_ couplet: MCPCouplet) -> JSONValue {
        let m = couplet.measurement
        return ["volume": .string(couplet.key), "sweep": .int(m.sweepIndex),
                "from": [.rounded(m.outbound.position.latitude, 5), .rounded(m.outbound.position.longitude, 5)],
                "to": [.rounded(m.inbound.position.latitude, 5), .rounded(m.inbound.position.longitude, 5)],
                "quantity": .string(m.velocityQuantity.name)]
    }

    /// A view document for set_view_state that shows `couplet` measured (a track's strongest supported member): its
    /// volume's time, viewport A a PPI of its sweep and velocity centred on it 10 km out (of `radar`, given in a
    /// multi-radar session), and its `caliper` as settings.calipers (which replaces the calipers set before). The
    /// caliper alone is drawn only where a viewport shows that volume, sweep and a velocity.
    static func show(_ couplet: MCPCouplet, radar: String? = nil) -> JSONValue {
        let m = couplet.measurement
        var viewport: [String: JSONValue] = [
            "index": .int(0), "content": "ppi", "quantity": .string(m.velocityQuantity.name), "sweep": .int(m.sweepIndex),
            "camera": ["lat": .rounded(couplet.midpoint.latitude, 5), "lon": .rounded(couplet.midpoint.longitude, 5), "range_km": .number(10)],
        ]
        if let radar { viewport["radar"] = .string(radar) }
        return ["time": .string(ISOTime.string(couplet.time)), "viewports": [.object(viewport)], "settings": ["calipers": [caliper(couplet)]]]
    }

    /// How far apart (m) two couplets of one volume on different sweeps may lie and be one feature.
    static func vertical(_ a: CoupletCaliper.Measurement, _ b: CoupletCaliper.Measurement) -> Double {
        min(a.separation / 2, 1500) + min(b.separation / 2, 1500) + 1000 + 0.5 * abs(a.beamHeight - b.beamHeight)
    }

    /// Least-squares velocity of the features' positions against time, with the RMS distance from the line; nil for
    /// fewer than two volumes.
    static func fit(_ features: [Feature], times: [Date]) -> Motion? {
        guard features.count >= 2, let t0 = features.first.map({ times[$0.volume] }) else { return nil }
        let t = features.map { times[$0.volume].timeIntervalSince(t0) }
        let n = Double(features.count)
        let st = t.reduce(0, +), stt = t.map { $0 * $0 }.reduce(0, +)
        let sx = features.map(\.x).reduce(0, +), sy = features.map(\.y).reduce(0, +)
        let stx = zip(t, features).map { $0 * $1.x }.reduce(0, +), sty = zip(t, features).map { $0 * $1.y }.reduce(0, +)
        let denominator = n * stt - st * st
        guard denominator > 1e-6 else { return nil }
        let u = (n * stx - st * sx) / denominator, v = (n * sty - st * sy) / denominator
        let x0 = (sx - u * st) / n, y0 = (sy - v * st) / n
        let rms = (zip(t, features).map { pow($1.x - x0 - u * $0, 2) + pow($1.y - y0 - v * $0, 2) }.reduce(0, +) / n).squareRoot()
        return Motion(velocity: WindVector(u: u, v: v), rms: rms)
    }

    /// A track's reliability (0 low, 1 moderate, 2 higher) and why. Low: one volume, one elevation, fewer than two
    /// volumes with a supported member (moderate or higher, not likely a jet, at the echo edge or broad shear), or half
    /// or more of the members likely a jet. Higher: supported members in at least three volumes and in two thirds of the
    /// track's, on two or more sweeps in at least two volumes, and a path within 1.5 km RMS of a straight line. Moderate
    /// otherwise. Flagged members thus lower a track by not counting: Moore, 20 May 2013 19:59–20:16 keeps "higher" with 9
    /// of its 25 couplets likely a jet (the tornado's own strong gradients), its supported ones in all 5 volumes.
    static func reliability(_ track: Track, members: [Member], times: [Date]) -> (level: Int, reasons: [String]) {
        let all = track.features.flatMap(\.members).map { members[$0] }
        let volumes = track.features.count
        let elevations = Set(all.map { ($0.couplet.measurement.elevation * 10).rounded() }).count
        let supported = track.features.count { $0.members.contains { members[$0].supported } }
        let deep = track.features.count { f in Set(f.members.filter { members[$0].supported }.map { members[$0].couplet.measurement.sweepIndex }).count >= 2 }
        let jets = all.count(where: \.jet), edges = all.count(where: \.edge), broad = all.count(where: \.broad)
        let motion = fit(track.features, times: times)
        var reasons: [String] = []
        reasons.append("supported members (moderate or higher; not likely a jet, at the echo edge or broad shear) in \(supported) of \(volumes) volume(s)")
        if volumes > 1 { reasons.append("2 or more supported sweeps in \(deep) volume(s)") }
        let flagged = [(jets, "likely a single jet"), (edges, "at the echo edge"), (broad, "broad shear")].filter { $0.0 > 0 }
        if !flagged.isEmpty { reasons.append("members " + flagged.map { "\($0.0) \($0.1)" }.joined(separator: ", ")) }
        if let motion, volumes >= 3 { reasons.append(String(format: "path within %.1f km RMS of a straight line", motion.rms / 1000)) }
        if volumes == 1 { return (0, ["one volume only"] + reasons) }
        if elevations == 1 { return (0, ["one elevation only: no depth"] + reasons) }
        if supported < 2 { return (0, ["fewer than 2 volumes with a supported member"] + reasons) }
        if 2 * jets >= all.count { return (0, ["half or more of the members likely a single jet"] + reasons) }
        var short: [String] = []
        if supported < 3 { short.append("fewer than 3 volumes with a supported member") }
        if 3 * supported < 2 * volumes { short.append("supported in fewer than two thirds of its volumes") }
        if deep < 2 { short.append("fewer than 2 volumes with 2 or more supported sweeps") }
        if let motion, volumes >= 3, motion.rms > 1500 { short.append("an erratic path") }
        if short.isEmpty { return (2, ["persistent, deep and consistent"] + reasons) }
        return (1, ["not higher: " + short.joined(separator: "; ")] + reasons)
    }
}

extension MCPToolbox {
    /// find_couplets' answer for group_by "track": the tracks with a couplet in the circle, ranked and described.
    func coupletTracks(_ members: [CoupletTracker.Member], keys: [String], times: [Date], radar: String, site: LatLon, centre: LatLon,
                       radius: Double, motions: [String: (vector: WindVector, title: String)], sense: String, found: Int, droppedWeak: Int,
                       settings: (minimumVrot: Double, minimumDBZ: Double, minimumReliability: Int, rankBy: String, maxResults: Int),
                       preset: (CoupletPreset, Double)?) -> ToolResult {
        let words = ["low", "moderate", "higher"]
        // The VAD mean wind of volumes without a storm motion (too shallow to be the default one, `VADMeanWind`).
        let meanWinds = keys.map { motions[$0] == nil ? model.analysis.analysis($0)?.meanWind?.wind : nil }
        let all = CoupletTracker.tracks(members, keys: keys, times: times, site: site, motion: keys.map { motions[$0]?.vector },
                                        meanWind: meanWinds)
        let listed = all.filter { $0.features.contains { $0.members.contains { members[$0].inside } } }
        let rated = listed.map { (track: $0, reliability: CoupletTracker.reliability($0, members: members, times: times)) }
        func strongest(_ t: CoupletTracker.Track, supported: Bool = false) -> CoupletTracker.Member? {
            t.features.flatMap(\.members).map { members[$0] }.filter { !supported || $0.supported }
                .max { $0.couplet.measurement.rotationalVelocity < $1.couplet.measurement.rotationalVelocity }
        }
        func vrot(_ t: CoupletTracker.Track) -> Double { strongest(t)?.couplet.measurement.rotationalVelocity ?? 0 }
        let order = rated.indices.filter { rated[$0].reliability.level >= settings.minimumReliability }.sorted { i, j in
            let a = rated[i], b = rated[j]
            let byReliability = (a.reliability.level, a.track.features.count, vrot(a.track)) > (b.reliability.level, b.track.features.count, vrot(b.track))
            let tie = (a.reliability.level, a.track.features.count, vrot(a.track)) == (b.reliability.level, b.track.features.count, vrot(b.track))
            switch settings.rankBy {
            case "vrot", "shear": if vrot(a.track) != vrot(b.track) { return vrot(a.track) > vrot(b.track) }
            case "time":
                let ta = times[a.track.features[0].volume], tb = times[b.track.features[0].volume]
                if ta != tb { return ta < tb }
            default: break
            }
            return tie ? i < j : byReliability
        }
        func memberID(_ m: CoupletTracker.Member) -> String { ISOTime.string(m.couplet.time) + "/" + String(m.couplet.measurement.sweepIndex) }
        func flags(_ m: CoupletTracker.Member) -> [String] {
            [(m.jet, "likely a single jet"), (m.edge, "echo edge"), (m.broad, "broad shear")].filter(\.0).map(\.1)
        }
        func memberJSON(_ m: CoupletTracker.Member) -> JSONValue {
            let c = m.couplet.measurement
            var o: [String: JSONValue] = [
                "id": .string(memberID(m)), "elevation_deg": .rounded(c.elevation, 1), "height_km_msl": .rounded(c.beamHeight / 1000, 2),
                "vrot_ms": Self.isRotational(c) ? .rounded(c.rotationalVelocity, 1) : .null, "half_delta_v_ms": .rounded(c.rotationalVelocity, 1),
                "separation_km": .rounded(c.separation / 1000, 2), "at": m.couplet.midpoint.json, "reliability": .string(words[m.reliability]),
            ]
            if !flags(m).isEmpty { o["flags"] = .array(flags(m).map { .string($0) }) }
            if !m.inside { o["outside_circle"] = true }
            return .object(o)
        }
        func motionJSON(_ w: WindVector) -> JSONValue { ["toward_deg": .rounded(w.heading, 0), "speed_ms": .rounded(w.speed, 1)] }
        func text(_ n: Int, _ r: (track: CoupletTracker.Track, reliability: (level: Int, reasons: [String]))) -> String {
            let t = r.track
            let ms = t.features.flatMap(\.members).map { members[$0] }
            let first = times[t.features[0].volume], last = times[t.features[t.features.count - 1].volume]
            let heights = ms.map(\.couplet.measurement.beamHeight), elevations = ms.map(\.couplet.measurement.elevation)
            func hhmm(_ d: Date) -> String { String(ISOTime.string(d).dropFirst(11).prefix(5)) }
            var s = "Track \(n): \(t.sense.rawValue), \(t.features.count) volume(s) \(hhmm(first))–\(hhmm(last))"
            let missing = t.features[t.features.count - 1].volume - t.features[0].volume + 1 - t.features.count
            if missing > 0 { s += " (\(missing) missing)" }
            let (low, high) = (elevations.min() ?? 0, elevations.max() ?? 0)
            s += String(format: ", %.1f–%.1f km on ", (heights.min() ?? 0) / 1000, (heights.max() ?? 0) / 1000)
                + (low == high ? String(format: "%.1f°", low) : String(format: "%.1f–%.1f°", low, high))
            let what = Self.isRotational(ms[0].couplet.measurement) ? "Vrot" : "ΔV/2"
            if let m = strongest(t) {
                s += String(format: ", max %@ %.1f m/s (%@, %.1f°, %@%@)", what, m.couplet.measurement.rotationalVelocity,
                            hhmm(m.couplet.time), m.couplet.measurement.elevation,
                            words[m.reliability], flags(m).isEmpty ? "" : ", " + flags(m).joined(separator: ", "))
                if let b = strongest(t, supported: true), b.couplet.measurement.rotationalVelocity < m.couplet.measurement.rotationalVelocity {
                    s += String(format: "; %.1f among supported members", b.couplet.measurement.rotationalVelocity)
                }
            }
            if let fit = CoupletTracker.fit(t.features, times: times) {
                s += String(format: ", moving towards %.0f° at %.1f m/s", fit.velocity.heading, fit.velocity.speed)
            }
            return s + ", reliability \(words[r.reliability.level]) (\(r.reliability.reasons[0]))."
        }
        var tracksJSON: [JSONValue] = []
        var lines: [String] = []
        for (n, i) in order.prefix(settings.maxResults).enumerated() {
            let (t, reliability) = rated[i]
            let ms = t.features.flatMap(\.members).map { members[$0] }
            let byHeight = ms.sorted { $0.couplet.measurement.beamHeight < $1.couplet.measurement.beamHeight }
            let firstVolume = t.features[0].volume, lastVolume = t.features[t.features.count - 1].volume
            let path: [JSONValue] = t.features.map { f in
                let fm = f.members.map { members[$0] }
                let top = fm.max { $0.couplet.measurement.rotationalVelocity < $1.couplet.measurement.rotationalVelocity }
                let hs = fm.map(\.couplet.measurement.beamHeight)
                return ["time": Self.iso(times[f.volume]), "at": site.point(x: f.x, y: f.y).json,
                        "lowest_km_msl": .rounded((hs.min() ?? 0) / 1000, 2), "highest_km_msl": .rounded((hs.max() ?? 0) / 1000, 2),
                        "sweeps": .int(fm.count), "max_half_delta_v_ms": .rounded(top?.couplet.measurement.rotationalVelocity, 1),
                        "separation_km": .rounded((top?.couplet.measurement.separation ?? 0) / 1000, 2),
                        "max_supported_ms": .rounded(fm.filter(\.supported).map(\.couplet.measurement.rotationalVelocity).max(), 1)]
            }
            var o: [String: JSONValue] = [
                "track": .int(n + 1), "sense": .string(t.sense.rawValue), "reliability": .string(words[reliability.level]),
                "reasons": .array(reliability.reasons.map { .string($0) }),
                "start": Self.iso(times[firstVolume]), "end": Self.iso(times[lastVolume]),
                "duration_min": .rounded(times[lastVolume].timeIntervalSince(times[firstVolume]) / 60, 1),
                "volumes": .int(t.features.count), "volumes_missing": .int(lastVolume - firstVolume + 1 - t.features.count),
                "depth": ["lowest_km_msl": .rounded((byHeight.first?.couplet.measurement.beamHeight ?? 0) / 1000, 2),
                          "lowest_elevation_deg": .rounded(byHeight.first?.couplet.measurement.elevation, 1),
                          "highest_km_msl": .rounded((byHeight.last?.couplet.measurement.beamHeight ?? 0) / 1000, 2),
                          "highest_elevation_deg": .rounded(byHeight.last?.couplet.measurement.elevation, 1),
                          "elevations_deg": .array(Set(ms.map { ($0.couplet.measurement.elevation * 10).rounded() / 10 }).sorted().map { .number($0) })],
                "separation_km": ["min": .rounded((ms.map(\.couplet.measurement.separation).min() ?? 0) / 1000, 2),
                                  "max": .rounded((ms.map(\.couplet.measurement.separation).max() ?? 0) / 1000, 2)],
                "members_by_reliability": ["higher": .int(ms.count { $0.reliability == 2 }), "moderate": .int(ms.count { $0.reliability == 1 }),
                                           "low": .int(ms.count { $0.reliability == 0 })],
                "members_flagged": ["likely_jet": .int(ms.count(where: \.jet)), "echo_edge": .int(ms.count(where: \.edge)),
                                    "broad_shear": .int(ms.count(where: \.broad))],
                "path": .array(path), "members": .array(ms.map(memberJSON)),
            ]
            if let m = strongest(t) { o["strongest"] = memberJSON(m) }
            if let m = strongest(t, supported: true) ?? strongest(t) {
                o["show"] = CoupletTracker.show(m.couplet, radar: model.isMultiRadar ? radar : nil)
            }
            o["max_half_delta_v_supported_ms"] = .rounded(strongest(t, supported: true)?.couplet.measurement.rotationalVelocity, 1)
            if let fit = CoupletTracker.fit(t.features, times: times) {
                var motion = motionJSON(fit.velocity)
                if case .object(var m) = motion { m["rms_km"] = .rounded(fit.rms / 1000, 2); motion = .object(m) }
                o["motion"] = motion
            } else {
                o["motion"] = .null
            }
            if let storm = motions[keys[lastVolume]] {
                var m = motionJSON(storm.vector)
                if case .object(var x) = m { x["source"] = .string(storm.title); m = .object(x) }
                o["storm_motion"] = m
            }
            let byMeanWind = t.features.count(where: \.byMeanWind)
            if byMeanWind > 0 { o["links_by_vad_mean_wind"] = .int(byMeanWind) }
            tracksJSON.append(.object(o))
            lines.append(text(n + 1, rated[i]))
        }
        let multi = listed.count { $0.features.count >= 2 }
        let tracked = members.count(where: \.inside)
        var summary = String(format: "%d track(s) of %d %@ couplet(s) in the circle (ΔV/2 ≥ %.0f m/s, echo ≥ %.0f dBZ); %d span 2 or more volumes",
                             listed.count, tracked, sense, settings.minimumVrot, settings.minimumDBZ, multi)
        summary += order.count < listed.count ? "; \(order.count) at the reliability asked." : "."
        if order.count > settings.maxResults { summary += " The best \(settings.maxResults) are listed (max_results)." }
        summary += lines.isEmpty ? "" : " " + lines.joined(separator: " ")
        if droppedWeak > 0 { summary += " \(droppedWeak) weaker-echo candidate(s) dropped (min_dbz)." }
        let unmoved = keys.count { motions[$0] == nil }
        if unmoved > 0 {
            let withMean = meanWinds.count { $0 != nil }
            let links = all.reduce(0) { $0 + $1.features.count(where: \.byMeanWind) }
            summary += " No storm motion for \(unmoved) of \(keys.count) volume(s)"
                + (withMean == 0 ? " and no VAD mean wind: first links only within the gate of a stationary vortex."
                   : "; the VAD mean wind of \(withMean) was tried for first links (\(links) made by it).")
        }
        if let (p, _) = preset { summary += " Preset \(p.rawValue): " + p.summary + "." }
        let method = "Couplets of one sense (sense; default rotation, each sense apart) linked over the window's volumes, from the circle and "
            + "12 km around it. Within a volume, couplets on different sweeps are one feature when their midpoints lie within r1 + r2 + 1 km "
            + "+ half their height difference (r: half the separation, at most 1.5 km), one per sweep, strongest first. A feature continues "
            + "a track when it lies within 10 m/s × Δt (1.5–6 km; 3 km at 5 min) of where the track is expected: moved by the storm motion "
            + "(when known) or by the track's own fitted motion (stationary before two volumes), the nearer (with no storm motion and "
            + "the first link not within the gate, by the volume's VAD mean wind: links_by_vad_mean_wind); consecutive volumes first; "
            + "one missing volume is bridged. Couplets capped as likely one jet (an extreme shared with an opposite-sense pair) and broad "
            + "shear never link: they join a feature of their volume or stand alone. path: per volume, the mean position of the linking "
            + "couplets, with max_supported_ms among the supported ones. motion: a least-squares fit of the path (rms_km: scatter about it); storm_motion: the analysis' motion. "
            + "Reliability: low for one volume, one elevation, fewer than 2 volumes with a supported member (moderate or higher, not likely "
            + "a jet, at the echo edge or broad shear), or half the members likely a jet; higher for supported members in 3 or more "
            + "volumes and two thirds of the track's, on 2 or more sweeps in 2 or more volumes, and a path within 1.5 km RMS of a "
            + "straight line; moderate otherwise. Tracks with a couplet in the circle are listed, by rank_by (reliability: then "
            + "volumes, then max ΔV/2). Member reliability as in group_by time; members: id time/sweep, which find_couplets with that "
            + "start, end and sweep near the member gives in full. show: a set_view_state document that shows the strongest supported member with its caliper."
        var result: [String: JSONValue] = [
            "radar": .string(radar), "centre": centre.json, "radius_km": .rounded(radius / 1000, 0), "group_by": "track",
            "sense": .string(sense), "volumes_searched": .int(keys.count), "min_vrot_ms": .number(settings.minimumVrot),
            "min_dbz": .number(settings.minimumDBZ), "min_reliability": .string(words[settings.minimumReliability]),
            "rank_by": .string(settings.rankBy), "candidates": .int(found), "couplets_tracked": .int(tracked),
            "tracks_total": .int(listed.count), "tracks_multi_volume": .int(multi), "tracks": .array(tracksJSON),
            "method": .string(method),
            "caveats": .array([
                "A track is a candidate for a human to check, not a tornado or mesocyclone detection or a warning.",
                "Linking is by position only: two circulations can swap within a gate, and a circulation can split into two tracks.",
                "Radar sees rotation aloft (beam height given); it cannot confirm a tornado at the ground.",
            ].map { .string($0) }),
        ]
        if let (p, maxElevation) = preset {
            result["preset"] = p.settings(radius: radius, maxElevation: maxElevation, minimumVrot: settings.minimumVrot, minimumDBZ: settings.minimumDBZ)
        }
        return .data(summary + " Read each track's reasons and its members' flags before relying on any.", .object(result))
    }
}
