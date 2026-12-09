import Foundation
import Testing
@testable import RadarData

/// The Blosc decoder against frames written by the reference library (c-blosc 1.21.6 via ctypes, generator
/// `make_blosc.py` in the research scratchpad), the Zarr metadata reader against ARCO-ERA5's real `.zmetadata`
/// (trimmed), and the zip reader.
@Suite struct EnvironmentFormatTests {
    struct Case: Decodable {
        var name: String
        var raw: String
        var typesize: Int
        var cname: String
        var shuffle: Int
        var flags: Int
    }

    static func cases() throws -> [Case] {
        struct File: Decodable { var cases: [Case] }
        return try JSONDecoder().decode(File.self, from: DataFixtures.data("environment/blosc/cases.json")).cases
    }

    /// The uncompressed data the generator compressed (recomputed rather than stored).
    static func raw(_ kind: String) -> Data {
        var data = Data()
        switch kind {
        case "f32":
            for i in 0..<70_000 {
                let v = Float((250 + 30 * sin(Double(i) * 0.0013)).rounded()) + 0.25 * Float(i % 4)
                withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
        case "i64":
            for i in 0..<700 { withUnsafeBytes(of: Int64(1_000_000 + i).littleEndian) { data.append(contentsOf: $0) } }
        default:
            for i in 0..<3000 { data.append(UInt8(truncatingIfNeeded: (UInt64(i) &* 2_654_435_761) >> 13)) }
        }
        return data
    }

    static let names = ["lz4_shuffle_split", "lz4_shuffle_nosplit", "lz4_bitshuffle", "lz4_noshuffle", "lz4hc_shuffle", "zlib_shuffle",
                        "lz4_i64_shuffle", "lz4_i64_bitshuffle", "lz4_memcpy", "zstd_shuffle", "blosclz_shuffle"]

    @Test(arguments: names) func bloscFramesDecodeLikeTheReference(name: String) throws {
        let c = try #require(try Self.cases().first { $0.name == name })
        let frame = try DataFixtures.data("environment/blosc/\(name).blosc")
        let raw = Self.raw(c.raw)
        let header = try? Blosc.Header(frame)
        if c.cname == "zstd" || c.cname == "blosclz" {
            // Not built in: a clear error naming the codec, never garbage.
            #expect(header == nil)
            #expect(throws: EnvironmentError.self) { try Blosc.decompress(frame) }
            do {
                _ = try Blosc.decompress(frame)
            } catch {
                #expect(error.localizedDescription.contains(c.cname))
            }
            return
        }
        let h = try #require(header)
        #expect(Int(h.flags) == c.flags)
        #expect(h.typeSize == c.typesize)
        #expect(h.uncompressedSize == raw.count)
        let decoded = try Blosc.decompress(frame)
        #expect(decoded == raw)
        // Every block on its own, from its stored bytes only.
        let offsets = try Blosc.blockOffsets(frame, header: h)
        #expect(h.blockCount >= 1)
        var joined = Data()
        for k in 0..<h.blockCount {
            let r = Blosc.range(ofBlock: k, offsets: offsets, header: h)
            joined.append(try Blosc.decodeBlock(frame.subdata(in: r), index: k, header: h))
        }
        #expect(joined == raw)
    }

    @Test func multiBlockFramesWithLeftoverAreCovered() throws {
        // 280 000 bytes in 64 KB blocks: four full blocks and a 17 856-byte leftover (never split into streams).
        let split = try Blosc.Header(try DataFixtures.data("environment/blosc/lz4_shuffle_split.blosc"))
        #expect(split.blockSize == 65_536 && split.blockCount == 5 && split.size(ofBlock: 4) == 17_856)
        #expect(!split.dontSplit)
        let nosplit = try Blosc.Header(try DataFixtures.data("environment/blosc/lz4_shuffle_nosplit.blosc"))
        #expect(nosplit.dontSplit && nosplit.blockCount == 5)
        // Bitshuffle with a 188-element leftover block (not a multiple of 8): stored as is in format version 2.
        let bits = try Blosc.Header(try DataFixtures.data("environment/blosc/lz4_i64_bitshuffle.blosc"))
        #expect(bits.version == 2 && bits.bitShuffle && bits.blockCount == 3 && bits.size(ofBlock: 2) == 1504)
    }

    @Test func truncatedAndForeignFramesFailReadably() throws {
        let frame = try DataFixtures.data("environment/blosc/lz4_shuffle_split.blosc")
        #expect(throws: EnvironmentError.self) { try Blosc.decompress(frame.prefix(frame.count - 10)) }
        #expect(throws: EnvironmentError.self) { try Blosc.decodeBlock(Data([0, 0, 0, 0]), index: 0, header: try Blosc.Header(frame)) }
        #expect(throws: EnvironmentError.self) { try Blosc.decodeBlock(Data(), index: 99, header: try Blosc.Header(frame)) }
        #expect(throws: EnvironmentError.self) { try Blosc.Header(Data([1, 2, 3])) }
        var bad = frame
        bad[0] = 9   // not a Blosc 1 version
        #expect(throws: EnvironmentError.self) { try Blosc.Header(bad) }
    }

    @Test func realARCOChunkPrefix() throws {
        // The first 1 616 bytes of an ARCO-ERA5 pressure-level chunk, fetched 2026-12-09.
        let prefix = try DataFixtures.data("environment/zarr/arco_chunk_prefix.bin")
        let h = try Blosc.Header(prefix)
        #expect(h.codec == .lz4)
        #expect(h.byteShuffle && !h.bitShuffle)
        #expect(h.typeSize == 4)
        #expect(h.uncompressedSize == 37 * 721 * 1440 * 4)
        #expect(h.blockSize == 524_288)
        #expect(h.blockCount == 294)
        #expect(h.prefixSize == 1192)
        let offsets = try Blosc.blockOffsets(prefix, header: h)
        #expect(offsets.first == 1192)
        #expect(zip(offsets, offsets.dropFirst()).allSatisfy { $0 < $1 })
        #expect(Blosc.range(ofBlock: 293, offsets: offsets, header: h).upperBound == h.compressedSize)
    }

    // MARK: Zarr

    @Test func realARCOMetadata() throws {
        let store = try ZarrStore.parse(consolidated: DataFixtures.data("environment/zarr/arco_zmetadata_trimmed.json"))
        let t = try #require(store.arrays["temperature"])
        #expect(t.shape == [1_323_648, 37, 721, 1440])
        #expect(t.chunks == [1, 37, 721, 1440])
        #expect(t.scalar == .float32 && t.littleEndian)
        #expect(t.compressor == .blosc(codec: "lz4"))
        #expect(t.fillValue?.isNaN == true)
        #expect(t.dimensions == ["time", "level", "latitude", "longitude"])
        #expect(t.unsupported == nil)
        #expect(store.arrays["time"]?.units == "hours since 1900-01-01 00:00:00")
        #expect(store.arrays["time"]?.chunks == [67_706])
        // Element (hour, level 36, row 115, column 93) is in chunk (hour, 0, 0, 0).
        let located = try #require(t.locate([1_109_965, 36, 115, 93]))
        #expect(located.chunk == [1_109_965, 0, 0, 0])
        #expect(located.offset == (36 * 721 + 115) * 1440 + 93)
        #expect(t.key(located.chunk) == "1109965.0.0.0")
        #expect(t.locate([1_323_648, 0, 0, 0]) == nil)

        let availability = try ERA5Availability(attributes: store.attributes, checked: Date())
        #expect(EnvironmentFormatTestsSupport.hour(availability.start) == "1940-01-01 00Z")
        #expect(EnvironmentFormatTestsSupport.hour(availability.finalEnd) == "2026-08-31 23Z")
        #expect(EnvironmentFormatTestsSupport.hour(availability.preliminaryEnd) == "2026-12-03 23Z")
        #expect(availability.lastUpdated != nil)
    }

    @Test func zarrFeaturesThisReaderRefuses() throws {
        func array(_ extra: [String: Any]) throws -> ZarrArray {
            var z: [String: Any] = ["shape": [10, 4], "chunks": [5, 4], "dtype": "<f4", "order": "C", "fill_value": "NaN",
                                    "compressor": NSNull(), "filters": NSNull(), "zarr_format": 2]
            for (k, v) in extra { z[k] = v }
            return try ZarrArray(name: "x", zarray: z, zattrs: ["scale_factor": 0.5, "add_offset": 10])
        }
        #expect(try array([:]).unsupported == nil)
        #expect(try array(["order": "F"]).unsupported?.contains("order 'F'") == true)
        #expect(try array(["filters": [["id": "delta"]]]).unsupported?.contains("filters") == true)
        #expect(try array(["compressor": ["id": "zstd"]]).unsupported?.contains("zstd") == true)
        #expect(try array(["dtype": "|S8"]).unsupported?.contains("dtype") == true)
        #expect(throws: EnvironmentError.self) { try array(["order": "F"]).decompress(Data(count: 80)) }
        #expect(throws: EnvironmentError.self) { try array(["shape": [10], "chunks": [5, 4]]) }
        #expect(throws: EnvironmentError.self) { try array(["chunks": [0, 4]]) }

        // Big-endian int16 with scale/offset and a fill value; dimension separator "/".
        let be = try array(["dtype": ">i2", "fill_value": -32768, "dimension_separator": "/"])
        #expect(be.key([1, 0]) == "1/0")
        let bytes: [UInt8] = [0x00, 0x04, 0x80, 0x00, 0xFF, 0xFE]   // 4, fill, -2
        bytes.withUnsafeBytes { raw in
            #expect(be.value(raw, at: 0) == 12)          // 4 × 0.5 + 10
            #expect(be.value(raw, at: 1).isNaN)          // fill value
            #expect(be.value(raw, at: 2) == 9)           // −2 × 0.5 + 10
            #expect(be.value(raw, at: 3).isNaN)          // out of range
        }
    }

    // MARK: Zip

    @Test func zipReaderStreamsLinesAndStopsEarly() throws {
        let zip = DataFixtures.url("environment/igra/FIM00002935-data.txt.zip")
        let entry = try ZipArchive.firstEntry(zip)
        #expect(entry.name == "FIM00002935-data.txt")
        #expect(entry.method == 8)
        var lines = 0, headers = 0
        try ZipArchive.inflateLines(zip, entry: entry) { line in
            lines += 1
            if line.first == UInt8(ascii: "#") { headers += 1 }
            return true
        }
        #expect(headers == 10)
        #expect(lines > 500)
        var seen = 0
        try ZipArchive.inflateLines(zip, entry: entry) { _ in
            seen += 1
            return seen < 5
        }
        #expect(seen == 5)
        #expect(throws: (any Error).self) { try ZipArchive.firstEntry(DataFixtures.url("environment/igra/igra2-station-list.txt")) }
    }
}

enum EnvironmentFormatTestsSupport {
    static func hour(_ date: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour], from: date)
        return String(format: "%04d-%02d-%02d %02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0)
    }
}
