import Foundation
import RadarCore
import Testing

@Suite("MeteoGate ORD files", .enabled(if: Fixtures.hasORD, Fixtures.missing))
struct ORDReaderTests {

    @Test func everyFileEveryGateMatchesLibhdf5() throws {
        let files = try Fixtures.all("ord")
        #expect(files.count == 12)
        for url in files {
            let volume = try ODIMReader.read(url: url)
            #expect(!volume.sweeps.isEmpty, "\(url.lastPathComponent)")
            for sweep in volume.sweeps {
                #expect(!sweep.moments.isEmpty, "\(url.lastPathComponent) dataset\(sweep.sourceIndex)")
                #expect(sweep.azimuthStart.count == sweep.rayCount && sweep.azimuthStop.count == sweep.rayCount)
                for moment in sweep.moments.values {
                    #expect(moment.plane.rays == sweep.rayCount && moment.plane.bins == sweep.binCount)
                    let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                    #expect(check.mismatches.isEmpty, "\(url.lastPathComponent): \(check.mismatches)")
                    #expect(check.checked == sweep.rayCount * sweep.binCount)
                }
            }
        }
    }

    @Test func netherlandsMixedTypesAndChunks() throws {
        let url = try Fixtures.ord("2026_12_08_NL_nldhl_PVOL")
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 16)
        #expect(volume.sweeps.map(\.elevation) == [90, 12, 8, 4.5, 2, 0.8, 0.3, 25, 20, 15, 10, 6, 2.8, 1.2, 0.3, 0.3])
        #expect(volume.sweeps[0].binCount == 399 && volume.sweeps[0].rangeStep == 75)
        #expect(volume.sweeps[12].rangeStep == 223.5)
        #expect(volume.site.id == "nldhl" && volume.site.name == "Den Helder")
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 20))
        #expect(approx(volume.beamWidthH, 0.942) && approx(volume.beamWidthV, 0.942))   // how/beamwidth only
        let quantities: Set<String> = ["DBZH", "TH", "VRADH", "WRADH", "ZDR", "PHIDP", "RHOHV", "SQIH", "CCORH"]
        #expect(volume.sweeps.allSatisfy { Set($0.moments.keys.map(\.name)) == quantities })
        let first = volume.sweeps[0]
        #expect(first.moments[.zdr]?.sourceEncoding.dataType == "uint8")
        #expect(first.moments[.dbzh]?.sourceEncoding.dataType == "uint16")
        #expect(approx(first.nyquistVelocity, 31.998))
        #expect(first.hasMeasuredAzimuths)
        #expect(approx(Double(first.azimuthStop[359]), 0.0494385, 1e-4))   // 360.049 normalised
        // DBZH is stored in 45 × 100 chunks with full-size edge chunks (399 bins): spot-check the last column.
        let dbzh = try #require(first.moments[.dbzh])
        if let raw = try h5dumpSubset(url: url, dataset: "/dataset1/data1/data", start: (40, 290), count: (10, 109)) {
            for (k, value) in raw.enumerated() {
                #expect(dbzh.plane[40 + k / 109, 290 + k % 109] == UInt16(value))
            }
        }
    }

    @Test func norwayWideFirstSweepAndSuperblockV1() throws {
        let url = try Fixtures.ord("2026_12_08_NO_nohur_PVOL_nohur@20261208T1820")
        // The file starts with a version-1 superblock using 4-byte offsets and lengths.
        let header = try FileHandle(forReadingFrom: url).read(upToCount: 16) ?? Data()
        #expect(header.count == 16 && header[8] == 1 && header[13] == 4 && header[14] == 4)

        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 12)
        #expect(volume.sweeps.map(\.elevation) == [0.5, 1, 1.6, 2.4, 3.2, 4.2, 5.4, 6.8, 8.5, 10.4, 12.8, 15.5])
        let first = volume.sweeps[0]
        #expect(first.rayCount == 720 && first.binCount == 960 && first.rangeStep == 250)
        #expect(volume.sweeps.dropFirst().allSatisfy { $0.rayCount == 360 })
        #expect(first.moments[.dbzh]?.plane.rays == 720)
        // No per-ray angles in the file: uniform rays, ray i spans [i, i+1) × 0.5°.
        #expect(!first.hasMeasuredAzimuths)
        #expect(first.azimuthStart[0] == 0 && first.azimuthStop[0] == 0.5 && first.azimuthStart[719] == 359.5)
        #expect(first.firstRayIndex == 511)
        #expect(first.nyquistVelocity == nil)
        #expect(volume.site.id == "nohur")
        #expect(volume.site.name == "Hurum")                   // no PLC in what/source: the known name of the node
        #expect(volume.attributes["WMO"] == "01498")
        #expect(approx(volume.wavelength, 5.319))               // only in dataset how
        #expect(approx(volume.beamWidthH, 0.95))
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 20, 7))
        #expect(volume.quantities == [.dbzh])                   // quality groups ignored
    }

    @Test func norwayVelocityVolume() throws {
        let volume = try ODIMReader.read(url: try Fixtures.ord("2026_12_08_NO_nohur_PVOL_nohur@20261208T1816"))
        #expect(volume.sweeps.count == 8)
        #expect(volume.sweeps.last?.elevation == 90)
        #expect(volume.sweeps.last?.rangeStep == 30)
        #expect(approx(volume.sweeps[0].nyquistVelocity, 63.8))
        #expect(approx(volume.sweeps[7].nyquistVelocity, 16))
        #expect(volume.quantities == [.vradh])
    }

    @Test func spainFloat64AndRangeStartInMetres() throws {
        let url = try Fixtures.ord("2026_12_08_ES_esahr_PVOL")
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 3)
        #expect(volume.sweeps.allSatisfy { $0.rayCount == 360 && $0.binCount == 250 && $0.rangeStep == 1000 })
        // where/rstart = 200 is metres, not kilometres.
        #expect(volume.sweeps.allSatisfy { $0.rangeStart == 200 })
        #expect(volume.site.name == "Alhaurin Grande")
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 20, 3))
        let sweep = volume.sweeps[0]
        #expect(approx(sweep.nyquistVelocity, 7.462))          // root how
        #expect(sweep.pulseWidth == 2)                         // 2e-06 s → 2 µs
        #expect(sweep.highPRF == 560)
        let dbzh = try #require(sweep.moments[.dbzh])
        #expect(dbzh.sourceEncoding == SourceEncoding(dataType: "float64", gain: 1, offset: 0, nodata: 95.5, undetect: -32))
        #expect(dbzh.encoding.gain <= 0.01)
        // Physical values survive within half a step; sentinels map to the canonical codes.
        let codes = Set(dbzh.plane.samples)
        #expect(codes.contains(MomentEncoding.undetectCode))
    }

    @Test func swedenInt16() throws {
        let url = try Fixtures.ord("2026_12_08_SE_seang_SCAN")
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 1)
        let sweep = volume.sweeps[0]
        #expect(Set(sweep.moments.keys) == [.dbzh, .th, .vradh])
        let dbzh = try #require(sweep.moments[.dbzh])
        #expect(dbzh.sourceEncoding.dataType == "int16")
        #expect(dbzh.sourceEncoding.nodata == -32768 && dbzh.sourceEncoding.undetect == -32767)
        // int16 shifted by +32767: code −32766 → 1.
        #expect(approx(dbzh.encoding.gain, 0.009999999776, 1e-12))
        #expect(dbzh.encoding.gain == dbzh.sourceEncoding.gain)
        #expect(dbzh.encoding.offset == dbzh.sourceEncoding.offset - 32767 * dbzh.sourceEncoding.gain)
        #expect(volume.site.id == "seang" && volume.site.name == "Ängelholm")
        #expect(volume.attributes["object"] == "SCAN")
        #expect(sweep.hasMeasuredAzimuths)                    // root how/startazA, stopazA
        #expect(approx(Double(sweep.azimuthStart[0]), 0.06042480469, 1e-4))
        #expect(approx(sweep.nyquistVelocity, 24.06897354))
        #expect(sweep.highPRF == 600 && sweep.lowPRF == 450)
        #expect(approx(sweep.pulseWidth, 0.5, 1e-9))           // 5e-07 s
        #expect(sweep.firstRayIndex == 127)
    }

    @Test func franceVelocityUndetect254() throws {
        let url = try Fixtures.ord("2026_12_08_FR_frabb_SCAN")
        let volume = try ODIMReader.read(url: url)
        let sweep = try #require(volume.sweeps.first)
        #expect(sweep.rangeStep == 960 && sweep.binCount == 267 && sweep.elevation == 0.4)
        let velocity = try #require(sweep.moments[.vradh])
        // uint8 with undetect 254 and nodata 255: valid codes 0...253 move up by one.
        #expect(velocity.encoding == MomentEncoding(gain: 0.5, offset: -60.5))
        #expect(velocity.encoding.value(1) == -60)
        #expect(velocity.encoding.value(254) == 66.5)
        let dbzh = try #require(sweep.moments[.dbzh])
        #expect(dbzh.encoding == MomentEncoding(gain: 0.5, offset: -40))
        #expect(volume.site.id == "frabb" && volume.site.name == "Abbeville")
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 19, 41))
        #expect(approx(sweep.nyquistVelocity, 58.76188278))
        #expect(approx(volume.beamWidthH, 1.1))
    }

    @Test func polandAndGermany() throws {
        let poland = try ODIMReader.read(url: try Fixtures.ord("2026_12_08_PL_plbrz_PVOL"))
        #expect(poland.sweeps.map(\.elevation) == [0.5, 1.5, 2.5, 3.5, 5.4, 9.1, 15, 23.8])
        #expect(poland.sweeps.map(\.binCount) == [500, 500, 500, 500, 340, 250, 250, 250])
        #expect(poland.site.name == "Brzuchania")
        #expect(poland.quantities == [.dbzh])

        let velocity = try ODIMReader.read(url: try Fixtures.ord("2026_12_08_DE_deess_SCAN_deess@20261208T1755@8.0@VRADH"))
        let sweep = try #require(velocity.sweeps.first)
        #expect(velocity.site.id == "deess" && velocity.site.name == "Essen")    // no PLC: DWD name table
        #expect(sweep.highPRF == 1200 && sweep.lowPRF == 800)
        #expect(approx(sweep.nyquistVelocity, 32.08234226))
        #expect(sweep.attributes["task"] == "SCAN 7 of 10")
        #expect(velocity.quantities == [.vradh])
    }

    @Test(.enabled(if: Fixtures.hasFMI, Fixtures.missing)) func finnishSweepMatchesTheFullVolume() throws {
        let scan = try ODIMReader.read(url: try Fixtures.ord("2026_12_08_FI_fivih_SCAN"))
        let volume = try ODIMReader.read(url: Fixtures.fmi("202612081810_fivih_PVOL.h5"), quantities: [.dbzh, .th, .vradh])
        let a = try #require(scan.sweeps.first)
        let b = volume.sweeps[0]
        #expect(a.elevation == b.elevation && a.azimuthStart == b.azimuthStart)
        for quantity in [Quantity.dbzh, .th, .vradh] {
            let x = try #require(a.moments[quantity]), y = try #require(b.moments[quantity])
            #expect(Array(x.plane.samples) == Array(y.plane.samples), "\(quantity)")
        }
    }

    @Test func inMemoryImageMatchesFile() throws {
        let url = try Fixtures.ord("2026_12_08_SE_seang_SCAN")
        let fromFile = try ODIMReader.read(url: url)
        let fromData = try ODIMReader.read(data: try Data(contentsOf: url))
        #expect(fromData.site == fromFile.site)
        #expect(fromData.sweeps.count == fromFile.sweeps.count)
        for quantity in fromFile.quantities {
            let a = try #require(fromFile.sweeps[0].moments[quantity]), b = try #require(fromData.sweeps[0].moments[quantity])
            #expect(Array(a.plane.samples) == Array(b.plane.samples))
            #expect(a.encoding == b.encoding)
        }
    }
}
