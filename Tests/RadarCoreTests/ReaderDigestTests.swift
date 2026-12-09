import CryptoKit
import Foundation
import RadarCore
import Testing

/// Digest of everything the ODIM reader decodes from every fixture file (geometry, azimuths, encodings and
/// every plane's bytes), written to `$RADARVIEW_READER_DIGEST` when that variable is set. Used to prove that a
/// reader change leaves files it is not meant to touch bit-identical: dump before, dump after, diff.
@Suite("Reader digest")
struct ReaderDigestTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_READER_DIGEST"] != nil))
    func dumpDigests() throws {
        let path = try #require(ProcessInfo.processInfo.environment["RADARVIEW_READER_DIGEST"])
        let fm = FileManager.default
        var lines: [String] = []
        let providers = try fm.contentsOfDirectory(atPath: Fixtures.root.path).sorted()
        for provider in providers where provider != "nexrad" {
            guard let files = try? Fixtures.all(provider) else { continue }
            for url in files {
                guard let volume = try? ODIMReader.read(url: url) else {
                    lines.append("\(provider)/\(url.lastPathComponent) unreadable")
                    continue
                }
                for (s, sweep) in volume.sweeps.enumerated() {
                    var geometry = SHA256()
                    for a in sweep.azimuthStart + sweep.azimuthStop { withUnsafeBytes(of: a) { geometry.update(bufferPointer: $0) } }
                    let g = geometry.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
                    lines.append("\(provider)/\(url.lastPathComponent) s\(s) rays=\(sweep.rayCount) bins=\(sweep.binCount) a1=\(sweep.firstRayIndex) az=\(g)")
                    for quantity in sweep.moments.keys.sorted(by: { $0.name < $1.name }) {
                        guard let m = sweep.moments[quantity] else { continue }
                        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: m.plane.baseAddress, count: m.plane.count * 2))
                        let d = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
                        lines.append("  \(quantity.name) \(m.encoding.gain) \(m.encoding.offset) \(m.plane.rays)x\(m.plane.bins) \(d)")
                    }
                }
            }
        }
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}
