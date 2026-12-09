import Foundation

/// Little-endian binary output with 8-byte block alignment and back-patching of offsets.
struct BinaryWriter {
    var data = Data()
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
    mutating func align(_ n: Int = 8) { while data.count % n != 0 { data.append(0) } }
    mutating func zeros(_ n: Int) { data.append(Data(count: n)) }
    mutating func patch32(at offset: Int, _ v: UInt32) {
        withUnsafeBytes(of: v.littleEndian) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }
    mutating func patch64(at offset: Int, _ v: UInt64) {
        withUnsafeBytes(of: v.littleEndian) { data.replaceSubrange(offset..<(offset + 8), with: $0) }
    }
    /// Appends float32 (lon, lat) pairs in one bulk copy.
    mutating func vertices(_ v: [SIMD2<Float>]) {
        precondition(1.littleEndian == 1)
        v.withUnsafeBytes { data.append(contentsOf: $0) }
    }
    mutating func u32s(_ v: [UInt32]) {
        precondition(1.littleEndian == 1)
        v.withUnsafeBytes { data.append(contentsOf: $0) }
    }
}
