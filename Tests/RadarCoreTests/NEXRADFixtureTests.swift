import Foundation
import RadarCore
import Testing

extension Fixtures {
    static let hasNEXRAD = has("nexrad")
    static func nexrad(_ name: String) -> URL { root.appendingPathComponent("nexrad").appendingPathComponent(name) }
    /// Real-time chunks saved as `Fixtures/nexrad/chunks/<ICAO>/<volume>/<chunk>`.
    static func nexradChunks(_ site: String, _ volume: Int) -> [URL] {
        let directory = root.appendingPathComponent("nexrad/chunks/\(site)/\(volume)")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted().map { directory.appendingPathComponent($0) }
    }
}

/// Per-sweep code statistics, compared with numbers computed independently with Py-ART 2.3
/// (`NEXRADLevel2File`, raw codes of every radial of the scan; gates whose near edge lies behind the antenna
/// left out). The whole files were also compared gate for gate (every code, every state) during development.
struct CodeStatistics: Equatable, CustomStringConvertible {
    var valid = 0
    var sum = 0
    var rangeFolded = 0
    var undetect = 0

    init(valid: Int, sum: Int, rangeFolded: Int, undetect: Int) {
        self.valid = valid; self.sum = sum; self.rangeFolded = rangeFolded; self.undetect = undetect
    }

    init(_ moment: Moment) {
        for code in moment.plane.samples {
            switch code {
            case MomentEncoding.undetectCode: undetect += 1
            case MomentEncoding.nodataCode: break
            case _ where moment.encoding.isRangeFolded(code): rangeFolded += 1
            default: valid += 1; sum += Int(code)
            }
        }
    }

    var description: String { "valid \(valid) sum \(sum) folded \(rangeFolded) undetect \(undetect)" }
}

@Suite("NEXRAD fixtures", .enabled(if: Fixtures.hasNEXRAD, Fixtures.missing))
struct NEXRADFixtureTests {
    static func statistics(_ volume: RadarVolume, _ sweep: Int, _ quantity: Quantity) throws -> CodeStatistics {
        CodeStatistics(try #require(volume.sweeps[sweep].moments[quantity]))
    }

    static func samePlanes(_ a: Moment?, _ b: Moment?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.plane.rays == b.plane.rays && a.plane.bins == b.plane.bins && a.plane.samples.elementsEqual(b.plane.samples)
    }

    /// Moore, 2013-05-20: VCP 12 with split cuts, super resolution, dual-pol; gzip-wrapped AR2V0006.
    @Test func mooreVolume() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KTLX20130520_200356_V06.gz"))
        #expect(volume.site.id == "ktlx" && volume.site.name == "Oklahoma City, OK")
        #expect(abs(volume.site.latitude - 35.3331) < 1e-3 && abs(volume.site.longitude + 97.2775) < 1e-3)
        #expect(volume.site.height == 388)
        #expect(volume.nominalTime == utc(2013, 5, 20, 20, 3, 56))
        #expect(volume.attributes["vcp"] == "12" && volume.attributes["radarType"] == "WSR-88D")
        #expect(approx(volume.wavelength, 10.32, 0.01))
        #expect(volume.sweeps.count == 17)
        #expect(volume.sweeps.map(\.sourceIndex) == Array(1...17))

        // Split cuts: surveillance (dual-pol, 460 km) then Doppler (velocity, 300 km) at each low angle.
        let cs = volume.sweeps[0], cd = volume.sweeps[1]
        #expect(cs.elevation == cd.elevation && abs(cs.elevation - 0.483) < 0.001)
        #expect(Set(cs.moments.keys) == [.dbzh, .zdr, .phidp, .rhohv] && Set(cd.moments.keys) == [.dbzh, .vradh, .wradh])
        #expect(cs.rayCount == 720 && cs.attributes["azimuthResolution"] == "0.5")
        #expect(cs.rangeStart == 2000 && cs.rangeStep == 250 && cs.binCount == 1832 && cd.binCount == 1192)
        #expect(approx(cs.nyquistVelocity, 8.30, 1e-5) && approx(cd.nyquistVelocity, 26.12, 1e-5))
        #expect(cs.attributes["waveform"] == "CS" && cd.attributes["waveform"] == "CDW")
        #expect((cs.startTime ?? .distantFuture) < (cd.startTime ?? .distantPast))
        // Higher Nyquist velocities aloft.
        #expect(approx(volume.sweeps[16].nyquistVelocity, 33.04, 1e-5))
        #expect(volume.sweeps[6].rayCount == 360)

        #expect(try Self.statistics(volume, 0, .dbzh) == CodeStatistics(valid: 181_227, sum: 18_572_888, rangeFolded: 0, undetect: 1_137_813))
        #expect(try Self.statistics(volume, 1, .vradh) == CodeStatistics(valid: 145_923, sum: 18_498_026, rangeFolded: 11_944, undetect: 700_373))
        let phi = try Self.statistics(volume, 0, .phidp)
        #expect(phi.valid == 171_139 && phi.sum == 31_545_437 && phi.undetect == 687_101)
    }

    /// Mobile, 2026-12-09: VCP 212 with one SAILS repeat of 0.5°, AVSET ending the volume at 6.4° (16 of 21
    /// cuts), CFP.
    @Test func sailsVolume() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KMOB20261209_005741_V06"))
        #expect(volume.attributes["vcp"] == "212" && volume.attributes["vcpCuts"] == "21")
        #expect(volume.attributes["endOfVolume"] == nil)
        #expect(volume.sweeps.count == 16)
        let sails = volume.sweeps[8], base = volume.sweeps[0]
        #expect(sails.elevation == base.elevation && abs(sails.elevation - 0.176) < 0.001)
        #expect(sails.attributes["supplemental"] == "SAILS 1" && base.attributes["supplemental"] == nil)
        #expect((sails.startTime ?? .distantPast) > (volume.sweeps[7].startTime ?? .distantFuture))
        #expect(try Self.statistics(volume, 8, .dbzh) == CodeStatistics(valid: 151_795, sum: 10_322_502, rangeFolded: 0, undetect: 1_167_245))
        #expect(try Self.statistics(volume, 9, .vradh) == CodeStatistics(valid: 62_038, sum: 7_650_661, rangeFolded: 4_227, undetect: 791_975))
        // CFP: codes 0–7 are filter states → undetect; no range-folded state.
        let cfp = try #require(base.moments[.cfp])
        #expect(cfp.encoding.rangeFoldedCode == nil)
        #expect(CodeStatistics(cfp) == CodeStatistics(valid: 129_343, sum: 3_797_066, rangeFolded: 0, undetect: 1_189_697))
    }

    /// The real-time chunks of the Mobile volume decode to the same planes (skipped without the 79 chunks; before, the
    /// check returned early and passed).
    @Test(.enabled(if: Fixtures.nexradChunks("KMOB", 389).count == 79, "needs the 79 real-time chunks in Fixtures/nexrad/chunks/KMOB/389"))
    func sailsVolumeFromItsChunks() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KMOB20261209_005741_V06"))
        let chunks = Fixtures.nexradChunks("KMOB", 389)
        let fromChunks = try NEXRADReader.read(chunks: chunks)
        #expect(fromChunks.nominalTime == volume.nominalTime && fromChunks.sweeps.count == volume.sweeps.count)
        for (a, b) in zip(fromChunks.sweeps, volume.sweeps) {
            #expect(a.elevation == b.elevation && a.azimuthStart == b.azimuthStart && a.startTime == b.startTime)
            #expect(a.attributes == b.attributes)
            #expect(Set(a.moments.keys) == Set(b.moments.keys))
            for (q, m) in a.moments { #expect(Self.samePlanes(m, b.moments[q])) }
        }
        // Mid-volume: only complete sweeps, each identical to the final one.
        let partial = try NEXRADReader.read(chunks: Array(chunks.prefix(30)))
        #expect(!partial.sweeps.isEmpty && partial.sweeps.count < volume.sweeps.count)
        #expect(partial.sweeps.allSatisfy { $0.attributes["incomplete"] == nil })
        for (a, b) in zip(partial.sweeps, volume.sweeps) {
            #expect(a.rayCount == b.rayCount && a.startTime == b.startTime)
            #expect(Self.samePlanes(a.moments[.dbzh], b.moments[.dbzh]))
        }
    }

    /// Dallas/Fort Worth TDWR (C band, 0.55° beam): no Nyquist velocity in the file, 150 m Doppler gates.
    @Test func tdwrVolume() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("TDFW20261208_000334_V08"))
        #expect(volume.site.id == "tdfw" && volume.attributes["radarType"] == "TDWR")
        #expect(volume.beamWidthH == 0.55 && volume.wavelength == 5.33)
        #expect(volume.attributes["wavelengthSource"] == "nominal TDWR C band")
        #expect(volume.sweeps.count == 16)
        #expect(volume.sweeps.allSatisfy { $0.nyquistVelocity == nil })
        // Long-range surveillance cut: 300 m gates; the gate centred at 0 m is dropped.
        #expect(volume.sweeps[0].rangeStep == 300 && volume.sweeps[0].rangeStart == 150)
        #expect(volume.sweeps[1].rangeStep == 150 && volume.sweeps[1].rangeStart == 75)
        let ref = try Self.statistics(volume, 0, .dbzh)
        #expect(ref.valid == 51_295 && ref.sum == 2_358_524)
        let vel = try Self.statistics(volume, 1, .vradh)
        #expect(vel.valid == 96_104 && vel.sum == 12_490_249 && vel.rangeFolded == 4_613)
    }

    /// Regression: the TDWR Doppler cut ends at 88.7 km; the caliper trapped for a centre at 93 km and beyond
    /// (find_couplets' default 120 km grid). It now returns nil there.
    @Test func tdwrCaliperBeyondTheDopplerRange() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("TDFW20261208_000334_V08"))
        #expect(abs(volume.sweeps[1].maxRange - 88_725) < 100)
        let site = LatLon(volume.site)
        for km in [80.0, 90.0, 92.0, 93.0, 95.0, 100.0, 120.0] {
            let m = CoupletCaliper.find(volume: volume, sweepIndex: 1, centre: site.point(x: 0, y: km * 1000))
            if km >= 93 { #expect(m == nil) }
        }
    }

    /// 1999-05-03 (Bridge Creek–Moore): legacy Message 1, VCP 11, 1 km reflectivity and 250 m Doppler gates.
    @Test func legacyVolume() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KTLX19990503_233134.gz"))
        #expect(volume.attributes["messageFormat"] == "1" && volume.attributes["vcp"] == "11")
        #expect(volume.site.id == "ktlx" && volume.site.height == 389.5)   // from the site table: no VOL block
        #expect(volume.sweeps.count == 28)   // 16 cuts; batch cuts in two range grids
        let surveillance = volume.sweeps[0], doppler = volume.sweeps[1]
        #expect(surveillance.elevation == 0.5 && doppler.elevation == 0.5)
        #expect(surveillance.rangeStep == 1000 && surveillance.rangeStart == 500)
        #expect(doppler.rangeStep == 250 && doppler.rangeStart == 0 && Set(doppler.moments.keys) == [.vradh, .wradh])
        #expect(approx(doppler.nyquistVelocity, 26.10, 1e-5))
        #expect(try Self.statistics(volume, 0, .dbzh) == CodeStatistics(valid: 25_554, sum: 2_018_466, rangeFolded: 0, undetect: 142_899))
        let vel = try Self.statistics(volume, 1, .vradh)
        #expect(vel.valid == 99_085 && vel.sum == 12_786_746 && vel.rangeFolded == 548)
        // Batch cut 5: one cut, two sweeps.
        #expect(volume.sweeps[4].attributes["rangeGrid"] == "1 of 2" && volume.sweeps[5].attributes["rangeGrid"] == "2 of 2")
    }

    /// A legacy file cut short after 68 radials: one incomplete sweep, no end of volume.
    @Test func truncatedLegacyVolume() throws {
        let volume = try NEXRADReader.read(url: Fixtures.nexrad("KTLX19990503_230052.gz"))
        #expect(volume.sweeps.count == 1 && volume.sweeps[0].rayCount == 68)
        #expect(volume.sweeps[0].attributes["incomplete"] == "true")
        #expect(volume.attributes["endOfVolume"] == "missing")
    }

    @Test func odimReaderDispatch() throws {
        let volume = try ODIMReader.read(url: Fixtures.nexrad("KMOB20261209_005741_V06"), quantities: [.vradh])
        #expect(volume.site.id == "kmob" && volume.quantities == [.vradh])
    }
}
