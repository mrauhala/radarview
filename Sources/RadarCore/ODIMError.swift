import Foundation

/// Errors thrown by `ODIMReader`. Every case that concerns a particular object carries its HDF5 path
/// (e.g. `/dataset3/data2/data`) so a bad file can be diagnosed from the message alone.
public enum ODIMError: Error, CustomStringConvertible, Sendable {
    /// The file could not be opened as HDF5 (missing, unreadable, not HDF5, truncated superblock).
    case cannotOpen(String)
    /// The file is HDF5 but contains no `datasetN` group with a usable sweep.
    case noSweeps(String)
    /// A required attribute is absent, e.g. `/where/lat` or `/dataset2/where/elangle`.
    case missingAttribute(path: String)
    /// An attribute is present but its value is unusable (NaN, zero gain, negative bin count, ...).
    case invalidAttribute(path: String, reason: String)
    /// A libhdf5 call failed on the object at `path`.
    case hdf5(path: String, operation: String)
    /// Dataset dimensions, chunk layout or sizes are outside sane limits or inconsistent.
    case invalidLayout(path: String, reason: String)
    /// Compressed chunk bytes did not inflate to the expected size.
    case corruptData(path: String, reason: String)

    public var description: String {
        switch self {
        case .cannotOpen(let what): "Cannot open HDF5 file \(what)"
        case .noSweeps(let what): "No sweeps (datasetN groups) found in \(what)"
        case .missingAttribute(let path): "Missing ODIM attribute \(path)"
        case .invalidAttribute(let path, let reason): "Invalid ODIM attribute \(path): \(reason)"
        case .hdf5(let path, let operation): "HDF5 \(operation) failed at \(path)"
        case .invalidLayout(let path, let reason): "Unsupported or malformed dataset \(path): \(reason)"
        case .corruptData(let path, let reason): "Corrupt data in \(path): \(reason)"
        }
    }
}
