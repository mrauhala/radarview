import Foundation
import RadarCore
import Testing

@Suite("FMI volumes", .enabled(if: Fixtures.hasFMI, Fixtures.missing))
struct FMIReaderTests {
    static let vihti = Fixtures.fmi("202612081810_fivih_PVOL.h5")

    @Test func vihtiStructure() throws {
        let volume = try ODIMReader.read(url: Self.vihti)

        #expect(volume.sweeps.count == 13)
        #expect(volume.sweeps.map(\.sourceIndex) == Array(1...13))
        #expect(volume.sweeps.map(\.elevation) == [0.3, 0.7, 1.5, 3, 5, 8, 0.7, 2, 4, 6.5, 11, 16, 25])
        #expect(volume.sweeps.allSatisfy { $0.rayCount == 360 })
        #expect(volume.sweeps.map(\.rangeStep) == [500, 500, 500, 500, 500, 500, 250, 250, 250, 250, 250, 250, 250])
        #expect(volume.sweeps.map(\.binCount) == [500, 500, 500, 500, 367, 230, 748, 596, 596, 565, 335, 232, 151])
        #expect(volume.sweeps.allSatisfy { $0.rangeStart == 0 })

        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 10))
        #expect(volume.site.id == "fivih")
        #expect(volume.site.name == "Vihti")
        #expect(approx(volume.site.latitude, 60.55619001, 1e-7))
        #expect(approx(volume.site.longitude, 24.49559201, 1e-7))
        #expect(volume.site.height == 181)
        #expect(volume.conventions == "ODIM_H5/V2_3")
        #expect(approx(volume.wavelength, 5.35))
        #expect(approx(volume.beamWidthH, 0.94, 1e-6))
        #expect(approx(volume.beamWidthV, 0.91, 1e-6))
        #expect(volume.attributes["WIGOS"] == "0-21010-0-814")
        #expect(volume.attributes["system"] == "VAISWRM200")

        // 17 quantities in the first four sweeps (with FMI's TH_DBZH), 16 in the rest.
        let all: Set<String> = ["TH", "DBZH", "VRADH", "WRADH", "ZDR", "KDP", "RHOHV", "SQIH", "PHIDP", "HCLASS",
                                "TV", "DBZV", "SNR", "PMI", "LOG", "CSP"]
        for (index, sweep) in volume.sweeps.enumerated() {
            let names = Set(sweep.moments.keys.map(\.name))
            #expect(names == (index < 4 ? all.union(["TH_DBZH"]) : all), "sweep \(index)")
        }

        let first = volume.sweeps[0]
        #expect(approx(first.nyquistVelocity, 7.62375))
        #expect(approx(volume.sweeps[6].nyquistVelocity, 32.1))
        #expect(approx(volume.sweeps[9].nyquistVelocity, 40.125))
        #expect(first.highPRF == 570 && first.lowPRF == 570)
        #expect(first.pulseWidth == 2)
        #expect(first.firstRayIndex == 285)
        #expect(first.startTime == utc(2026, 12, 8, 18, 10, 1))
        #expect(first.endTime == utc(2026, 12, 8, 18, 10, 23))
        #expect(first.attributes["task"] == "PPI3_A")
        #expect(first.attributes["scan_optimized"] == "DBZH")
        #expect(first.attributes["product"] == "SCAN")

        // Per-ray azimuths from how/startazA, stopazA; ray 0 wraps through north.
        #expect(first.hasMeasuredAzimuths)
        #expect(first.azimuthStart.count == 360 && first.azimuthStop.count == 360)
        #expect(approx(Double(first.azimuthStart[0]), 359.5056152, 1e-4))
        #expect(approx(Double(first.azimuthStop[0]), 0.5218505859, 1e-4))
        #expect(approx(Double(first.azimuthStart[1]), 0.5493164062, 1e-4))
        #expect(approx(Double(first.azimuthStop[359]), 359.5056152, 1e-4))

        let dbzh = try #require(first.moments[.dbzh])
        #expect(dbzh.sourceName == "DBZH")
        #expect(dbzh.encoding == MomentEncoding(gain: 0.01, offset: -327.68))
        #expect(dbzh.sourceEncoding == SourceEncoding(dataType: "uint16", gain: 0.01, offset: -327.68, nodata: 65535, undetect: 0))
        #expect(dbzh.plane.rays == 360 && dbzh.plane.bins == 500)
    }

    @Test func vihtiUInt16PlanesAreBitIdenticalToFile() throws {
        let volume = try ODIMReader.read(url: Self.vihti, quantities: [.dbzh, .vradh])
        for sweep in volume.sweeps {
            for moment in sweep.moments.values {
                let path = try referencePath(url: Self.vihti, sweep: sweep, moment: moment)
                let reference = try HDF5ReferenceReader.readDataset(url: Self.vihti, path: path + "/data")
                let codes = reference.values.map { UInt16($0) }
                #expect(Array(moment.plane.samples) == codes, "\(path)")
            }
        }
    }

    @Test(arguments: ["202612081800_fivih_PVOL.h5", "202612081805_fivih_PVOL.h5",
                      "202612081810_fikau_PVOL.h5", "202612081810_fivih_PVOL.h5"])
    func everyGateMatchesLibhdf5(file: String) throws {
        let url = Fixtures.fmi(file)
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 13)
        var checked = 0
        for sweep in volume.sweeps {
            for moment in sweep.moments.values {
                let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                checked += check.checked
                #expect(check.mismatches.isEmpty, "\(check.mismatches)")
            }
        }
        #expect(checked > 30_000_000)
    }

    @Test func kaunispaaUTF8Name() throws {
        let volume = try ODIMReader.read(url: Fixtures.fmi("202612081810_fikau_PVOL.h5"), quantities: [.dbzh])
        #expect(volume.site.id == "fikau")
        #expect(volume.site.name == "Kaunispää")
        #expect(approx(volume.site.latitude, 68.43442999, 1e-7))
        #expect(volume.sweeps.count == 13)
        #expect(volume.sweeps.allSatisfy { $0.moments.keys.map(\.name) == ["DBZH"] })
    }

    @Test func quantityFilter() throws {
        let volume = try ODIMReader.read(url: Self.vihti, quantities: [.dbzh])
        #expect(volume.quantities == [.dbzh])
        #expect(volume.sweeps.allSatisfy { $0.moments.count == 1 })

        let none = try ODIMReader.read(url: Self.vihti, quantities: [Quantity("NOPE")])
        #expect(none.sweeps.count == 13)
        #expect(none.quantities.isEmpty)
    }

    @Test func metadataOnly() throws {
        let (volume, quantities) = try ODIMReader.readMetadata(url: Self.vihti)
        let full = try ODIMReader.read(url: Self.vihti, quantities: [.dbzh])
        #expect(volume.sweeps.count == 13)
        #expect(volume.sweeps.allSatisfy { $0.moments.isEmpty })
        #expect(quantities.count == 13)
        #expect(quantities[0].count == 17)
        #expect(quantities[0].prefix(4) == [.th, .dbzh, .vradh, .wradh])
        #expect(quantities[0].last == Quantity("TH_DBZH"))
        #expect(quantities[12].count == 16)
        #expect(volume.sweeps.map(\.elevation) == full.sweeps.map(\.elevation))
        #expect(volume.sweeps.map(\.binCount) == full.sweeps.map(\.binCount))
        #expect(volume.sweeps.map(\.azimuthStart) == full.sweeps.map(\.azimuthStart))
        #expect(volume.site == full.site)
        #expect(volume.nominalTime == full.nominalTime)
    }

    @Test(.enabled(if: H5dump.available, H5dump.missing)) func spotCheckWithH5dump() throws {
        let volume = try ODIMReader.read(url: Self.vihti, quantities: [.dbzh, .zdr])
        for (sweepIndex, quantity, start) in [(0, Quantity.dbzh, (100, 0)), (6, .dbzh, (200, 300)), (2, .zdr, (10, 20))] {
            let sweep = volume.sweeps[sweepIndex]
            let moment = try #require(sweep.moments[quantity])
            let path = try referencePath(url: Self.vihti, sweep: sweep, moment: moment) + "/data"
            let raw = try #require(try h5dumpSubset(url: Self.vihti, dataset: path, start: start, count: (3, 40)))
            #expect(raw.count == 120)
            for (k, value) in raw.enumerated() {
                let code = moment.plane[start.0 + k / 40, start.1 + k % 40]
                #expect(Double(code) == value, "\(path) \(k)")   // uint16 0/65535: codes are unchanged
            }
        }
    }
}
