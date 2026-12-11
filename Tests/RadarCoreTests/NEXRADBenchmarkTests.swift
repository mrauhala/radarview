import Foundation
import RadarCore
import Testing

/// Wall time of the Level II reader on the fixture volumes. Prints, does not assert targets. Run alone, in release:
///   swift test -c release --scratch-path .build-nex --filter RadarCoreTests.NEXRADBenchmark
@Suite("NEXRAD benchmark", .serialized, .tags(.benchmark), .enabled(if: Fixtures.hasNEXRAD, Fixtures.missing))
struct NEXRADBenchmark {
    #if DEBUG
    static let runs = 3
    static let configuration = "debug"
    #else
    static let runs = 15
    static let configuration = "release"
    #endif

    private func measure(_ label: String, _ body: () throws -> Void) rethrows {
        try body()
        var times: [Double] = []
        for _ in 0..<Self.runs {
            let start = ContinuousClock.now
            try body()
            let elapsed = ContinuousClock.now - start
            times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
        }
        times.sort()
        print(String(format: "[benchmark %@] %@: min %.2f ms, median %.2f ms (%d runs)",
                     Self.configuration, label, times[0], times[times.count / 2], Self.runs))
    }

    /// Only the volumes present are measured (a missing one is left out of the arguments rather than passing unmeasured).
    @Test(arguments: ["KTLX20130520_200356_V06.gz", "KMOB20261209_005741_V06", "TDFW20261208_000334_V08",
                      "KTLX19990503_233134.gz"].filter { FileManager.default.fileExists(atPath: Fixtures.nexrad($0).path) })
    func volume(_ name: String) throws {
        let url = Fixtures.nexrad(name)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        var decoded = 0, moments = 0
        try measure("\(name) (\(size / 1_000_000) MB file), all moments") {
            let volume = try NEXRADReader.read(url: url)
            moments = volume.sweeps.reduce(0) { $0 + $1.moments.count }
            decoded = volume.sweeps.reduce(0) { $0 + $1.moments.values.reduce(0) { $0 + $1.plane.count * 2 } }
        }
        print("[benchmark \(Self.configuration)] \(name): \(moments) moments, \(decoded / 1_000_000) MB decoded")
        try measure("\(name), DBZH only") { _ = try NEXRADReader.read(url: url, quantities: [.dbzh]) }
    }

    @Test(.enabled(if: !Fixtures.nexradChunks("KMOB", 389).isEmpty, "needs the real-time chunks in Fixtures/nexrad/chunks/KMOB/389"))
    func chunks() throws {
        let chunks = Fixtures.nexradChunks("KMOB", 389)
        try measure("KMOB \(chunks.count) real-time chunks") { _ = try NEXRADReader.read(chunks: chunks) }
    }
}
