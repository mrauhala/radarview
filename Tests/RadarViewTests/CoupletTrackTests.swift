import Foundation
@testable import RadarCore
import Synchronization
import RadarMCP
import RadarModel
import Testing
@testable import RadarView

/// find_couplets' group_by "track" (`CoupletTracker`): synthetic vortices moving over five volumes of three sweeps, a
/// missing volume, two vortices whose paths cross, opposite-sense neighbours and a jet, the same tracks for any circle
/// that covers them, and the Moore tornado on the fixture volumes.
/// The searches run on a GCD queue, one test at a time: off the main actor (this target's tests are MainActor by
/// default) and off Swift's cooperative pool, whose threads the other tests' off-main work needs (held for a minute by
/// these searches, they made MCPArgumentTests' 60 s limits run out).
@Suite(.serialized) struct CoupletTrackTests {
    /// Runs `work` on a global GCD queue.
    nonisolated static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    nonisolated static let site = RadarSite(id: "test", name: "Test", latitude: 61.0, longitude: 25.0, height: 100)
    nonisolated static let t0 = Date(timeIntervalSince1970: 1_748_790_000)   // 2025-06-01 15:00 UTC
    nonisolated static let elevations = [0.5, 1.5, 2.5]
    /// The point the vortices move around: 30 km from the radar towards 45°.
    nonisolated static let p = (x: 30_000 * sin(Double.pi / 4), y: 30_000 * cos(Double.pi / 4))

    /// A vortex: centre (m east and north of the radar) at the ground, core radius, peak tangential wind (+ cyclonic,
    /// − anticyclonic), and its tilt (m east per m of height).
    nonisolated struct Vortex { var x: Double; var y: Double; var radius = 600.0; var vmax = 15.0; var tilt = 0.0 }

    /// One volume with the radial velocity of `vortices` (plus `extra`, a field of the gate's plane position) on three
    /// sweeps of 250 m gates, 30 dBZ and RHOHV 0.98 everywhere.
    nonisolated static func volume(_ k: Int, _ vortices: [Vortex], extra: (@Sendable (Double, Double) -> Double)? = nil) -> RadarVolume {
        let rays = 360, bins = 200, step = 250.0
        let start = (0..<rays).map { Float($0) }, stop = (0..<rays).map { Float(($0 + 1) % 360) }
        func moment(_ q: Quantity, gain: Double, offset: Double, _ value: (Int, Int) -> Double) -> Moment {
            let plane = PlaneBuffer(rays: rays, bins: bins) { b in
                for r in 0..<rays { for g in 0..<bins { b[r * bins + g] = UInt16(((value(r, g) - offset) / gain).rounded()) } }
            }
            return Moment(quantity: q, sourceName: q.name, encoding: MomentEncoding(gain: gain, offset: offset),
                          sourceEncoding: SourceEncoding(dataType: "derived", gain: gain, offset: offset, nodata: 65535, undetect: 0), plane: plane)
        }
        let time = t0.addingTimeInterval(300 * Double(k))
        let sweeps = elevations.enumerated().map { n, e in
            Sweep(sourceIndex: n + 1, elevation: e, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: step,
                  azimuthStart: start, azimuthStop: stop, hasMeasuredAzimuths: true, startTime: time.addingTimeInterval(20 * Double(n)),
                  nyquistVelocity: 48, moments: [
                    .dealiasedVelocity: moment(.dealiasedVelocity, gain: 0.01, offset: -100) { r, g in
                        let a = (Double(r) + 0.5) * .pi / 180
                        let s = BeamGeometry.standard.groundDistance(range: (Double(g) + 0.5) * step, elevation: e)
                        let x = s * sin(a), y = s * cos(a)
                        let h = BeamGeometry.standard.heightAboveAntenna(range: (Double(g) + 0.5) * step, elevation: e)
                        var u = 0.0, v = 0.0
                        for w in vortices {
                            let dx = x - w.x - w.tilt * h, dy = y - w.y, d = max(hypot(dx, dy), 1)
                            let speed = d < w.radius ? w.vmax * d / w.radius : w.vmax * w.radius / d
                            u -= speed * dy / d
                            v += speed * dx / d
                        }
                        return (u * sin(a) + v * cos(a)) * cos(e * .pi / 180) + (extra?(x, y) ?? 0)
                    },
                    .dbzh: moment(.dbzh, gain: 0.5, offset: -32) { _, _ in 30 },
                    .rhohv: moment(.rhohv, gain: 0.005, offset: 0) { _, _ in 0.98 },
                  ])
        }
        return RadarVolume(site: site, nominalTime: time, sweeps: sweeps, beamWidthH: 1, beamWidthV: 1)
    }

    /// What find_couplets gives the tracker for a circle: every volume's couplets in it and 12 km around it, with their
    /// continuity and jet notes (reliability: moderate with a supporting couplet, else low).
    nonisolated static func members(_ volumes: [RadarVolume], centre: LatLon, radius: Double, maximumSeparation: Double? = 2500,
                                    margin: Double = CoupletTracker.contextMargin, sense: String = "rotation") -> [CoupletTracker.Member] {
        var found: [MCPCouplet] = [], around: [MCPCouplet] = []
        for (k, v) in volumes.enumerated() {
            let scan = MCPToolbox.scanCouplets(key: "v\(k)", time: v.nominalTime, volume: v, sweeps: Array(v.sweeps.indices), centre: centre,
                                               radius: radius, minimumVrot: 5, minimumDBZ: 20, maximumSeparation: maximumSeparation,
                                               margin: margin)
            found += scan.couplets
            around += scan.around
        }
        let all = found + around
        let continuities = all.map { MCPToolbox.continuity($0, among: all) }
        let jets = MCPToolbox.jetNotes(all, continuities: continuities, pool: all)
        return all.indices.filter { MCPToolbox.senseMatches(all[$0].measurement, sense) }.map { k in
            CoupletTracker.Member(couplet: all[k], inside: k < found.count, reliability: continuities[k].supporting > 0 ? 1 : 0,
                                  jet: jets[k]?.capped == true, edge: MCPToolbox.echoEdgeCap(all[k]) != nil)
        }
    }

    nonisolated struct Found: Sendable {
        var members: [CoupletTracker.Member]
        var tracks: [CoupletTracker.Track]
        var times: [Date]
    }

    /// The tracks with a couplet in the circle (by default 10 km around `p`, without the margin, which only the
    /// circle test needs), off the main actor.
    nonisolated static func track(_ vortices: @escaping @Sendable (Int) -> [Vortex], volumes n: Int = 5, skip: Set<Int> = [],
                                  centre: LatLon? = nil, radius: Double = 10_000, margin: Double = 0, motion: WindVector? = nil,
                                  meanWind: WindVector? = nil, extra: (@Sendable (Int, Double, Double) -> Double)? = nil) async -> Found {
        await onQueue {
            let volumes = (0..<n).map { k in volume(k, skip.contains(k) ? [] : vortices(k), extra: extra.map { f in { x, y in f(k, x, y) } }) }
            let site = LatLon(Self.site)
            let c = centre ?? site.point(x: p.x, y: p.y)
            let members = Self.members(volumes, centre: c, radius: radius, margin: margin)
            let times = volumes.map(\.nominalTime)
            let tracks = CoupletTracker.tracks(members, keys: (0..<n).map { "v\($0)" }, times: times, site: site,
                                               motion: Array(repeating: motion, count: n), meanWind: Array(repeating: meanWind, count: n))
            return Found(members: members, tracks: tracks.filter { $0.features.contains { $0.members.contains { members[$0].inside } } }, times: times)
        }
    }

    nonisolated static func heading(_ f: Found, _ t: CoupletTracker.Track) -> (heading: Double, speed: Double)? {
        CoupletTracker.fit(t.features, times: f.times).map { ($0.velocity.heading, $0.velocity.speed) }
    }

    nonisolated static func angle(_ a: Double, _ b: Double) -> Double { abs(SweepGeometry.angleDifference(a, b)) }

    /// A cyclonic vortex moving towards 60° at 8 m/s (2.4 km a volume), tilted 0.3 km east per km of height: one track
    /// over the 5 volumes and the 3 sweeps, its fitted motion the vortex's.
    @Test(.timeLimit(.minutes(5))) func movingVortexIsOneTrack() async throws {
        let towards = WindVector(speed: 8, heading: 60)
        let found = await Self.track { k in
            [Vortex(x: Self.p.x + towards.u * 300 * Double(k - 2), y: Self.p.y + towards.v * 300 * Double(k - 2), tilt: 0.3)]
        }
        let long = found.tracks.filter { $0.features.count > 1 }
        #expect(long.count == 1, "\(found.tracks.map { $0.features.map(\.volume) })")
        let track = try #require(long.first)
        #expect(track.sense == .cyclonic && track.features.map(\.volume) == [0, 1, 2, 3, 4])
        try #require(track.features.count == 5)
        #expect(track.features.allSatisfy { f in Set(f.members.map { found.members[$0].couplet.measurement.sweepIndex }) == [0, 1, 2] })
        let motion = try #require(Self.heading(found, track))
        #expect(Self.angle(motion.heading, 60) < 8 && abs(motion.speed - 8) < 1.0, "\(motion)")
        let rated = CoupletTracker.reliability(track, members: found.members, times: found.times)
        #expect(rated.level == 1 || rated.level == 2, "\(rated)")
        // Unrelated couplets of the field make no track of more than one volume.
        #expect(found.tracks.filter { $0.features.count > 1 && $0.sense == .anticyclonic }.isEmpty)
    }

    /// Faster than the gate allows between two volumes (15 m/s: 4.5 km in 5 min): with the storm motion known the
    /// vortex is one track; without it no link is made before the track has a motion of its own, unless the VAD mean
    /// wind (tried only for a first link with no storm motion known) brings it within the gate.
    @Test(.timeLimit(.minutes(5))) func aFastVortexNeedsTheStormMotion() async throws {
        let towards = WindVector(speed: 15, heading: 80)
        let path: @Sendable (Int) -> [Vortex] = { k in
            [Vortex(x: Self.p.x + towards.u * 300 * Double(k - 2), y: Self.p.y + towards.v * 300 * Double(k - 2))]
        }
        let known = await Self.track(path, radius: 12_000, motion: WindVector(speed: 12, heading: 70))
        #expect(known.tracks.contains { $0.features.count == 5 }, "\(known.tracks.map { $0.features.map(\.volume) })")
        let unknown = await Self.track(path, radius: 12_000)
        #expect(Set(unknown.tracks.flatMap { $0.features.map(\.volume) }) == Set(0..<5), "\(unknown.tracks.map { $0.features.map(\.volume) })")
        #expect(unknown.tracks.allSatisfy { $0.features.count == 1 }, "\(unknown.tracks.map { $0.features.map(\.volume) })")
        // No storm motion (a VAD too shallow for the default one): its mean wind links the first volumes, the fit the rest.
        let shallow = await Self.track(path, radius: 12_000, meanWind: WindVector(speed: 12, heading: 70))
        #expect(shallow.tracks.contains { $0.features.count == 5 }, "\(shallow.tracks.map { $0.features.map(\.volume) })")
        // With a storm motion known, the mean wind is not tried: a wrong storm motion leaves it unlinked.
        let wrong = await Self.track(path, radius: 12_000, motion: WindVector(speed: 12, heading: 250),
                                     meanWind: WindVector(speed: 12, heading: 70))
        #expect(Set(wrong.tracks.flatMap { $0.features.map(\.volume) }) == Set(0..<5), "\(wrong.tracks.map { $0.features.map(\.volume) })")
        #expect(wrong.tracks.allSatisfy { $0.features.count == 1 }, "\(wrong.tracks.map { $0.features.map(\.volume) })")
        // Only for a first link: a track moving 5 m/s that then jumps 4.8 km in 5 min along the mean wind stays apart.
        let jump = await Self.track({ k in [Vortex(x: Self.p.x + [0, 1500, 6300][k], y: Self.p.y)] }, volumes: 3, radius: 12_000,
                                    meanWind: WindVector(speed: 16, heading: 90))
        #expect(jump.tracks.contains { $0.features.map(\.volume) == [0, 1] } && !jump.tracks.contains { $0.features.count == 3 },
                "\(jump.tracks.map { $0.features.map(\.volume) })")
    }

    /// The vortex is missing from the third volume: one track of 4 volumes with 1 missing.
    @Test(.timeLimit(.minutes(5))) func oneMissingVolumeIsBridged() async throws {
        let towards = WindVector(speed: 6, heading: 120)
        let found = await Self.track({ k in
            [Vortex(x: Self.p.x + towards.u * 300 * Double(k - 2), y: Self.p.y + towards.v * 300 * Double(k - 2))]
        }, skip: [2])
        let long = found.tracks.filter { $0.features.count > 1 }
        #expect(long.count == 1 && long.first?.features.map(\.volume) == [0, 1, 3, 4], "\(found.tracks.map { $0.features.map(\.volume) })")
        // Two missing volumes end it.
        let twice = await Self.track({ k in
            [Vortex(x: Self.p.x + towards.u * 300 * Double(k - 2), y: Self.p.y + towards.v * 300 * Double(k - 2))]
        }, skip: [1, 2])
        #expect(Set(twice.tracks.flatMap { $0.features.map(\.volume) }) == [0, 3, 4], "\(twice.tracks.map { $0.features.map(\.volume) })")
        #expect(!twice.tracks.contains { $0.features.count > 2 }, "\(twice.tracks.map { $0.features.map(\.volume) })")
    }

    /// Two cyclonic vortices at 8 m/s, one towards the east and one towards the north, whose paths cross where the first
    /// was two volumes before the second (3.4 km apart at their closest): two tracks, each with its own motion.
    @Test(.timeLimit(.minutes(5))) func crossingPathsStayApart() async throws {
        let found = await Self.track { k in
            [Vortex(x: Self.p.x + 2400 * Double(k - 1), y: Self.p.y), Vortex(x: Self.p.x, y: Self.p.y + 2400 * Double(k - 3))]
        }
        let long = found.tracks.filter { $0.features.count > 1 }
        #expect(long.count == 2 && long.allSatisfy { $0.features.count == 5 }, "\(found.tracks.map { $0.features.map(\.volume) })")
        let headings = long.compactMap { Self.heading(found, $0)?.heading }
        #expect(headings.contains { Self.angle($0, 90) < 10 } && headings.contains { Self.angle($0, 0) < 10 }, "\(headings)")
    }

    /// A cyclonic and an anticyclonic vortex 4 km apart moving together: two tracks of their own sense, never one. A jet
    /// (one velocity maximum between two minima, seen as rotation both ways on one gate) moving the same way: no track of
    /// more than one volume, every one rated low.
    @Test(.timeLimit(.minutes(5))) func oppositeSensesAndAJet() async throws {
        let towards = WindVector(speed: 7, heading: 90)
        let pair = await Self.track { k in
            let x = Self.p.x + towards.u * 300 * Double(k - 2), y = Self.p.y + towards.v * 300 * Double(k - 2)
            // Across the beam (the beam points towards 45°): 4 km apart towards 135°.
            return [Vortex(x: x, y: y), Vortex(x: x + 2828, y: y - 2828, vmax: -15)]
        }
        let long = pair.tracks.filter { $0.features.count > 1 }
        #expect(long.count == 2 && Set(long.map(\.sense)) == [.cyclonic, .anticyclonic] && long.allSatisfy { $0.features.count == 5 },
                "\(pair.tracks.map { ($0.sense, $0.features.map(\.volume)) })")
        try #require(!pair.members.isEmpty)
        #expect(pair.members.allSatisfy { !$0.jet })
        // The jet: +12 m/s between two −9 m/s minima 2 km to either side across the beam.
        let jet = await Self.track({ _ in [] }, extra: { k, x, y in
            let cx = Self.p.x + towards.u * 300 * Double(k - 2), cy = Self.p.y + towards.v * 300 * Double(k - 2)
            func blob(_ dx: Double, _ dy: Double) -> Double { exp(-(pow(x - cx - dx, 2) + pow(y - cy - dy, 2)) / (2 * 800 * 800)) }
            return 12 * blob(0, 0) - 9 * blob(1414, -1414) - 9 * blob(-1414, 1414)
        })
        #expect(jet.members.contains { $0.jet } && jet.members.contains { $0.couplet.measurement.sense == .cyclonic }
                && jet.members.contains { $0.couplet.measurement.sense == .anticyclonic }, "\(jet.members.map { ($0.couplet.measurement.sense, $0.jet) })")
        let jetTracks = jet.tracks.filter { $0.features.contains { $0.members.contains { jet.members[$0].jet } } }
        #expect(!jetTracks.isEmpty && jetTracks.allSatisfy { t in
            t.features.count == 1 && CoupletTracker.reliability(t, members: jet.members, times: jet.times).level == 0
        }, "\(jetTracks.map { $0.features.map(\.volume) })")
    }

    /// Several vortices of both senses moving different ways: the tracks whose couplets all lie in two circles are the
    /// same in both, couplet for couplet; and a circle covering a track returns it whole.
    @Test(.timeLimit(.minutes(5))) func anyCircleThatCoversATrackReturnsIt() async throws {
        let vortices: @Sendable (Int) -> [Vortex] = { k in
            let t = Double(k - 2) * 300
            return [Vortex(x: Self.p.x - 6000 + 7 * t, y: Self.p.y + 2000 + 3 * t),
                    Vortex(x: Self.p.x + 5000 + 2 * t, y: Self.p.y - 4000 + 8 * t, radius: 500, vmax: 18),
                    Vortex(x: Self.p.x + 1000 - 6 * t, y: Self.p.y + 9000, radius: 800, vmax: -12),
                    Vortex(x: Self.p.x - 9000, y: Self.p.y - 8000 + 5 * t, radius: 400, vmax: 20)]
        }
        let site = LatLon(Self.site)
        let circles = [(site.point(x: Self.p.x, y: Self.p.y), 20_000.0), (site.point(x: Self.p.x - 3000, y: Self.p.y + 1000), 14_000.0),
                       (site.point(x: Self.p.x + 4000, y: Self.p.y - 2000), 25_000.0)]
        var runs: [(circle: (LatLon, Double), found: Found)] = []
        for c in circles { runs.append((c, await Self.track(vortices, centre: c.0, radius: c.1, margin: CoupletTracker.contextMargin))) }
        func key(_ f: Found, _ t: CoupletTracker.Track) -> String {
            t.features.map { feature in
                "\(feature.volume):" + feature.members.map { k -> String in
                    let m = f.members[k].couplet.measurement
                    return "\(m.sweepIndex)/\(m.outbound.ray).\(m.outbound.bin)/\(m.inbound.ray).\(m.inbound.bin)/\(m.rotationalVelocity)"
                }.sorted().joined(separator: ",")
            }.joined(separator: " ")
        }
        func within(_ f: Found, _ t: CoupletTracker.Track, _ circles: [(LatLon, Double)]) -> Bool {
            t.features.allSatisfy { $0.members.allSatisfy { k in
                circles.allSatisfy { f.members[k].couplet.midpoint.distanceAndAzimuth(to: $0.0).distance <= $0.1 - 1 }
            } }
        }
        var compared = 0
        for i in runs.indices {
            for j in runs.indices where j > i {
                let both = [runs[i].circle, runs[j].circle]
                let left = Set(runs[i].found.tracks.filter { within(runs[i].found, $0, both) }.map { key(runs[i].found, $0) })
                let right = Set(runs[j].found.tracks.filter { within(runs[j].found, $0, both) }.map { key(runs[j].found, $0) })
                #expect(!left.isEmpty, "circles \(i), \(j): no track within both")
                #expect(left == right, "circles \(i), \(j): \(left.symmetricDifference(right))")
                compared += left.filter { $0.contains(" ") }.count
            }
        }
        #expect(compared >= 2, "multi-volume tracks inside two circles: \(compared)")
        #expect(runs[2].found.tracks.filter { $0.features.count == 5 }.count >= 3)
    }

    nonisolated static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/nexrad")
    nonisolated static let moore = ["KTLX20130520_200356_V06.gz", "KTLX20130520_200811_V06.gz", "KTLX20130520_201229_V06.gz"]

    /// A sweep's first gates out to `range` (m).
    nonisolated static func cropped(_ sweep: Sweep, range: Double) -> Sweep {
        let n = min(sweep.binCount, Int(((range - sweep.rangeStart) / sweep.rangeStep).rounded(.up)))
        var s = sweep
        s.binCount = n
        s.moments = sweep.moments.mapValues { m in
            var c = m
            c.plane = PlaneBuffer(rays: m.plane.rays, bins: min(n, m.plane.bins)) { b in
                let bins = min(n, m.plane.bins)
                for r in 0..<m.plane.rays { for k in 0..<bins { b[r * bins + k] = m.plane[r, k] } }
            }
            return c
        }
        return s
    }

    /// KTLX, Moore, 20 May 2013 20:03–20:12 (the fixture volumes), sweeps up to 2.4°, dealiased: the tornado is one
    /// cyclonic track over the 3 volumes, deep (2 or more sweeps in each), Vrot 35 m/s or more in each volume (up to
    /// 46.2 on the 1.8° sweep at 20:12), moving towards the east.
    @Test(.enabled(if: moore.allSatisfy { FileManager.default.fileExists(atPath: fixtures.appendingPathComponent($0).path) }),
          .timeLimit(.minutes(8)))
    func mooreTornadoIsOneDeepTrack() async throws {
        let result = await Self.onQueue { () -> Result<(Found, [RadarVolume]), any Error> in Result {
            // The sweeps up to 2.4° within 60 km (the tornado is at 27 km): a quarter of the dealiasing.
            let read = Mutex<[Int: Result<RadarVolume, any Error>]>([:])
            DispatchQueue.concurrentPerform(iterations: Self.moore.count) { k in
                let volume = Result { () throws -> RadarVolume in
                    var raw = try NEXRADReader.read(url: Self.fixtures.appendingPathComponent(Self.moore[k]))
                    raw.sweeps = raw.sweeps.filter { $0.elevation <= 2.6 }.map { Self.cropped($0, range: 60_000) }
                    return VelocityDealiaser.dealias(volume: raw).applied(to: raw)
                }
                read.withLock { $0[k] = volume }
            }
            let volumes = try read.withLock { r in try Self.moore.indices.map { try r[$0]!.get() } }
            let site = LatLon(volumes[0].site)
            var found: [MCPCouplet] = [], margin: [MCPCouplet] = []
            for (k, v) in volumes.enumerated() {
                let sweeps = v.sweeps.indices.filter { v.sweeps[$0].moments[.vradh] != nil || v.sweeps[$0].moments[.dealiasedVelocity] != nil }
                let scan = MCPToolbox.scanCouplets(key: "v\(k)", time: v.nominalTime, volume: v, sweeps: sweeps,
                                                   centre: LatLon(latitude: 35.31, longitude: -97.55), radius: 9000, minimumVrot: 20,
                                                   minimumDBZ: 20, margin: CoupletTracker.contextMargin)
                found += scan.couplets
                margin += scan.around
            }
            let all = found + margin
            let continuities = all.map { MCPToolbox.continuity($0, among: all) }
            let jets = MCPToolbox.jetNotes(all, continuities: continuities, pool: all)
            let members = all.indices.filter { MCPToolbox.isRotational(all[$0].measurement) }.map { k in
                CoupletTracker.Member(couplet: all[k], inside: k < found.count, reliability: continuities[k].supporting > 0 ? 1 : 0,
                                      jet: jets[k]?.capped == true, edge: MCPToolbox.echoEdgeCap(all[k]) != nil)
            }
            let times = volumes.map(\.nominalTime)
            let tracks = CoupletTracker.tracks(members, keys: ["v0", "v1", "v2"], times: times, site: site, motion: [nil, nil, nil])
            return (Found(members: members, tracks: tracks, times: times), volumes)
        } }
        let (found, volumes) = try result.get()
        let tornado = try #require(found.tracks.filter { $0.sense == .cyclonic }.max { a, b in
            a.features.flatMap(\.members).map { found.members[$0].couplet.measurement.rotationalVelocity }.max() ?? 0
                < b.features.flatMap(\.members).map { found.members[$0].couplet.measurement.rotationalVelocity }.max() ?? 0
        })
        let vrot = tornado.features.flatMap(\.members).map { found.members[$0].couplet.measurement.rotationalVelocity }
        let motion = try #require(Self.heading(found, tornado))
        print(String(format: "[couplet track] Moore 20:03–20:12: %d volumes, %d couplets, Vrot %.1f–%.1f, towards %.0f° at %.1f m/s",
                     tornado.features.count, vrot.count, vrot.min() ?? 0, vrot.max() ?? 0, motion.heading, motion.speed))
        #expect(tornado.features.map(\.volume) == [0, 1, 2])
        try #require(tornado.features.count == 3)
        #expect(tornado.features.allSatisfy { f in Set(f.members.map { found.members[$0].couplet.measurement.sweepIndex }).count >= 2 })
        #expect((vrot.max() ?? 0) >= 40 && (vrot.max() ?? 0) <= 50 && (vrot.min() ?? 0) >= 25, "\(vrot)")
        #expect(tornado.features.allSatisfy { f in f.members.contains { found.members[$0].couplet.measurement.rotationalVelocity >= 35 } })
        #expect(motion.heading > 45 && motion.heading < 100 && motion.speed > 4 && motion.speed < 16, "\(motion)")

        // The track's `show` (a set_view_state document): the strongest supported member's time, sweep and velocity in
        // viewport A, and its caliper, read back as the settings reader does and measured as the window does: the same
        // two gates and Vrot.
        let best = try #require(tornado.features.flatMap(\.members).map { found.members[$0] }.filter(\.supported)
            .max { $0.couplet.measurement.rotationalVelocity < $1.couplet.measurement.rotationalVelocity })
        let show = CoupletTracker.show(best.couplet)
        #expect(show["time"]?.stringValue == ISOTime.string(best.couplet.time))
        let viewport = try #require(show["viewports"]?.arrayValue?.first)
        #expect(viewport["sweep"]?.intValue == best.couplet.measurement.sweepIndex && viewport["content"]?.stringValue == "ppi"
                && viewport["quantity"]?.stringValue == best.couplet.measurement.velocityQuantity.name)
        let json = try #require(show["settings"]?["calipers"]?.arrayValue?.first)
        let fromItems = try #require(json["from"]?.arrayValue), toItems = try #require(json["to"]?.arrayValue)
        let from = fromItems.compactMap { $0.doubleValue }, to = toItems.compactMap { $0.doubleValue }
        #expect(from.count == 2 && to.count == 2)
        let key = try #require(json["volume"]?.stringValue), sweep = try #require(json["sweep"]?.intValue)
        let request = CaliperRequest(volumeKey: key, sweepIndex: sweep,
                                     from: LatLon(latitude: from[0], longitude: from[1]), to: LatLon(latitude: to[0], longitude: to[1]),
                                     quantity: json["quantity"]?.stringValue.map { Quantity($0.uppercased()) })
        let k = try #require(["v0", "v1", "v2"].firstIndex(of: request.volumeKey))
        let measured = try #require(AnalysisStore.measure(request, volume: volumes[k]).measurement)
        let m = best.couplet.measurement
        print(String(format: "[couplet track] Moore caliper: %@ sweep %d (%.1f°), Vrot %.1f, measured again %.1f", request.volumeKey,
                     request.sweepIndex, m.elevation, m.rotationalVelocity, measured.rotationalVelocity))
        #expect(measured.velocityQuantity == m.velocityQuantity && measured.sweepIndex == m.sweepIndex)
        #expect((measured.outbound.ray, measured.outbound.bin, measured.inbound.ray, measured.inbound.bin)
                == (m.outbound.ray, m.outbound.bin, m.inbound.ray, m.inbound.bin))
        #expect(abs(measured.rotationalVelocity - m.rotationalVelocity) < 0.01 && abs(measured.separation - m.separation) < 1)
    }
}
