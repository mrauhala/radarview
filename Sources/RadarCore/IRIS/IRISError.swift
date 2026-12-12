import Foundation

/// Errors thrown by `IRISReader`. Damage that leaves complete sweeps (a file cut short, a sweep whose rays run
/// past its records) does not throw: the damaged sweeps are left out and counted in the volume's attributes
/// (`droppedIncompleteSweeps`, `truncated`). These cases are for input that yields nothing usable.
public enum IRISError: Error, CustomStringConvertible, Sendable, Equatable {
    /// The file could not be read from disk.
    case cannotOpen(String)
    /// The first two records are not an IRIS `product_hdr` and `ingest_header` (structure ids 27 and 23).
    case notIRIS(String)
    /// An IRIS product other than RAW (PPI, CAPPI, … products are images, not polar data).
    case notRawProduct(String, productType: Int)
    /// A range-height (RHI) scan: the app shows plan-position volumes only.
    case rhiScan(String)
    /// A header value is outside what the format allows (named, with the value).
    case malformed(String)
    /// The file is larger than the reader's sanity limit, or a sweep would need more memory than it allows.
    case tooLarge(String)
    /// No complete sweep could be decoded.
    case noSweeps(String)

    public var description: String {
        switch self {
        case .cannotOpen(let what): "Cannot read IRIS file \(what)"
        case .notIRIS(let what): "Not an IRIS RAW product file: \(what)"
        case let .notRawProduct(what, type): "IRIS product type \(type) is not a RAW product (polar data): \(what)"
        case .rhiScan(let what): "RHI scan: not supported (\(what) holds range-height scans; RadarView shows PPI volumes)"
        case .malformed(let what): "Malformed IRIS RAW file: \(what)"
        case .tooLarge(let what): "IRIS RAW file beyond the size limit: \(what)"
        case .noSweeps(let what): "No complete sweep in IRIS RAW file \(what)"
        }
    }
}
