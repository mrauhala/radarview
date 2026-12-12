import Foundation
import RadarCore
import RadarData
import Testing

/// Real IRIS RAW files, when `RADARVIEW_IRIS_SAMPLES` names a directory holding some (searched recursively for
/// `*.raw`). Skipped otherwise: the samples are not part of the repository. Prints what each volume holds and
/// how long it takes to read.
///
///     RADARVIEW_IRIS_SAMPLES=/path/to/raw swift test --filter IRISSampleTests
@Suite("IRIS samples", .serialized,
       .enabled(if: IRISSamples.directory != nil, "set RADARVIEW_IRIS_SAMPLES to a directory of IRIS RAW files"))
struct IRISSampleTests {
    @Test func everyVolumeReads() throws {
        let files = try IRISSamples.files()
        #expect(!files.isEmpty)
        var ppiVolumes = 0
        for group in IRISFileName.groupVolumes(files, name: \.lastPathComponent) {
            let label = group.count == 1 ? group[0].lastPathComponent : "\(group[0].lastPathComponent) + \(group.count - 1)"
            let start = ContinuousClock.now
            let volume: RadarVolume
            do {
                volume = group.count == 1 ? try IRISReader.read(url: group[0])
                    : try IRISReader.readMerged(urls: group).volume
            } catch let error as IRISError {
                guard case .rhiScan = error else { throw error }
                print("[iris] \(label): \(error)")
                continue
            }
            let ms = (ContinuousClock.now - start).milliseconds
            ppiVolumes += 1
            print(String(format: "[iris] %@: %@ %.4f %.4f %.0f m, %@, λ %.2f cm, beam %.2f°, %d sweeps, read %.1f ms",
                         label, volume.site.name, volume.site.latitude, volume.site.longitude, volume.site.height,
                         ISO8601DateFormatter().string(from: volume.nominalTime), volume.wavelength ?? 0, volume.beamWidthH ?? 0,
                         volume.sweeps.count, ms))
            var sampleSizes: Set<String> = []
            for sweep in volume.sweeps {
                let quantities = sweep.moments.keys.map(\.name).sorted().joined(separator: " ")
                sampleSizes.formUnion(sweep.moments.values.map(\.sourceEncoding.dataType))
                print(String(format: "[iris]   %5.2f° %@ %d×%d, %.0f m from %.0f m, NI %.1f, PRF %.0f/%.0f, %@ %@: %@",
                             sweep.elevation, sweep.attributes["task"] ?? "", sweep.rayCount, sweep.binCount, sweep.rangeStep,
                             sweep.rangeStart, sweep.nyquistVelocity ?? 0, sweep.highPRF ?? 0, sweep.lowPRF ?? 0,
                             sweep.startTime.map { ISO8601DateFormatter().string(from: $0) } ?? "-",
                             sweep.attributes["unsupportedIRISTypes"] ?? "", quantities))
                print("[iris]          stored types: \(sweep.attributes["irisDataTypes"] ?? "")")
                #expect(!sweep.moments.isEmpty)
                #expect(sweep.azimuthStart.count == sweep.rayCount)
            }
            print("[iris]   sample sizes in this volume: \(sampleSizes.sorted().joined(separator: ", "))")
        }
        #expect(ppiVolumes > 0)
    }

    /// The largest volume (most files), read several times: the minimum wall time.
    @Test func decodeTime() throws {
        let groups = IRISFileName.groupVolumes(try IRISSamples.files(), name: \.lastPathComponent)
        guard let largest = groups.max(by: { $0.count < $1.count }) else { return }
        var times: [Double] = []
        var gates = 0
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let volume = try IRISReader.readMerged(urls: largest).volume
            times.append((ContinuousClock.now - start).milliseconds)
            gates = volume.sweeps.reduce(0) { $0 + $1.moments.count * $1.rayCount * $1.binCount }
        }
        times.sort()
        let bytes = largest.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        print(String(format: "[iris benchmark %@] %d files (%.1f MB), %.1f M gates: min %.1f ms, median %.1f ms",
                     configuration, largest.count, Double(bytes) / 1e6, Double(gates) / 1e6, times[0], times[times.count / 2]))
        #expect(times[0] < 1000)
    }
}

extension IRISSampleTests {
    /// ODIM HDF5 conversions of sample volumes ("twins"), when the sample directory holds some (`*.h5`): each is
    /// matched to the IRIS volume of the same radar (within 2 km) and nominal time, and compared sweep by sweep
    /// (geometry, Nyquist, times) and gate by gate for every quantity both carry. Prints the differences; asserts
    /// only what a correct reader must give (see the expectations).
    @Test func odimTwinsAgree() throws {
        let twins = try IRISSamples.files(extension: "h5")
        guard !twins.isEmpty else {
            print("[twin] no ODIM files under the sample directory")
            return
        }
        let groups = IRISFileName.groupVolumes(try IRISSamples.files(), name: \.lastPathComponent)
        let stamps = Set(groups.compactMap { IRISFileName($0[0].lastPathComponent)?.time })
        var compared = 0, unmatched = 0
        for twin in twins {
            // Other ODIM files (no IRIS volume at their time) are passed over after reading their metadata.
            guard let meta = try? ODIMReader.readMetadata(url: twin), stamps.contains(meta.volume.nominalTime) else {
                unmatched += 1
                continue
            }
            let odim = try ODIMReader.read(url: twin)
            var match: RadarVolume?
            for group in groups {
                guard let name = IRISFileName(group[0].lastPathComponent), name.time == odim.nominalTime,
                      let volume = try? IRISReader.readMerged(urls: group).volume,
                      TwinComparison.distance(volume.site, odim.site) < 2000 else { continue }
                match = volume
                break
            }
            guard let iris = match else {
                unmatched += 1
                continue
            }
            compared += 1
            let result = TwinComparison.compare(iris: iris, odim: odim)
            for line in result.lines { print("[twin] " + line) }
            #expect(result.unmatchedODIMSweeps == 0)
            for sweep in result.sweeps {
                #expect(sweep.rayCountsEqual)
                #expect(sweep.geometryEqual)
                #expect(sweep.maxAzimuthDifference < 0.1)
            }
            // Reflectivity is the moment every conversion keeps: values within one step, the same gates empty.
            if let dbzh = result.quantities["DBZH"] {
                #expect(dbzh.fractionWithinStep > 0.99)
                #expect(dbzh.stateAgreement > 0.99)
            }
        }
        print("[twin] \(compared) volumes compared, \(unmatched) ODIM files without an IRIS volume of their radar and time")
        #expect(compared > 0)
    }
}

/// Comparison of an IRIS volume with its ODIM conversion (`IRISSampleTests.odimTwinsAgree`).
enum TwinComparison {
    struct SweepResult {
        var rayCountsEqual: Bool
        /// Elevation, Nyquist velocity (0.01), bin count, range step and start (1 cm) equal.
        var geometryEqual = false
        var maxAzimuthDifference: Double
    }

    /// Gate statistics of one quantity over all matched sweeps.
    struct QuantityStats {
        var pairs = 0                 // gates with a value in both
        var sumDifference = 0.0
        var sumSignedDifference = 0.0
        var maxDifference = 0.0
        var withinStep = 0
        var step = 0.0
        /// [IRIS state][ODIM state], states value, undetect, nodata.
        var states = [[Int]](repeating: [0, 0, 0], count: 3)
        var irisEncoding = ""
        var odimEncoding = ""
        var fractionWithinStep: Double { pairs == 0 ? 0 : Double(withinStep) / Double(pairs) }
        /// Gates in the same state (value, undetect, nodata) in both.
        var stateAgreement: Double {
            let total = states.joined().reduce(0, +)
            return total == 0 ? 0 : Double(states[0][0] + states[1][1] + states[2][2]) / Double(total)
        }
    }

    struct Result {
        var lines: [String] = []
        var sweeps: [SweepResult] = []
        var quantities: [String: QuantityStats] = [:]
        var unmatchedODIMSweeps = 0
    }

    static func distance(_ a: RadarSite, _ b: RadarSite) -> Double {
        let r = 6_371_000.0, rad = Double.pi / 180
        let dLat = (b.latitude - a.latitude) * rad, dLon = (b.longitude - a.longitude) * rad
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a.latitude * rad) * cos(b.latitude * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, h.squareRoot()))
    }

    static func angleDifference(_ a: Double, _ b: Double) -> Double { abs(remainder(a - b, 360)) }

    static func centre(_ sweep: Sweep, _ ray: Int) -> Double {
        let a = Double(sweep.azimuthStart[ray]), b = Double(sweep.azimuthStop[ray])
        var width = (b - a).truncatingRemainder(dividingBy: 360)
        if width < 0 { width += 360 }
        return a + width / 2
    }

    static func state(_ code: UInt16) -> Int {
        code == MomentEncoding.undetectCode ? 1 : code == MomentEncoding.nodataCode ? 2 : 0
    }

    static func compare(iris: RadarVolume, odim: RadarVolume) -> Result {
        var result = Result()
        let iso = ISO8601DateFormatter()
        result.lines.append("ODIM \(odim.sweeps.count) sweeps vs IRIS \(iris.sweeps.count) sweeps, nominal \(iso.string(from: odim.nominalTime)); "
            + String(format: "site Δ %.0f m, height ODIM %.0f / IRIS %.0f m, λ %.3f / %.3f cm, beam %.2f / %.2f°",
                     distance(iris.site, odim.site), odim.site.height, iris.site.height, odim.wavelength ?? 0,
                     iris.wavelength ?? 0, odim.beamWidthH ?? 0, iris.beamWidthH ?? 0))
        var used = Set<Int>()
        for (o, os) in odim.sweeps.enumerated() {
            // The IRIS sweep at the same elevation with the nearest start time.
            let candidates = iris.sweeps.indices.filter { !used.contains($0) && abs(iris.sweeps[$0].elevation - os.elevation) < 0.15 }
            func gap(_ i: Int) -> Double {
                guard let a = iris.sweeps[i].startTime, let b = os.startTime else { return 0 }
                return abs(a.timeIntervalSince(b))
            }
            guard let i = candidates.min(by: { gap($0) < gap($1) }) else {
                result.unmatchedODIMSweeps += 1
                result.lines.append(String(format: "ODIM sweep %d (%.2f°): no IRIS sweep", o, os.elevation))
                continue
            }
            used.insert(i)
            let s = iris.sweeps[i]
            var line = String(format: "sweep O%d/I%d el %.2f/%.2f rays %d/%d bins %d/%d step %.0f/%.0f start %.0f/%.0f NI %.2f/%.2f PRF %.0f/%.0f low %.0f/%.0f",
                              o, i, os.elevation, s.elevation, os.rayCount, s.rayCount, os.binCount, s.binCount, os.rangeStep,
                              s.rangeStep, os.rangeStart, s.rangeStart, os.nyquistVelocity ?? 0, s.nyquistVelocity ?? 0,
                              os.highPRF ?? 0, s.highPRF ?? 0, os.lowPRF ?? 0, s.lowPRF ?? 0)
            if let a = os.startTime, let b = s.startTime { line += String(format: " t0 Δ %+.3f s", b.timeIntervalSince(a)) }
            if let a = os.endTime, let b = s.endTime { line += String(format: " t1 Δ %+.3f s", b.timeIntervalSince(a)) }
            if let a = os.startTime, let b = os.endTime, let c = s.startTime, let d = s.endTime {
                line += String(format: " duration %.1f/%.1f s", b.timeIntervalSince(a), d.timeIntervalSince(c))
            }
            line += " first ray \(os.firstRayIndex)/\(s.firstRayIndex)"
            guard os.rayCount == s.rayCount, os.rayCount > 0 else {
                result.sweeps.append(SweepResult(rayCountsEqual: false, maxAzimuthDifference: .infinity))
                result.lines.append(line + " (ray counts differ: gates not compared)")
                continue
            }
            // Ray offset: the shift of ODIM rays against IRIS rays with the smallest azimuth difference.
            let n = s.rayCount
            var offset = 0, best = Double.infinity
            for k in 0..<n {
                var sum = 0.0
                for r in stride(from: 0, to: n, by: max(1, n / 36)) { sum += angleDifference(centre(s, r), centre(os, (r + k) % n)) }
                if sum < best { best = sum; offset = k }
            }
            var maxStart = 0.0, maxStop = 0.0, maxElevation = 0.0
            for r in 0..<n {
                let q = (r + offset) % n
                maxStart = max(maxStart, angleDifference(Double(s.azimuthStart[r]), Double(os.azimuthStart[q])))
                maxStop = max(maxStop, angleDifference(Double(s.azimuthStop[r]), Double(os.azimuthStop[q])))
                if let ie = s.rayElevationStart, let oe = os.rayElevationStart {
                    maxElevation = max(maxElevation, abs(Double(ie[r]) - Double(oe[q])))
                }
            }
            line += String(format: " ray shift %d, az start Δmax %.4f° stop Δmax %.4f°, ray el Δmax %.4f° (ODIM measured az: %@)",
                           offset, maxStart, maxStop, maxElevation, os.hasMeasuredAzimuths ? "yes" : "no")
            let geometryEqual = abs(s.elevation - os.elevation) < 0.01 && s.binCount == os.binCount
                && abs(s.rangeStep - os.rangeStep) < 0.01 && abs(s.rangeStart - os.rangeStart) < 0.01
                && abs((s.nyquistVelocity ?? 0) - (os.nyquistVelocity ?? 0)) < 0.01
            result.sweeps.append(SweepResult(rayCountsEqual: true, geometryEqual: geometryEqual,
                                             maxAzimuthDifference: max(maxStart, maxStop)))
            let onlyIRIS = Set(s.moments.keys).subtracting(os.moments.keys).map(\.name).sorted()
            let onlyODIM = Set(os.moments.keys).subtracting(s.moments.keys).map(\.name).sorted()
            if !onlyIRIS.isEmpty { line += "; only IRIS: " + onlyIRIS.joined(separator: " ") }
            if !onlyODIM.isEmpty { line += "; only ODIM: " + onlyODIM.joined(separator: " ") }
            result.lines.append(line)

            // Gates: bin b of IRIS against the ODIM bin at the same range.
            guard abs(s.rangeStep - os.rangeStep) < 0.01 else { continue }
            let binShift = Int(((s.rangeStart - os.rangeStart) / s.rangeStep).rounded())
            // Quantities both carry, then each quantity only one side carries against each of the other side's (a
            // renamed quantity shows up as such a pair agreeing gate for gate).
            var pairs: [(key: String, iris: Moment, odim: Moment)] = s.moments.compactMap { quantity, im in
                os.moments[quantity].map { (quantity.name, im, $0) }
            }
            for i in Set(s.moments.keys).subtracting(os.moments.keys) {
                for o in Set(os.moments.keys).subtracting(s.moments.keys) {
                    if let im = s.moments[i], let om = os.moments[o] { pairs.append(("IRIS \(i.name) vs ODIM \(o.name)", im, om)) }
                }
            }
            for (key, im, om) in pairs {
                var stats = result.quantities[key] ?? QuantityStats()
                stats.step = max(stats.step, im.encoding.gain, om.encoding.gain)
                stats.irisEncoding = "\(im.sourceName) \(im.sourceEncoding.dataType)"
                stats.odimEncoding = String(format: "%@ %@ gain %g offset %g nodata %g undetect %g", om.sourceName,
                                            om.sourceEncoding.dataType, om.sourceEncoding.gain, om.sourceEncoding.offset,
                                            om.sourceEncoding.nodata, om.sourceEncoding.undetect)
                let step = max(im.encoding.gain, om.encoding.gain)
                let cyclic = im.quantity.name.hasPrefix("PHIDP")
                let iSamples = im.plane.samples, oSamples = om.plane.samples
                for r in 0..<n {
                    let q = (r + offset) % n
                    for b in 0..<s.binCount {
                        let ob = b + binShift
                        guard ob >= 0, ob < os.binCount else { continue }
                        let ci = iSamples[r * s.binCount + b], co = oSamples[q * os.binCount + ob]
                        let si = state(ci), so = state(co)
                        stats.states[si][so] += 1
                        guard si == 0, so == 0, let vi = im.encoding.value(ci), let vo = om.encoding.value(co) else { continue }
                        let d = cyclic ? angleDifference(vi, vo) : abs(vi - vo)
                        stats.pairs += 1
                        stats.sumDifference += d
                        stats.sumSignedDifference += cyclic ? remainder(vi - vo, 360) : vi - vo
                        stats.maxDifference = max(stats.maxDifference, d)
                        if d <= step * 1.0001 + 1e-9 { stats.withinStep += 1 }
                    }
                }
                result.quantities[key] = stats
            }
        }
        let unmatchedIRIS = iris.sweeps.indices.filter { !used.contains($0) }
        if !unmatchedIRIS.isEmpty {
            result.lines.append("IRIS sweeps without an ODIM sweep: " + unmatchedIRIS.map {
                String(format: "I%d %.2f°", $0, iris.sweeps[$0].elevation) }.joined(separator: ", "))
        }
        for (name, q) in result.quantities.sorted(by: { $0.key < $1.key }) {
            let st = q.states
            result.lines.append(String(format: "%@: %d value pairs, |Δ| max %.4g mean %.4g, bias %+.4g, within one step (%.4g) %.4f; IRIS %@ / ODIM %@",
                                       name, q.pairs, q.maxDifference, q.pairs > 0 ? q.sumDifference / Double(q.pairs) : 0,
                                       q.pairs > 0 ? q.sumSignedDifference / Double(q.pairs) : 0, q.step, q.fractionWithinStep,
                                       q.irisEncoding, q.odimEncoding)
                + "; states IRIS→ODIM v→v \(st[0][0]) v→u \(st[0][1]) v→n \(st[0][2]) u→v \(st[1][0]) u→u \(st[1][1]) u→n \(st[1][2]) n→v \(st[2][0]) n→u \(st[2][1]) n→n \(st[2][2])")
        }
        return result
    }
}

enum IRISSamples {
    static let directory: URL? = ProcessInfo.processInfo.environment["RADARVIEW_IRIS_SAMPLES"].flatMap { path in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    /// Files under the directory with the extension (any case), sorted by path.
    static func files(extension wanted: String = "raw") throws -> [URL] {
        guard let directory else { return [] }
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        var files: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension.lowercased() == wanted { files.append(url) }
        }
        return files.sorted { $0.path < $1.path }
    }
}

private extension Duration {
    var milliseconds: Double { Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15 }
}
