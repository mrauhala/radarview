import Compression
import Foundation

/// A minimal Blosc 1 (c-blosc ≤ 1.21 frame format) decoder: exactly what ARCO-ERA5 and similar Zarr v2 stores
/// need, with whole-frame and single-block decoding so a reader can range-GET only the blocks that hold the values
/// it wants.
///
/// Frame layout (c-blosc README_HEADER): 16-byte header — version, versionlz, flags, typesize, then little-endian
/// uint32 nbytes (uncompressed), blocksize and cbytes (whole frame) — followed, unless the frame is a plain copy
/// (flag 0x02), by one int32 offset per block (from the frame start). Each block is stored as one or `typesize`
/// "splits" (flag 0x10 clear, a full block, typesize ≤ 16 and blocksize/typesize ≥ 128), each an int32 compressed
/// length and the codec stream (stored raw when the length equals the split size). After decompression the block is
/// byte-unshuffled (flag 0x01, typesize > 1) or bit-unshuffled (flag 0x04; in format version 2 only blocks of a
/// multiple of 8 elements are bit-shuffled, the others are stored as they are).
///
/// Codecs (flags bits 5–7): LZ4 and LZ4HC (1) through Apple's Compression framework (`COMPRESSION_LZ4_RAW`), zlib (3)
/// through `COMPRESSION_ZLIB` after the 2-byte zlib header. BloscLZ (0), Snappy (2) and Zstd (4) are not available
/// without another library and fail with `EnvironmentError.unsupportedFormat` naming the codec.
public enum Blosc {
    public static let headerSize = 16

    public enum Codec: Int, Sendable, CustomStringConvertible {
        case bloscLZ = 0, lz4 = 1, snappy = 2, zlib = 3, zstd = 4

        public var description: String {
            switch self {
            case .bloscLZ: "blosclz"
            case .lz4: "lz4"
            case .snappy: "snappy"
            case .zlib: "zlib"
            case .zstd: "zstd"
            }
        }

        public var isSupported: Bool { self == .lz4 || self == .zlib }
    }

    /// The parsed 16-byte header.
    public struct Header: Sendable, Hashable {
        public var version: Int
        public var flags: UInt8
        public var typeSize: Int
        /// Uncompressed size of the frame, bytes.
        public var uncompressedSize: Int
        public var blockSize: Int
        /// Size of the whole compressed frame (header included), bytes.
        public var compressedSize: Int

        public var byteShuffle: Bool { flags & 0x01 != 0 }
        public var isPlainCopy: Bool { flags & 0x02 != 0 }
        public var bitShuffle: Bool { flags & 0x04 != 0 }
        public var dontSplit: Bool { flags & 0x10 != 0 }
        public var codecID: Int { Int(flags >> 5) }
        public var codec: Codec? { Codec(rawValue: codecID) }

        public var blockCount: Int {
            guard blockSize > 0 else { return 0 }
            return (uncompressedSize + blockSize - 1) / blockSize
        }

        /// Bytes of the header plus the block-offset table (what must be read before any block).
        public var prefixSize: Int { isPlainCopy ? headerSize : headerSize + 4 * blockCount }

        /// Uncompressed size of block `k` (the last one may be shorter).
        public func size(ofBlock k: Int) -> Int {
            k == blockCount - 1 ? uncompressedSize - k * blockSize : blockSize
        }

        public init(_ data: Data) throws {
            guard data.count >= headerSize else { throw EnvironmentError.corruptData("Blosc header shorter than 16 bytes") }
            let b = [UInt8](data.prefix(headerSize))
            func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
            version = Int(b[0])
            flags = b[2]
            typeSize = Int(b[3])
            uncompressedSize = u32(4)
            blockSize = u32(8)
            compressedSize = u32(12)
            guard (1...4).contains(version) else { throw EnvironmentError.corruptData("Blosc version \(version) is not a Blosc 1 frame") }
            guard typeSize >= 1, blockSize >= 1 || uncompressedSize == 0, compressedSize >= headerSize,
                  uncompressedSize <= 1 << 31, blockSize <= 1 << 31 else {
                throw EnvironmentError.corruptData("Blosc header out of range (typesize \(typeSize), blocksize \(blockSize), nbytes \(uncompressedSize))")
            }
            if !isPlainCopy, let codec, !codec.isSupported {
                throw EnvironmentError.unsupportedFormat("Blosc codec '\(codec)' is not supported (only lz4, lz4hc and zlib are built in)")
            }
            if !isPlainCopy && codec == nil {
                throw EnvironmentError.unsupportedFormat("Blosc codec #\(codecID) is unknown")
            }
        }
    }

    /// Block start offsets (from the frame start) from the header and offset table (`data` holds at least
    /// `header.prefixSize` bytes). For a plain-copy frame, the offsets of the raw blocks.
    public static func blockOffsets(_ data: Data, header: Header) throws -> [Int] {
        let n = header.blockCount
        if header.isPlainCopy { return (0..<n).map { headerSize + $0 * header.blockSize } }
        guard data.count >= header.prefixSize else {
            throw EnvironmentError.corruptData("Blosc offset table truncated (\(data.count) of \(header.prefixSize) bytes)")
        }
        let bytes = [UInt8](data.prefix(header.prefixSize))
        var offsets: [Int] = []
        offsets.reserveCapacity(n)
        for k in 0..<n {
            let i = headerSize + 4 * k
            let value = Int(Int32(bitPattern: UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24))
            guard value >= header.prefixSize, value < header.compressedSize else {
                throw EnvironmentError.corruptData("Blosc block \(k) offset \(value) outside the frame")
            }
            offsets.append(value)
        }
        return offsets
    }

    /// The byte range of block `k` in the frame (`offsets` from `blockOffsets`).
    public static func range(ofBlock k: Int, offsets: [Int], header: Header) -> Range<Int> {
        if header.isPlainCopy {
            let start = headerSize + k * header.blockSize
            return start..<(start + header.size(ofBlock: k))
        }
        let end = k + 1 < offsets.count ? offsets[k + 1] : header.compressedSize
        return offsets[k]..<max(offsets[k], end)
    }

    /// Decompresses the whole frame.
    public static func decompress(_ frame: Data) throws -> Data {
        let header = try Header(frame)
        guard frame.count >= header.compressedSize else {
            throw EnvironmentError.corruptData("Blosc frame truncated (\(frame.count) of \(header.compressedSize) bytes)")
        }
        let offsets = try blockOffsets(frame, header: header)
        var out = Data(capacity: header.uncompressedSize)
        for k in 0..<header.blockCount {
            let r = range(ofBlock: k, offsets: offsets, header: header)
            let start = frame.startIndex
            out.append(try decodeBlock(frame.subdata(in: (start + r.lowerBound)..<(start + r.upperBound)), index: k, header: header))
        }
        return out
    }

    /// Decodes block `k` from its stored bytes (from its offset up to the next block's).
    public static func decodeBlock(_ stored: Data, index k: Int, header: Header) throws -> Data {
        guard k >= 0, k < header.blockCount else { throw EnvironmentError.corruptData("Blosc block \(k) of \(header.blockCount)") }
        let size = header.size(ofBlock: k)
        if header.isPlainCopy {
            guard stored.count >= size else { throw EnvironmentError.corruptData("Blosc copy block \(k) truncated") }
            return Data(stored.prefix(size))
        }
        guard let codec = header.codec, codec.isSupported else {
            throw EnvironmentError.unsupportedFormat("Blosc codec #\(header.codecID) is not supported")
        }
        let leftover = k == header.blockCount - 1 && size < header.blockSize
        let typeSize = header.typeSize
        let splits = (!header.dontSplit && !leftover && typeSize <= 16 && size / typeSize >= 128) ? typeSize : 1
        let splitSize = size / splits
        var buffer = [UInt8](repeating: 0, count: size)
        let src = [UInt8](stored)
        var position = 0
        for s in 0..<splits {
            guard position + 4 <= src.count else { throw EnvironmentError.corruptData("Blosc block \(k) split \(s) truncated") }
            let length = Int(Int32(bitPattern: UInt32(src[position]) | UInt32(src[position + 1]) << 8
                                   | UInt32(src[position + 2]) << 16 | UInt32(src[position + 3]) << 24))
            position += 4
            guard length > 0, position + length <= src.count else {
                throw EnvironmentError.corruptData("Blosc block \(k) split \(s): length \(length) beyond the block")
            }
            let target = s * splitSize
            if length == splitSize {
                buffer.replaceSubrange(target..<(target + splitSize), with: src[position..<(position + length)])
            } else {
                let produced = try decode(codec, src, position..<(position + length), into: &buffer, at: target, count: splitSize)
                guard produced == splitSize else {
                    throw EnvironmentError.corruptData("Blosc block \(k) split \(s): \(codec) gave \(produced) of \(splitSize) bytes")
                }
            }
            position += length
        }
        if header.byteShuffle && typeSize > 1 {
            buffer = unshuffle(buffer, typeSize: typeSize)
        } else if header.bitShuffle && size >= typeSize {
            // Format version 2 (c-blosc ≤ 1.x) leaves a block whose element count is not a multiple of 8 unshuffled;
            // later versions bit-shuffle the multiple-of-8 part and copy the rest.
            if header.version >= 3 || (size / typeSize) % 8 == 0 {
                buffer = bitUnshuffle(buffer, typeSize: typeSize)
            }
        }
        return Data(buffer)
    }

    /// Runs one codec stream into `buffer[at..<at+count]`; returns the bytes produced.
    private static func decode(_ codec: Codec, _ src: [UInt8], _ range: Range<Int>, into buffer: inout [UInt8], at: Int,
                               count: Int) throws -> Int {
        var input = range
        let algorithm: compression_algorithm
        switch codec {
        case .lz4:
            algorithm = COMPRESSION_LZ4_RAW
        case .zlib:
            // zlib wrapper: CMF, FLG (deflate, (CMF·256 + FLG) % 31 == 0), then raw deflate.
            guard input.count > 2, src[input.lowerBound] & 0x0F == 8,
                  (Int(src[input.lowerBound]) * 256 + Int(src[input.lowerBound + 1])) % 31 == 0 else {
                throw EnvironmentError.corruptData("Blosc zlib stream without a zlib header")
            }
            input = (input.lowerBound + 2)..<input.upperBound
            algorithm = COMPRESSION_ZLIB
        default:
            throw EnvironmentError.unsupportedFormat("Blosc codec '\(codec)' is not supported")
        }
        return src.withUnsafeBufferPointer { s in
            buffer.withUnsafeMutableBufferPointer { d in
                guard let sBase = s.baseAddress, let dBase = d.baseAddress else { return 0 }
                return compression_decode_buffer(dBase + at, count, sBase + input.lowerBound, input.count, nil, algorithm)
            }
        }
    }

    /// Inverse of the byte shuffle: byte j of element i was stored at j·n + i (n = whole elements); trailing bytes
    /// that do not make a whole element were copied unshuffled.
    static func unshuffle(_ src: [UInt8], typeSize: Int) -> [UInt8] {
        let n = src.count / typeSize
        var out = src
        for i in 0..<n {
            for j in 0..<typeSize { out[i * typeSize + j] = src[j * n + i] }
        }
        return out
    }

    /// Inverse of the bitshuffle filter (bitshuffle library, as c-blosc uses it): for n elements (a multiple of 8
    /// of them; the remainder is copied) bit b of byte j of element i is bit (i mod 8) of byte (j·8 + b)·n/8 + i/8.
    static func bitUnshuffle(_ src: [UInt8], typeSize: Int) -> [UInt8] {
        let elements = src.count / typeSize
        let n = elements - elements % 8
        guard n > 0 else { return src }
        var out = src
        let rowBytes = n / 8
        for i in 0..<n {
            let byteInRow = i >> 3, bit = UInt8(i & 7)
            for j in 0..<typeSize {
                var value: UInt8 = 0
                for b in 0..<8 {
                    let x = src[(j * 8 + b) * rowBytes + byteInRow]
                    value |= ((x >> bit) & 1) << UInt8(b)
                }
                out[i * typeSize + j] = value
            }
        }
        return out
    }
}
