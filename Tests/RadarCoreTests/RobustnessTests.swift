import Foundation
import RadarCore
import Synchronization
import Testing

@Suite("Malformed and unusual input")
struct RobustnessTests {

    private static func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RadarCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Many threads reading at once must serialise on the HDF5 lock and give the same results.
    @Test(.enabled(if: Fixtures.hasORD, Fixtures.missing))
    func concurrentReadsAgreeWithSequential() throws {
        let files = try Fixtures.all("ord")
        let sequential = try files.map { try ODIMReader.read(url: $0) }
        let results = Mutex<[Int: Result<RadarVolume, any Error>]>([:])
        DispatchQueue.concurrentPerform(iterations: files.count * 3) { k in
            let index = k % files.count
            let result = Result { try ODIMReader.read(url: files[index], quantities: k % 2 == 0 ? nil : [.dbzh]) }
            results.withLock { $0[k] = result }
        }
        let collected = results.withLock { $0 }
        #expect(collected.count == files.count * 3)
        for (k, result) in collected {
            let volume = try result.get()
            let reference = sequential[k % files.count]
            #expect(volume.sweeps.count == reference.sweeps.count)
            for (a, b) in zip(volume.sweeps, reference.sweeps) {
                for (quantity, moment) in a.moments {
                    let other = try #require(b.moments[quantity])
                    #expect(Array(moment.plane.samples) == Array(other.plane.samples))
                }
            }
        }
    }

    @Test func missingFileThrows() {
        #expect(throws: ODIMError.self) {
            try ODIMReader.read(url: URL(fileURLWithPath: "/nonexistent/volume.h5"))
        }
    }

    @Test func garbageImageThrows() {
        #expect(throws: ODIMError.self) { try ODIMReader.read(data: Data("not an HDF5 file".utf8)) }
        #expect(throws: ODIMError.self) { try ODIMReader.read(data: Data()) }
    }

    @Test(.enabled(if: Fixtures.hasORD, Fixtures.missing))
    func truncatedFileThrows() throws {
        let data = try Data(contentsOf: try Fixtures.ord("2026_12_08_FR_frabb_SCAN"))
        for fraction in [0.1, 0.5, 0.9] {
            let prefix = data.prefix(Int(Double(data.count) * fraction))
            #expect(throws: ODIMError.self) { try ODIMReader.read(data: prefix) }
        }
    }

    /// A corrupt chunk costs its moment, not the file (deliberate change: it used to fail the whole file), and the
    /// sweep records which dataset and why, for the data-quality notes.
    @Test(.enabled(if: Fixtures.hasORD, Fixtures.missing))
    func corruptChunkCostsItsMomentAndIsRecordedWithPath() throws {
        let source = try Fixtures.ord("2026_12_08_FR_frabb_SCAN")
        let chunk = try HDF5ReferenceReader.firstChunk(url: source, path: "/dataset1/data2/data")
        let intact = try ODIMReader.read(url: source)
        var data = try Data(contentsOf: source)
        let middle = Int(chunk.address) + Int(chunk.size) / 2
        for i in middle..<(middle + 64) { data[i] ^= 0x5A }
        let volume = try ODIMReader.read(data: data)
        let sweep = try #require(volume.sweeps.first)
        let note = try #require(sweep.attributes[ODIMReader.undecodableAttribute], "corrupt chunk was not detected")
        #expect(note.contains("/dataset1/data2/data"), "\(note)")
        #expect(sweep.moments.count == intact.sweeps[0].moments.count - 1)
        #expect(intact.sweeps[0].attributes[ODIMReader.undecodableAttribute] == nil)
    }

    /// A sweep holding two datasets with the same quantity keeps the first (numeric dataN order) and
    /// does not crash. Built with h5copy: `/dataset1/data9` gets VRADH metadata over DBZH samples.
    @Test(.enabled(if: Fixtures.hasORD && FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/h5copy"),
                   "needs Fixtures/ord and /opt/homebrew/bin/h5copy"))
    func duplicateQuantityKeepsFirst() throws {
        let source = try Fixtures.ord("2026_12_08_FR_frabb_SCAN")
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("duplicate.h5")
        // The file itself: a symlinked fixture (a worktree's) copied as a link would be written through.
        try FileManager.default.copyItem(at: source.resolvingSymlinksInPath(), to: target)
        for (from, to) in [("/dataset1/data3/what", "/dataset1/data9/what"), ("/dataset1/data1/data", "/dataset1/data9/data")] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/h5copy")
            process.arguments = ["-p", "-i", source.path, "-o", target.path, "-s", from, "-d", to]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        let (_, quantities) = try ODIMReader.readMetadata(url: target)
        #expect(quantities == [[.dbzh, .th, .vradh]])
        let original = try ODIMReader.read(url: source)
        let modified = try ODIMReader.read(url: target)
        let a = try #require(original.sweeps[0].moments[.vradh]), b = try #require(modified.sweeps[0].moments[.vradh])
        #expect(Array(a.plane.samples) == Array(b.plane.samples))
    }
}
