import CBZip2
import CDeflate
import Foundation

// The byte level of NEXRAD Level II (Archive II, ICD 2620010): an optional gzip wrapper (the AWS archive gzips
// files until 2016), a 24-byte volume header, then either LDM records (4-byte big-endian size, negative on the
// last record of a volume, followed by one bzip2 stream) or, in older and re-packed files, the messages
// themselves uncompressed. Real-time chunks are the same records one per object, the first (`…-S`) with the
// volume header in front.

/// A heap block owned by the reader: file contents, inflated gzip, decompressed records. Immutable once
/// shared between threads.
final class ByteBuffer: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    let count: Int

    /// Takes ownership of `malloc`ed memory.
    init(taking base: UnsafeMutableRawPointer, count: Int) {
        self.base = base
        self.count = count
    }

    deinit { free(base) }

    var bytes: BigEndianBytes { BigEndianBytes(base: UnsafeRawPointer(base), count: count) }

    /// Copies `data`.
    static func copy(of data: Data) throws -> ByteBuffer {
        guard let base = malloc(max(1, data.count)) else { throw NEXRADError.tooLarge("\(data.count) bytes") }
        data.withUnsafeBytes { buffer in
            if let source = buffer.baseAddress { base.copyMemory(from: source, byteCount: buffer.count) }
        }
        return ByteBuffer(taking: base, count: data.count)
    }

    /// Reads a whole file with POSIX `read` into a fresh buffer (no intermediate `Data`).
    static func read(contentsOf url: URL, limit: Int) throws -> ByteBuffer {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw NEXRADError.cannotOpen(url.path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw NEXRADError.cannotOpen(url.path) }
        let size = Int(info.st_size)
        guard size <= limit else { throw NEXRADError.tooLarge(url.lastPathComponent) }
        guard let base = malloc(max(1, size)) else { throw NEXRADError.tooLarge(url.lastPathComponent) }
        var done = 0
        while done < size {
            let n = Darwin.read(fd, base + done, size - done)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            done += n
        }
        guard done == size else {
            free(base)
            throw NEXRADError.cannotOpen(url.path)
        }
        return ByteBuffer(taking: base, count: size)
    }
}

/// Bounds-checked big-endian loads. Callers check `has(_:_:)` once per structure, then load inside it.
struct BigEndianBytes {
    let base: UnsafeRawPointer
    let count: Int

    @inline(__always) func has(_ offset: Int, _ length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= count - length
    }

    @inline(__always) func u8(_ o: Int) -> UInt8 { base.load(fromByteOffset: o, as: UInt8.self) }
    @inline(__always) func u16(_ o: Int) -> UInt16 { UInt16(bigEndian: base.loadUnaligned(fromByteOffset: o, as: UInt16.self)) }
    @inline(__always) func i16(_ o: Int) -> Int16 { Int16(bitPattern: u16(o)) }
    @inline(__always) func u32(_ o: Int) -> UInt32 { UInt32(bigEndian: base.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
    @inline(__always) func i32(_ o: Int) -> Int32 { Int32(bitPattern: u32(o)) }
    @inline(__always) func f32(_ o: Int) -> Float { Float(bitPattern: u32(o)) }

    /// `length` bytes at `offset` as ASCII, or nil if out of range or not printable.
    func ascii(_ offset: Int, _ length: Int) -> String? {
        guard has(offset, length) else { return nil }
        var scalars = String.UnicodeScalarView()
        for i in 0..<length {
            let c = u8(offset + i)
            guard c >= 0x20, c < 0x7f else { return nil }
            scalars.append(Unicode.Scalar(c))
        }
        return String(scalars)
    }

    /// True when the three bytes at `offset` are the bzip2 stream magic "BZh".
    func isBZip2(at offset: Int) -> Bool {
        has(offset, 3) && u8(offset) == 0x42 && u8(offset + 1) == 0x5a && u8(offset + 2) == 0x68
    }
}

/// The volume header record that starts an Archive II file and the first real-time chunk of a volume.
struct ArchiveIIHeader: Sendable, Hashable {
    /// "AR2V0006", "ARCHIVE2", …
    var tapeID: String
    /// Volume start, when the header carries a plausible one.
    var time: Date?
    /// Radar id (ICAO), when present (legacy `ARCHIVE2` files leave it zero).
    var icao: String?

    static let size = 24
}

/// How one input (file or chunk) is laid out after the gzip wrapper is removed.
struct ArchiveIIContainer {
    var buffer: ByteBuffer
    var header: ArchiveIIHeader?
    /// Byte ranges of the bzip2 streams of the LDM records, in file order.
    var records: [Range<Int>] = []
    /// The rest of the file when the messages are stored uncompressed.
    var plainMessages: Range<Int>?
    /// The record structure ended early (a size running past the end of the file).
    var truncated = false

    /// Upper limit for anything inflated: one full volume decompresses to ≈ 70–110 MB.
    static let inflateLimit = 1 << 30

    static let gzipMagic: (UInt8, UInt8) = (0x1f, 0x8b)

    /// True when `bytes` (the first few bytes of a file are enough) look like NEXRAD Level II: an Archive II
    /// volume header, a real-time chunk (record size + "BZh"), or gzip (which the ODIM reader cannot read).
    static func looksLikeLevelII(_ bytes: BigEndianBytes) -> Bool {
        guard bytes.has(0, 4) else { return false }
        if let tag = bytes.ascii(0, 4), tag == "AR2V" || tag == "ARCH" { return true }
        if bytes.u8(0) == gzipMagic.0, bytes.u8(1) == gzipMagic.1 { return true }
        return bytes.isBZip2(at: 4)
    }

    /// Unwraps gzip if present and locates the records. `name` is for messages.
    static func parse(_ input: ByteBuffer, name: String) throws -> ArchiveIIContainer {
        var buffer = input
        if input.bytes.has(0, 2), input.bytes.u8(0) == gzipMagic.0, input.bytes.u8(1) == gzipMagic.1 {
            buffer = try gunzip(input, name: name)
        }
        let bytes = buffer.bytes
        var container = ArchiveIIContainer(buffer: buffer)
        var offset = 0
        if let tag = bytes.ascii(0, 4), tag == "AR2V" || tag == "ARCH" {
            guard bytes.has(0, ArchiveIIHeader.size) else { throw NEXRADError.notArchiveII("\(name): header cut short") }
            container.header = header(bytes)
            offset = ArchiveIIHeader.size
        } else if !bytes.isBZip2(at: 4) {
            throw NEXRADError.notArchiveII(name)
        }

        if bytes.isBZip2(at: offset + 4) {
            while bytes.has(offset, 4) {
                let size = Int(bytes.i32(offset))
                if size == 0 { break }
                let length = size == Int(Int32.min) ? Int(Int32.max) : abs(size)
                let start = offset + 4
                guard bytes.has(start, length), bytes.isBZip2(at: start) else {
                    // A size running past the end (cut-short download) or not followed by a bzip2 stream: keep
                    // what is left as a possibly truncated last record.
                    if bytes.isBZip2(at: start), bytes.count - start > 3 {
                        container.records.append(start..<bytes.count)
                    }
                    container.truncated = true
                    break
                }
                container.records.append(start..<(start + length))
                offset = start + length
            }
        } else if bytes.count > offset {
            container.plainMessages = offset..<bytes.count
        }
        return container
    }

    static func header(_ bytes: BigEndianBytes) -> ArchiveIIHeader {
        let tapeID = bytes.ascii(0, 8) ?? "AR2V"
        let julian = Int(bytes.u32(12)), milliseconds = Int(bytes.u32(16))
        var time: Date?
        // Modified Julian date with 1970-01-01 = day 1; plausible range 1990…2100.
        if julian > 7300, julian < 47_500, milliseconds < 86_400_000 {
            time = Date(timeIntervalSince1970: Double(julian - 1) * 86_400 + Double(milliseconds) / 1000)
        }
        var icao: String?
        if let text = bytes.ascii(20, 4), text.utf8.allSatisfy({ (0x41...0x5a).contains($0) || (0x30...0x39).contains($0) }) {
            icao = text
        }
        return ArchiveIIHeader(tapeID: tapeID, time: time, icao: icao)
    }

    // MARK: gzip

    /// Inflates every gzip member with libdeflate. The output size comes from the last member's ISIZE trailer
    /// (exact for single-member files), growing on demand.
    static func gunzip(_ input: ByteBuffer, name: String) throws -> ByteBuffer {
        guard let inflater = libdeflate_alloc_decompressor() else { throw NEXRADError.gzip(name) }
        defer { libdeflate_free_decompressor(inflater) }
        let bytes = input.bytes
        guard bytes.has(0, 18) else { throw NEXRADError.gzip("\(name): too short") }
        let trailer = Int(UInt32(littleEndian: bytes.base.loadUnaligned(fromByteOffset: bytes.count - 4, as: UInt32.self)))
        var capacity = max(trailer, bytes.count * 2, 1 << 16)
        capacity = min(capacity, inflateLimit)
        guard var output = malloc(capacity) else { throw NEXRADError.tooLarge(name) }
        var produced = 0
        var consumed = 0
        while consumed < bytes.count {
            // Trailing zero padding after the last member is tolerated.
            guard bytes.has(consumed, 2), bytes.u8(consumed) == gzipMagic.0, bytes.u8(consumed + 1) == gzipMagic.1 else { break }
            var inUsed = 0, outUsed = 0
            let result = libdeflate_gzip_decompress_ex(inflater, bytes.base + consumed, bytes.count - consumed,
                                                       output + produced, capacity - produced, &inUsed, &outUsed)
            if result == LIBDEFLATE_INSUFFICIENT_SPACE {
                guard capacity < inflateLimit else {
                    free(output)
                    throw NEXRADError.tooLarge(name)
                }
                capacity = min(inflateLimit, capacity * 2)
                guard let grown = realloc(output, capacity) else {
                    free(output)
                    throw NEXRADError.tooLarge(name)
                }
                output = grown
                continue
            }
            guard result == LIBDEFLATE_SUCCESS, inUsed > 0 else {
                free(output)
                throw NEXRADError.gzip(produced == 0 ? name : "\(name) (member at byte \(consumed))")
            }
            produced += outUsed
            consumed += inUsed
        }
        return ByteBuffer(taking: output, count: produced)
    }
}

// MARK: - bzip2

/// Decompresses LDM records (bzip2 streams) with libbz2.
enum BZip2 {
    enum Outcome {
        /// The whole stream (or several concatenated streams) decoded.
        case complete(ByteBuffer)
        /// The input ended inside the stream; what was decoded before that is kept.
        case truncated(ByteBuffer)
        /// libbz2 reported corrupt data; nothing is kept.
        case corrupt(Int32)
    }

    /// One record never legitimately inflates beyond this (≈ 1.2 MB in practice).
    static let recordLimit = 256 << 20

    static func decompress(_ input: UnsafeRawPointer, count: Int) -> Outcome {
        var capacity = min(recordLimit, max(1 << 18, count * 16))
        guard var output = malloc(capacity) else { return .corrupt(BZ_MEM_ERROR) }
        var produced = 0
        var stream = bz_stream()
        guard BZ2_bzDecompressInit(&stream, 0, 0) == BZ_OK else {
            free(output)
            return .corrupt(BZ_MEM_ERROR)
        }
        var open = true
        defer { if open { BZ2_bzDecompressEnd(&stream) } }

        var remainingIn = count
        var nextIn = UnsafeMutablePointer(mutating: input.assumingMemoryBound(to: CChar.self))
        while true {
            let chunkIn = min(remainingIn, Int(UInt32.max))
            stream.next_in = nextIn
            stream.avail_in = UInt32(chunkIn)
            let room = capacity - produced
            stream.next_out = (output + produced).assumingMemoryBound(to: CChar.self)
            stream.avail_out = UInt32(min(room, Int(UInt32.max)))
            let before = Int(stream.avail_out)
            let status = BZ2_bzDecompress(&stream)
            produced += before - Int(stream.avail_out)
            let used = chunkIn - Int(stream.avail_in)
            nextIn += used
            remainingIn -= used

            if status == BZ_STREAM_END {
                // Another stream concatenated in the same record?
                let rest = BigEndianBytes(base: UnsafeRawPointer(nextIn), count: remainingIn)
                guard rest.isBZip2(at: 0) else { break }
                BZ2_bzDecompressEnd(&stream)
                stream = bz_stream()
                guard BZ2_bzDecompressInit(&stream, 0, 0) == BZ_OK else {
                    open = false
                    break
                }
                continue
            }
            guard status == BZ_OK else {
                free(output)
                return .corrupt(status)
            }
            if stream.avail_out == 0 {
                guard capacity < recordLimit else {
                    free(output)
                    return .corrupt(BZ_OUTBUFF_FULL)
                }
                capacity = min(recordLimit, capacity * 2)
                guard let grown = realloc(output, capacity) else {
                    free(output)
                    return .corrupt(BZ_MEM_ERROR)
                }
                output = grown
                continue
            }
            if remainingIn == 0 {
                return .truncated(shrink(output, produced))
            }
        }
        return .complete(shrink(output, produced))
    }

    private static func shrink(_ output: UnsafeMutableRawPointer, _ produced: Int) -> ByteBuffer {
        ByteBuffer(taking: realloc(output, max(1, produced)) ?? output, count: produced)
    }
}
