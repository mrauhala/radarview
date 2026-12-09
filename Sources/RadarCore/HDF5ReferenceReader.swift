import CHDF5
import Foundation

/// Test support (package access only): reads a dataset or attribute straight through libhdf5 with its
/// own filter pipeline and type conversion, independently of the reader's raw-chunk path and
/// canonical conversion, so tests can cross-check decoded gates against it.
package enum HDF5ReferenceReader {

    /// Runs `body` holding the process-wide libhdf5 lock, for tests that call libhdf5 directly
    /// (e.g. to write synthetic files) while readers run in parallel.
    package static func withLibraryLock<T>(_ body: () throws -> T) rethrows -> T {
        try HDF5.withLock(body)
    }

    /// Reads a whole 2-D dataset converted to `Double` by libhdf5.
    package static func readDataset(url: URL, path: String) throws -> (rays: Int, bins: Int, values: [Double]) {
        try HDF5.withLock {
            let file = try H5File.open(path: url.path)
            guard let dataset = H5Handle(H5Dopen2(file.id, path, HDF5.defaultPlist)) else {
                throw ODIMError.hdf5(path: path, operation: "H5Dopen2")
            }
            let (rays, bins) = try RawDataset.dimensions(dataset.id, path: path)
            var ok = false
            let values = [Double](unsafeUninitializedCapacity: rays * bins) { buffer, initialised in
                ok = H5Dread(dataset.id, rv_h5t_native_double(), HDF5.all, HDF5.all, HDF5.defaultPlist, buffer.baseAddress) >= 0
                initialised = ok ? rays * bins : 0
            }
            guard ok else { throw ODIMError.hdf5(path: path, operation: "H5Dread") }
            return (rays, bins, values)
        }
    }

    /// Numeric attributes of the group or dataset at `path` ("/" for the root).
    package static func attributes(url: URL, path: String) throws -> [String: [Double]] {
        var result: [String: [Double]] = [:]
        for (key, value) in try attributeSet(url: url, path: path).values {
            if case .numbers(let numbers) = value { result[key] = numbers }
        }
        return result
    }

    /// String attributes (first element) of the group or dataset at `path`.
    package static func stringAttributes(url: URL, path: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in try attributeSet(url: url, path: path).values {
            if case .strings(let strings) = value, let first = strings.first { result[key] = first }
        }
        return result
    }

    /// Names of the links in the group at `path`.
    package static func childNames(url: URL, path: String) throws -> [String] {
        try HDF5.withLock {
            let file = try H5File.open(path: url.path)
            guard let group = H5Handle(H5Gopen2(file.id, path, HDF5.defaultPlist)) else {
                throw ODIMError.hdf5(path: path, operation: "H5Gopen2")
            }
            return H5Links.names(in: group.id)
        }
    }

    /// File address and stored size of the first chunk of a chunked dataset.
    package static func firstChunk(url: URL, path: String) throws -> (address: UInt64, size: UInt64) {
        try HDF5.withLock {
            let file = try H5File.open(path: url.path)
            guard let dataset = H5Handle(H5Dopen2(file.id, path, HDF5.defaultPlist)) else {
                throw ODIMError.hdf5(path: path, operation: "H5Dopen2")
            }
            var offset: [hsize_t] = [0, 0]
            var mask: UInt32 = 0
            var address: haddr_t = 0
            var size: hsize_t = 0
            guard H5Dget_chunk_info(dataset.id, HDF5.all, 0, &offset, &mask, &address, &size) >= 0 else {
                throw ODIMError.hdf5(path: path, operation: "H5Dget_chunk_info")
            }
            return (address, size)
        }
    }

    private static func attributeSet(url: URL, path: String) throws -> AttributeSet {
        try HDF5.withLock {
            let file = try H5File.open(path: url.path)
            guard let object = H5Handle(H5Oopen(file.id, path, HDF5.defaultPlist)) else {
                throw ODIMError.hdf5(path: path, operation: "H5Oopen")
            }
            return AttributeSet.read(object.id)
        }
    }
}
