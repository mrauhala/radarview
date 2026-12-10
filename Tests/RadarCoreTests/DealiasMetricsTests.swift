import Foundation
import Testing
@testable import RadarCore

/// Dealiasing quality on the real cases of docs/test-cases.md, volumes chained as the app chains them (each one
/// dealiased with its predecessor's result as `previous:`). Per sweep: mean confidence, unresolved share, gates
/// shown with |fold| ≥ 3, fold-sized jumps between neighbouring gates (|ΔVRADDH| > NI: the dealiaser chose a
/// non-minimal unwrapping between them), and for low-Nyquist sweeps with a coincident high-Nyquist sweep the share
/// of gates within NI of it. Prints a table (and writes it to `RADARVIEW_DEALIAS_METRICS`, a path, when not "1");
/// asserts nothing. Off unless that variable is set:
///   RADARVIEW_DEALIAS_METRICS=/path/out.tsv swift test --scratch-path .build-app --filter DealiasMetrics
/// `RADARVIEW_DEALIAS_CASES=paula,kuopio` restricts the cases.
func dealiasMetricsOn(_ name: String) -> Bool { ProcessInfo.processInfo.environment["RADARVIEW_DEALIAS_" + name] != nil }

@Suite("DealiasMetrics", .serialized,
       .enabled(if: dealiasMetricsOn("METRICS") || dealiasMetricsOn("SPECKS") || dealiasMetricsOn("COVERAGE") || dealiasMetricsOn("REGIONS") || dealiasMetricsOn("BOX") || dealiasMetricsOn("PREVREF"), "set RADARVIEW_DEALIAS_METRICS"))
struct DealiasMetrics {
    struct Case {
        var name: String
        /// Runs of volumes chained in order (a run starts unchained).
        var runs: [[URL]]
        var nexrad = false
    }

    static func fmi(_ directory: String, _ site: String, _ stamps: [String]) -> [URL] {
        stamps.map { ProductFixtures.url(directory, "\($0)_\(site)_PVOL.h5") }
    }

    static func stamps(_ day: String, from: Int, to: Int) -> [String] {
        var out: [String] = []
        var t = from
        while t <= to {
            out.append(day + String(format: "%04d", t))
            t += 5
            if t % 100 >= 60 { t += 40 }
        }
        return out
    }

    static var cases: [Case] {
        let cache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/RadarView/volumes/fmi/fikan")
        let trombi = stamps("20260816", from: 1310, to: 1345).map { cache.appendingPathComponent("\($0)_fikan_PVOL.h5") }
        return [
            Case(name: "paula", runs: [fmi("fmi-convective", "fiuta", ["202106221400", "202106221405", "202106221410"]),
                                       fmi("fmi-convective", "fiuta", ["202106221530"]),
                                       fmi("fmi-convective", "finur", ["202106221400"]),
                                       fmi("fmi-convective", "finur", ["202106221530"])]),
            Case(name: "kuopio", runs: [fmi("fmi-supercell-2009", "fikuo", stamps("20090628", from: 1430, to: 1530))]),
            Case(name: "ahti", runs: [fmi("fmi-ahti-2021", "fiuta", stamps("20210621", from: 1120, to: 1155))]),
            Case(name: "trombi", runs: [trombi]),
            Case(name: "moore", runs: [["KTLX20130520_200356_V06.gz", "KTLX20130520_200811_V06.gz",
                                        "KTLX20130520_201229_V06.gz"].map { Fixtures.nexrad($0) }], nexrad: true),
        ]
    }

    struct Row {
        var line: String
    }

    /// How well the previous volume's VRADDH (VCONF ≥ 50) predicts the coincident high-NI sweep at the low sweeps'
    /// gates: in place, advected by the echo motion from reflectivity (`EchoMotion`) or by the profile's 0–6 km mean,
    /// with and without turning the advected value to the new beam (`RADARVIEW_DEALIAS_PREVREF=1`).
    @Test(.enabled(if: dealiasMetricsOn("PREVREF"))) func previousReference() throws {
        var lines: [String] = []
        var totals: [String: (n: Int, ok: Int, ad: Double)] = [:]
        for c in Self.cases where !c.nexrad {
            for run in c.runs where run.count > 1 {
                var previous: RadarVolume? = nil
                for url in run where FileManager.default.fileExists(atPath: url.path) {
                    let volume = try ODIMReader.read(url: url)
                    let prepared = volume.withDerivedNyquistVelocities()
                    var options = VelocityDealiaser.Options()
                    options.quantity = .vradh
                    Self.configure(&options)
                    if let previous {
                        let (all, profile) = VelocityDealiaser.works(volume: prepared, options: options, previous: previous)
                        let estimate = EchoMotion.estimate(previous: previous, current: prepared)
                        var vadMotion: WindVector? = nil
                        if let p = profile {
                            let winds = stride(from: 250.0, through: 6000, by: 250).compactMap { p.wind(atHeight: prepared.site.height + $0) }
                            if !winds.isEmpty {
                                vadMotion = WindVector(u: winds.map(\.u).reduce(0, +) / Double(winds.count), v: winds.map(\.v).reduce(0, +) / Double(winds.count))
                            }
                        }
                        lines.append(String(format: "# %@ %@ echo %@ corr %.2f (at rest %.2f) cells %d | vad 0–6 km %@", c.name,
                                            ISO8601DateFormatter().string(from: volume.nominalTime),
                                            estimate.map { String(format: "%.1f m/s from %.0f°", $0.motion.speed, $0.motion.directionFrom) } ?? "none",
                                            estimate?.correlation ?? .nan, estimate?.correlationAtRest ?? .nan, estimate?.cells ?? 0,
                                            vadMotion.map { String(format: "%.1f m/s from %.0f°", $0.speed, $0.directionFrom) } ?? "none"))
                        let motions: [(String, WindVector?)] = [("none", nil), ("echo", estimate?.motion), ("vad", vadMotion)]
                        for (name, motion) in motions {
                            if name != "none" && motion == nil { continue }
                            var o = options
                            o.echoMotion = motion
                            let refs = VelocityDealiaser.previousReferences(previous, for: prepared, works: all, options: o)
                            for (k, p) in refs.sorted(by: { $0.key < $1.key }) {
                                let ni = all[k].nyquist
                                guard let hc = all.indices.filter({ all[$0].nyquist >= 1.5 * ni && abs(all[$0].elevation - all[k].elevation) <= 0.5 })
                                    .min(by: { abs(all[$0].elevation - all[k].elevation) < abs(all[$1].elevation - all[k].elevation) }) else { continue }
                                let truth = all[k].reference(from: all[hc], beam: options.beam, median: true)
                                for project in [false, true] where !(project && motion == nil) {
                                    let pr = all[k].reference(previous: p, beam: options.beam, profile: project ? profile : nil)
                                    var n = 0, ok = 0, ad = 0.0
                                    for g in pr.indices where !pr[g].isNaN && !truth[g].isNaN && all[k].gateRegion[g] >= 0 {
                                        n += 1
                                        let d = abs(pr[g] - truth[g])
                                        if d < ni { ok += 1 }
                                        ad += Double(min(d, 3 * ni))
                                    }
                                    let key = name + (project ? "+turn" : "")
                                    lines.append(String(format: "%@ %@ sweep %d el %.1f %-9@ n %7d within NI %.2f%% mean|d| %.2f", c.name,
                                                        ISO8601DateFormatter().string(from: volume.nominalTime), k, all[k].elevation, key,
                                                        n, n > 0 ? 100 * Double(ok) / Double(n) : 0, n > 0 ? ad / Double(n) : 0))
                                    let t = totals["\(c.name) \(key)"] ?? (0, 0, 0)
                                    totals["\(c.name) \(key)"] = (t.n + n, t.ok + ok, t.ad + ad)
                                }
                            }
                        }
                    }
                    previous = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous)
                        .applied(to: volume, includeFoldNumbers: true, includeConfidence: true)
                }
            }
        }
        for (key, t) in totals.sorted(by: { $0.key < $1.key }) {
            lines.append(String(format: "TOTAL %-22@ n %8d within NI %.2f%% mean|d| %.2f", key, t.n, 100 * Double(t.ok) / Double(max(1, t.n)), t.ad / Double(max(1, t.n))))
        }
        print(lines.joined(separator: "\n"))
    }

    @Test(.enabled(if: dealiasMetricsOn("METRICS"))) func table() throws {
        let env = ProcessInfo.processInfo.environment
        let wanted = env["RADARVIEW_DEALIAS_CASES"].map { Set($0.split(separator: ",").map(String.init)) }
        var lines = ["case\ttime\tsweep\televation\tNI\tvalid\tconf%\tunres%\tfold3shown\tfold3masked\tjumps\tjumps‰\tjumps15\trefAgree%\tgrade\trefinement\tcoincident\tcontinuity\tvertical\tprevious\tcontradicted"]
        for c in Self.cases where wanted?.contains(c.name) ?? true {
            for run in c.runs {
                var previous: RadarVolume? = nil
                for url in run where FileManager.default.fileExists(atPath: url.path) {
                    let full = c.nexrad ? try NEXRADReader.read(url: url) : try ODIMReader.read(url: url)
                    var options = VelocityDealiaser.Options()
                    options.quantity = .vradh
                    Self.configure(&options)
                    let variants = env["RADARVIEW_DEALIAS_VARIANT"] ?? ""
                    // "lowonly": the high-NI sweeps' velocity removed (no VAD profile); refAgree against the full volume.
                    var volume = full
                    var truth: VelocityDealiaser.VolumeResult? = nil
                    if variants.contains("lowonly") {
                        truth = VelocityDealiaser.dealias(volume: full, options: options)
                        let derived = full.withDerivedNyquistVelocities()
                        for i in volume.sweeps.indices where (derived.sweeps[i].nyquistVelocity ?? 0) >= 25 {
                            volume.sweeps[i].moments[.vradh] = nil
                        }
                    }
                    // "motion=xcorr": the previous volume advected by the echo motion from reflectivity.
                    if variants.contains("motion=xcorr"), let previous, let e = EchoMotion.estimate(previous: previous, current: full) {
                        options.echoMotion = e.motion
                    }
                    // "fgecho": that echo motion as a uniform first guess where the volume has no VAD profile.
                    if variants.contains("fgecho"), let previous, let e = EchoMotion.estimate(previous: previous, current: full) {
                        options.environmentalWind = WindProfile(uniform: e.motion)
                        options.environmentalWindRole = .fallback
                    }
                    let result = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous)
                    let prepared = volume.withDerivedNyquistVelocities()
                    if env["RADARVIEW_DEALIAS_SCAN"] != nil {
                        for (i, s) in prepared.sweeps.enumerated() where s.moments[.vradh] != nil {
                            lines.append(String(format: "# %@ %@ sweep %d el %.2f NI %.1f PRF %.0f/%.0f step %.0f bins %d rays %d",
                                                c.name, ISO8601DateFormatter().string(from: volume.nominalTime), i, s.elevation,
                                                s.nyquistVelocity ?? 0, s.highPRF ?? 0, s.lowPRF ?? 0, s.rangeStep, s.binCount, s.rayCount))
                        }
                    }
                    for (i, r) in result.sweeps.enumerated() {
                        guard let r else { continue }
                        lines.append(Self.row(case: c.name + "/" + volume.site.id, volume: truth == nil ? prepared : full.withDerivedNyquistVelocities(),
                                              index: i, result: r, all: truth ?? result))
                    }
                    previous = result.applied(to: volume, includeFoldNumbers: true, includeConfidence: true)
                }
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        print(text)
        if let path = env["RADARVIEW_DEALIAS_METRICS"], path != "1" {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// Paula fiuta 14:00–14:10: every gate of the low sweeps unfolded by 3 or more, with what the other sweeps say there.
    @Test(.enabled(if: dealiasMetricsOn("SPECKS")))
    func specks() throws {
        let env = ProcessInfo.processInfo.environment
        let elevations = (env["RADARVIEW_DEALIAS_SPECKS"] ?? "0.3").split(separator: ",").compactMap { Double($0) }
        var previous: RadarVolume? = nil
        for url in Self.fmi("fmi-convective", "fiuta", ["202106221400", "202106221405", "202106221410"]) {
            let volume = try ODIMReader.read(url: url).withDerivedNyquistVelocities()
            var options = VelocityDealiaser.Options()
            options.quantity = .vradh
            Self.configure(&options)
            let result = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous)
            let beam = BeamGeometry.standard
            func sample(_ k: Int, ground: Double, azimuth: Double) -> String {
                guard let r = result.sweeps[k] else { return "-" }
                let s = volume.sweeps[k], g = SweepGeometry(s)
                guard let range = beam.slantRange(groundDistance: ground, elevation: s.elevation), let b = g.bin(slantRange: range),
                      let ray = g.ray(azimuth: azimuth) else { return String(format: "%.1f°:out", s.elevation) }
                let v = r.velocity.physicalValues()[ray * g.bins + b]
                return String(format: "%.1f°:%@(f%d c%d)", s.elevation, v.isNaN ? "nan" : String(format: "%.1f", v),
                              Int(r.foldNumbers[ray * g.bins + b]), Int(r.confidence[ray * g.bins + b]))
            }
            for k in volume.sweeps.indices where elevations.contains(where: { abs(volume.sweeps[k].elevation - $0) < 0.05 }) {
                guard let r = result.sweeps[k] else { continue }
                let g = SweepGeometry(volume.sweeps[k])
                let raw = volume.sweeps[k].moments[.vradh]!.physicalValues()
                let values = r.velocity.physicalValues()
                var lines: [String] = []
                for ray in 0..<g.rays {
                    for b in 0..<g.bins {
                        let i = ray * g.bins + b
                        guard abs(Int(r.foldNumbers[i])) >= 3, !raw[i].isNaN else { continue }
                        let range = g.rangeCenter(bin: b), az = g.azimuthCenter[ray]
                        let ground = beam.groundDistance(range: range, elevation: volume.sweeps[k].elevation)
                        let others = volume.sweeps.indices.filter { $0 != k && volume.sweeps[$0].elevation < 2.5 && result.sweeps[$0] != nil }
                            .map { sample($0, ground: ground, azimuth: az) }.joined(separator: " ")
                        let prev = previous.map { p -> String in
                            guard let j = p.sweeps.indices.first(where: { abs(p.sweeps[$0].elevation - volume.sweeps[k].elevation) < 0.05 && p.sweeps[$0].moments[.dealiasedVelocity] != nil }) else { return "-" }
                            let pg = SweepGeometry(p.sweeps[j])
                            guard let pb = pg.bin(slantRange: beam.slantRange(groundDistance: ground, elevation: p.sweeps[j].elevation) ?? -1),
                                  let pr = pg.ray(azimuth: az) else { return "out" }
                            let v = p.sweeps[j].moments[.dealiasedVelocity]!.physicalValues()[pr * pg.bins + pb]
                            let c = p.sweeps[j].moments[.dealiasingConfidence]?.physicalValues()[pr * pg.bins + pb] ?? .nan
                            return String(format: "%.1f(c%.0f)", v, c)
                        } ?? "-"
                        lines.append(String(format: "az %5.1f r %5.1f km raw %5.1f fold %d conf %3d shown %@ | %@ | prev %@", az, range / 1000,
                                            raw[i], Int(r.foldNumbers[i]), Int(r.confidence[i]), values[i].isNaN ? "no " : "yes", others, prev))
                    }
                }
                print("== \(ISO8601DateFormatter().string(from: volume.nominalTime)) sweep \(k) (\(volume.sweeps[k].elevation)°): \(lines.count) gates |fold| ≥ 3")
                for l in lines { print(l) }
            }
            previous = result.applied(to: volume, includeFoldNumbers: true, includeConfidence: true)
        }
    }

    /// Paula fiuta 14:00 → 14:05 (or `RADARVIEW_DEALIAS_REGIONS=stamp,elevation,refElevation`): the merge-tree regions
    /// of the low sweep's |fold| ≥ 3 gates, their subtree sizes, and the coincident reference's votes in them.
    @Test(.enabled(if: dealiasMetricsOn("REGIONS")))
    func regions() throws {
        let env = ProcessInfo.processInfo.environment
        let parts = (env["RADARVIEW_DEALIAS_REGIONS"] ?? "202106221405,0.3,0.4").split(separator: ",").map(String.init)
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        Self.configure(&options)
        let stamps = ["202106221400", "202106221405", "202106221410"]
        var previous: RadarVolume? = nil
        for stamp in stamps.prefix(through: stamps.firstIndex(of: parts[0])!) {
            let volume = try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "\(stamp)_fiuta_PVOL.h5")).withDerivedNyquistVelocities()
            if stamp != parts[0] {
                previous = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous)
                    .applied(to: volume, includeFoldNumbers: true, includeConfidence: true)
                continue
            }
            let (all, _) = VelocityDealiaser.works(volume: volume, options: options, previous: previous)
            let low = try #require(all.firstIndex { abs($0.elevation - Double(parts[1])!) < 0.05 })
            let ref = try #require(all.firstIndex { abs($0.elevation - Double(parts[2])!) < 0.05 })
            var w = all[low]
            w.computeConfidence(options: options)
            let median = w.reference(from: all[ref], beam: options.beam, median: true)
            let nearest = w.reference(from: all[ref], beam: options.beam, median: false)
            let regions = w.regionParent.count
            var size = [Int](repeating: 0, count: regions)
            for r in w.gateRegion where r >= 0 { size[Int(r)] += 1 }
            var subtree = size
            var votes = [[Int: Int]](repeating: [:], count: regions)
            let interval = 2 * w.nyquist
            for g in w.gateRegion.indices where w.gateRegion[g] >= 0 && !median[g].isNaN {
                let k = Int(((median[g] - w.dealiased(g)) / interval).rounded())
                votes[Int(w.gateRegion[g])][k, default: 0] += 1
            }
            var subVotes = votes
            for x in w.mergeTreeOrder().reversed() {
                let p = Int(w.regionParent[Int(x)])
                if p == Int(x) { continue }
                subtree[p] += subtree[Int(x)]
                for (k, n) in subVotes[Int(x)] { subVotes[p][k, default: 0] += n }
            }
            var seen = Set<Int>()
            let g = w.geometry
            for ray in 0..<g.rays {
                for b in 0..<g.bins {
                    let i = ray * g.bins + b
                    let r = Int(w.gateRegion[i])
                    guard r >= 0 else { continue }
                    let fold = Int(w.regionFold[r] + w.componentShift[Int(w.regionComponent[r])])
                    guard abs(fold) >= 3 else { continue }
                    let first = seen.insert(r).inserted
                    print(String(format: "az %5.1f r %5.1f fold %d conf %3d | region %d size %d subtree %d parent %d clarity %.2f weight %.0f | own votes %@ subtree votes %@ | ref median %@ nearest %@ value %.1f",
                                 g.azimuthCenter[ray], g.rangeCenter(bin: b) / 1000, fold, Int(w.confidence[i]), r, size[r], subtree[r],
                                 Int(w.regionParent[r]), w.regionEdgeClarity[r], w.regionEdgeWeight[r],
                                 first ? votes[r].description : "″", first ? subVotes[r].description : "″",
                                 median[i].isNaN ? "nan" : String(format: "%.1f", median[i]),
                                 nearest[i].isNaN ? "nan" : String(format: "%.1f", nearest[i]), w.dealiased(i)))
                }
            }
        }
    }

    /// A character map of a box of a low sweep: per gate, its VRADDH minus another sweep's at the same ground point, in
    /// intervals (`RADARVIEW_DEALIAS_BOX=stamp,elevation,otherElevation,az0,az1,r0km,r1km`); '.' = 0, '+'/'-' = ±1,
    /// digits beyond, ' ' = no value here, '?' = none in the other sweep. Then the fold map of the low sweep.
    @Test(.enabled(if: dealiasMetricsOn("BOX")))
    func box() throws {
        let env = ProcessInfo.processInfo.environment
        let p = (env["RADARVIEW_DEALIAS_BOX"] ?? "202106221405,0.3,0.5,76,96,54,72").split(separator: ",").map(String.init)
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        Self.configure(&options)
        let stamps = ["202106221400", "202106221405", "202106221410"]
        var previous: RadarVolume? = nil
        for stamp in stamps.prefix(through: stamps.firstIndex(of: p[0])!) {
            let volume = try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "\(stamp)_fiuta_PVOL.h5")).withDerivedNyquistVelocities()
            let result = VelocityDealiaser.dealias(volume: volume, options: options, previous: previous)
            if stamp != p[0] { previous = result.applied(to: volume, includeFoldNumbers: true, includeConfidence: true); continue }
            let k = try #require(volume.sweeps.indices.first { abs(volume.sweeps[$0].elevation - Double(p[1])!) < 0.05 && result.sweeps[$0] != nil })
            let o = try #require(volume.sweeps.indices.first { abs(volume.sweeps[$0].elevation - Double(p[2])!) < 0.05 && result.sweeps[$0] != nil })
            let g = SweepGeometry(volume.sweeps[k]), go = SweepGeometry(volume.sweeps[o])
            let v = result.sweeps[k]!.velocity.physicalValues(), vo = result.sweeps[o]!.velocity.physicalValues()
            let folds = result.sweeps[k]!.foldNumbers
            let beam = BeamGeometry.standard
            let interval = Float(2 * result.sweeps[k]!.nyquist)
            var diffMap = "", foldMap = ""
            for ray in 0..<g.rays where (Double(p[3])!...Double(p[4])!).contains(g.azimuthCenter[ray]) {
                var a = String(format: "%5.1f ", g.azimuthCenter[ray]), b = a
                for bin in 0..<g.bins where (Double(p[5])! * 1000...Double(p[6])! * 1000).contains(g.rangeCenter(bin: bin)) {
                    let i = ray * g.bins + bin
                    if v[i].isNaN { a += " "; b += " "; continue }
                    let f = Int(folds[i])
                    b += f >= 0 ? String(min(f, 9)) : (f == -1 ? "-" : "=")
                    let ground = beam.groundDistance(range: g.rangeCenter(bin: bin), elevation: volume.sweeps[k].elevation)
                    guard let r = beam.slantRange(groundDistance: ground, elevation: volume.sweeps[o].elevation), let ob = go.bin(slantRange: r),
                          let oray = go.ray(azimuth: g.azimuthCenter[ray]), !vo[oray * go.bins + ob].isNaN else { a += "?"; continue }
                    let d = Int(((v[i] - vo[oray * go.bins + ob]) / interval).rounded())
                    a += d == 0 ? "." : d == 1 ? "+" : d == -1 ? "-" : String(abs(d))
                }
                diffMap += a + "\n"; foldMap += b + "\n"
            }
            print("difference \(p[1])° − \(p[2])° in intervals, range \(p[5])–\(p[6]) km left to right:\n" + diffMap)
            print("folds of \(p[1])°:\n" + foldMap)
        }
    }

    /// Paula fiuta 14:05 0.4°: valid raw gates, gates left after the dual-PRF step, and gates its validation lets vote,
    /// per km of range in a sector.
    @Test(.enabled(if: dealiasMetricsOn("COVERAGE")))
    func coverage() throws {
        let env = ProcessInfo.processInfo.environment
        let parts = (env["RADARVIEW_DEALIAS_COVERAGE"] ?? "202106221405,0.4,70,95,40,90").split(separator: ",").map(String.init)
        let volume = try ODIMReader.read(url: ProductFixtures.url("fmi-convective", "\(parts[0])_fiuta_PVOL.h5")).withDerivedNyquistVelocities()
        let elevation = Double(parts[1])!, az0 = Double(parts[2])!, az1 = Double(parts[3])!
        let r0 = Double(parts[4])!, r1 = Double(parts[5])!
        let k = try #require(volume.sweeps.indices.first { abs(volume.sweeps[$0].elevation - elevation) < 0.05 })
        var options = VelocityDealiaser.Options()
        options.quantity = .vradh
        let sweep = volume.sweeps[k]
        let work = SweepWork(sweep: sweep, index: k, nyquist: sweep.nyquistVelocity!, wavelength: volume.wavelength,
                             siteHeight: volume.site.height, options: options)
        let g = work.geometry
        let raw = sweep.moments[.vradh]!.physicalValues()
        print("sweep \(k) el \(sweep.elevation) bins \(g.bins) step \(g.rangeStep) maxRange \(g.rangeCenter(bin: g.bins - 1))")
        var line = ""
        for km in stride(from: r0, to: r1, by: 1) {
            var nRaw = 0, nCorr = 0, nMask = 0, nFlag2 = 0
            for ray in 0..<g.rays where (az0...az1).contains(g.azimuthCenter[ray]) {
                for b in 0..<g.bins where (km * 1000..<(km + 1) * 1000).contains(g.rangeCenter(bin: b)) {
                    let i = ray * g.bins + b
                    if !raw[i].isNaN { nRaw += 1 }
                    if !work.values[i].isNaN { nCorr += 1 }
                    if !work.values[i].isNaN && work.referenceMask[i] { nMask += 1 }
                    if work.dualFlags[i] != 0 { nFlag2 += 1 }
                }
            }
            line += String(format: "%3.0f km raw %4d after %4d votes %4d flagged %4d\n", km, nRaw, nCorr, nMask, nFlag2)
        }
        print(line)
    }

    /// Variants for comparisons (`RADARVIEW_DEALIAS_VARIANT`, comma-separated).
    static func configure(_ options: inout VelocityDealiaser.Options) {
        let variants = Set((ProcessInfo.processInfo.environment["RADARVIEW_DEALIAS_VARIANT"] ?? "").split(separator: ",").map(String.init))
        if variants.contains("nomedian") { options.dualPRFReferenceMedian = false }
        if variants.contains("nocoincident") { options.maximumRefinementElevationGap = 0 }
        if variants.contains("nocrosscheck") { options.crossCheckLargeFolds = false }
        if variants.contains("notemporal") { options.temporalContinuity = false }
    }

    static func row(case name: String, volume: RadarVolume, index i: Int, result r: VelocityDealiaser.SweepResult,
                    all: VelocityDealiaser.VolumeResult) -> String {
        let sweep = volume.sweeps[i]
        let s = r.statistics
        let ni = Float(r.nyquist)
        let values = r.velocity.physicalValues()
        let rays = r.velocity.plane.rays, bins = r.velocity.plane.bins
        var shownLarge = 0
        for g in values.indices where !values[g].isNaN && abs(Int(r.foldNumbers[g])) >= 3 { shownLarge += 1 }
        var jumps = 0, pairs = 0, jumps15 = 0
        let full = rays >= 300
        for ray in 0..<rays {
            for b in 0..<bins {
                let v = values[ray * bins + b]
                if v.isNaN { continue }
                if b + 1 < bins, !values[ray * bins + b + 1].isNaN {
                    pairs += 1
                    if abs(values[ray * bins + b + 1] - v) > ni { jumps += 1 }
                    if abs(values[ray * bins + b + 1] - v) > 1.5 * ni { jumps15 += 1 }
                }
                let next = ray + 1 < rays ? ray + 1 : (full ? 0 : -1)
                if next >= 0, !values[next * bins + b].isNaN {
                    pairs += 1
                    if abs(values[next * bins + b] - v) > ni { jumps += 1 }
                    if abs(values[next * bins + b] - v) > 1.5 * ni { jumps15 += 1 }
                }
            }
        }
        // Agreement with a coincident high-NI sweep (within 0.5°, ≥ 1.5 × NI), nearest gate at the same ground point.
        var agree = "-"
        if Double(ni) < 25, let c = all.sweeps.indices.filter({ k in
            guard let o = all.sweeps[k], k != i else { return false }
            return o.nyquist >= 1.5 * r.nyquist && abs(volume.sweeps[k].elevation - sweep.elevation) <= 0.5
        }).min(by: { abs(volume.sweeps[$0].elevation - sweep.elevation) < abs(volume.sweeps[$1].elevation - sweep.elevation) }),
           let other = all.sweeps[c] {
            let g1 = SweepGeometry(sweep), g2 = SweepGeometry(volume.sweeps[c])
            let ov = other.velocity.physicalValues()
            let beam = BeamGeometry.standard
            var n = 0, ok = 0
            var otherBin = [Int](repeating: -1, count: bins)
            for b in 0..<bins {
                let ground = beam.groundDistance(range: g1.rangeCenter(bin: b), elevation: sweep.elevation)
                if let rr = beam.slantRange(groundDistance: ground, elevation: volume.sweeps[c].elevation),
                   let ob = g2.bin(slantRange: rr) { otherBin[b] = ob }
            }
            for ray in 0..<rays {
                guard let oray = g2.ray(azimuth: g1.azimuthCenter[ray]) else { continue }
                for b in 0..<bins where otherBin[b] >= 0 {
                    let v = values[ray * bins + b], w = ov[oray * g2.bins + otherBin[b]]
                    if v.isNaN || w.isNaN { continue }
                    n += 1
                    if abs(v - w) < ni { ok += 1 }
                }
            }
            if n > 0 { agree = String(format: "%.2f", 100 * Double(ok) / Double(n)) }
        }
        let valid = max(1, s.validGates)
        let unresolved = Double(s.unresolvedGates) / Double(valid)
        // The app's grade (SweepDealiasInfo.grade, RadarView), repeated here.
        var poor = false, fair = false
        let conf = 100 * s.meanConfidence
        if s.validGates > 0 {
            if conf < 50 { poor = true } else if conf < 75 { fair = true }
            if unresolved > 0.25 { poor = true } else if unresolved > 0.10 { fair = true }
        }
        if r.nyquist < 25 && s.refinementStatus != .refined {
            if s.previousVolumeUsed { fair = true } else { poor = true }
        }
        if !s.inputQuality.problems.isEmpty { fair = true }
        if s.validGates > 0, Double(s.maskedLargeFoldGates) > 0.005 * Double(s.validGates) { fair = true }
        let grade = poor ? "POOR" : fair ? "FAIR" : "good"
        let time = ISO8601DateFormatter().string(from: volume.nominalTime)
        return [name, time, "\(i)", String(format: "%.2f", sweep.elevation), String(format: "%.1f", r.nyquist), "\(s.validGates)",
                String(format: "%.2f", conf), String(format: "%.2f", 100 * unresolved), "\(shownLarge)", "\(s.maskedLargeFoldGates)",
                "\(jumps)", String(format: "%.3f", pairs > 0 ? 1000 * Double(jumps) / Double(pairs) : 0), "\(jumps15)", agree, grade,
                s.refinementStatus.rawValue, s.coincidentReferenceSweep.map { "\($0)" } ?? "-", s.continuityReferenceSweep.map { "\($0)" } ?? "-",
                s.verticalReferenceSweep.map { "\($0)" } ?? "-", s.previousVolumeUsed ? "yes" : "no", "\(s.contradictedLargeFoldGates)"].joined(separator: "\t")
    }
}
