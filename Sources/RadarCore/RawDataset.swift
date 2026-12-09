import CHDF5
import Foundation

/// Sample type of a moment dataset as stored (after libhdf5's own conversion on the fallback path).
enum SampleType: String, Sendable {
    case uint8, int8, uint16, int16, uint32, int32, uint64, int64, float32, float64

    var byteCount: Int {
        switch self {
        case .uint8, .int8: 1
        case .uint16, .int16: 2
        case .uint32, .int32, .float32: 4
        case .uint64, .int64, .float64: 8
        }
    }

    /// Maps an HDF5 atomic integer or float type; nil for anything else (strings, compounds, ...).
    init?(hdf5Type type: hid_t) {
        let size = H5Tget_size(type)
        switch H5Tget_class(type) {
        case H5T_INTEGER:
            let signed = H5Tget_sign(type) == H5T_SGN_2
            switch size {
            case 1: self = signed ? .int8 : .uint8
            case 2: self = signed ? .int16 : .uint16
            case 4: self = signed ? .int32 : .uint32
            case 8: self = signed ? .int64 : .uint64
            default: return nil
            }
        case H5T_FLOAT:
            switch size {
            case 4: self = .float32
            case 8: self = .float64
            default: return nil
            }
        default:
            return nil
        }
    }
}

/// One stored chunk, exactly as it is in the file.
struct RawChunk: Sendable {
    var rayOffset: Int
    var binOffset: Int
    /// True when the bytes are zlib-compressed (deflate in the pipeline and not skipped for this chunk).
    var compressed: Bool
    var bytes: [UInt8]
}

enum RawStorage: Sendable {
    /// Chunks of `chunkRays × chunkBins` samples covering the dataset; edge chunks are full-size.
    case chunks(chunkRays: Int, chunkBins: Int, [RawChunk])
    /// The whole dataset, `rays × bins` samples in native byte order, decoded by libhdf5.
    case samples([UInt8])
}

/// The bytes of one moment dataset collected under the HDF5 lock, to be decoded outside it.
struct RawDataset: Sendable {
    var path: String
    var type: SampleType
    var rays: Int
    var bins: Int
    var storage: RawStorage

    static let maxDimension = 1 << 16
    static let maxSamples = 1 << 26              // 128 MB of UInt16 per plane
    static let maxChunkBytes = 1 << 28

    var storedByteCount: Int {
        switch storage {
        case .chunks(_, _, let chunks): chunks.reduce(0) { $0 + $1.bytes.count }
        case .samples(let bytes): bytes.count
        }
    }

    /// Reads the dims of a 2D dataset, validating them. Call under the HDF5 lock.
    static func dimensions(_ dataset: hid_t, path: String) throws -> (rays: Int, bins: Int) {
        guard let space = H5Handle(H5Dget_space(dataset)) else { throw ODIMError.hdf5(path: path, operation: "H5Dget_space") }
        guard H5Sget_simple_extent_ndims(space.id) == 2 else {
            throw ODIMError.invalidLayout(path: path, reason: "rank \(H5Sget_simple_extent_ndims(space.id)), expected 2 (rays × bins)")
        }
        var dims: [hsize_t] = [0, 0]
        guard H5Sget_simple_extent_dims(space.id, &dims, nil) == 2 else {
            throw ODIMError.hdf5(path: path, operation: "H5Sget_simple_extent_dims")
        }
        guard dims[0] >= 1, dims[1] >= 1, dims[0] <= UInt64(maxDimension), dims[1] <= UInt64(maxDimension),
              dims[0] * dims[1] <= UInt64(maxSamples) else {
            throw ODIMError.invalidLayout(path: path, reason: "dimensions \(dims[0]) × \(dims[1]) out of range")
        }
        return (Int(dims[0]), Int(dims[1]))
    }

    /// Collects a moment dataset. Returns nil for sample types the reader does not handle (the moment is
    /// skipped); throws for malformed layouts. Call under the HDF5 lock.
    static func read(_ dataset: hid_t, path: String) throws -> RawDataset? {
        guard let fileType = H5Handle(H5Dget_type(dataset)) else { throw ODIMError.hdf5(path: path, operation: "H5Dget_type") }
        guard let type = SampleType(hdf5Type: fileType.id) else { return nil }
        let (rays, bins) = try dimensions(dataset, path: path)

        let order = H5Tget_order(fileType.id)
        let littleEndian = order == H5T_ORDER_LE || (type.byteCount == 1 && order == H5T_ORDER_NONE)
        if littleEndian, let storage = try readChunksDirect(dataset, path: path, type: type, rays: rays, bins: bins) {
            return RawDataset(path: path, type: type, rays: rays, bins: bins, storage: storage)
        }
        return try readThroughLibrary(dataset, path: path, fileType: fileType.id, rays: rays, bins: bins)
    }

    /// Fast path: the raw (still compressed) chunk bytes via `H5Dread_chunk2`, when the dataset is chunked
    /// and its filter pipeline is empty or deflate alone, and every chunk is allocated. Returns nil to
    /// request the library fallback.
    private static func readChunksDirect(_ dataset: hid_t, path: String, type: SampleType,
                                         rays: Int, bins: Int) throws -> RawStorage? {
        guard let dcpl = H5Handle(H5Dget_create_plist(dataset)) else { return nil }
        guard H5Pget_layout(dcpl.id) == H5D_CHUNKED else { return nil }

        let filterCount = H5Pget_nfilters(dcpl.id)
        let deflate: Bool
        switch filterCount {
        case 0:
            deflate = false
        case 1:
            var flags: UInt32 = 0
            var elements = 0
            var values = [UInt32](repeating: 0, count: 8)
            var config: UInt32 = 0
            let filter = H5Pget_filter2(dcpl.id, 0, &flags, &elements, &values, 0, nil, &config)
            guard filter == H5Z_FILTER_DEFLATE else { return nil }
            deflate = true
        default:
            return nil
        }

        var chunkDims: [hsize_t] = [0, 0]
        guard H5Pget_chunk(dcpl.id, 2, &chunkDims) == 2, chunkDims[0] >= 1, chunkDims[1] >= 1,
              chunkDims[0] <= UInt64(maxDimension), chunkDims[1] <= UInt64(maxDimension) else {
            throw ODIMError.invalidLayout(path: path, reason: "chunk dimensions \(chunkDims[0]) × \(chunkDims[1])")
        }
        let chunkRays = Int(chunkDims[0]), chunkBins = Int(chunkDims[1])
        let chunkBytes = chunkRays * chunkBins * type.byteCount
        guard chunkBytes <= maxChunkBytes else {
            throw ODIMError.invalidLayout(path: path, reason: "chunk of \(chunkBytes) bytes")
        }
        let gridRays = (rays + chunkRays - 1) / chunkRays
        let gridBins = (bins + chunkBins - 1) / chunkBins
        let expected = gridRays * gridBins

        // Enumerate stored chunks in one B-tree walk.
        struct Entry { var ray: UInt64; var bin: UInt64; var mask: UInt32; var size: UInt64 }
        final class Box { var entries: [Entry] = []; var limit = 0; var overflow = false }
        let box = Box()
        box.limit = expected
        box.entries.reserveCapacity(expected)
        let status = withExtendedLifetime(box) {
            H5Dchunk_iter(dataset, HDF5.defaultPlist, { offset, mask, _, size, op in
                guard let offset, let op else { return -1 }
                let box = Unmanaged<Box>.fromOpaque(op).takeUnretainedValue()
                guard box.entries.count < box.limit else { box.overflow = true; return 1 }
                box.entries.append(Entry(ray: offset[0], bin: offset[1], mask: mask, size: size))
                return 0
            }, Unmanaged.passUnretained(box).toOpaque())
        }
        guard status >= 0 else { throw ODIMError.hdf5(path: path, operation: "H5Dchunk_iter") }
        if box.overflow {
            throw ODIMError.invalidLayout(path: path, reason: "more stored chunks than the \(gridRays) × \(gridBins) grid")
        }
        // Unallocated chunks hold the fill value: let libhdf5 handle that case.
        guard box.entries.count == expected else { return nil }

        var seen = [Bool](repeating: false, count: expected)
        let maxStored = UInt64(chunkBytes + chunkBytes / 8 + 4096)
        var chunks: [RawChunk] = []
        chunks.reserveCapacity(expected)
        for entry in box.entries {
            guard entry.ray % UInt64(chunkRays) == 0, entry.bin % UInt64(chunkBins) == 0,
                  entry.ray < UInt64(rays), entry.bin < UInt64(bins) else {
                throw ODIMError.invalidLayout(path: path, reason: "chunk offset (\(entry.ray), \(entry.bin)) off the chunk grid")
            }
            let ray = Int(entry.ray), bin = Int(entry.bin)
            let cell = (ray / chunkRays) * gridBins + bin / chunkBins
            guard !seen[cell] else {
                throw ODIMError.invalidLayout(path: path, reason: "duplicate chunk at (\(ray), \(bin))")
            }
            seen[cell] = true

            let compressed = deflate && (entry.mask & 1) == 0
            guard entry.size > 0, entry.size <= maxStored, compressed || entry.size == UInt64(chunkBytes) else {
                throw ODIMError.invalidLayout(path: path, reason: "chunk at (\(ray), \(bin)) stores \(entry.size) bytes for \(chunkBytes) raw")
            }
            let size = Int(entry.size)
            var offset: [hsize_t] = [entry.ray, entry.bin]
            var filters: UInt32 = 0
            var readSize = size
            var ok = false
            let bytes = [UInt8](unsafeUninitializedCapacity: size) { buffer, initialised in
                ok = H5Dread_chunk2(dataset, HDF5.defaultPlist, &offset, &filters, buffer.baseAddress, &readSize) >= 0
                    && readSize == size
                initialised = ok ? size : 0
            }
            guard ok else { throw ODIMError.hdf5(path: path, operation: "H5Dread_chunk2 at (\(ray), \(bin))") }
            chunks.append(RawChunk(rayOffset: ray, binOffset: bin,
                                   compressed: deflate && (filters & 1) == 0, bytes: bytes))
        }
        return .chunks(chunkRays: chunkRays, chunkBins: chunkBins, chunks)
    }

    /// Slow path: let libhdf5 read, unfilter and convert the whole dataset to the native type.
    private static func readThroughLibrary(_ dataset: hid_t, path: String, fileType: hid_t,
                                           rays: Int, bins: Int) throws -> RawDataset? {
        guard let memoryType = H5Handle(H5Tget_native_type(fileType, H5T_DIR_ASCEND)),
              let type = SampleType(hdf5Type: memoryType.id) else { return nil }
        let byteCount = rays * bins * type.byteCount
        var ok = false
        let bytes = [UInt8](unsafeUninitializedCapacity: byteCount) { buffer, initialised in
            ok = H5Dread(dataset, memoryType.id, HDF5.all, HDF5.all, HDF5.defaultPlist, buffer.baseAddress) >= 0
            initialised = ok ? byteCount : 0
        }
        guard ok else { throw ODIMError.hdf5(path: path, operation: "H5Dread") }
        return RawDataset(path: path, type: type, rays: rays, bins: bins, storage: .samples(bytes))
    }
}
