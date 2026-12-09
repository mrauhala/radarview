import Foundation
import RadarCore

/// One array of a Zarr v2 store, from its `.zarray` and `.zattrs`: exactly the features the environment readers
/// need. Unsupported features (F order, filters, compressors other than Blosc/zlib/none, non-numeric dtypes) are
/// reported with a clear `EnvironmentError.unsupportedFormat` when the array is used, not silently misread.
struct ZarrArray: Sendable, Hashable {
    enum Scalar: String, Sendable, Hashable {
        case float32 = "f4", float64 = "f8", int8 = "i1", int16 = "i2", int32 = "i4", int64 = "i8"
        case uint8 = "u1", uint16 = "u2", uint32 = "u4", uint64 = "u8"

        var size: Int {
            switch self {
            case .int8, .uint8: 1
            case .int16, .uint16: 2
            case .float32, .int32, .uint32: 4
            case .float64, .int64, .uint64: 8
            }
        }
    }

    enum Compressor: Sendable, Hashable {
        case none
        case blosc(codec: String)
        case zlib
        case unsupported(String)
    }

    var name: String
    var shape: [Int]
    var chunks: [Int]
    var scalar: Scalar
    var littleEndian: Bool
    var compressor: Compressor
    /// NaN for "NaN"; nil when the store gives no fill value.
    var fillValue: Double?
    var separator: String
    /// `_ARRAY_DIMENSIONS` (xarray convention).
    var dimensions: [String]
    var scaleFactor: Double?
    var addOffset: Double?
    var units: String?
    /// Reasons this reader cannot decode the array (F order, filters, odd dtype), nil when it can.
    var unsupported: String?

    var itemSize: Int { scalar.size }
    /// Elements per chunk.
    var chunkElements: Int { chunks.reduce(1, *) }
    var chunkBytes: Int { chunkElements * itemSize }

    /// Parses a `.zarray` object (and the `.zattrs` object when given).
    init(name: String, zarray: [String: Any], zattrs: [String: Any]?) throws {
        self.name = name
        guard let shape = (zarray["shape"] as? [Any])?.compactMap({ JSONNumber.int($0) }),
              let chunks = (zarray["chunks"] as? [Any])?.compactMap({ JSONNumber.int($0) }),
              shape.count == chunks.count, !shape.isEmpty || chunks.isEmpty,
              shape.allSatisfy({ $0 >= 0 }), chunks.allSatisfy({ $0 > 0 }),
              (zarray["shape"] as? [Any])?.count == shape.count else {
            throw EnvironmentError.corruptData("Zarr array '\(name)': shape or chunks missing or not whole numbers")
        }
        self.shape = shape
        self.chunks = chunks
        var problems: [String] = []
        let dtype = zarray["dtype"] as? String ?? ""
        let code = String(dtype.dropFirst())
        if let s = Scalar(rawValue: code), let first = dtype.first, "<>|".contains(first) {
            scalar = s
            littleEndian = first != ">"
        } else {
            scalar = .float32
            littleEndian = true
            problems.append("dtype '\(dtype)'")
        }
        if let order = zarray["order"] as? String, order != "C" { problems.append("order '\(order)'") }
        if let filters = zarray["filters"] as? [Any], !filters.isEmpty { problems.append("filters \(filters.count)") }
        if let c = zarray["compressor"] as? [String: Any] {
            switch c["id"] as? String {
            case "blosc": compressor = .blosc(codec: c["cname"] as? String ?? "?")
            case "zlib", "gzip": compressor = (c["id"] as? String) == "zlib" ? .zlib : .unsupported("gzip")
            case let other: compressor = .unsupported(other ?? "unnamed")
            }
        } else {
            compressor = .none
        }
        if case .unsupported(let id) = compressor { problems.append("compressor '\(id)'") }
        switch zarray["fill_value"] {
        case let s as String where s == "NaN": fillValue = .nan
        case let s as String where s == "Infinity": fillValue = .infinity
        case let s as String where s == "-Infinity": fillValue = -.infinity
        case is NSNull, nil: fillValue = nil
        case let other: fillValue = JSONNumber.double(other)
        }
        separator = zarray["dimension_separator"] as? String ?? "."
        dimensions = (zattrs?["_ARRAY_DIMENSIONS"] as? [String]) ?? []
        scaleFactor = JSONNumber.double(zattrs?["scale_factor"])
        addOffset = JSONNumber.double(zattrs?["add_offset"])
        units = zattrs?["units"] as? String
        unsupported = problems.isEmpty ? nil : "Zarr array '\(name)' uses " + problems.joined(separator: ", ") + ", which this reader does not support"
    }

    /// Throws when the array uses a feature this reader does not implement.
    func checkSupported() throws {
        if let unsupported { throw EnvironmentError.unsupportedFormat(unsupported) }
    }

    /// The chunk holding an element and the element's C-order offset inside it; nil outside the array.
    func locate(_ element: [Int]) -> (chunk: [Int], offset: Int)? {
        guard element.count == shape.count else { return nil }
        var chunk: [Int] = [], offset = 0
        for d in 0..<shape.count {
            guard element[d] >= 0, element[d] < shape[d] else { return nil }
            chunk.append(element[d] / chunks[d])
            offset = offset * chunks[d] + element[d] % chunks[d]
        }
        return (chunk, offset)
    }

    /// The object key of a chunk ("1102296.0.0.0").
    func key(_ chunk: [Int]) -> String {
        chunk.isEmpty ? "0" : chunk.map(String.init).joined(separator: separator)
    }

    /// Element `index` of decoded (uncompressed) chunk bytes, with the fill value as NaN and scale/offset applied.
    func value(_ bytes: UnsafeRawBufferPointer, at index: Int) -> Double {
        let at = index * itemSize
        guard index >= 0, at + itemSize <= bytes.count else { return .nan }
        func raw<T: FixedWidthInteger>(_ type: T.Type) -> T {
            var x: T = 0
            withUnsafeMutableBytes(of: &x) { dst in
                for k in 0..<MemoryLayout<T>.size { dst[k] = bytes[at + k] }
            }
            return littleEndian ? T(littleEndian: x) : T(bigEndian: x)
        }
        var v: Double
        switch scalar {
        case .float32: v = Double(Float(bitPattern: raw(UInt32.self)))
        case .float64: v = Double(bitPattern: raw(UInt64.self))
        case .int8: v = Double(Int8(bitPattern: bytes[at]))
        case .uint8: v = Double(bytes[at])
        case .int16: v = Double(Int16(bitPattern: raw(UInt16.self)))
        case .uint16: v = Double(raw(UInt16.self))
        case .int32: v = Double(Int32(bitPattern: raw(UInt32.self)))
        case .uint32: v = Double(raw(UInt32.self))
        case .int64: v = Double(Int64(bitPattern: raw(UInt64.self)))
        case .uint64: v = Double(raw(UInt64.self))
        }
        if let fill = fillValue, (fill.isNaN && v.isNaN) || v == fill { return .nan }
        if let scaleFactor { v *= scaleFactor }
        if let addOffset { v += addOffset }
        return v
    }

    /// Decodes a whole stored chunk (compressed bytes) into its uncompressed bytes.
    func decompress(_ stored: Data) throws -> Data {
        try checkSupported()
        switch compressor {
        case .none: return stored
        case .blosc: return try Blosc.decompress(stored)
        case .zlib: return try Self.inflateZlib(stored, expected: chunkBytes)
        case .unsupported(let id): throw EnvironmentError.unsupportedFormat("Zarr compressor '\(id)'")
        }
    }

    static func inflateZlib(_ data: Data, expected: Int) throws -> Data {
        guard data.count > 2 else { throw EnvironmentError.corruptData("zlib chunk too short") }
        let body = [UInt8](data.dropFirst(2))
        var out = [UInt8](repeating: 0, count: max(1, expected))
        let n = body.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d -> Int in
                guard let sb = s.baseAddress, let db = d.baseAddress else { return 0 }
                return compression_decode_buffer(db, expected, sb, body.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == expected else { throw EnvironmentError.corruptData("zlib chunk gave \(n) of \(expected) bytes") }
        return Data(out.prefix(n))
    }
}

import Compression

/// A consolidated Zarr v2 store (`.zmetadata`): its arrays and root attributes.
struct ZarrStore: Sendable {
    var arrays: [String: ZarrArray]
    /// String-valued root attributes (`.zattrs`).
    var attributes: [String: String]

    static func parse(consolidated data: Data) throws -> ZarrStore {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = object["metadata"] as? [String: Any] else {
            throw EnvironmentError.corruptData("not a consolidated Zarr .zmetadata document")
        }
        if let format = JSONNumber.int(object["zarr_consolidated_format"]), format != 1 {
            throw EnvironmentError.unsupportedFormat("consolidated metadata format \(format)")
        }
        var arrays: [String: ZarrArray] = [:]
        for (key, value) in metadata where key.hasSuffix("/.zarray") {
            let name = String(key.dropLast("/.zarray".count))
            guard let zarray = value as? [String: Any] else { continue }
            if let format = JSONNumber.int(zarray["zarr_format"]), format != 2 { continue }
            arrays[name] = try ZarrArray(name: name, zarray: zarray, zattrs: metadata[name + "/.zattrs"] as? [String: Any])
        }
        var attributes: [String: String] = [:]
        for (key, value) in (metadata[".zattrs"] as? [String: Any]) ?? [:] {
            if let s = value as? String { attributes[key] = s } else if let d = JSONNumber.double(value) { attributes[key] = String(d) }
        }
        return ZarrStore(arrays: arrays, attributes: attributes)
    }
}
