import Foundation
import RadarCore
import Testing

extension Fixtures {
    static let hasSMHI = has("smhi")
    static func smhi(_ name: String) -> URL { root.appendingPathComponent("smhi").appendingPathComponent(name) }
}

/// SMHI `qcvol` volumes from the open radar API: ODIM_H5 2.2 PVOL written by BALTRAD, 10 sweeps × 15 int16
/// quantities (nodata −32768, undetect −32767) plus three uint8 quality fields, per-ray azimuths and NI in
/// each `datasetN/how`.
@Suite("SMHI volumes", .enabled(if: Fixtures.hasSMHI, Fixtures.missing))
struct SMHIReaderTests {
    static let angelholm = Fixtures.smhi("radar_angelholm_qcvol_202612081945.h5")
    static let files = ["radar_angelholm_qcvol_202612081945.h5", "radar_hemse_qcvol_202612081945.h5",
                        "radar_kiruna_qcvol_202612081945.h5"]
    static let quantityNames = ["DBZH", "LDR", "UPSPH", "CPA", "WRADH", "CID", "VRADDH", "USNRHC", "ULDR",
                                "UVRADH", "CI", "SQIH", "CCORH", "VRADH", "TH"]

    @Test func angelholmStructure() throws {
        let volume = try ODIMReader.read(url: Self.angelholm)

        #expect(volume.sweeps.count == 10)
        #expect(volume.sweeps.map(\.sourceIndex) == Array(1...10))
        #expect(volume.sweeps.map(\.elevation) == [0.5, 1, 1.5, 2, 2.5, 4, 8, 14, 24, 40])
        #expect(volume.sweeps.allSatisfy { $0.rayCount == 360 && $0.rangeStart == 0 })
        #expect(volume.sweeps.map(\.binCount) == [480, 480, 480, 480, 592, 592, 592, 592, 480, 480])
        #expect(volume.sweeps.map(\.rangeStep) == [500, 500, 500, 500, 250, 250, 250, 250, 250, 250])

        #expect(volume.nominalTime == utc(2026, 12, 8, 19, 45))
        #expect(volume.site.id == "seang")
        #expect(volume.site.name == "Ängelholm")              // raw UTF-8 in what/source PLC
        #expect(approx(volume.site.latitude, 56.3675, 1e-4))
        #expect(approx(volume.site.longitude, 12.8517, 1e-4))
        #expect(volume.site.height == 209)
        #expect(volume.conventions == "ODIM_H5/V2_2")
        #expect(volume.attributes["object"] == "PVOL")
        #expect(volume.attributes["software"] == "BALTRAD")
        #expect(volume.attributes["WMO"] == "02606" && volume.attributes["RAD"] == "SE50")
        #expect(approx(volume.wavelength, 5.34866))            // only in datasetN/how
        #expect(approx(volume.beamWidthH, 1) && approx(volume.beamWidthV, 1))

        for sweep in volume.sweeps {
            // Quality groups (quality1…3) are not moments.
            #expect(Set(sweep.moments.keys.map(\.name)) == Set(Self.quantityNames))
            #expect(sweep.moments.values.allSatisfy { $0.sourceEncoding.dataType == "int16" })
            #expect(sweep.moments.values.allSatisfy { $0.sourceEncoding.nodata == -32768 && $0.sourceEncoding.undetect == -32767 })
            #expect(sweep.pulseWidth == 0.5)
            #expect(sweep.attributes["task"] == "ang_vol_ldr05")
            #expect(sweep.attributes["product"] == "SCAN")
            #expect(sweep.hasMeasuredAzimuths)
        }
        // Long-range sweeps at 600/450 Hz (NI 24.07 m/s), the rest at 1000/750 Hz (NI 40.11 m/s).
        // BALTRAD rounds attribute values through float32 (gain 0.01 is stored as 0.009999999776).
        #expect(volume.sweeps.prefix(4).allSatisfy {
            approx($0.nyquistVelocity, 24.06897, 1e-4) && approx($0.highPRF, 600, 1e-3) && approx($0.lowPRF, 450, 1e-3)
        })
        #expect(volume.sweeps.dropFirst(4).allSatisfy {
            approx($0.nyquistVelocity, 40.11496, 1e-4) && approx($0.highPRF, 1000, 1e-3) && approx($0.lowPRF, 750, 1e-3)
        })

        let first = volume.sweeps[0]
        #expect(first.firstRayIndex == 217)
        #expect(first.startTime == utc(2026, 12, 8, 19, 45, 4))
        #expect(first.endTime == utc(2026, 12, 8, 19, 45, 34))
        // Row 0 starts just east of north; rays are about 1° wide and run clockwise.
        #expect(approx(Double(first.azimuthStart[0]), 0.0549316, 1e-4))
        #expect(approx(Double(first.azimuthStop[0]), 1.03821, 1e-4))
        #expect(approx(Double(first.azimuthStart[1]), 1.06018, 1e-4))
        #expect(approx(Double(first.azimuthStart[359]), 359.0, 0.1))
        for sweep in volume.sweeps {
            let widths = zip(sweep.azimuthStart, sweep.azimuthStop).map { start, stop in
                (Double(stop) - Double(start) + 360).truncatingRemainder(dividingBy: 360)
            }
            #expect(widths.allSatisfy { $0 > 0.8 && $0 < 1.2 }, "sweep \(sweep.sourceIndex)")
            #expect(zip(sweep.azimuthStart, sweep.azimuthStart.dropFirst()).allSatisfy { $0 < $1 })
        }

        // int16 shifted by +32767 into the canonical codes: raw −32766…32767 → 1…65534, scaling unchanged.
        let dbzh = try #require(first.moments[.dbzh])
        #expect(dbzh.sourceEncoding.dataType == "int16" && dbzh.sourceEncoding.offset == 0)
        #expect(approx(dbzh.sourceEncoding.gain, 0.009999999776, 1e-12))
        #expect(dbzh.encoding.gain == dbzh.sourceEncoding.gain)
        #expect(dbzh.encoding.offset == -32767 * dbzh.sourceEncoding.gain)
        #expect(approx(dbzh.encoding.value(32767 - 3200), -32, 1e-5))   // raw −3200 → −32 dBZ
        // VRADH gain is NI/100, so raw ±100 spans ±NI.
        let velocity = try #require(first.moments[.vradh])
        #expect(approx(velocity.sourceEncoding.gain, 0.24069, 1e-6) && velocity.sourceEncoding.offset == 0)
        #expect(velocity.encoding.offset == -32767 * velocity.sourceEncoding.gain)
        #expect(approx(first.moments[Quantity("VRADDH")]?.sourceEncoding.gain, 0.01, 1e-8))
    }

    @Test(arguments: files)
    func everyGateMatchesLibhdf5(file: String) throws {
        let url = Fixtures.smhi(file)
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 10)
        var checked = 0
        for sweep in volume.sweeps {
            #expect(sweep.moments.count == 15)
            for moment in sweep.moments.values {
                let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                checked += check.checked
                #expect(check.mismatches.isEmpty, "\(check.mismatches)")
                #expect(check.checked == sweep.rayCount * sweep.binCount)
            }
        }
        // 10 sweeps × 15 quantities × 360 rays × (4·480 + 4·592 + 2·480) bins.
        #expect(checked == 15 * 360 * (6 * 480 + 4 * 592))
    }

    @Test func sitesFromTheirOwnFiles() throws {
        let hemse = try ODIMReader.read(url: Fixtures.smhi("radar_hemse_qcvol_202612081945.h5"), quantities: [.dbzh])
        #expect(hemse.site.id == "sehem" && hemse.site.name == "Hemse(Ase)")
        #expect(approx(hemse.site.latitude, 57.3035, 1e-4) && approx(hemse.site.longitude, 18.4001, 1e-4))
        #expect(hemse.site.height == 85)
        #expect(hemse.sweeps[0].firstRayIndex == 60)

        let kiruna = try ODIMReader.read(url: Fixtures.smhi("radar_kiruna_qcvol_202612081945.h5"), quantities: [.vradh])
        #expect(kiruna.site.id == "sekrn" && kiruna.site.name == "Kiruna")
        #expect(approx(kiruna.site.latitude, 67.7088, 1e-4) && approx(kiruna.site.longitude, 20.6178, 1e-4))
        #expect(kiruna.site.height == 647)
        #expect(approx(kiruna.sweeps[0].nyquistVelocity, 24.02611, 1e-4))
        #expect(kiruna.quantities == [.vradh])
    }

    @Test func velocityAndDealiasedVelocityAgree() throws {
        // VRADH (gain NI/100) and SMHI's VRADDH (gain 0.01) decode to the same radial velocity, sign included,
        // up to about one VRADH step or a whole number of Nyquist intervals.
        for file in Self.files {
            let volume = try ODIMReader.read(url: Fixtures.smhi(file), quantities: [.vradh, Quantity("VRADDH")])
            var compared = 0, close = 0, folded = 0, worst = 0.0
            for sweep in volume.sweeps {
                let a = try #require(sweep.moments[.vradh]), b = try #require(sweep.moments[Quantity("VRADDH")])
                let nyquist = try #require(sweep.nyquistVelocity)
                for i in 0..<a.plane.count {
                    guard let v = a.encoding.value(a.plane.samples[i]), let d = b.encoding.value(b.plane.samples[i]) else { continue }
                    let folds = ((d - v) / (2 * nyquist)).rounded()
                    let residual = abs(d - v - folds * 2 * nyquist)
                    compared += 1
                    if residual <= a.encoding.gain + 1e-6 { close += 1 }
                    if folds != 0 { folded += 1 }
                    worst = max(worst, residual)
                }
            }
            // Measured: 7164/7164, 31139/31139 and 26845/26852 gates within one step; 2, 0 and 0 gates folded.
            #expect(compared > 1000, "\(file)")
            #expect(Double(close) >= 0.999 * Double(compared), "\(file): \(close) of \(compared), worst \(worst)")
            #expect(folded * 100 < compared, "\(file)")
        }
    }

    @Test func metadataOnly() throws {
        let (volume, quantities) = try ODIMReader.readMetadata(url: Self.angelholm)
        #expect(volume.sweeps.count == 10)
        #expect(volume.sweeps.allSatisfy { $0.moments.isEmpty })
        #expect(quantities.allSatisfy { $0.map(\.name) == Self.quantityNames })   // file order, data1…data15
        #expect(volume.site.name == "Ängelholm")
    }

    @Test(.enabled(if: H5dump.available, H5dump.missing)) func spotCheckWithH5dump() throws {
        let volume = try ODIMReader.read(url: Self.angelholm, quantities: [.th, .vradh])
        for (sweepIndex, quantity, start) in [(0, Quantity.th, (100, 0)), (4, .vradh, (200, 300)), (9, .th, (10, 20))] {
            let sweep = volume.sweeps[sweepIndex]
            let moment = try #require(sweep.moments[quantity])
            let path = try referencePath(url: Self.angelholm, sweep: sweep, moment: moment) + "/data"
            let raw = try #require(try h5dumpSubset(url: Self.angelholm, dataset: path, start: start, count: (3, 40)))
            #expect(raw.count == 120)
            for (k, value) in raw.enumerated() {
                let code = moment.plane[start.0 + k / 40, start.1 + k % 40]
                let expected: UInt16 = switch value {
                case -32768: MomentEncoding.nodataCode
                case -32767: MomentEncoding.undetectCode
                default: UInt16(value + 32767)
                }
                #expect(code == expected, "\(path) \(k)")
            }
        }
    }
}
