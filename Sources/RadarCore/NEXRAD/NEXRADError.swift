import Foundation

/// Errors thrown by `NEXRADReader`. Damage that leaves something readable (a corrupt record, a truncated last
/// record, a radial with impossible values) does not throw: it is skipped and counted in the volume's
/// attributes (`corruptRecords`, `skippedRadials`, `truncated`). These cases are for input that yields nothing.
public enum NEXRADError: Error, CustomStringConvertible, Sendable, Equatable {
    /// The file could not be read from disk.
    case cannotOpen(String)
    /// Neither an Archive II volume header (`AR2V…`, `ARCHIVE2`), nor a real-time chunk (a bzip2 LDM record),
    /// nor gzip.
    case notArchiveII(String)
    /// The gzip wrapper could not be inflated (corrupt or cut short).
    case gzip(String)
    /// The input inflates beyond the sanity limit (garbage or a decompression bomb).
    case tooLarge(String)
    /// Nothing decodable: no Message 31 or Message 1 radial survived.
    case noRadials(String)
    /// A legacy file without a VOL block for a radar that is not in the site table: it cannot be placed.
    case unknownLocation(String)

    public var description: String {
        switch self {
        case .cannotOpen(let what): "Cannot read NEXRAD file \(what)"
        case .notArchiveII(let what): "Not a NEXRAD Level II (Archive II) file: \(what)"
        case .gzip(let what): "Cannot inflate the gzip wrapper of \(what)"
        case .tooLarge(let what): "NEXRAD data in \(what) inflates beyond the size limit"
        case .noRadials(let what): "No readable radials in \(what)"
        case .unknownLocation(let what): "Legacy NEXRAD file \(what) has no position and its radar is unknown"
        }
    }
}
