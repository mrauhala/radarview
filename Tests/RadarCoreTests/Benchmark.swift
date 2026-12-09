import Foundation
import RadarCore
import Testing

extension Tag {
    @Tag static var benchmark: Self
}

/// Wall-time of the reader on a full FMI volume. Prints, does not assert targets.
/// Run alone, in release:
///   swift test -c release --scratch-path .build-core --filter RadarCoreTests.Benchmark
@Suite("Benchmark", .serialized, .tags(.benchmark), .enabled(if: Fixtures.hasFMI, Fixtures.missing))
struct Benchmark {
    static let url = Fixtures.fmi("202612081810_fivih_PVOL.h5")

    #if DEBUG
    static let runs = 3
    static let configuration = "debug"
    #else
    static let runs = 15
    static let configuration = "release"
    #endif

    private func measure(_ label: String, _ body: () throws -> Void) rethrows {
        try body()   // warm the page cache and the library
        var times: [Double] = []
        for _ in 0..<Self.runs {
            let start = ContinuousClock.now
            try body()
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
        }
        times.sort()
        let median = times[times.count / 2]
        print(String(format: "[benchmark %@] %@: min %.2f ms, median %.2f ms (%d runs)",
                     Self.configuration, label, times[0], median, Self.runs))
    }

    @Test func fmiVolume() throws {
        var decodedBytes = 0
        var datasets = 0
        try measure("full volume, all quantities") {
            let volume = try ODIMReader.read(url: Self.url)
            datasets = volume.sweeps.reduce(0) { $0 + $1.moments.count }
            decodedBytes = volume.sweeps.reduce(0) { $0 + $1.moments.values.reduce(0) { $0 + $1.plane.count * 2 } }
        }
        print("[benchmark \(Self.configuration)] full volume: \(datasets) moments, \(decodedBytes / 1_000_000) MB decoded")
        try measure("DBZH only") { _ = try ODIMReader.read(url: Self.url, quantities: [.dbzh]) }
        try measure("metadata only") { _ = try ODIMReader.readMetadata(url: Self.url) }
        let data = try Data(contentsOf: Self.url)
        try measure("full volume from Data") { _ = try ODIMReader.read(data: data) }
    }
}
