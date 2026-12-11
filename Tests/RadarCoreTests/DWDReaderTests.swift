import Foundation
import RadarCore
import Testing

/// DWD open-data sweeps (`Fixtures/dwd`): one file per sweep per quantity, Isen 2026-12-08 20:35 plus a few
/// files from Rostock and Feldberg. File names are the server names with `.h5` appended.
@Suite("DWD sweep files", .enabled(if: Fixtures.hasDWD, Fixtures.missing))
struct DWDReaderTests {

    static func files(_ filter: (String) -> Bool) throws -> [URL] {
        try Fixtures.all("dwd").filter { filter($0.lastPathComponent) }
    }

    /// The polarimetric volume of isn (no `stqual-`), every quantity.
    static func isnVolumeFiles() throws -> [URL] {
        try files { $0.hasPrefix("ras07-vol5minng01_") && $0.contains("-isn-") }
    }

    @Test func everyFileEveryGateMatchesLibhdf5() throws {
        let files = try Fixtures.all("dwd")
        #expect(files.count == 77)
        for url in files {
            let volume = try ODIMReader.read(url: url)
            #expect(volume.sweeps.count == 1, "\(url.lastPathComponent)")
            let sweep = try #require(volume.sweeps.first)
            #expect(sweep.moments.count == 1, "\(url.lastPathComponent)")
            for moment in sweep.moments.values {
                let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                #expect(check.mismatches.isEmpty, "\(url.lastPathComponent): \(check.mismatches)")
                #expect(check.checked == sweep.rayCount * sweep.binCount)
            }
            #expect(sweep.rayElevationStart?.count == sweep.rayCount)
            #expect(sweep.rayElevationStop?.count == sweep.rayCount)
        }
    }

    @Test func nonStandardQuantityNamesAndSiteName() throws {
        func only(_ name: String) throws -> Moment {
            let volume = try ODIMReader.read(url: Fixtures.dwd(name))
            #expect(volume.site.id == "deisn")
            #expect(volume.site.name == "Isen")                   // no PLC: DWD name table
            #expect(volume.attributes["WMO"] == "10873")
            return try #require(volume.sweeps.first?.moments.values.first)
        }
        let suffix = "_05-2026120820380000-isn-10873-hd5.h5"
        let zdr = try only("ras07-vol5minng01_sweeph5onem_attcorrzdrcorr" + suffix)
        #expect(zdr.quantity == .zdr && zdr.sourceName == "AttCorrZDRCorr")
        let kdp = try only("ras07-vol5minng01_sweeph5onem_kdpcorr" + suffix)
        #expect(kdp.quantity == .kdp && kdp.sourceName == "KDPCorr")
        let uzdr = try only("ras07-vol5minng01_sweeph5onem_uzdr" + suffix)
        #expect(uzdr.quantity == .uzdr && uzdr.quantity.family == .zdr && uzdr.quantity.isUncorrectedVariant)
        let urhohv = try only("ras07-vol5minng01_sweeph5onem_urhohv" + suffix)
        #expect(urhohv.quantity == .urhohv && urhohv.quantity.family == .rhohv)
        let uphidp = try only("ras07-vol5minng01_sweeph5onem_uphidp" + suffix)
        #expect(uphidp.quantity == .uphidp && uphidp.quantity.family == .phidp)
        let tv = try only("ras07-vol5minng01_sweeph5onem_tv" + suffix)
        #expect(tv.quantity == .tv && tv.quantity.family == .dbzv)
        // The uint16 sentinels are 0/65535 already: codes pass through unchanged.
        #expect(urhohv.sourceEncoding.dataType == "uint16" && urhohv.encoding.gain == urhohv.sourceEncoding.gain)
    }

    @Test func familyHelper() {
        #expect(Quantity.th.family == .dbzh && Quantity.th.isUncorrectedVariant)
        #expect(Quantity.dbzh.family == .dbzh && !Quantity.dbzh.isUncorrectedVariant)
        #expect(Quantity("UKDP").family == .kdp)
        #expect(Quantity("UWRADH").family == .wradh)
        #expect(Quantity("UNKNOWN").family == Quantity("UNKNOWN"))
        #expect(Quantity(odimName: "attcorrzdrcorr") == .zdr)
    }

    @Test func filteredMaskQualityGroupIsIgnored() throws {
        // filter_polarimetric DBZH carries data1/quality1 ("FILTERED", uint8); only the moment is loaded.
        let url = Fixtures.dwd("ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5.h5")
        let quality = try HDF5ReferenceReader.stringAttributes(url: url, path: "/dataset1/data1/quality1/what")
        #expect(quality["quantity"] == "FILTERED")
        let volume = try ODIMReader.read(url: url)
        #expect(volume.quantities == [.dbzh])
        let metadata = try ODIMReader.readMetadata(url: url)
        #expect(metadata.quantitiesBySweep == [[.dbzh]])
    }

    @Test func mergedVolumeInScanOrder() throws {
        let urls = try Self.isnVolumeFiles()
        #expect(urls.count == 42)       // dbzh, vradh, th × 10; zdr, kdp, tv, uzdr, urhohv, uphidp × 2
        let start = ContinuousClock.now
        let merged = try ODIMReader.readMerged(urls: urls.shuffled())
        let elapsed = ContinuousClock.now - start
        print("DWD merged read: \(urls.count) files in \(elapsed)")
        #expect(merged.issues.isEmpty, "\(merged.issues)")
        #expect(merged.sourceCount == 42)
        let volume = merged.volume
        #expect(volume.sweeps.count == 10)
        let expected = [5.5, 4.5, 3.5, 2.5, 1.5, 0.5, 8, 12, 17, 25]
        #expect(zip(volume.sweeps.map(\.elevation), expected).allSatisfy { abs($0 - $1) < 0.01 })
        #expect(volume.sweeps.map(\.sourceIndex) == Array(1...10))
        #expect(volume.sweeps.map { $0.attributes["scan_index"] } == (1...10).map { String($0) })
        #expect(volume.sweeps.map(\.binCount) == [720, 720, 720, 720, 720, 720, 496, 240, 240, 240])
        // Slot 20:35; the DWD root time says 20:35:20.
        #expect(volume.nominalTime == utc(2026, 12, 8, 20, 35))
        #expect(volume.sweeps.first?.startTime == utc(2026, 12, 8, 20, 35, 34))
        #expect(volume.site.id == "deisn" && volume.site.name == "Isen")
        let basic: Set<Quantity> = [.dbzh, .vradh, .th]
        let dualPol: Set<Quantity> = basic.union([.zdr, .kdp, .tv, .uzdr, .urhohv, .uphidp])
        for (index, sweep) in volume.sweeps.enumerated() {
            #expect(Set(sweep.moments.keys) == ((index == 0 || index == 5) ? dualPol : basic), "sweep \(index)")
            #expect(!sweep.isTerrainFollowing)
            #expect(sweep.attributes["sourceFile"]?.contains("-isn-") == true)
        }
        // Moments came through unchanged: compare one against its own file read alone.
        let alone = try ODIMReader.read(url: Fixtures.dwd("ras07-vol5minng01_sweeph5onem_vradh_07-2026120820383500-isn-10873-hd5.h5"))
        let a = try #require(alone.sweeps.first?.moments[.vradh]), b = try #require(volume.sweeps[7].moments[.vradh])
        #expect(Array(a.plane.samples) == Array(b.plane.samples))
        #expect(approx(volume.sweeps[5].meanElevation, 0.47, 0.05))
    }

    @Test func duplicatesKeepTheFirstAndOtherSitesAreLeftOut() throws {
        let polarimetric = Fixtures.dwd("ras07-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5.h5")
        let simple = Fixtures.dwd("ras07-stqual-vol5minng01_sweeph5onem_dbzh_05-2026120820380000-isn-10873-hd5.h5")
        let velocity = Fixtures.dwd("ras07-vol5minng01_sweeph5onem_vradh_05-2026120820380000-isn-10873-hd5.h5")
        let rostock = Fixtures.dwd("ras07-stqual-vol5minng01_sweeph5onem_dbzh_05-2026120820375300-ros-10169-hd5.h5")
        let merged = try ODIMReader.readMerged(urls: [polarimetric, simple, velocity, rostock])
        #expect(merged.volume.sweeps.count == 1)
        #expect(Set(merged.volume.sweeps[0].moments.keys) == [.dbzh, .vradh])
        #expect(merged.issues.count == 2)
        #expect(merged.issues.contains { if case .duplicateMoment(let file, .dbzh, _, _) = $0 { file == simple.lastPathComponent } else { false } })
        #expect(merged.issues.contains { if case .differentSite(_, "deros") = $0 { true } else { false } })
        let kept = try #require(merged.volume.sweeps[0].moments[.dbzh])
        let first = try #require(try ODIMReader.read(url: polarimetric).sweeps[0].moments[.dbzh])
        #expect(Array(kept.plane.samples) == Array(first.plane.samples))
    }

    @Test func precipitationScanIsTerrainFollowing() throws {
        let urls = try Self.files { $0.contains("pcpng01") }
        #expect(urls.count == 11)
        let merged = try ODIMReader.readMerged(urls: urls)
        let volume = merged.volume
        #expect(volume.sweeps.count == 1)
        let sweep = volume.sweeps[0]
        #expect(Set(sweep.moments.keys) == [.dbzh, .vradh, .th, .tv, .zdr, .kdp, .uzdr, .urhohv, .uphidp])
        // filter_simple DBZH and VRADH are the same sweep again: duplicates, first (sorted name) kept.
        #expect(merged.issues.count == 2)
        #expect(abs(sweep.elevation - 0.802) < 0.001)          // placeholder
        #expect(sweep.isTerrainFollowing)
        #expect(sweep.elevationSpread > 1)
        let start = try #require(sweep.rayElevationStart)
        #expect(start.count == 360)
        #expect(abs(Double(start[0]) - 0.483398) < 1e-4 && abs(Double(start[150]) - 1.64795) < 1e-4)
        #expect(sweep.rayElevation(150) > 1.6 && sweep.rayElevation(300) < 0.5)
        #expect(volume.nominalTime == utc(2026, 12, 8, 20, 35))
        #expect(sweep.attributes["scan_index"] == "1")
    }

    /// Regression: the column history placed the terrain-following precipitation scan at its placeholder elevation
    /// (0.80°): at 100 km, azimuth 137° (measured 1.74° there) it said 2667 m MSL for a beam at about 4279 m.
    @Test func columnHistoryUsesEachRaysElevation() throws {
        let volume = try ODIMReader.read(url: Fixtures.dwd("ras07-pcpng01_sweeph5onem_dbzh_00-2026120820353300-isn-10873-hd5.h5"))
        let sweep = volume.sweeps[0]
        #expect(sweep.isTerrainFollowing)
        let highest = (0..<sweep.rayCount).max { sweep.rayElevation($0) < sweep.rayElevation($1) } ?? 0
        #expect(abs(Double(sweep.azimuthStart[highest]) - 137) < 1)
        let point = LatLon(volume.site).destination(azimuth: Double(sweep.azimuthStart[highest]) + 0.5, distance: 100_000)
        let samples = ColumnHistory.sample(volume: volume, centre: point, radius: 3000)
        let sample = try #require(samples.first)                       // not excluded
        #expect(abs(sample.centreHeight - 4279) < 60, "\(sample.centreHeight)")
        #expect(abs(sample.elevation - sweep.rayElevation(highest)) < 0.05)
        let heights = try #require(sample.heightRange)
        #expect(heights.lowerBound > 3900 && heights.upperBound < 4700, "\(heights)")
        if let top = sample.maximumHeight { #expect(top > 3900 && top < 4700) }
    }

    @Test func explicitNominalTimeWins() throws {
        let urls = try Self.files { $0.hasPrefix("ras07-vol5minng01_sweeph5onem_dbzh_0") && $0.contains("-isn-") }
        let nominal = utc(2026, 12, 8, 20, 35, 0)
        let merged = try ODIMReader.readMerged(urls: urls, quantities: [.dbzh], nominalTime: nominal.addingTimeInterval(1))
        #expect(merged.volume.nominalTime == nominal.addingTimeInterval(1))
        #expect(merged.volume.sweeps.count == 10)
    }

    @Test func unreadableFilesAreReportedAndSkipped() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dwd-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let junk = directory.appendingPathComponent("junk.h5")
        try Data(repeating: 7, count: 4096).write(to: junk)
        let good = Fixtures.dwd("ras07-vol5minng01_sweeph5onem_th_09-2026120820390200-isn-10873-hd5.h5")
        let merged = try ODIMReader.readMerged(urls: [junk, good])
        #expect(merged.volume.sweeps.count == 1)
        #expect(merged.issues.count == 1)
        #expect(throws: ODIMError.self) { _ = try ODIMReader.readMerged(urls: [junk]) }
        #expect(throws: ODIMError.self) { _ = try ODIMReader.readMerged(urls: []) }
    }
}

@Suite("Merging ORD and FMI files", .enabled(if: Fixtures.hasORD, Fixtures.missing))
struct ORDMergeTests {
    @Test func germanOneFilePerQuantity() throws {
        let urls = try ["DBZH", "TH", "VRADH"].map { try Fixtures.ord("2026_12_08_DE_deess_SCAN_deess@20261208T1755@8.0@\($0)") }
        let merged = try ODIMReader.readMerged(urls: urls)
        #expect(merged.issues.isEmpty)
        #expect(merged.volume.sweeps.count == 1)
        #expect(merged.volume.quantities == [.dbzh, .th, .vradh])
        #expect(merged.volume.site.name == "Essen")
    }

    @Test func wholeVolumePerQuantity() throws {
        // NO and PL publish one whole volume per quantity; emulate with the NL volume split by quantity.
        let url = try Fixtures.ord("2026_12_08_NL_nldhl_PVOL")
        let inputs = try [Quantity.dbzh, .vradh, .zdr].map {
            VolumeMerger.Input(name: $0.name, volume: try ODIMReader.read(url: url, quantities: [$0]))
        }
        let merged = try VolumeMerger.merge(inputs)
        let whole = try ODIMReader.read(url: url, quantities: [.dbzh, .vradh, .zdr])
        #expect(merged.issues.isEmpty)
        #expect(merged.volume.sweeps.count == whole.sweeps.count)
        #expect(merged.volume.sweeps.allSatisfy { Set($0.moments.keys) == [.dbzh, .vradh, .zdr] })
        // Ordered by start time, which for this file is not file order (90° first).
        let times = merged.volume.sweeps.compactMap(\.startTime)
        #expect(times.count == whole.sweeps.count && times == times.sorted())
        #expect(merged.volume.nominalTime == utc(2026, 12, 8, 18, 20))
    }

    @Test func singleSweepFilesOfDifferentTimesStaySeparate() throws {
        // The NO DBZH (18:20) and VRADH (18:16) volumes are different scans: nothing matches.
        let dbzh = try Fixtures.ord("2026_12_08_NO_nohur_PVOL_nohur@20261208T1820")
        let vradh = try Fixtures.ord("2026_12_08_NO_nohur_PVOL_nohur@20261208T1816")
        let merged = try ODIMReader.readMerged(urls: [dbzh, vradh])
        #expect(merged.volume.sweeps.count == 20)
        #expect(merged.issues.isEmpty)
        #expect(merged.volume.nominalTime == utc(2026, 12, 8, 18, 16))
    }

    @Test(.enabled(if: Fixtures.hasFMI, Fixtures.missing)) func finnishSweepMergesIntoTheFullVolume() throws {
        let scan = try Fixtures.ord("2026_12_08_FI_fivih_SCAN")
        let full = Fixtures.fmi("202612081810_fivih_PVOL.h5")
        let merged = try ODIMReader.readMerged(urls: [scan, full])
        let volume = merged.volume
        #expect(volume.sweeps.count == 13)
        #expect(volume.sweeps[0].elevation == 0.3)
        #expect(volume.sweeps[0].moments.count == 17)
        #expect(volume.sweeps[0].attributes["sourceFile"] == scan.lastPathComponent)
        // DBZH, TH and VRADH of the 0.3° sweep came twice; the ORD copies (first) were kept.
        let duplicates = merged.issues.compactMap { issue -> Quantity? in
            if case .duplicateMoment(_, let quantity, _, _) = issue { return quantity }
            return nil
        }
        #expect(Set(duplicates) == [Quantity.dbzh, .th, .vradh])
        #expect(volume.nominalTime == utc(2026, 12, 8, 18, 10))
        // The two 0.7° sweeps (500 m and 250 m gates) stay separate.
        #expect(volume.sweeps.filter { $0.elevation == 0.7 }.map(\.rangeStep).sorted() == [250, 500])
    }
}
