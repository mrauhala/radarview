import Foundation
import RadarCore
import Testing

/// Fill rays in FMI's 2009 Kuopio volumes (`ODIMFillRays`): dropped by the reader; every other fixture untouched.
@Suite("Reader: fill rays")
struct ReaderFillRayTests {
    static let hasKuopio = Fixtures.has("fmi-supercell-2009")
    static func kuopio(_ time: String) -> URL {
        Fixtures.root.appendingPathComponent("fmi-supercell-2009").appendingPathComponent("20090628\(time)_fikuo_PVOL.h5")
    }

    /// 14:55: the 125 m sweeps (0.3° and 2.0°, NI 35.91) carry 168 and 178 fill rays among 360.
    @Test(.enabled(if: hasKuopio, Fixtures.missing))
    func kuopio1455() throws {
        let url = Self.kuopio("1455")
        let raw = try ODIMReader.read(url: url, fillRays: .keep)
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == raw.sweeps.count)
        let doppler = volume.sweeps.indices.filter { volume.sweeps[$0].rangeStep < 200 }
        #expect(doppler == [5, 6])
        #expect(doppler.map { volume.sweeps[$0].rayCount } == [192, 182])
        #expect(volume.sweeps.indices.filter { !doppler.contains($0) }.allSatisfy { volume.sweeps[$0].rayCount == 360 })

        for s in doppler {
            let sweep = volume.sweeps[s], source = raw.sweeps[s]
            #expect(sweep.attributes["fill_rays"]?.contains("dropped") == true)
            // In the file: every fill ray is VRADH at +NI along the whole ray, TH/DBZH/WRADH nodata.
            let rawV = try #require(source.moments[.vradh])
            let ni = try #require(source.nyquistVelocity)
            let saturated = (0..<source.rayCount).filter { r in
                (0..<source.binCount).allSatisfy { b in abs((rawV.encoding.value(rawV.plane[r, b]) ?? 0) - ni) < 0.01 }
            }
            #expect(saturated.count == 360 - sweep.rayCount)
            for r in saturated {
                for q in [Quantity.th, .dbzh, .wradh] {
                    let m = try #require(source.moments[q])
                    #expect((0..<source.binCount).allSatisfy { m.plane[r, $0] == MomentEncoding.nodataCode })
                }
            }
            // ... and repeats the azimuth of the ray before it.
            #expect(saturated.allSatisfy { r in source.azimuthStart[r] == source.azimuthStart[(r + 359) % 360] })
            // What remains: no ray at +NI throughout, the real rays unchanged and in azimuth order.
            let v = try #require(sweep.moments[.vradh])
            #expect(!(0..<sweep.rayCount).contains { r in
                (0..<sweep.binCount).allSatisfy { v.encoding.value(v.plane[r, $0]).map { abs($0 - ni) < 0.01 } ?? false }
            })
            let kept = (0..<source.rayCount).filter { !saturated.contains($0) }
            for q in sweep.moments.keys {
                let a = try #require(sweep.moments[q]), b = try #require(source.moments[q])
                for (k, r) in kept.enumerated() {
                    #expect((0..<sweep.binCount).allSatisfy { a.plane[k, $0] == b.plane[r, $0] })
                }
            }
            #expect(sweep.azimuthStart == kept.map { source.azimuthStart[$0] })
            let geometry = SweepGeometry(sweep)
            #expect(geometry.isAzimuthOrdered && geometry.isFullCircle)
            #expect(!SweepGeometry(source).isAzimuthOrdered)
        }
    }

    /// The eight volumes with fill rays in their 125 m sweeps, and one with fill rays in a 500 m sweep.
    @Test(.enabled(if: hasKuopio, Fixtures.missing))
    func everyAffectedKuopioVolume() throws {
        for time in ["1240", "1355", "1425", "1455", "1525", "1540", "1625", "1710"] {
            let volume = try ODIMReader.read(url: Self.kuopio(time))
            let doppler = volume.sweeps.filter { $0.rangeStep < 200 }
            #expect(doppler.count == 2, "\(time)")
            #expect(doppler.allSatisfy { (180...195).contains($0.rayCount) && $0.attributes["fill_rays"] != nil },
                    "\(time): \(doppler.map(\.rayCount))")
        }
        // 13:00: one fill ray in the 2.0° 500 m sweep (NI 7.58).
        let v1300 = try ODIMReader.read(url: Self.kuopio("1300"))
        #expect(v1300.sweeps.map(\.rayCount).filter { $0 != 360 } == [359])
        // 12:30: none.
        let v1230 = try ODIMReader.read(url: Self.kuopio("1230"))
        #expect(v1230.sweeps.allSatisfy { $0.rayCount == 360 && $0.attributes["fill_rays"] == nil })
    }

    /// The rule touches nothing else: no sweep of any other fixture is repaired, so their planes are the file's
    /// (the repair only ever rewrites a sweep it labels `fill_rays`).
    @Test func otherFixturesAreUntouched() throws {
        var files = 0
        for provider in ["fmi", "fmi-ahti-2021", "fmi-convective", "smhi", "dmi", "dwd", "ord"] where Fixtures.has(provider) {
            for url in try Fixtures.all(provider) {
                guard let volume = try? ODIMReader.read(url: url) else { continue }
                files += 1
                #expect(volume.sweeps.allSatisfy { $0.attributes["fill_rays"] == nil }, "\(url.lastPathComponent)")
            }
        }
        print("[fill rays] \(files) other fixture files untouched")
    }
}
