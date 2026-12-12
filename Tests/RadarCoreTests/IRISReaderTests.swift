import Foundation
import Testing
@testable import RadarCore

/// The IRIS RAW reader on synthetic files (`IRISFileBuilder`): decoding of 1- and 2-byte types and the run-length
/// coding, headers, damaged files, several sweeps and files, RHI refusal and content detection.
@Suite("IRIS reader")
struct IRISReaderTests {
    static let dbz8 = IRISFileBuilder.DataType(code: 2, bits: 8)
    static let vel2 = IRISFileBuilder.DataType(code: 10, bits: 16)
    static let rhohv8 = IRISFileBuilder.DataType(code: 19, bits: 8)
    static let dbt2 = IRISFileBuilder.DataType(code: 8, bits: 16)

    /// Codes with zero runs (bins 20…29), a lone zero (bin 50), a nodata code (bin 60) and zeros at the end of
    /// the ray (bins 90…99), different per ray and type.
    static func code(_ ray: Int, _ type: Int, _ bin: Int, bits: Int) -> Int {
        if (20..<30).contains(bin) || bin == 50 || bin >= 90 { return 0 }
        if bin == 60 { return bits == 8 ? 255 : 65535 }
        return bits == 8 ? 1 + (ray * 7 + type * 31 + bin) % 254 : 1 + (ray * 977 + type * 7919 + bin * 13) % 65534
    }

    static func builder(types: [IRISFileBuilder.DataType] = [dbz8, vel2, rhohv8, dbt2], sweeps elevations: [Double] = [0.5],
                        rays: Int = 360, bins: Int = 100) -> IRISFileBuilder {
        let sweeps = elevations.enumerated().map { i, elevation in
            IRISFileBuilder.SweepSpec(elevation: elevation, offset: 30 * i,
                                      rays: IRISFileBuilder.ppi(count: rays, elevation: elevation, types: types.count, bins: bins) { r, t, b in
                                          code(r, t, b, bits: types[t].bits)
                                      },
                                      raysPer360: rays)
        }
        var builder = IRISFileBuilder(types: types, sweeps: sweeps)
        builder.bins = bins
        return builder
    }

    static func read(_ builder: IRISFileBuilder, quantities: Set<Quantity>? = nil) throws -> RadarVolume {
        var b = builder
        return try IRISReader.read(data: b.data(), quantities: quantities)
    }

    static func samples(_ sweep: Sweep, _ quantity: String) throws -> [UInt16] {
        let moment = try #require(sweep.moments[Quantity(quantity)])
        return Array(moment.plane.samples)
    }

    // MARK: Decoding

    @Test func decodesOneAndTwoByteTypesAndTheRunLengthCoding() throws {
        var builder = Self.builder()
        builder.maxDataRun = 7   // many short data runs
        let data = builder.data()
        #expect(builder.runsCrossingRecords > 10)
        let volume = try IRISReader.read(data: data)
        let sweep = try #require(volume.sweeps.first)
        #expect(volume.sweeps.count == 1)
        #expect(sweep.rayCount == 360 && sweep.binCount == 100)
        for (t, name, bits) in [(0, "DBZH", 8), (1, "VRADH", 16), (3, "TH", 16)] {
            let plane = try Self.samples(sweep, name)
            for r in [0, 1, 179, 359] {
                for b in 0..<100 {
                    let stored = Self.code(r, t, b, bits: bits)
                    let expected: UInt16 = stored == (bits == 8 ? 255 : 65535) ? MomentEncoding.nodataCode : UInt16(stored)
                    #expect(plane[r * 100 + b] == expected, "\(name) ray \(r) bin \(b)")
                }
            }
        }
        // 1-byte RHOHV goes through the square-root table onto the 2-byte scale.
        let rhohv = try #require(sweep.moments[Quantity("RHOHV")])
        let stored = Self.code(5, 2, 10, bits: 8)
        let value = try #require(rhohv.encoding.value(rhohv.plane.samples[5 * 100 + 10]))
        #expect(abs(value - (Double(stored - 1) / 253).squareRoot()) < 1e-4)
        #expect(rhohv.plane.samples[5 * 100 + 25] == MomentEncoding.undetectCode)
        #expect(rhohv.plane.samples[5 * 100 + 60] == MomentEncoding.nodataCode)
    }

    @Test(arguments: [false, true])
    func trailingZerosWrittenOrOmittedDecodeAlike(_ omit: Bool) throws {
        var builder = Self.builder(types: [Self.vel2], rays: 36)
        builder.omitTrailingZeros = omit
        let plane = try Self.samples(try Self.read(builder).sweeps[0], "VRADH")
        for b in 90..<100 { #expect(plane[3 * 100 + b] == MomentEncoding.undetectCode) }
        #expect(plane[3 * 100 + 89] == UInt16(Self.code(3, 0, 89, bits: 16)))
    }

    @Test func physicalValues() throws {
        // 1-byte DBZ (N − 64)/2, 1-byte VEL (N − 128)/127 · Nyquist, 2-byte VEL (N − 32768)/100.
        var builder = Self.builder(types: [Self.dbz8, IRISFileBuilder.DataType(code: 3, bits: 8), Self.vel2], rays: 4, bins: 4)
        for r in 0..<4 { builder.sweeps[0].rays[r].samples = [[64, 84, 1, 254], [128, 1, 255, 254], [32768, 33768, 31768, 1]] }
        builder.prf = 1000
        builder.wavelength = 532
        let sweep = try Self.read(builder).sweeps[0]
        let nyquist = 0.0532 * 1000 / 4
        #expect(abs((sweep.nyquistVelocity ?? 0) - nyquist) < 1e-9)
        func values(_ q: String) throws -> [Double?] {
            let m = try #require(sweep.moments[Quantity(q)])
            return (0..<4).map { m.encoding.value(m.plane.samples[$0]) }
        }
        func near(_ a: [Double?], _ b: [Double]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy { x, y in x.map { abs($0 - y) < 1e-9 } ?? false }
        }
        #expect(near(try values("DBZH"), [0, 10, -31.5, 95]))
        // The 2-byte velocity is preferred over the 1-byte one.
        #expect(sweep.moments[Quantity("VRADH")]?.sourceName == "VEL2")
        #expect(near(try values("VRADH"), [0, 10, -10, -327.67]))
        // Reading only the 1-byte velocity.
        let only8 = try Self.read({ var b = builder; b.types = [IRISFileBuilder.DataType(code: 3, bits: 8)]
            for r in 0..<4 { b.sweeps[0].rays[r].samples = [[128, 1, 255, 254]] }; return b }()).sweeps[0]
        let v8 = try #require(only8.moments[Quantity("VRADH")])
        #expect(near((0..<4).map { v8.encoding.value(v8.plane.samples[$0]) }.enumerated().map { $0.offset == 2 ? 0 : $0.element },
                     [0, -nyquist, 0, 126.0 / 127 * nyquist]))
        #expect(v8.plane.samples[2] == MomentEncoding.nodataCode)
    }

    @Test func dualPRFNyquistAndHeaders() throws {
        var builder = Self.builder(types: [Self.vel2], rays: 8, bins: 10)
        builder.prf = 1200
        builder.multiPRF = 3   // 4:5
        builder.pulseWidth = 50
        builder.latitude = -33.9
        builder.longitude = -70.6
        builder.groundHeight = 400
        builder.towerHeight = 20
        builder.firstBinCentimetres = 25_000
        builder.stepCentimetres = 25_000
        let volume = try Self.read(builder)
        let sweep = volume.sweeps[0]
        #expect(abs((sweep.nyquistVelocity ?? 0) - 0.0532 * 1200 * 4 / 4) < 1e-9)
        #expect(sweep.highPRF == 1200 && sweep.lowPRF == 960)
        #expect(sweep.attributes["prfRatio"] == "4:5")
        #expect(sweep.pulseWidth == 0.5)
        #expect(sweep.rangeStart == 250 && sweep.rangeStep == 250)
        #expect(abs(volume.site.latitude + 33.9) < 1e-6 && abs(volume.site.longitude + 70.6) < 1e-6)
        #expect(volume.site.height == 420)
        #expect(volume.site.id == "abc" && volume.site.name == "Abc")
        #expect(volume.wavelength == 5.32)
        #expect(abs((volume.beamWidthH ?? 0) - 0.95) < 1e-6)
        #expect(volume.attributes["task"] == "SCAN_A")
        #expect(volume.conventions == "IRIS RAW")
        #expect(volume.attributes["truncated"] == nil)
    }

    @Test func unsupportedTypesAreListedAndFilteredQuantitiesKeepTheList() throws {
        let rain = IRISFileBuilder.DataType(code: 13, bits: 16)
        let builder = Self.builder(types: [Self.dbz8, rain, Self.vel2], rays: 8, bins: 10)
        let sweep = try Self.read(builder, quantities: [Quantity("DBZH")]).sweeps[0]
        #expect(Set(sweep.moments.keys) == [Quantity("DBZH")])
        #expect(sweep.attributes["unsupportedIRISTypes"] == "type 13")
        #expect(sweep.attributes[IRISReader.availableAttribute] == "DBZH,VRADH")
    }

    // MARK: Rays and times

    @Test func missingRaysShorterRaysAndCorruptBinCounts() throws {
        var builder = Self.builder(types: [Self.vel2], rays: 36, bins: 100)
        builder.sweeps[0].rays[4].recorded = false
        builder.sweeps[0].rays[5].samples[0] = Array(builder.sweeps[0].rays[5].samples[0].prefix(80))
        builder.sweeps[0].rays[6].headerBins = 30_000
        let sweep = try Self.read(builder).sweeps[0]
        #expect(sweep.binCount == 100)
        #expect(sweep.attributes["missingRays"] == "1")
        let plane = try Self.samples(sweep, "VRADH")
        #expect(plane[(4 * 100)..<(5 * 100)].allSatisfy { $0 == MomentEncoding.nodataCode })
        #expect(sweep.azimuthStart[4] == 35 && sweep.azimuthStop[4] == 45)   // the slot's nominal azimuths
        #expect(plane[5 * 100 + 79] == UInt16(Self.code(5, 0, 79, bits: 16)))
        #expect(plane[(5 * 100 + 80)..<(6 * 100)].allSatisfy { $0 == MomentEncoding.nodataCode })
        #expect(plane[6 * 100 + 10] == UInt16(Self.code(6, 0, 10, bits: 16)))
    }

    @Test func extendedHeadersGiveMillisecondTimes() throws {
        var builder = Self.builder(types: [Self.dbz8, Self.vel2], rays: 36, bins: 20)
        builder.extendedHeaders = true
        for r in 0..<36 { builder.sweeps[0].rays[r].milliseconds = 1_250 + r * 500 }
        let sweep = try Self.read(builder).sweeps[0]
        let start = try #require(sweep.startTime), end = try #require(sweep.endTime)
        let sweepStart = Date(timeIntervalSince1970: 1_747_742_400)   // 2025-05-20 12:00:00 UTC
        #expect(start == sweepStart)
        #expect(abs(end.timeIntervalSince(sweepStart) - 18.75) < 1e-6)
        #expect(Set(sweep.moments.keys) == [Quantity("DBZH"), Quantity("VRADH")])
        #expect(sweep.attributes["irisDataTypes"] == "XHDR,DBZ,VEL2")
        let plane = try Self.samples(sweep, "VRADH")
        #expect(plane[7 * 20 + 3] == UInt16(Self.code(7, 1, 3, bits: 16)))
    }

    @Test func localTimesAndTheFirstRayScanned() throws {
        var builder = Self.builder(types: [Self.vel2], rays: 36, bins: 10)
        // Recorded 15:00 local daylight time, two hours east of UTC (+1 h DST): 12:00 UTC.
        builder.volumeStart = IRISTime(seconds: 15 * 3600, millisecondsWord: IRISTime.dstFlag, year: 2025, month: 5, day: 20)
        builder.minutesWest = -120
        // The antenna started at ray 10.
        for r in 0..<36 { builder.sweeps[0].rays[r].seconds = (r - 10 + 36) % 36 }
        let volume = try Self.read(builder)
        let sweep = volume.sweeps[0]
        #expect(sweep.startTime == Date(timeIntervalSince1970: 1_747_742_400))
        #expect(sweep.firstRayIndex == 10)
        #expect(volume.nominalTime == Date(timeIntervalSince1970: 1_747_742_400))
    }

    @Test func anticlockwiseRaysAreStoredClockwise() throws {
        var builder = Self.builder(types: [Self.vel2], rays: 36, bins: 10)
        for r in 0..<36 {
            var ray = builder.sweeps[0].rays[r]
            (ray.azimuthStart, ray.azimuthStop) = (ray.azimuthStop, ray.azimuthStart)
            ray.seconds = 35 - r
            builder.sweeps[0].rays[r] = ray
        }
        let sweep = try Self.read(builder).sweeps[0]
        #expect(sweep.attributes["rotation"] == "anticlockwise")
        #expect(abs(sweep.azimuthStart[3] - 25) < 0.01 && abs(sweep.azimuthStop[3] - 35) < 0.01)
        #expect(sweep.firstRayIndex == 35)
    }

    // MARK: Several sweeps and files

    @Test func severalSweepsInOneFile() throws {
        let volume = try Self.read(Self.builder(types: [Self.dbz8, Self.vel2], sweeps: [0.5, 1.5, 3.0], rays: 360, bins: 50))
        #expect(volume.sweeps.map(\.elevation) == [0.5, 1.5, 3.0])
        #expect(volume.sweeps.map(\.attributes["irisSweep"]) == ["1", "2", "3"])
        let starts = volume.sweeps.compactMap(\.startTime)
        #expect(starts.count == 3 && starts == starts.sorted())
        let plane = try Self.samples(volume.sweeps[2], "VRADH")
        #expect(plane[200 * 50 + 40] == UInt16(Self.code(200, 1, 40, bits: 16)))
    }

    @Test func filesOfOneVolumeMerge() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iris-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Task A: long range, single PRF, two sweeps. Task B: short range, dual PRF, the same lowest elevation, later.
        var a = Self.builder(types: [Self.dbz8, Self.vel2], sweeps: [0.5, 1.5], rays: 360, bins: 50)
        var b = Self.builder(types: [Self.dbz8, Self.vel2], sweeps: [0.5], rays: 360, bins: 80)
        b.task = "SCAN_B"
        b.stepCentimetres = 25_000
        b.prf = 1200
        b.multiPRF = 2
        b.volumeStart.seconds += 75
        let urlA = directory.appendingPathComponent("202505201200_ABC.SCAN_A.raw")
        let urlB = directory.appendingPathComponent("202505201200_ABC.SCAN_B.raw")
        try a.data().write(to: urlA)
        try b.data().write(to: urlB)

        let merged = try ODIMReader.readMerged(urls: [urlB, urlA])
        let volume = merged.volume
        #expect(volume.sweeps.count == 3)
        #expect(volume.sweeps.map(\.elevation) == [0.5, 1.5, 0.5])
        #expect(volume.sweeps.map(\.rangeStep) == [500, 500, 250])
        #expect(volume.sweeps.map(\.binCount) == [50, 50, 80])
        #expect(abs((volume.sweeps[2].nyquistVelocity ?? 0) - 0.0532 * 1200 * 3 / 4) < 1e-9)
        #expect(volume.nominalTime == Date(timeIntervalSince1970: 1_747_742_400))
        #expect(merged.issues.isEmpty)

        // An RHI file among them is reported and left out.
        var rhi = Self.builder(types: [Self.dbz8], rays: 10, bins: 10)
        rhi.scanMode = 2
        let urlR = directory.appendingPathComponent("202505201200_ABC.WIDE.raw")
        try rhi.data().write(to: urlR)
        let withRHI = try IRISReader.readMerged(urls: [urlA, urlR])
        #expect(withRHI.volume.sweeps.count == 2)
        #expect(withRHI.issues.count == 1)
    }

    /// Older files carry 1-byte types, newer ones 2-byte types; a volume of both (and a file of both) reads with
    /// each sweep's own scaling.
    @Test func oneByteAndTwoByteFilesMergeIntoOneVolume() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iris-mixed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vel8 = IRISFileBuilder.DataType(code: 3, bits: 8), dbz2 = IRISFileBuilder.DataType(code: 9, bits: 16)
        var old = Self.builder(types: [Self.dbz8, vel8], rays: 4, bins: 3)
        for r in 0..<4 { old.sweeps[0].rays[r].samples = [[84, 0, 255], [1, 128, 255]] }
        var new = Self.builder(types: [dbz2, Self.vel2], sweeps: [1.5], rays: 4, bins: 3)
        new.task = "SCAN_B"
        new.volumeStart.seconds += 30
        for r in 0..<4 { new.sweeps[0].rays[r].samples = [[33768, 0, 65535], [31768, 32768, 65535]] }
        let urlA = directory.appendingPathComponent("202505201200_ABC.SCAN_A.raw")
        let urlB = directory.appendingPathComponent("202505201200_ABC.SCAN_B.raw")
        try old.data().write(to: urlA)
        try new.data().write(to: urlB)

        let volume = try IRISReader.readMerged(urls: [urlA, urlB]).volume
        #expect(volume.sweeps.count == 2)
        let nyquist = 0.0532 * 1000 / 4
        for (sweep, sizes) in zip(volume.sweeps, ["uint8", "uint16"]) {
            let dbz = try #require(sweep.moments[Quantity("DBZH")]), vel = try #require(sweep.moments[Quantity("VRADH")])
            #expect(dbz.sourceEncoding.dataType == sizes && vel.sourceEncoding.dataType == sizes)
            #expect(abs((dbz.encoding.value(dbz.plane.samples[0]) ?? .nan) - 10) < 1e-9)
            #expect(dbz.plane.samples[1] == MomentEncoding.undetectCode && dbz.plane.samples[2] == MomentEncoding.nodataCode)
            let v0 = try #require(vel.encoding.value(vel.plane.samples[0])), v1 = try #require(vel.encoding.value(vel.plane.samples[1]))
            // 1-byte code 1 is −Nyquist; 2-byte code 31768 is −10 m/s. Code 128 and 32768 are 0.
            #expect(abs(v0 - (sizes == "uint8" ? -nyquist : -10)) < 1e-9 && abs(v1) < 1e-9)
            #expect(vel.plane.samples[2] == MomentEncoding.nodataCode)
        }
    }

    // MARK: Refusal, detection, damage

    @Test func rhiFilesAreRefused() throws {
        var builder = Self.builder(types: [Self.dbz8], rays: 10, bins: 10)
        builder.scanMode = 2
        let error = #expect(throws: IRISError.self) { try IRISReader.read(data: builder.data()) }
        guard case .rhiScan = error else {
            Issue.record("expected rhiScan, got \(String(describing: error))")
            return
        }
        #expect(String(describing: error!).hasPrefix("RHI scan: not supported"))
    }

    @Test func detectionByContent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("iris-detect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var builder = Self.builder(types: [Self.dbz8], rays: 10, bins: 10)
        let data = builder.data()
        let odd = directory.appendingPathComponent("volume.dat")
        try data.write(to: odd)
        #expect(IRISReader.isIRIS(url: odd))
        #expect(IRISReader.isIRIS(data: data))
        #expect(try ODIMReader.read(url: odd).sweeps.count == 1)
        #expect(try ODIMReader.read(data: data).conventions == "IRIS RAW")
        #expect(try ODIMReader.readMetadata(url: odd).quantitiesBySweep == [[Quantity("DBZH")]])

        let other = directory.appendingPathComponent("other.raw")
        try Data([0x89, 0x48, 0x44, 0x46, 0x0d, 0x0a, 0x1a, 0x0a] + [UInt8](repeating: 0, count: 100)).write(to: other)
        #expect(!IRISReader.isIRIS(url: other))
        let short = directory.appendingPathComponent("short.raw")
        try Data(data.prefix(10)).write(to: short)
        #expect(!IRISReader.isIRIS(url: short))
        #expect(!IRISReader.isIRIS(url: directory.appendingPathComponent("missing.raw")))
        // Not a RAW product (another product type).
        var product = data
        product[24] = 1
        #expect(throws: IRISError.self) { try IRISReader.read(data: product) }
    }

    @Test func truncatedFilesKeepTheCompleteSweeps() throws {
        var builder = Self.builder(types: [Self.dbz8, Self.vel2], sweeps: [0.5, 1.5, 3.0], rays: 360, bins: 60)
        let data = builder.data()
        let records = data.count / IRISFileBuilder.recordSize
        // Cut in the middle of the last sweep (half a record into its final records).
        let cut = data.prefix((records - 2) * IRISFileBuilder.recordSize + 1000)
        let volume = try IRISReader.read(data: Data(cut))
        #expect(volume.sweeps.map(\.elevation) == [0.5, 1.5])
        #expect(volume.attributes["truncated"] == "true")
        #expect(volume.attributes["missingBytes"] == String(data.count - cut.count))
        #expect(volume.attributes["droppedIncompleteSweeps"] == "1")

        // Cut inside the first sweep: nothing to show.
        #expect(throws: IRISError.self) { try IRISReader.read(data: Data(data.prefix(3 * IRISFileBuilder.recordSize))) }
        // Cut inside the headers.
        #expect(throws: IRISError.self) { try IRISReader.read(data: Data(data.prefix(7000))) }
    }

    @Test func corruptLengthsAreBounded() throws {
        var builder = Self.builder(types: [Self.dbz8, Self.vel2], sweeps: [0.5, 1.5], rays: 90, bins: 40)
        let data = builder.data()
        let firstData = 2 * IRISFileBuilder.recordSize

        // Rays expected far beyond what the sweep holds: the sweep cannot complete and is dropped.
        var manyRays = data
        for t in 0..<2 { manyRays[firstData + 12 + 76 * t + 30] = 0xff; manyRays[firstData + 12 + 76 * t + 31] = 0x7f }
        let v1 = try IRISReader.read(data: manyRays)
        #expect(v1.sweeps.map(\.elevation) == [1.5])
        #expect(v1.attributes["droppedIncompleteSweeps"] == "1")

        // A data run longer than the rest of the stream (the first control word of sweep 1).
        var longRun = data
        let control = firstData + 12 + 2 * 76
        longRun[control] = 0xff
        longRun[control + 1] = 0xff
        let v2 = try IRISReader.read(data: longRun)
        #expect(v2.sweeps.map(\.elevation) == [1.5])

        // Zero bin spacing.
        var noSpacing = data
        for i in 0..<4 { noSpacing[IRISFileBuilder.recordSize + 492 + 772 + 16 + i] = 0 }
        #expect(throws: IRISError.self) { try IRISReader.read(data: noSpacing) }

        // Random damage anywhere after the first 14 bytes: errors or a volume of consistent planes, never a crash.
        var generator = SplitMix64(seed: 0x1215)
        for _ in 0..<300 {
            var damaged = data
            for _ in 0..<Int.random(in: 1...12, using: &generator) {
                damaged[Int.random(in: 14..<damaged.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            if Bool.random(using: &generator) { damaged = damaged.prefix(Int.random(in: 14..<damaged.count, using: &generator)) }
            guard let volume = try? IRISReader.read(data: Data(damaged)) else { continue }
            for sweep in volume.sweeps {
                #expect(sweep.azimuthStart.count == sweep.rayCount && sweep.azimuthStop.count == sweep.rayCount)
                #expect(sweep.binCount >= 1 && sweep.binCount <= IRISSweep.maxBins)
                for moment in sweep.moments.values { #expect(moment.plane.count == sweep.rayCount * sweep.binCount) }
            }
        }
    }

    @Test func aSourceSiteIDReplacesTheIRISSiteName() throws {
        let iris = try Self.read(Self.builder(types: [Self.dbz8], rays: 4, bins: 3))
        #expect(iris.site.id == "abc")
        let adopted = IRISReader.adoptingSiteID("xxabc", for: iris)
        #expect(adopted.site.id == "xxabc" && adopted.site.name == iris.site.name)
        #expect(adopted.attributes["irisSiteID"] == "abc")
        #expect(IRISReader.adoptingSiteID("", for: iris).site.id == "abc")
        var other = iris
        other.conventions = "ODIM_H5/V2_3"
        #expect(IRISReader.adoptingSiteID("xxabc", for: other).site.id == "abc")
    }

    @Test func fileNameTimes() {
        #expect(IRISReader.fileNameTime("202505201215_ABC.SCAN_A.raw") == Date(timeIntervalSince1970: 1_747_743_300))
        #expect(IRISReader.fileNameTime("ABC260701121500.RAWXYZ1") == nil)
        #expect(IRISReader.fileNameTime("202513201215_ABC.SCAN_A.raw") == nil)
    }
}

/// A small deterministic generator for the damage test.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
