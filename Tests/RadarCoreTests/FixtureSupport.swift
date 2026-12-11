import Foundation
import RadarCore
import Testing

/// Sample files from every provider live in `<repo>/Fixtures/{fmi,ord,dmi}/` (not committed).
/// Tests that need them are disabled with a clear message when the directory is missing.
enum Fixtures {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()      // RadarCoreTests
        .deletingLastPathComponent()      // Tests
        .deletingLastPathComponent()      // repo
        .appendingPathComponent("Fixtures", isDirectory: true)

    /// Whether the provider's radar files are present: the directory alone is not enough, since listings and
    /// index pages are committed while the radar files are not.
    static func has(_ provider: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(provider).path)) ?? []
        // ODIM files, or NEXRAD Level II files named after the radar (`KTLX20130520_200811_V06.gz`).
        return names.contains { $0.hasSuffix(".h5") || ($0.first == "K" && $0.contains("_")) }
    }

    static let hasFMI = has("fmi")
    static let hasORD = has("ord")
    static let hasDMI = has("dmi")
    static let hasDWD = has("dwd")
    static let missing: Comment = "Fixture directory not found under \(root.path); download the sample files to run reader tests"

    static func fmi(_ name: String) -> URL { root.appendingPathComponent("fmi").appendingPathComponent(name) }
    static func dmi(_ name: String) -> URL { root.appendingPathComponent("dmi").appendingPathComponent(name) }
    static func dwd(_ name: String) -> URL { root.appendingPathComponent("dwd").appendingPathComponent(name) }

    /// ORD file names are long; find one by its leading part (e.g. "2026_12_08_SE_seang_SCAN").
    static func ord(_ prefix: String) throws -> URL {
        let directory = root.appendingPathComponent("ord")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        guard let name = names.first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(".h5") }) else {
            throw FixtureError.notFound(prefix)
        }
        return directory.appendingPathComponent(name)
    }

    static func all(_ provider: String) throws -> [URL] {
        let directory = root.appendingPathComponent(provider)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".h5") }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }

    enum FixtureError: Error { case notFound(String) }
}

/// Builds a UTC date.
func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    var components = DateComponents()
    components.year = year; components.month = month; components.day = day
    components.hour = hour; components.minute = minute; components.second = second
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
    return calendar.date(from: components) ?? .distantPast
}

func approx(_ a: Double?, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tolerance
}

// MARK: - Independent reference values

/// Locates the `dataK` group of each canonical quantity in a sweep, the way an independent reader would:
/// first `dataK` (numeric order) whose `what/quantity` matches the moment's source name.
func referencePath(url: URL, sweep: Sweep, moment: Moment) throws -> String {
    let base = "/dataset\(sweep.sourceIndex)"
    let children = try HDF5ReferenceReader.childNames(url: url, path: base)
        .compactMap { name -> (Int, String)? in
            guard name.hasPrefix("data"), let n = Int(name.dropFirst(4)) else { return nil }
            return (n, name)
        }
        .sorted { $0.0 < $1.0 }
    for (_, name) in children {
        let strings = try HDF5ReferenceReader.stringAttributes(url: url, path: "\(base)/\(name)/what")
        if strings["quantity"] == moment.sourceName { return "\(base)/\(name)" }
    }
    throw Fixtures.FixtureError.notFound("\(base) \(moment.sourceName)")
}

struct GateCheck {
    var checked = 0
    var mismatches: [String] = []
}

/// Compares every gate of `moment` with libhdf5's own decode of the dataset (`H5Dread` to double) and
/// the file's `what` scaling read independently. Integer sources must round-trip exactly; float
/// sources within half a canonical step.
func checkMomentAgainstReference(url: URL, sweep: Sweep, moment: Moment) throws -> GateCheck {
    let path = try referencePath(url: url, sweep: sweep, moment: moment)
    let reference = try HDF5ReferenceReader.readDataset(url: url, path: path + "/data")
    let what = try HDF5ReferenceReader.attributes(url: url, path: path + "/what")
    let gain = what["gain"]?.first ?? 1
    let offset = what["offset"]?.first ?? 0
    let nodata = what["nodata"]?.first
    let undetect = what["undetect"]?.first

    var result = GateCheck()
    guard reference.rays == moment.plane.rays, reference.bins == moment.plane.bins else {
        result.mismatches.append("\(path): dims \(reference.rays)×\(reference.bins) vs \(moment.plane.rays)×\(moment.plane.bins)")
        return result
    }
    let isFloat = moment.sourceEncoding.dataType.hasPrefix("float")
    let tolerance = isFloat ? moment.encoding.gain / 2 + 1e-9 : 0
    let samples = moment.plane.samples
    reference.values.withUnsafeBufferPointer { values in
        for i in 0..<values.count {
            let raw = values[i]
            let code = samples[i]
            result.checked += 1
            var ok: Bool
            if raw == undetect {
                ok = code == MomentEncoding.undetectCode
            } else if raw == nodata || !raw.isFinite {
                ok = code == MomentEncoding.nodataCode
            } else if let value = moment.encoding.value(code) {
                let expected = raw * gain + offset
                ok = abs(value - expected) <= tolerance + 1e-9 * max(1, abs(expected))
            } else {
                ok = false
            }
            if !ok, result.mismatches.count < 5 {
                result.mismatches.append("\(path) gate \(i / reference.bins),\(i % reference.bins): raw \(raw) → code \(code)")
            }
        }
    }
    return result
}

/// Homebrew's `h5dump` (hdf5), the independent reference of the reader spot checks. A test that compares with it is
/// skipped without it (`.enabled(if: H5dump.available, H5dump.missing)`).
enum H5dump {
    static let path = "/opt/homebrew/bin/h5dump"
    static let available = FileManager.default.isExecutableFile(atPath: path)
    static let missing: Comment = "needs h5dump (brew install hdf5)"
}

/// Reads a hyperslab with the `h5dump` command-line tool (a separate process and code path).
/// Returns nil when h5dump is not installed, fails or prints no data.
func h5dumpSubset(url: URL, dataset: String, start: (Int, Int), count: (Int, Int)) throws -> [Double]? {
    let tool = H5dump.path
    guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = ["-d", dataset, "-s", "\(start.0),\(start.1)", "-c", "\(count.0),\(count.1)",
                         "-A", "0", "-y", "-w", "0", "-m", "%.17g", url.path]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    let text = String(decoding: output, as: UTF8.self)
    guard let dataRange = text.range(of: "DATA {"),
          let end = text.range(of: "}", range: dataRange.upperBound..<text.endIndex) else { return nil }
    return text[dataRange.upperBound..<end.lowerBound]
        .split(whereSeparator: { $0 == "," || $0.isWhitespace })
        .compactMap { Double($0) }
}
