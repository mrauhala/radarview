import Foundation

/// Minimal reader for ESRI shapefile polygon geometry (`.shp` only; attributes are not needed).
/// The input is untrusted: every length and offset is bounds-checked, malformed records are skipped.
struct ShapefilePolygonReader {
    /// One polygon record: rings in file order (GDAL writes each outer ring followed by its holes).
    struct Record {
        var bounds: Box
        var rings: [Polyline]
    }

    let data: Data

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count >= 100 else { throw Failure.malformed(url.path, "shorter than the 100-byte header") }
        let code = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
        guard code == 9994 else { throw Failure.malformed(url.path, "not a shapefile") }
    }

    enum Failure: Error, CustomStringConvertible {
        case malformed(String, String)
        var description: String {
            switch self {
            case let .malformed(path, reason): "\(path): \(reason)"
            }
        }
    }

    /// Calls `body` for every polygon record whose bounding box intersects `filter`.
    func forEachPolygon(intersecting filter: Box, _ body: (Record) -> Void) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func be32(_ o: Int) -> Int { Int(Int32(bigEndian: raw.loadUnaligned(fromByteOffset: o, as: Int32.self))) }
            func le32(_ o: Int) -> Int { Int(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: Int32.self))) }
            func f64(_ o: Int) -> Double { Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt64.self))) }

            var offset = 100
            while offset + 8 <= raw.count {
                let contentBytes = be32(offset + 4) * 2
                let content = offset + 8
                guard contentBytes >= 4, content + contentBytes <= raw.count else { return }
                offset = content + contentBytes
                let type = le32(content)
                // 5 = Polygon, 15 = PolygonZ, 25 = PolygonM: the x/y part has the same layout.
                guard type == 5 || type == 15 || type == 25, contentBytes >= 44 else { continue }
                let bounds = Box(minLon: f64(content + 4), minLat: f64(content + 12),
                                 maxLon: f64(content + 20), maxLat: f64(content + 28))
                guard bounds.intersects(filter) else { continue }
                let partCount = le32(content + 36), pointCount = le32(content + 40)
                let partsAt = content + 44
                let pointsAt = partsAt + partCount * 4
                guard partCount > 0, pointCount > 0, partCount <= pointCount,
                      pointsAt + pointCount * 16 <= content + contentBytes else { continue }
                var rings: [Polyline] = []
                rings.reserveCapacity(partCount)
                for part in 0..<partCount {
                    let start = le32(partsAt + part * 4)
                    let end = part + 1 < partCount ? le32(partsAt + (part + 1) * 4) : pointCount
                    guard start >= 0, start < end, end <= pointCount else { continue }
                    var ring = Polyline()
                    ring.reserveCapacity(end - start)
                    for i in start..<end {
                        let x = f64(pointsAt + i * 16), y = f64(pointsAt + i * 16 + 8)
                        guard x.isFinite, y.isFinite, abs(x) <= 360, abs(y) <= 90 else { continue }
                        if ring.last != Point(x, y) { ring.append(Point(x, y)) }
                    }
                    if ring.count >= 4 { rings.append(ring) }
                }
                if !rings.isEmpty { body(Record(bounds: bounds, rings: rings)) }
            }
        }
    }
}
