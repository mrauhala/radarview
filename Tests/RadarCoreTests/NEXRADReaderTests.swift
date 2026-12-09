import CBZip2
import CDeflate
import Foundation
import RadarCore
import Testing

// Synthetic Level II files with known values: Message 31 (with VOL/RAD blocks and a Message 5 coverage
// pattern), legacy Message 1, bzip2 LDM records, gzip, real-time chunks. Offline.

/// Builds Archive II bytes.
struct Level2Builder {
    struct MomentSpec {
        var name: String
        var first: Int16
        var spacing: Int16
        var wordSize: UInt8 = 8
        var scale: Float
        var offset: Float
        var codes: [UInt16]
    }

    struct RadialSpec {
        var azimuth: Float
        var elevation: Float
        var elevationNumber: UInt8
        var status: UInt8
        var milliseconds: UInt32
        var spacingCode: UInt8 = 2   // 1°
        var nyquist: Int16 = 2612
        var unambiguousRange: Int16 = 1170
        var moments: [MomentSpec]
    }

    var icao = "KTST"
    /// 2013-05-20 = 15845 days after 1970-01-01, Julian (1-based) 15846.
    var julian: UInt16 = 15846
    var latitude: Float = 35.25
    var longitude: Float = -97.5
    var siteHeight: Int16 = 370
    var feedhorn: UInt16 = 20
    var vcp: UInt16 = 212

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
    static func f32(_ v: Float) -> [UInt8] { be32(v.bitPattern) }
    static func ascii(_ s: String, _ n: Int) -> [UInt8] { Array((s + String(repeating: " ", count: n)).utf8.prefix(n)) }

    func volumeHeader(milliseconds: UInt32, tape: String = "AR2V0006.") -> [UInt8] {
        Self.ascii(tape, 9) + Self.ascii("001", 3) + Self.be32(UInt32(julian)) + Self.be32(milliseconds) + Self.ascii(icao, 4)
    }

    func messageHeader(type: UInt8, bodyLength: Int, milliseconds: UInt32) -> [UInt8] {
        [UInt8](repeating: 0, count: 12) + Self.be16(UInt16((16 + bodyLength) / 2)) + [0, type] + Self.be16(1)
            + Self.be16(julian) + Self.be32(milliseconds) + Self.be16(1) + Self.be16(1)
    }

    func message31(_ r: RadialSpec) -> [UInt8] {
        var vol: [UInt8] = Array("RVOL".utf8) + Self.be16(44) + [1, 0] + Self.f32(latitude) + Self.f32(longitude)
            + Self.be16(UInt16(bitPattern: siteHeight)) + Self.be16(feedhorn) + Self.f32(0) + Self.f32(0) + Self.f32(0)
            + Self.f32(0) + Self.f32(0)
        vol += Self.be16(vcp) + Self.be16(0)
        let rad: [UInt8] = Array("RRAD".utf8) + Self.be16(20) + Self.be16(UInt16(bitPattern: r.unambiguousRange))
            + Self.f32(-80) + Self.f32(-80) + Self.be16(UInt16(bitPattern: r.nyquist)) + [0, 0]
        var blocks: [[UInt8]] = [vol, rad]
        for m in r.moments {
            var block: [UInt8] = [0x44] + Self.ascii(m.name, 3) + Self.be32(0) + Self.be16(UInt16(m.codes.count))
                + Self.be16(UInt16(bitPattern: m.first)) + Self.be16(UInt16(bitPattern: m.spacing)) + Self.be16(0)
                + Self.be16(0) + [0, m.wordSize] + Self.f32(m.scale) + Self.f32(m.offset)
            for code in m.codes { block += m.wordSize == 8 ? [UInt8(truncatingIfNeeded: code)] : Self.be16(code) }
            if block.count % 2 == 1 { block.append(0) }
            blocks.append(block)
        }
        let headerLength = 32 + 4 * blocks.count
        var pointers: [UInt8] = []
        var offset = headerLength
        for block in blocks {
            pointers += Self.be32(UInt32(offset))
            offset += block.count
        }
        let bodyLength = offset
        var body: [UInt8] = Self.ascii(icao, 4) + Self.be32(r.milliseconds) + Self.be16(julian) + Self.be16(1) + Self.f32(r.azimuth)
            + [0, 0] + Self.be16(UInt16(bodyLength)) + [r.spacingCode, r.status, r.elevationNumber, 1] + Self.f32(r.elevation)
            + [0, 1] + Self.be16(UInt16(blocks.count))
        body += pointers
        for block in blocks { body += block }
        return messageHeader(type: 31, bodyLength: body.count, milliseconds: r.milliseconds) + body
    }

    /// Message 5 with cuts (elevation, waveform, supplemental), padded to the 2432-byte frame.
    func message5(_ cuts: [(Double, UInt8, UInt16)]) -> [UInt8] {
        var body: [UInt8] = Self.be16(UInt16(11 + 23 * cuts.count)) + Self.be16(2) + Self.be16(vcp) + Self.be16(UInt16(cuts.count))
            + [0, 0, 2, 2] + [UInt8](repeating: 0, count: 10)
        for (elevation, waveform, supplemental) in cuts {
            var cut = Self.be16(UInt16((elevation * 65536 / 360).rounded())) + [0, waveform, 0, 0]
            cut += [UInt8](repeating: 0, count: 22) + Self.be16(supplemental)
            cut += [UInt8](repeating: 0, count: 46 - cut.count)
            body += cut
        }
        let frame = messageHeader(type: 5, bodyLength: body.count, milliseconds: 0) + body
        return frame + [UInt8](repeating: 0, count: 2432 - frame.count)
    }

    /// A legacy Message 1 radial in its 2432-byte frame. Codes: REF (1 km), VEL and SW (250 m).
    func message1(azimuth: Double, elevation: Double, elevationNumber: UInt16, status: UInt16, milliseconds: UInt32,
                  ref: [UInt8], vel: [UInt8], survFirst: Int16 = 0, dopFirst: Int16 = -375) -> [UInt8] {
        let angle = { (degrees: Double) -> UInt16 in UInt16((degrees / 180 * 32768).rounded()) }
        var body: [UInt8] = Self.be32(milliseconds) + Self.be16(julian) + Self.be16(1170) + Self.be16(angle(azimuth))
            + Self.be16(1) + Self.be16(status) + Self.be16(angle(elevation)) + Self.be16(elevationNumber)
            + Self.be16(UInt16(bitPattern: survFirst)) + Self.be16(UInt16(bitPattern: dopFirst)) + Self.be16(1000) + Self.be16(250)
            + Self.be16(UInt16(ref.count)) + Self.be16(UInt16(vel.count)) + Self.be16(1) + Self.f32(0)
        let refPointer = ref.isEmpty ? 0 : 100
        let velPointer = vel.isEmpty ? 0 : 100 + ref.count
        let swPointer = vel.isEmpty ? 0 : velPointer + vel.count
        body += Self.be16(UInt16(refPointer)) + Self.be16(UInt16(velPointer)) + Self.be16(UInt16(swPointer))
            + Self.be16(vel.isEmpty ? 0 : 2) + Self.be16(11)
        body += [UInt8](repeating: 0, count: 60 - body.count) + Self.be16(2612)
        body += [UInt8](repeating: 0, count: 100 - body.count)
        body += ref + vel + vel.map { $0 == 0 || $0 == 1 ? $0 : 129 }
        let frame = messageHeader(type: 1, bodyLength: body.count, milliseconds: milliseconds) + body
        return frame + [UInt8](repeating: 0, count: max(0, 2432 - frame.count))
    }

    static func bzip2(_ data: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: data.count + data.count / 100 + 1024)
        var length = UInt32(output.count)
        var input = data
        let status = input.withUnsafeMutableBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.withMemoryRebound(to: CChar.self, capacity: dst.count) { d in
                    src.baseAddress!.withMemoryRebound(to: CChar.self, capacity: src.count) { s in
                        BZ2_bzBuffToBuffCompress(d, &length, s, UInt32(src.count), 9, 0, 0)
                    }
                }
            }
        }
        precondition(status == BZ_OK)
        return Array(output.prefix(Int(length)))
    }

    /// An LDM record: big-endian size (negative on the last record) and the bzip2 stream.
    static func record(_ messages: [UInt8], last: Bool = false) -> [UInt8] {
        let compressed = bzip2(messages)
        let size = Int32(compressed.count) * (last ? -1 : 1)
        return be32(UInt32(bitPattern: size)) + compressed
    }

    static func gzip(_ data: [UInt8]) -> [UInt8] {
        guard let compressor = libdeflate_alloc_compressor(6) else { return [] }
        defer { libdeflate_free_compressor(compressor) }
        var output = [UInt8](repeating: 0, count: libdeflate_gzip_compress_bound(compressor, data.count))
        let n = data.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                libdeflate_gzip_compress(compressor, src.baseAddress, data.count, dst.baseAddress, dst.count)
            }
        }
        return Array(output.prefix(n))
    }
}

/// The test volume: VCP 212-like, two cuts at 0.5° (CS with REF and PHI; CD with REF and VEL), four 1°-wide
/// radials each, scanned from 90° clockwise.
enum TestVolume {
    static let builder = Level2Builder()
    static let start: UInt32 = 72_236_000   // 20:03:56
    static let scanOrder: [Float] = [90, 180, 270, 0]

    static func radials() -> [Level2Builder.RadialSpec] {
        var radials: [Level2Builder.RadialSpec] = []
        for cut in 1...2 {
            for (k, azimuth) in scanOrder.enumerated() {
                let status: UInt8 = k == 0 ? (cut == 1 ? 3 : 0) : (k == 3 ? (cut == 2 ? 4 : 2) : 1)
                var moments: [Level2Builder.MomentSpec] = []
                // REF: 8 gates from 2125 m; ray k holds 2·(10k + g) + 66 except code 0 (below threshold) at gate 6
                // and code 1 (range folded) at gate 7.
                let ref = (0..<8).map { g -> UInt16 in g == 6 ? 0 : (g == 7 ? 1 : UInt16(2 * (10 * k + g) + 66)) }
                moments.append(.init(name: "REF", first: 2125, spacing: 250, scale: 2, offset: 66, codes: ref))
                if cut == 1 {
                    // PHI, 16-bit; a stray 65535 code must not become nodata.
                    let phi = (0..<8).map { g -> UInt16 in g == 5 ? 65535 : UInt16(1000 + 100 * k + g) }
                    moments.append(.init(name: "PHI", first: 2125, spacing: 250, wordSize: 16, scale: 2.8361, offset: 2, codes: phi))
                } else {
                    // VEL: 5 gates from 2375 m (one gate later than REF): −10 m/s, +12.5 m/s, folded, 0, …
                    let vel: [UInt16] = [109, 154, 1, 129, UInt16(129 + 2 * k)]
                    moments.append(.init(name: "VEL", first: 2375, spacing: 250, scale: 2, offset: 129, codes: vel))
                }
                radials.append(.init(azimuth: azimuth, elevation: 0.48 + Float(k) * 0.01, elevationNumber: UInt8(cut),
                                     status: status, milliseconds: start + UInt32(cut - 1) * 20_000 + UInt32(k) * 1000,
                                     nyquist: cut == 1 ? 830 : 2612, unambiguousRange: cut == 1 ? 4660 : 1480,
                                     moments: moments))
            }
        }
        return radials
    }

    static let pattern: [(Double, UInt8, UInt16)] = [(0.5, 1, 0), (0.5, 2, 0)]

    /// Header + one metadata record + one record per cut.
    static func archive(gzip: Bool = false) -> [UInt8] {
        let r = radials()
        var bytes = builder.volumeHeader(milliseconds: start)
        bytes += Level2Builder.record(builder.message5(pattern))
        bytes += Level2Builder.record(r[0..<4].flatMap(builder.message31))
        bytes += Level2Builder.record(r[4..<8].flatMap(builder.message31), last: true)
        return gzip ? Level2Builder.gzip(bytes) : bytes
    }

    /// The same volume as uncompressed messages after the header.
    static func plain() -> [UInt8] {
        builder.volumeHeader(milliseconds: start) + builder.message5(pattern) + radials().flatMap(builder.message31)
    }

    /// Real-time chunks: S (header + metadata), then radials split mid-cut, E.
    static func chunks() -> [(String, [UInt8])] {
        let r = radials()
        return [
            ("20130520-200356-001-S", builder.volumeHeader(milliseconds: start) + Level2Builder.record(builder.message5(pattern))),
            ("20130520-200356-002-I", Level2Builder.record(r[0..<3].flatMap(builder.message31))),
            ("20130520-200356-003-I", Level2Builder.record(r[3..<6].flatMap(builder.message31))),
            ("20130520-200356-004-E", Level2Builder.record(r[6..<8].flatMap(builder.message31), last: true)),
        ]
    }
}

@Suite("NEXRAD Level II reader (synthetic)")
struct NEXRADReaderTests {
    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nexrad-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func message31KnownValues() throws {
        let volume = try NEXRADReader.read(data: Data(TestVolume.archive()))
        #expect(volume.site.id == "ktst")
        #expect(volume.site.latitude == Double(Float(35.25)) && volume.site.longitude == Double(Float(-97.5)))
        #expect(volume.site.height == 390)   // ground 370 m + feedhorn 20 m
        #expect(volume.nominalTime == utc(2013, 5, 20, 20, 3, 56))
        #expect(volume.attributes["vcp"] == "212")
        #expect(volume.attributes["messageFormat"] == "31")
        #expect(volume.attributes["archiveFormat"] == "AR2V0006")
        #expect(volume.beamWidthH == 0.95)
        // λ = 8 · Va · Rmax / c: 8 · 26.12 m/s · 148 km / c = 10.315 cm, 8 · 8.30 · 466 km / c = 10.32 cm.
        #expect(approx(volume.wavelength, 10.32, 0.006))
        #expect(volume.attributes["wavelengthSource"]?.hasPrefix("derived") == true)
        #expect(volume.sweeps.count == 2)

        let cs = volume.sweeps[0], cd = volume.sweeps[1]
        #expect(cs.sourceIndex == 1 && cd.sourceIndex == 2)
        #expect(cs.elevation == 0.5 && cd.elevation == 0.5)
        #expect(cs.attributes["waveform"] == "CS" && cd.attributes["waveform"] == "CDW")
        #expect(cs.attributes["task"] == "VCP 212 cut 1/2 CS")
        #expect(cs.attributes["measuredElevation"] == "0.48…0.51")
        #expect(cs.startTime == utc(2013, 5, 20, 20, 3, 56) && cs.endTime == utc(2013, 5, 20, 20, 3, 59))
        #expect(cd.startTime == utc(2013, 5, 20, 20, 4, 16))
        #expect(approx(cs.nyquistVelocity, 8.30, 1e-5) && approx(cd.nyquistVelocity, 26.12, 1e-5))
        #expect(approx(cd.highPRF, 299_792_458 / (2 * 148_000), 1e-6))
        #expect(set(cs.moments.keys) == [.dbzh, .phidp] && set(cd.moments.keys) == [.dbzh, .vradh])

        // Rays sorted by azimuth; the first scanned (90°) is ray 1. 1° rays centred on the azimuth.
        #expect(cs.rayCount == 4 && cs.firstRayIndex == 1)
        #expect(cs.azimuthStart == [359.5, 89.5, 179.5, 269.5] && cs.azimuthStop == [0.5, 90.5, 180.5, 270.5])
        #expect(cs.hasMeasuredAzimuths)
        // First gate centre 2125 m → near edge 2000 m.
        #expect(cs.rangeStart == 2000 && cs.rangeStep == 250 && cs.binCount == 8)

        let ref = try #require(cs.moments[.dbzh])
        #expect(ref.sourceName == "REF")
        #expect(ref.encoding.gain == 0.5 && ref.encoding.offset == -33)
        #expect(ref.encoding.rangeFoldedCode == MomentEncoding.nexradRangeFoldedCode)
        // Ray 0 is azimuth 0°, scanned fourth (k = 3): 10·3 + g dBZ.
        for g in 0..<6 { #expect(ref.encoding.value(ref.plane[0, g]) == Double(30 + g)) }
        #expect(ref.plane[0, 6] == MomentEncoding.undetectCode)
        #expect(ref.plane[0, 7] == 1 && ref.encoding.isRangeFolded(ref.plane[0, 7]) && ref.encoding.value(1) == nil)
        #expect(ref.encoding.value(ref.plane[1, 2]) == 2)   // 90°, k = 0

        let phi = try #require(cs.moments[.phidp])
        #expect(phi.sourceEncoding.dataType == "uint16")
        #expect(approx(phi.encoding.value(phi.plane[1, 0]), (1000 - 2) / 2.8361, 1e-4))
        #expect(phi.plane[1, 5] == 65534)

        // VEL starts one gate later and has 5 gates: bins 1…5; bins 0, 6, 7 nodata. Positive = away.
        #expect(cd.rangeStart == 2000 && cd.binCount == 8)
        let vel = try #require(cd.moments[.vradh])
        #expect(vel.plane[0, 0] == MomentEncoding.nodataCode)
        #expect(vel.encoding.value(vel.plane[0, 1]) == -10 && vel.encoding.value(vel.plane[0, 2]) == 12.5)
        #expect(vel.encoding.isRangeFolded(vel.plane[0, 3]))
        #expect(vel.encoding.value(vel.plane[0, 4]) == 0)
        #expect(vel.plane[0, 6] == MomentEncoding.nodataCode && vel.plane[0, 7] == MomentEncoding.nodataCode)
        #expect(vel.rangeFoldedCount == 4)
        #expect(cd.attributes["levelIIMoments"] == "REF,VEL")
    }

    private func set(_ keys: Dictionary<Quantity, Moment>.Keys) -> Set<Quantity> { Set(keys) }

    @Test func containersDecodeIdentically() throws {
        let reference = try NEXRADReader.read(data: Data(TestVolume.archive()))
        for bytes in [TestVolume.archive(gzip: true), TestVolume.plain()] {
            let volume = try NEXRADReader.read(data: Data(bytes))
            #expect(volume.sweeps.count == reference.sweeps.count)
            for (a, b) in zip(volume.sweeps, reference.sweeps) {
                #expect(a.elevation == b.elevation && a.rayCount == b.rayCount && a.binCount == b.binCount)
                for (q, m) in a.moments {
                    #expect(Array(m.plane.samples) == b.moments[q].map { Array($0.plane.samples) })
                }
            }
        }
    }

    @Test func quantitySelection() throws {
        let volume = try NEXRADReader.read(data: Data(TestVolume.archive()), quantities: [.vradh])
        #expect(volume.sweeps.count == 2)
        #expect(volume.sweeps[0].moments.isEmpty)
        #expect(Set(volume.sweeps[1].moments.keys) == [.vradh])
        #expect(volume.sweeps[0].attributes["levelIIMoments"] == "REF,PHI")
    }

    @Test func truncatedAndDamagedInput() throws {
        let full = TestVolume.archive()
        // Cut inside the last record: the first cut survives, the second is lost or partial.
        let cut = try NEXRADReader.read(data: Data(full.prefix(full.count - 40)))
        #expect(cut.attributes["truncated"] == "true")
        #expect(cut.sweeps.count >= 1)
        #expect(cut.sweeps[0].rayCount == 4)
        #expect(cut.attributes["endOfVolume"] == "missing")

        // A corrupt bzip2 record costs only its radials.
        var damaged = full
        let header = 24
        let metadataRecord = Int(Int32(bitPattern: UInt32(damaged[header]) << 24 | UInt32(damaged[header + 1]) << 16
                                       | UInt32(damaged[header + 2]) << 8 | UInt32(damaged[header + 3])))
        let firstCut = header + 4 + metadataRecord
        for i in (firstCut + 30)..<(firstCut + 60) { damaged[i] ^= 0x5a }
        let partial = try NEXRADReader.read(data: Data(damaged))
        #expect(partial.attributes["corruptRecords"] == "1")
        #expect(partial.sweeps.count == 1 && partial.sweeps[0].moments[.vradh] != nil)

        #expect(throws: NEXRADError.self) { try NEXRADReader.read(data: Data()) }
        #expect(throws: NEXRADError.self) { try NEXRADReader.read(data: Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 7) })) }
        // A header and nothing else.
        #expect(throws: NEXRADError.self) { try NEXRADReader.read(data: Data(TestVolume.builder.volumeHeader(milliseconds: 0))) }
        // Gzip cut short.
        let gz = TestVolume.archive(gzip: true)
        #expect(throws: (any Error).self) { try NEXRADReader.read(data: Data(gz.prefix(gz.count / 2))) }
    }

    @Test func impossibleRadialsAreSkipped() throws {
        var radials = TestVolume.radials()
        radials[1].elevation = .nan
        radials[2].azimuth = 1e9
        let builder = TestVolume.builder
        let bytes = builder.volumeHeader(milliseconds: TestVolume.start) + Level2Builder.record(builder.message5(TestVolume.pattern))
            + Level2Builder.record(radials.flatMap(builder.message31), last: true)
        let volume = try NEXRADReader.read(data: Data(bytes))
        #expect(volume.attributes["skippedRadials"] == "2")
        #expect(volume.sweeps[0].rayCount == 2 && volume.sweeps[1].rayCount == 4)
    }

    @Test func legacyMessage1() throws {
        var builder = TestVolume.builder
        builder.icao = ""   // legacy headers often carry no radar id: the caller's hint places the file
        var bytes = builder.volumeHeader(milliseconds: TestVolume.start, tape: "ARCHIVE2.")
        // Cut 1: surveillance (REF only, 1 km); cut 2: batch with REF and VEL/SW (250 m).
        for cut in 1...2 {
            for (k, azimuth) in [0.0, 120.0, 240.0].enumerated() {
                let status: UInt16 = k == 0 ? (cut == 1 ? 3 : 0) : (k == 2 ? (cut == 2 ? 4 : 2) : 1)
                let ref: [UInt8] = (0..<4).map { UInt8(2 * (20 + $0) + 66) }
                let vel: [UInt8] = cut == 2 ? [129, 129, 109, 1, 149, 0] : []
                bytes += builder.message1(azimuth: azimuth, elevation: 0.48, elevationNumber: UInt16(cut), status: status,
                                          milliseconds: TestVolume.start + UInt32(cut * 20_000 + k * 1000), ref: ref, vel: vel)
            }
        }
        let volume = try NEXRADReader.read(data: Data(bytes), siteID: "ktlx")
        #expect(volume.attributes["messageFormat"] == "1")
        #expect(volume.attributes["archiveFormat"] == "ARCHIVE2")
        #expect(volume.attributes["vcp"] == "11")
        // No VOL block: the site comes from the bundled table.
        #expect(volume.site.id == "ktlx" && volume.site.name == "Oklahoma City, OK")
        #expect(volume.sweeps.count == 3)   // cut 1; cut 2 as a 1-km and a 250-m sweep
        let surveillance = volume.sweeps[0]
        // Measured 0.48° snaps to VCP 11's 0.5°.
        #expect(surveillance.elevation == 0.5 && surveillance.attributes["elevationSource"] == "VCP 11 nominal")
        // First gate centred at 0 m: it is dropped, the grid starts at 500 m.
        #expect(surveillance.rangeStep == 1000 && surveillance.rangeStart == 500 && surveillance.binCount == 3)
        let ref = try #require(surveillance.moments[.dbzh])
        #expect(ref.encoding.value(ref.plane[0, 0]) == 21)
        let doppler = volume.sweeps[2]
        #expect(doppler.rangeStep == 250 && doppler.rangeStart == 0 && doppler.binCount == 4)
        #expect(doppler.attributes["rangeGrid"] == "2 of 2")
        let vel = try #require(doppler.moments[.vradh])
        // Gates centred at −375 and −125 m are dropped: [109, 1, 149, 0] remain.
        #expect(vel.encoding.value(vel.plane[0, 0]) == -10 && vel.encoding.isRangeFolded(vel.plane[0, 1]))
        #expect(vel.encoding.value(vel.plane[0, 2]) == 10 && vel.plane[0, 3] == MomentEncoding.undetectCode)
        #expect(approx(doppler.nyquistVelocity, 26.12, 1e-5))
        #expect(doppler.moments[.wradh] != nil)
    }

    @Test func legacyWithoutLocationThrows() {
        let builder = TestVolume.builder
        var bytes = builder.volumeHeader(milliseconds: TestVolume.start, tape: "ARCHIVE2.")
        bytes += builder.message1(azimuth: 0, elevation: 0.5, elevationNumber: 1, status: 3, milliseconds: TestVolume.start,
                                  ref: [100, 100], vel: [])
        #expect(throws: NEXRADError.self) { try NEXRADReader.read(data: Data(bytes)) }
    }

    @Test func chunksEqualTheArchiveFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var urls: [URL] = []
        for (name, bytes) in TestVolume.chunks() {
            let url = directory.appendingPathComponent(name)
            try Data(bytes).write(to: url)
            urls.append(url)
        }
        let archive = try NEXRADReader.read(data: Data(TestVolume.archive()))
        let all = try NEXRADReader.read(chunks: urls.reversed())   // order restored from the names
        #expect(all.sweeps.count == 2 && all.attributes["chunks"] == "4")
        #expect(all.nominalTime == archive.nominalTime)
        for (a, b) in zip(all.sweeps, archive.sweeps) {
            #expect(a.azimuthStart == b.azimuthStart && a.startTime == b.startTime && a.nyquistVelocity == b.nyquistVelocity)
            for (q, m) in a.moments { #expect(Array(m.plane.samples) == b.moments[q].map { Array($0.plane.samples) }) }
        }
        // Still scanning (no end chunk): only the complete first cut.
        let partial = try NEXRADReader.read(chunks: Array(urls.prefix(3)))
        #expect(partial.sweeps.count == 1 && partial.attributes["droppedIncompleteSweeps"] == "1")
        let kept = try NEXRADReader.read(chunks: Array(urls.prefix(3)), options: .init(keepIncompleteSweeps: true))
        #expect(kept.sweeps.count == 2 && kept.sweeps[1].attributes["incomplete"] == "true" && kept.sweeps[1].rayCount == 2)
        // Only the metadata chunk: nothing to show yet.
        #expect(throws: NEXRADError.self) { try NEXRADReader.read(chunks: [urls[0]]) }
        // Memory variant.
        let fromData = try NEXRADReader.read(chunkData: TestVolume.chunks().map { Data($0.1) })
        #expect(fromData.sweeps.count == 2)
    }

    @Test func odimReaderHandsLevelIIOver() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("KTST20130520_200356_V06.gz")
        try Data(TestVolume.archive(gzip: true)).write(to: url)
        #expect(NEXRADReader.isLevelII(url: url))
        let volume = try ODIMReader.read(url: url, quantities: [.dbzh])
        #expect(volume.site.id == "ktst" && volume.sweeps.count == 2)
        #expect(Set(volume.sweeps.flatMap(\.moments.keys)) == [.dbzh])
        let fromData = try ODIMReader.read(data: Data(TestVolume.archive()))
        #expect(fromData.sweeps.count == 2)
        #expect(!NEXRADReader.isLevelII(data: Data("\u{89}HDF\r\n".utf8)))
    }

    @Test func names() {
        let a = NEXRADReader.parseArchiveFileName("KTLX20130520_200356_V06.gz")
        #expect(a?.icao == "KTLX" && a?.time == utc(2013, 5, 20, 20, 3, 56) && a?.version == "V06")
        #expect(NEXRADReader.parseArchiveFileName("KTLX19990503_233134.gz")?.version == nil)
        #expect(NEXRADReader.parseArchiveFileName("TDFW20261208_000334_V08")?.icao == "TDFW")
        #expect(NEXRADReader.parseArchiveFileName("KTLX20261208_000334_V06_MDM") == nil)
        #expect(NEXRADReader.parseArchiveFileName("KTLX20261208_000334_V06.001") == nil)
        #expect(NEXRADReader.parseArchiveFileName("KTLX20260231_000334_V06") == nil)
        #expect(NEXRADReader.parseArchiveFileName("ktlx20260201_000334_V06") == nil)
        let c = NEXRADReader.parseChunkName("20261209-005741-079-E")
        #expect(c?.volumeTime == utc(2026, 12, 9, 0, 57, 41) && c?.sequence == 79 && c?.kind == "E")
        #expect(NEXRADReader.parseChunkName("20261209-005741-079-X") == nil)
        #expect(NEXRADReader.parseChunkName("20261209-005741-000-S") == nil)
        #expect(NEXRADReader.quantity(forMoment: "SW ") == .wradh && NEXRADReader.quantity(forMoment: "RHO") == .rhohv)
        #expect(NEXRADReader.quantity(forMoment: "CFP") == .cfp && NEXRADReader.quantity(forMoment: "PHI") == .phidp)
    }

    @Test func rangeFoldedMasking() throws {
        let volume = try NEXRADReader.read(data: Data(TestVolume.archive()))
        let masked = volume.rangeFoldedAsNodata()
        let vel = try #require(masked.sweeps[1].moments[.vradh])
        #expect(vel.encoding.rangeFoldedCode == nil && vel.rangeFoldedCount == 0)
        #expect(vel.plane[0, 3] == MomentEncoding.nodataCode)
        #expect(vel.encoding.value(vel.plane[0, 1]) == -10)
        // Without the state, code 1 is a value (ODIM data).
        #expect(MomentEncoding(gain: 0.5, offset: -64.5).value(1) == -64)
        #expect(!MomentEncoding(gain: 0.5, offset: -64.5).isRangeFolded(1))
    }
}
