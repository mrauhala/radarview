import Foundation
import RadarCore
import Testing

@Suite("DMI volumes", .enabled(if: Fixtures.hasDMI, Fixtures.missing))
struct DMIReaderTests {
    static let bornholm = Fixtures.dmi("dkbor_202612081810.vol.h5")

    @Test func bornholmStructure() throws {
        let volume = try ODIMReader.read(url: Self.bornholm)
        #expect(volume.sweeps.count == 10)
        #expect(volume.sweeps.allSatisfy { $0.rayCount == 360 && $0.binCount == 474 && $0.rangeStep == 500 })
        // rstart = 0.5 (km) → 500 m.
        #expect(volume.sweeps.allSatisfy { $0.rangeStart == 500 })
        let elevations = volume.sweeps.map(\.elevation)
        let expected = [0.4851224125, 0.6525576833, 0.9614258917, 1.466971903, 2.368110792,
                        4.813490833, 8.391133042, 9.972817417, 12.98353194, 14.96070347]
        #expect(zip(elevations, expected).allSatisfy { abs($0 - $1) < 1e-8 })

        #expect(volume.site.id == "dkbor")
        #expect(volume.site.name == "Bornholm")
        #expect(approx(volume.site.latitude, 55.11275))
        #expect(approx(volume.site.longitude, 14.887517))
        #expect(volume.site.height == 171)
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 10))
        #expect(volume.conventions == "ODIM_H5/V2_0")
        #expect(approx(volume.beamWidthH, 0.95) && approx(volume.beamWidthV, 0.95))
        #expect(approx(volume.wavelength, 5.33))

        let canonical: Set<Quantity> = [.dbzh, .vradh, .th, .wradh, .zdr, .rhohv, .phidp, .ldr]
        for sweep in volume.sweeps {
            #expect(Set(sweep.moments.keys) == canonical)
            #expect(sweep.moments[.vradh]?.sourceName == "VRAD")
            #expect(sweep.moments[.wradh]?.sourceName == "WRAD")
            #expect(approx(sweep.nyquistVelocity, 8.3))
            #expect(sweep.highPRF == 625 && sweep.lowPRF == 625)   // root how/prf, prffac 1
            #expect(sweep.pulseWidth == 0.8)
        }

        let first = volume.sweeps[0]
        let dbzh = try #require(first.moments[.dbzh])
        // uint8 with undetect 0 / nodata 255: codes 1...254 are kept, so the canonical scaling is the source's.
        #expect(dbzh.encoding == MomentEncoding(gain: 0.5, offset: -32))
        #expect(dbzh.sourceEncoding == SourceEncoding(dataType: "uint8", gain: 0.5, offset: -32, nodata: 255, undetect: 0))

        // Azimuths from the non-standard how/azangels string.
        #expect(first.hasMeasuredAzimuths)
        #expect(approx(Double(first.azimuthStart[0]), 359.594, 1e-3))
        #expect(approx(Double(first.azimuthStop[0]), 0.505371, 1e-3))
        #expect(approx(Double(first.azimuthStart[1]), 0.565796, 1e-4))
        #expect(approx(Double(first.azimuthStop[1]), 1.51611, 1e-4))
        #expect(first.startTime == utc(2026, 12, 8, 18, 10, 1))
    }

    @Test(arguments: ["dkbor_202612081805.vol.h5", "dkbor_202612081810.vol.h5", "dkrom_202612081810.vol.h5",
                      "dksam_202612081810.vol.h5", "dksin_202612081810.vol.h5", "dkste_202612081810.vol.h5"])
    func everyGateMatchesLibhdf5(file: String) throws {
        let url = Fixtures.dmi(file)
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 10)
        // DMI alternates tasks: REFLECTI (474/475 bins, 625 Hz) and VELOCITY (238 bins, 1180 Hz, prffac 2).
        #expect(volume.sweeps.allSatisfy { $0.moments.count == 8 && $0.rayCount == 360 && [238, 474, 475].contains($0.binCount) })
        for sweep in volume.sweeps {
            for moment in sweep.moments.values {
                let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                #expect(check.mismatches.isEmpty, "\(check.mismatches)")
                #expect(check.checked == sweep.rayCount * sweep.binCount)
            }
        }
    }

    @Test func velocityTaskVolume() throws {
        let volume = try ODIMReader.read(url: Fixtures.dmi("dkbor_202612081805.vol.h5"), quantities: [.vradh])
        #expect(volume.attributes["task"] == "VELOCITY")
        #expect(volume.sweeps.allSatisfy { $0.binCount == 238 && $0.rangeStep == 500 })
        #expect(volume.sweeps.allSatisfy { $0.highPRF == 1180 && $0.lowPRF == nil })   // prffac 2: low PRF not derivable
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 5))
    }

    @Test(.enabled(if: H5dump.available, H5dump.missing)) func multiChunkEdgeCropAgainstH5dump() throws {
        // 360 × 474 uint8 in 90 × 119 chunks: the last chunk column holds 116 valid bins of 119.
        let volume = try ODIMReader.read(url: Self.bornholm, quantities: [.dbzh])
        let sweep = volume.sweeps[0]
        let moment = try #require(sweep.moments[.dbzh])
        for start in [(85, 110), (178, 350), (300, 440)] {
            let raw = try #require(try h5dumpSubset(url: Self.bornholm, dataset: "/dataset1/data1/data", start: start, count: (10, 34)))
            #expect(raw.count == 340)
            for (k, value) in raw.enumerated() {
                let expected: UInt16 = value == 255 ? MomentEncoding.nodataCode : UInt16(value)
                #expect(moment.plane[start.0 + k / 34, start.1 + k % 34] == expected)
            }
        }
    }
}
