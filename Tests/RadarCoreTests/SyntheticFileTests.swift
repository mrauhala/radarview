import CDeflate
import CHDF5
import Foundation
import RadarCore
import Testing

/// Synthetic ODIM files written with libhdf5 to exercise what the fixtures do not: big-endian and
/// contiguous datasets, shuffle, int8/uint32/float32 samples, unallocated chunks, chunks stored with the
/// filter skipped, variable-length and Latin-1 string attributes, int32/float32 attributes, missing
/// `nrays`/`nbins`, non-contiguous `datasetN` numbering, alias duplicates and corrupt chunks.
@Suite("Synthetic ODIM files")
struct SyntheticFileTests {

    // MARK: Writing (call under HDF5ReferenceReader.withLibraryLock)

    struct WriteError: Error { var what: String }

    private static func check(_ status: herr_t, _ what: String) throws {
        if status < 0 { throw WriteError(what: what) }
    }

    private static func create(_ make: @autoclosure () -> hid_t, _ what: String) throws -> hid_t {
        let id = make()
        if id < 0 { throw WriteError(what: what) }
        return id
    }

    private static func group(_ parent: hid_t, _ name: String, _ body: (hid_t) throws -> Void) throws {
        let id = try create(H5Gcreate2(parent, name, 0, 0, 0), "group \(name)")
        defer { H5Gclose(id) }
        try body(id)
    }

    private static func attribute<T>(_ location: hid_t, _ name: String, type: hid_t, memoryType: hid_t,
                                     _ values: [T]) throws {
        var dims = [hsize_t(values.count)]
        let space = try create(values.count == 1 ? H5Screate(H5S_SCALAR) : H5Screate_simple(1, &dims, nil), "space")
        defer { H5Sclose(space) }
        let attribute = try create(H5Acreate2(location, name, type, space, 0, 0), "attribute \(name)")
        defer { H5Aclose(attribute) }
        try values.withUnsafeBytes { try check(H5Awrite(attribute, memoryType, $0.baseAddress), "write \(name)") }
    }

    private static func number(_ location: hid_t, _ name: String, _ value: Double) throws {
        try attribute(location, name, type: rv_h5t_ieee_f64le(), memoryType: rv_h5t_native_double(), [value])
    }

    private static func float(_ location: hid_t, _ name: String, _ value: Float) throws {
        try attribute(location, name, type: rv_h5t_ieee_f32le(), memoryType: rv_h5t_native_float(), [value])
    }

    private static func int32(_ location: hid_t, _ name: String, _ value: Int32) throws {
        try attribute(location, name, type: rv_h5t_std_i32le(), memoryType: rv_h5t_native_int32(), [value])
    }

    private static func numbers(_ location: hid_t, _ name: String, _ values: [Double]) throws {
        try attribute(location, name, type: rv_h5t_ieee_f64le(), memoryType: rv_h5t_native_double(), values)
    }

    /// Fixed-length, NUL-terminated string attribute holding raw bytes (declared ASCII).
    private static func fixedString(_ location: hid_t, _ name: String, _ bytes: [UInt8]) throws {
        let type = try create(H5Tcopy(rv_h5t_c_s1()), "string type")
        defer { H5Tclose(type) }
        try check(H5Tset_size(type, bytes.count + 1), "set size")
        try check(H5Tset_strpad(type, H5T_STR_NULLTERM), "set pad")
        let space = try create(H5Screate(H5S_SCALAR), "space")
        defer { H5Sclose(space) }
        let attribute = try create(H5Acreate2(location, name, type, space, 0, 0), "attribute \(name)")
        defer { H5Aclose(attribute) }
        try (bytes + [0]).withUnsafeBytes { try check(H5Awrite(attribute, type, $0.baseAddress), "write \(name)") }
    }

    private static func string(_ location: hid_t, _ name: String, _ value: String) throws {
        try fixedString(location, name, Array(value.utf8))
    }

    /// Variable-length UTF-8 string attribute.
    private static func variableString(_ location: hid_t, _ name: String, _ value: String) throws {
        let type = try create(H5Tcopy(rv_h5t_c_s1()), "string type")
        defer { H5Tclose(type) }
        try check(H5Tset_size(type, rv_h5t_variable()), "set size")
        try check(H5Tset_cset(type, H5T_CSET_UTF8), "set cset")
        let space = try create(H5Screate(H5S_SCALAR), "space")
        defer { H5Sclose(space) }
        let attribute = try create(H5Acreate2(location, name, type, space, 0, 0), "attribute \(name)")
        defer { H5Aclose(attribute) }
        try value.withCString { pointer in
            var pointers: [UnsafePointer<CChar>?] = [pointer]
            try pointers.withUnsafeMutableBytes { try check(H5Awrite(attribute, type, $0.baseAddress), "write \(name)") }
        }
    }

    struct Layout {
        var chunk: (Int, Int)? = nil
        var shuffle = false
        var deflate = false
        var writtenRays: Int? = nil              // write only the first rays (leaves chunks unallocated)
        var fill: Double? = nil
    }

    /// Creates `<location>/data` (rays × bins) and writes `values` (memory type `memoryType`).
    @discardableResult
    private static func dataset<T>(_ location: hid_t, fileType: hid_t, memoryType: hid_t, rays: Int, bins: Int,
                                   _ values: [T], layout: Layout = Layout(), write: Bool = true) throws -> hid_t {
        let dcpl = try create(H5Pcreate(rv_h5p_dataset_create()), "dcpl")
        defer { H5Pclose(dcpl) }
        if let chunk = layout.chunk {
            var dims = [hsize_t(chunk.0), hsize_t(chunk.1)]
            try check(H5Pset_chunk(dcpl, 2, &dims), "chunk")
            if layout.shuffle { try check(H5Pset_shuffle(dcpl), "shuffle") }
            if layout.deflate { try check(H5Pset_deflate(dcpl, 6), "deflate") }
        }
        if var fill = layout.fill {
            try check(H5Pset_fill_value(dcpl, rv_h5t_native_double(), &fill), "fill")
        }
        var dims = [hsize_t(rays), hsize_t(bins)]
        let space = try create(H5Screate_simple(2, &dims, nil), "space")
        defer { H5Sclose(space) }
        let dataset = try create(H5Dcreate2(location, "data", fileType, space, 0, dcpl, 0), "dataset")
        guard write else { return dataset }
        defer { H5Dclose(dataset) }
        let written = layout.writtenRays ?? rays
        var count = [hsize_t(written), hsize_t(bins)]
        var start: [hsize_t] = [0, 0]
        let memorySpace = try create(H5Screate_simple(2, &count, nil), "memory space")
        defer { H5Sclose(memorySpace) }
        try check(H5Sselect_hyperslab(space, H5S_SELECT_SET, &start, nil, &count, nil), "select")
        try values.withUnsafeBytes {
            try check(H5Dwrite(dataset, memoryType, memorySpace, space, 0, $0.baseAddress), "write data")
        }
        return -1
    }

    private static func what(_ location: hid_t, quantity: String, gain: Double, offset: Double,
                             nodata: Double?, undetect: Double?) throws {
        try group(location, "what") { what in
            try string(what, "quantity", quantity)
            try number(what, "gain", gain)
            try number(what, "offset", offset)
            if let nodata { try number(what, "nodata", nodata) }
            if let undetect { try number(what, "undetect", undetect) }
        }
    }

    private static func zlib(_ bytes: [UInt8]) throws -> [UInt8] {
        guard let compressor = libdeflate_alloc_compressor(6) else { throw WriteError(what: "compressor") }
        defer { libdeflate_free_compressor(compressor) }
        var output = [UInt8](repeating: 0, count: libdeflate_zlib_compress_bound(compressor, bytes.count))
        let size = bytes.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { out in
                libdeflate_zlib_compress(compressor, input.baseAddress, input.count, out.baseAddress, out.count)
            }
        }
        guard size > 0 else { throw WriteError(what: "compress") }
        return Array(output.prefix(size))
    }

    private static func writeChunk(_ dataset: hid_t, offset: (Int, Int), filterMask: UInt32, _ bytes: [UInt8]) throws {
        var position = [hsize_t(offset.0), hsize_t(offset.1)]
        try bytes.withUnsafeBytes {
            try check(H5Dwrite_chunk(dataset, 0, filterMask, &position, $0.count, $0.baseAddress), "write chunk")
        }
    }

    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
        mutating func uniform(_ range: ClosedRange<Double>) -> Double {
            range.lowerBound + Double(next() % 1_000_000) / 1_000_000 * (range.upperBound - range.lowerBound)
        }
    }

    static let rays = 36, bins = 50

    /// The synthetic volume; see the suite comment.
    private static func writeVolume(_ path: String) throws {
        try HDF5ReferenceReader.withLibraryLock {
            let file = try create(H5Fcreate(path, rv_h5f_acc_trunc(), 0, 0), "file")
            defer { H5Fclose(file) }
            var random = Generator(state: 0x9E3779B97F4A7C15)
            let n = rays * bins

            try variableString(file, "Conventions", "ODIM_H5/V2_4")
            try group(file, "what") { what in
                try string(what, "object", "PVOL")
                try string(what, "date", "20261208")
                try variableString(what, "time", "120000")
                try fixedString(what, "source", Array("NOD:sesml,PLC:Sm".utf8) + [0xE5] + Array("land,WMO:02999".utf8))
            }
            try group(file, "where") { place in
                try float(place, "lat", 57.5)
                try float(place, "lon", 14.25)
                try int32(place, "height", 120)
            }
            try group(file, "how") { how in
                try float(how, "beamwidth", 1)
                try number(how, "wavelength", 5.3)
            }

            try group(file, "dataset1") { sweep in
                try group(sweep, "where") { place in
                    try float(place, "elangle", 0.5)
                    try int32(place, "rscale", 250)
                    try number(place, "rstart", 0.125)
                    try int32(place, "a1gate", 3)
                }
                try group(sweep, "how") { how in
                    try number(how, "astart", 0.5)
                    try float(how, "NI", 12.5)
                    try number(how, "pulsewidth", 8e-7)
                }
                try group(sweep, "what") { what in
                    try string(what, "startdate", "20261208")
                    try string(what, "starttime", "120001")
                    try variableString(what, "enddate", "20261208")
                    try variableString(what, "endtime", "120031")
                }
                // uint16 big-endian, contiguous → read through libhdf5.
                try group(sweep, "data1") { data in
                    try what(data, quantity: "DBZH", gain: 0.5, offset: -32, nodata: 65535, undetect: 0)
                    let values = (0..<n).map { i -> UInt16 in i % 17 == 0 ? 65535 : i % 13 == 0 ? 0 : UInt16(random.next() % 65535) }
                    try dataset(data, fileType: rv_h5t_std_u16be(), memoryType: rv_h5t_native_uint16(), rays: rays, bins: bins, values)
                }
                // float32, shuffle + deflate, edge chunks → read through libhdf5, requantised.
                try group(sweep, "data2") { data in
                    try what(data, quantity: "VRAD", gain: 1, offset: 0, nodata: -9999, undetect: -9998)
                    let values = (0..<n).map { i -> Float in
                        i % 19 == 0 ? -9999 : i % 23 == 0 ? -9998 : i == 77 ? .nan : Float(random.uniform(-30...30))
                    }
                    try dataset(data, fileType: rv_h5t_ieee_f32le(), memoryType: rv_h5t_native_float(), rays: rays, bins: bins,
                                values, layout: Layout(chunk: (12, 20), shuffle: true, deflate: true))
                }
                // int8, deflate only → direct chunk path, shifted by +127.
                try group(sweep, "data3") { data in
                    try what(data, quantity: "ZDR", gain: 0.1, offset: 0, nodata: -128, undetect: -127)
                    let values = (0..<n).map { _ in Int8(truncatingIfNeeded: random.next()) }
                    try dataset(data, fileType: rv_h5t_std_i8le(), memoryType: rv_h5t_native_int8(), rays: rays, bins: bins,
                                values, layout: Layout(chunk: (rays, bins), deflate: true))
                }
                // uint32 contiguous → data-dependent exact shift.
                try group(sweep, "data4") { data in
                    try what(data, quantity: "WRAD", gain: 0.001, offset: -100, nodata: 4_294_967_295, undetect: 0)
                    let values = (0..<n).map { i -> UInt32 in i % 11 == 0 ? 4_294_967_295 : i % 7 == 0 ? 0 : 100_000 + UInt32(random.next() % 50_000) }
                    try dataset(data, fileType: rv_h5t_std_u32le(), memoryType: rv_h5t_native_uint32(), rays: rays, bins: bins, values)
                }
                // Alias duplicate of data2 (VRAD → VRADH): must be ignored.
                try group(sweep, "data5") { data in
                    try what(data, quantity: "VRADH", gain: 1, offset: 0, nodata: 255, undetect: 0)
                    try dataset(data, fileType: rv_h5t_std_i8le(), memoryType: rv_h5t_native_int8(), rays: rays, bins: bins,
                                [Int8](repeating: 7, count: n))
                }
                // float64 with only the first 12 rays written: unallocated chunks hold the fill value.
                try group(sweep, "data6") { data in
                    try what(data, quantity: "KDP", gain: 1, offset: 0, nodata: nil, undetect: nil)
                    let values = (0..<(12 * bins)).map { _ in random.uniform(-2...8) }
                    try dataset(data, fileType: rv_h5t_ieee_f64le(), memoryType: rv_h5t_native_double(), rays: rays, bins: bins,
                                values, layout: Layout(chunk: (12, 25), deflate: true, writtenRays: 12, fill: -1))
                }
                // uint16 in two chunks written directly: one compressed, one with deflate skipped (mask 1).
                try group(sweep, "data7") { data in
                    try what(data, quantity: "RHOHV", gain: 1.0 / 65533, offset: 0, nodata: 65535, undetect: 0)
                    let dataset = try dataset(data, fileType: rv_h5t_std_u16le(), memoryType: rv_h5t_native_uint16(),
                                              rays: rays, bins: bins, [UInt16](), layout: Layout(chunk: (18, bins), deflate: true),
                                              write: false)
                    defer { H5Dclose(dataset) }
                    for (index, mask) in [(0, UInt32(0)), (1, UInt32(1))] {
                        let samples = (0..<(18 * bins)).map { _ in UInt16(random.next() % 65536) }
                        let bytes = samples.withUnsafeBytes { Array($0) }
                        try writeChunk(dataset, offset: (index * 18, 0), filterMask: mask, mask == 0 ? zlib(bytes) : bytes)
                    }
                }
                // Quality groups are ignored.
                try group(sweep, "quality1") { quality in
                    try what(quality, quantity: "QIND", gain: 1, offset: 0, nodata: nil, undetect: nil)
                    try dataset(quality, fileType: rv_h5t_std_i8le(), memoryType: rv_h5t_native_int8(), rays: rays, bins: bins,
                                [Int8](repeating: 1, count: n))
                }
            }

            // Non-contiguous numbering: dataset3 (no dataset2), data2 (no data1).
            try group(file, "dataset3") { sweep in
                try group(sweep, "where") { place in
                    try number(place, "elangle", 1.5)
                    try int32(place, "nrays", Int32(rays))
                    try int32(place, "nbins", Int32(bins))
                    try number(place, "rscale", 500)
                    try number(place, "rstart", 0)
                }
                try group(sweep, "how") { how in
                    try numbers(how, "startazA", (0..<rays).map { Double($0 * 10) - 5 + 360 })
                    try numbers(how, "stopazA", (0..<rays).map { Double($0 * 10) + 5 })
                }
                try group(sweep, "data2") { data in
                    try what(data, quantity: "DBZH", gain: 0.5, offset: -32, nodata: 255, undetect: 0)
                    let values = (0..<n).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                    try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(), rays: rays, bins: bins,
                                values, layout: Layout(chunk: (rays, bins), deflate: true))
                }
            }
        }
    }

    /// A one-sweep file whose only chunk is `chunk` (stored as-is with filter mask 0).
    /// `goodVelocity`: a second, intact moment (VRADH) beside the DBZH chunk.
    private static func writeSingleChunkFile(_ path: String, chunk: [UInt8], goodVelocity: Bool = false) throws {
        try HDF5ReferenceReader.withLibraryLock {
            let file = try create(H5Fcreate(path, rv_h5f_acc_trunc(), 0, 0), "file")
            defer { H5Fclose(file) }
            try group(file, "what") { what in
                try string(what, "date", "20261208")
                try string(what, "time", "120000")
                try string(what, "source", "NOD:xxtst")
            }
            try group(file, "where") { place in
                try number(place, "lat", 60)
                try number(place, "lon", 25)
            }
            try group(file, "dataset1") { sweep in
                try group(sweep, "where") { place in
                    try number(place, "elangle", 0.5)
                    try number(place, "rscale", 500)
                }
                try group(sweep, "data1") { data in
                    try what(data, quantity: "DBZH", gain: 0.01, offset: -327.68, nodata: 65535, undetect: 0)
                    let dataset = try dataset(data, fileType: rv_h5t_std_u16le(), memoryType: rv_h5t_native_uint16(),
                                              rays: rays, bins: bins, [UInt16](), layout: Layout(chunk: (rays, bins), deflate: true),
                                              write: false)
                    defer { H5Dclose(dataset) }
                    try writeChunk(dataset, offset: (0, 0), filterMask: 0, chunk)
                }
                if goodVelocity {
                    try group(sweep, "data2") { data in
                        try what(data, quantity: "VRADH", gain: 0.5, offset: -64, nodata: 255, undetect: 0)
                        try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(), rays: rays, bins: bins,
                                    [UInt8](repeating: 140, count: rays * bins))
                    }
                }
            }
        }
    }

    /// FMI-2009-style fill rays (see `ODIMFillRays`), 12 declared rays × 20 bins:
    /// - dataset1 (measured azimuths): real rays at even indices; rays 1, 3, 5, 7, 9 repeat the azimuth of the ray
    ///   before them with VRADH raw 255 (nodata = undetect = 0) and TH/DBZH/WRADH raw 255 (= nodata); ray 11
    ///   also has VRADH 255 throughout but DBZH has echo, so it is data. `a1gate` = 3 (a fill ray).
    /// - dataset2 (uniform azimuths, no per-ray angles): ray 4 is fill: stays, VRADH blanked.
    /// - dataset3: VRADH only (no reflectivity to vouch): ray 2 at raw 255 stays as it is.
    static let fillRays = [1, 3, 5, 7, 9]
    private static func writeFillRayFile(_ path: String) throws {
        try HDF5ReferenceReader.withLibraryLock {
            let file = try create(H5Fcreate(path, rv_h5f_acc_trunc(), 0, 0), "file")
            defer { H5Fclose(file) }
            var random = Generator(state: 0xD1B54A32D192ED03)
            let rays = 12, bins = 20, n = rays * bins
            try group(file, "what") { what in
                try string(what, "date", "20090628")
                try string(what, "time", "145500")
                try string(what, "source", "NOD:fikuo")
            }
            try group(file, "where") { place in
                try number(place, "lat", 62.86)
                try number(place, "lon", 27.38)
            }
            func sweep(_ name: String, measured: Bool, reflectivity: Bool, fill: [Int], saturatedWithEcho: [Int]) throws {
                try group(file, name) { sweep in
                    try group(sweep, "where") { place in
                        try number(place, "elangle", 0.3)
                        try int32(place, "nrays", Int32(rays))
                        try int32(place, "nbins", Int32(bins))
                        try number(place, "rscale", 125)
                        try int32(place, "a1gate", 3)
                    }
                    try group(sweep, "how") { how in
                        try number(how, "NI", 35.91)
                        if measured {
                            // Real ray 2k at 60k°; ray 2k+1 repeats it.
                            try numbers(how, "startazA", (0..<rays).map { Double($0 / 2) * 60 })
                            try numbers(how, "stopazA", (0..<rays).map { Double($0 / 2) * 60 + 50 })
                        }
                    }
                    func plane(nodataRays: [Int], value: (Int) -> UInt8) -> [UInt8] {
                        (0..<n).map { i in nodataRays.contains(i / bins) ? 255 : value(i) }
                    }
                    let fillAndSaturated = fill + saturatedWithEcho
                    var index = 1
                    if reflectivity {
                        for q in ["TH", "DBZH"] {
                            try group(sweep, "data\(index)") { data in
                                try what(data, quantity: q, gain: 0.5, offset: -32, nodata: 255, undetect: 0)
                                let values = plane(nodataRays: fill) { _ in UInt8(1 + random.next() % 250) }
                                try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(),
                                            rays: rays, bins: bins, values, layout: Layout(chunk: (rays, bins), deflate: true))
                            }
                            index += 1
                        }
                    }
                    try group(sweep, "data\(index)") { data in
                        try what(data, quantity: "VRADH", gain: 0.282756, offset: -36.1928, nodata: 0, undetect: 0)
                        let values = plane(nodataRays: fillAndSaturated) { _ in UInt8(1 + random.next() % 250) }
                        try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(),
                                    rays: rays, bins: bins, values, layout: Layout(chunk: (rays, bins), deflate: true))
                    }
                    index += 1
                    if reflectivity {
                        try group(sweep, "data\(index)") { data in
                            try what(data, quantity: "WRADH", gain: 0.0467578, offset: 0, nodata: 255, undetect: 0)
                            let values = plane(nodataRays: fill) { _ in UInt8(1 + random.next() % 250) }
                            try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(),
                                        rays: rays, bins: bins, values, layout: Layout(chunk: (rays, bins), deflate: true))
                        }
                    }
                }
            }
            try sweep("dataset1", measured: true, reflectivity: true, fill: fillRays, saturatedWithEcho: [11])
            try sweep("dataset2", measured: false, reflectivity: true, fill: [4], saturatedWithEcho: [])
            try sweep("dataset3", measured: true, reflectivity: false, fill: [], saturatedWithEcho: [2])
        }
    }

    private static func scratchFile(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RadarCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }

    // MARK: Tests

    @Test func syntheticVolume() throws {
        let url = try Self.scratchFile("synthetic.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeVolume(url.path)

        let volume = try ODIMReader.read(url: url)
        #expect(volume.conventions == "ODIM_H5/V2_4")                 // variable-length string
        #expect(volume.nominalTime == utc(2026, 12, 8, 12, 0))
        #expect(volume.site.id == "sesml")
        #expect(volume.site.name == "Småland")                         // Latin-1 byte decoded leniently
        #expect(volume.site.latitude == 57.5 && volume.site.longitude == 14.25 && volume.site.height == 120)
        #expect(volume.beamWidthH == 1 && volume.beamWidthV == 1 && volume.wavelength == 5.3)
        #expect(volume.sweeps.map(\.sourceIndex) == [1, 3])

        let first = volume.sweeps[0]
        #expect(first.rayCount == Self.rays && first.binCount == Self.bins)   // from the data: no nrays/nbins
        #expect(first.elevation == 0.5 && first.rangeStep == 250 && first.rangeStart == 125)
        #expect(first.firstRayIndex == 3)
        #expect(first.nyquistVelocity == 12.5)
        #expect(approx(first.pulseWidth, 0.8, 1e-9))
        #expect(first.startTime == utc(2026, 12, 8, 12, 0, 1) && first.endTime == utc(2026, 12, 8, 12, 0, 31))
        #expect(!first.hasMeasuredAzimuths)
        #expect(first.azimuthStart[0] == 0.5 && first.azimuthStop[0] == 10.5 && first.azimuthStop[35] == 0.5)

        #expect(Set(first.moments.keys.map(\.name)) == ["DBZH", "VRADH", "ZDR", "WRADH", "KDP", "RHOHV"])
        #expect(first.moments[.vradh]?.sourceName == "VRAD")
        let types = first.moments.mapValues(\.sourceEncoding.dataType)
        #expect(types[.dbzh] == "uint16" && types[.vradh] == "float32" && types[.zdr] == "int8")
        #expect(types[Quantity("WRADH")] == "uint32" && types[.kdp] == "float64" && types[.rhohv] == "uint16")
        let zdr = try #require(first.moments[.zdr])
        #expect(zdr.encoding.gain == 0.1 && approx(zdr.encoding.offset, -12.7, 1e-12))   // int8 shifted by +127

        for sweep in volume.sweeps {
            for moment in sweep.moments.values {
                let check = try checkMomentAgainstReference(url: url, sweep: sweep, moment: moment)
                #expect(check.mismatches.isEmpty, "\(check.mismatches)")
                #expect(check.checked == Self.rays * Self.bins)
            }
        }

        let second = volume.sweeps[1]
        #expect(second.elevation == 1.5 && second.moments.keys.map(\.name) == ["DBZH"])
        #expect(second.hasMeasuredAzimuths && second.azimuthStart[0] == 355 && second.azimuthStop[0] == 5)

        let (metadata, quantities) = try ODIMReader.readMetadata(url: url)
        #expect(quantities == [[.dbzh, .vradh, .zdr, .wradh, .kdp, .rhohv], [.dbzh]])
        #expect(metadata.sweeps.map(\.binCount) == [Self.bins, Self.bins])

        let fromData = try ODIMReader.read(data: try Data(contentsOf: url), quantities: [.kdp])
        #expect(fromData.quantities == [.kdp])
        let kdpFromData = try #require(fromData.sweeps[0].moments[.kdp])
        let kdpFromFile = try #require(first.moments[.kdp])
        #expect(Array(kdpFromData.plane.samples) == Array(kdpFromFile.plane.samples))
    }

    @Test func fillRaysAreDroppedOrBlanked() throws {
        let url = try Self.scratchFile("fill.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeFillRayFile(url.path)

        let raw = try ODIMReader.read(url: url, fillRays: .keep)
        #expect(raw.sweeps.map(\.rayCount) == [12, 12, 12])
        let rawV = try #require(raw.sweeps[0].moments[.vradh])
        #expect(abs((rawV.encoding.value(rawV.plane[1, 0]) ?? 0) - 35.91) < 0.01)   // +NI, as the file says

        let volume = try ODIMReader.read(url: url)
        // dataset1: the five fill rays are dropped from every moment and per-ray array.
        let s = volume.sweeps[0]
        let kept = (0..<12).filter { !Self.fillRays.contains($0) }      // 0, 2, 4, 6, 8, 10, 11
        #expect(s.rayCount == kept.count)
        #expect(s.azimuthStart == kept.map { Float($0 / 2) * 60 })
        #expect(s.azimuthStop.count == kept.count)
        #expect(s.firstRayIndex == 2)                                   // a1gate 3 was fill: next kept ray (4)
        for (q, m) in s.moments {
            let source = try #require(raw.sweeps[0].moments[q])
            #expect(m.plane.rays == kept.count && m.plane.bins == 20)
            for (k, r) in kept.enumerated() {
                #expect((0..<20).allSatisfy { m.plane[k, $0] == source.plane[r, $0] }, "\(q) ray \(r)")
            }
        }
        // Ray 11 (VRADH 255 throughout, but DBZH has echo) is data and stays as it is.
        let v = try #require(s.moments[.vradh])
        #expect((0..<20).allSatisfy { v.plane[kept.count - 1, $0] == rawV.plane[11, $0] })
        #expect(s.attributes["fill_rays"]?.hasPrefix("5 of 12 dropped: VRADH") == true)

        // dataset2 (uniform azimuths): the ray stays, its VRADH becomes nodata, nothing else changes.
        let u = volume.sweeps[1]
        #expect(u.rayCount == 12 && !u.hasMeasuredAzimuths)
        let uv = try #require(u.moments[.vradh])
        #expect((0..<20).allSatisfy { uv.plane[4, $0] == MomentEncoding.nodataCode })
        let rawU = try #require(raw.sweeps[1].moments[.vradh])
        for r in 0..<12 where r != 4 { #expect((0..<20).allSatisfy { uv.plane[r, $0] == rawU.plane[r, $0] }) }
        #expect(u.attributes["fill_rays"]?.hasPrefix("1 of 12 set to nodata") == true)

        // dataset3: no reflectivity to vouch: untouched.
        #expect(volume.sweeps[2].rayCount == 12 && volume.sweeps[2].attributes["fill_rays"] == nil)
        let w = try #require(volume.sweeps[2].moments[.vradh]), rawW = try #require(raw.sweeps[2].moments[.vradh])
        #expect(Array(w.plane.samples) == Array(rawW.plane.samples))

        // A read restricted to VRADH still checks against TH/DBZH (loaded, not returned): same rays.
        let restricted = try ODIMReader.read(url: url, quantities: [.vradh])
        #expect(restricted.quantities == [.vradh])
        #expect(restricted.sweeps.map(\.rayCount) == volume.sweeps.map(\.rayCount))
        let rv = try #require(restricted.sweeps[0].moments[.vradh])
        #expect(Array(rv.plane.samples) == Array(v.plane.samples))
    }

    @Test func shortChunkIsCorruptData() throws {
        let url = try Self.scratchFile("short.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeSingleChunkFile(url.path, chunk: try Self.zlib([UInt8](repeating: 3, count: 100)))
        do {
            _ = try ODIMReader.read(url: url)
            Issue.record("short chunk accepted")
        } catch let error as ODIMError {
            guard case .corruptData(let path, _) = error else { Issue.record("unexpected \(error)"); return }
            #expect(path == "/dataset1/data1/data")
        }
        // Metadata does not touch the samples.
        #expect(try ODIMReader.readMetadata(url: url).volume.sweeps.count == 1)
    }

    @Test func oversizedChunkIsRejectedBeforeReading() throws {
        let url = try Self.scratchFile("oversized.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeSingleChunkFile(url.path, chunk: [UInt8](repeating: 0x55, count: 64 * 1024))
        do {
            _ = try ODIMReader.read(url: url)
            Issue.record("oversized chunk accepted")
        } catch let error as ODIMError {
            guard case .invalidLayout(let path, _) = error else { Issue.record("unexpected \(error)"); return }
            #expect(path == "/dataset1/data1/data")
        }
    }

    /// Regression: one undecodable dataset (here DBZH's corrupt chunk) made the whole file unreadable, losing the
    /// intact VRADH beside it. The moment is left out and the problem recorded on the sweep.
    @Test func oneCorruptMomentLeavesTheOthers() throws {
        let url = try Self.scratchFile("onebad.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeSingleChunkFile(url.path, chunk: [UInt8](repeating: 0x55, count: 1000), goodVelocity: true)
        let volume = try ODIMReader.read(url: url)
        let sweep = try #require(volume.sweeps.first)
        #expect(sweep.moments[.dbzh] == nil)
        let v = try #require(sweep.moments[.vradh])
        #expect(v.encoding.value(v.plane[0, 0]).map { abs($0 - 6) < 1e-9 } == true)
        let note = try #require(sweep.attributes[ODIMReader.undecodableAttribute])
        #expect(note.hasPrefix("DBZH (") && note.contains("/dataset1/data1/data"))
    }

    @Test func garbageChunkIsCorruptData() throws {
        let url = try Self.scratchFile("garbage.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeSingleChunkFile(url.path, chunk: [UInt8](repeating: 0x55, count: 1000))
        #expect(throws: ODIMError.self) { try ODIMReader.read(url: url) }
    }

    /// A one-sweep file with a float32 VRADH of `gain` and `values`, plus a sane uint8 DBZH.
    private static func writeFloatFile(_ path: String, gain: Double, values: [Float]) throws {
        try HDF5ReferenceReader.withLibraryLock {
            let file = try create(H5Fcreate(path, rv_h5f_acc_trunc(), 0, 0), "file")
            defer { H5Fclose(file) }
            try group(file, "what") { what in
                try string(what, "date", "20261208")
                try string(what, "time", "120000")
                try string(what, "source", "NOD:xxtst")
            }
            try group(file, "where") { place in
                try number(place, "lat", 60)
                try number(place, "lon", 25)
            }
            try group(file, "dataset1") { sweep in
                try group(sweep, "where") { place in
                    try number(place, "elangle", 0.5)
                    try number(place, "rscale", 500)
                }
                try group(sweep, "data1") { data in
                    try what(data, quantity: "VRADH", gain: gain, offset: 0, nodata: nil, undetect: nil)
                    try dataset(data, fileType: rv_h5t_ieee_f32le(), memoryType: rv_h5t_native_float(), rays: rays, bins: bins, values)
                }
                try group(sweep, "data2") { data in
                    try what(data, quantity: "DBZH", gain: 0.5, offset: -32, nodata: 255, undetect: 0)
                    try dataset(data, fileType: rv_h5t_std_u8le(), memoryType: rv_h5t_native_uint8(), rays: rays, bins: bins,
                                [UInt8](repeating: 100, count: rays * bins))
                }
            }
        }
    }

    /// Regression: a float dataset whose gain overflows the physical range (gain 1e300, raw 0 and 1e10) gave the
    /// requantisation a NaN offset, and `UInt16(NaN)` trapped. The gates become nodata instead.
    @Test func overflowingGainDoesNotTrap() throws {
        let url = try Self.scratchFile("gain.h5")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Self.writeFloatFile(url.path, gain: 1e300, values: (0..<(Self.rays * Self.bins)).map { $0 % 2 == 0 ? 0 : 1e10 })
        let volume = try ODIMReader.read(url: url)
        #expect(volume.sweeps.count == 1 && volume.sweeps[0].moments[.dbzh] != nil)
    }
}
