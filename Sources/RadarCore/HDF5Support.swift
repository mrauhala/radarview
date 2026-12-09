import CHDF5
import Foundation

// Thin, lock-guarded access to libhdf5. Homebrew's libhdf5 is built without thread safety, so every
// call into the library in this process goes through `HDF5.withLock`. Nothing that holds an HDF5 id
// may escape the closure.

enum HDF5 {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var initialised = false

    static let defaultPlist: hid_t = 0          // H5P_DEFAULT
    static let all: hid_t = 0                   // H5S_ALL

    /// Runs `body` with exclusive access to libhdf5.
    static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        if !initialised {
            _ = H5open()
            // Failures are reported through return codes; the default handler would print stack dumps.
            _ = H5Eset_auto2(0, nil, nil)
            initialised = true
        }
        return try body()
    }
}

/// An HDF5 identifier released when it goes out of scope. Only create and drop these under `HDF5.withLock`.
struct H5Handle: ~Copyable {
    let id: hid_t
    init?(_ id: hid_t) {
        guard id >= 0 else { return nil }
        self.id = id
    }
    /// A handle that may hold a failed (negative) id; check `isValid`.
    init(allowingInvalid id: hid_t) { self.id = id }
    var isValid: Bool { id >= 0 }
    deinit { if id >= 0 { _ = H5Idec_ref(id) } }
}

// MARK: - Opening files

enum H5File {
    /// Opens a file on disk read-only.
    static func open(path: String) throws -> H5Handle {
        guard let file = H5Handle(H5Fopen(path, rv_h5f_acc_rdonly(), HDF5.defaultPlist)) else {
            throw ODIMError.cannotOpen(path)
        }
        return file
    }

    /// Opens an in-memory HDF5 file image read-only with the core driver, without copying it.
    /// `image` and the bytes it points to must stay valid until the returned handle is dropped.
    static func open(image: UnsafeMutablePointer<rv_file_image>, name: String) throws -> H5Handle {
        guard image.pointee.bytes != nil, image.pointee.size > 0,
              let fapl = H5Handle(H5Pcreate(rv_h5p_file_access())),
              H5Pset_fapl_core(fapl.id, 1 << 20, false) >= 0,
              rv_set_file_image_nocopy(fapl.id, image) >= 0,
              let file = H5Handle(H5Fopen(name, rv_h5f_acc_rdonly(), fapl.id))
        else { throw ODIMError.cannotOpen(name) }
        return file
    }
}

// MARK: - Links

enum H5Links {
    /// Names of the links directly below `group`, in the library's native (name-index) order.
    static func names(in group: hid_t) -> [String] {
        final class Box { var names: [String] = [] }
        let box = Box()
        _ = withExtendedLifetime(box) {
            H5Literate2(group, H5_INDEX_NAME, H5_ITER_NATIVE, nil, { _, name, _, op in
                guard let name, let op else { return 0 }
                Unmanaged<Box>.fromOpaque(op).takeUnretainedValue().names.append(String(cString: name))
                return 0
            }, Unmanaged.passUnretained(box).toOpaque())
        }
        return box.names
    }

    /// Opens the group `name` below `parent`; nil if there is no such link or it is not a group.
    /// (No `H5Lexists` first: the objects asked for nearly always exist, and the lookup is not free.)
    static func openGroup(_ parent: hid_t, _ name: String) -> H5Handle? {
        H5Handle(H5Gopen2(parent, name, HDF5.defaultPlist))
    }

    /// Opens the dataset `name` below `parent`; nil if there is no such link or it is not a dataset.
    static func openDataset(_ parent: hid_t, _ name: String) -> H5Handle? {
        H5Handle(H5Dopen2(parent, name, HDF5.defaultPlist))
    }
}

// MARK: - Attributes

/// One attribute value. Numbers of any integer or float width are widened to `Double`.
enum AttributeValue: Sendable {
    case numbers([Double])
    case strings([String])
}

/// All attributes of one HDF5 object, read in one pass.
struct AttributeSet: Sendable {
    var values: [String: AttributeValue] = [:]
    static let empty = AttributeSet()

    /// Upper bound on elements read from a single attribute (untrusted input).
    static let maxElements = 1 << 20
    static let maxStringBytes = 16 << 20

    /// First element as a number; strings are parsed leniently ("2.5" → 2.5).
    func number(_ name: String) -> Double? {
        switch values[name] {
        case .numbers(let v): v.first
        case .strings(let s): s.first.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        case nil: nil
        }
    }

    func numbers(_ name: String) -> [Double]? {
        switch values[name] {
        case .numbers(let v): v
        case .strings(let s):
            // Accept a single comma-separated string of numbers as well.
            s.count == 1 ? s[0].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } : nil
        case nil: nil
        }
    }

    /// First element as a string; numbers are formatted compactly.
    func string(_ name: String) -> String? {
        switch values[name] {
        case .strings(let s): s.first
        case .numbers(let v): v.first.map(formatNumber)
        case nil: nil
        }
    }

    func has(_ name: String) -> Bool { values[name] != nil }

    /// Reads every attribute of `object`. Attributes of unsupported types (compound, enum, ...) and
    /// attributes that fail to read are skipped: metadata is best effort, required values are checked later.
    static func read(_ object: hid_t) -> AttributeSet {
        final class Box { var set = AttributeSet() }
        let box = Box()
        _ = withExtendedLifetime(box) {
            H5Aiterate2(object, H5_INDEX_NAME, H5_ITER_NATIVE, nil, { location, name, _, op in
                guard let name, let op else { return 0 }
                let key = String(cString: name)
                if let value = AttributeSet.readOne(location, name) {
                    Unmanaged<Box>.fromOpaque(op).takeUnretainedValue().set.values[key] = value
                }
                return 0
            }, Unmanaged.passUnretained(box).toOpaque())
        }
        return box.set
    }

    /// Reads only the named attributes of `object` (those that exist).
    static func read(_ object: hid_t, names: [String]) -> AttributeSet {
        var set = AttributeSet()
        for name in names {
            guard H5Aexists(object, name) > 0 else { continue }
            if let value = name.withCString({ readOne(object, $0) }) { set.values[name] = value }
        }
        return set
    }

    static func read(_ parent: hid_t, group name: String, names: [String]) -> AttributeSet {
        guard let group = H5Links.openGroup(parent, name) else { return .empty }
        return read(group.id, names: names)
    }

    /// Reads the attributes of the child group `name` of `parent`, or an empty set if it does not exist.
    static func read(_ parent: hid_t, group name: String) -> AttributeSet {
        guard let group = H5Links.openGroup(parent, name) else { return .empty }
        return read(group.id)
    }

    private static func readOne(_ location: hid_t, _ name: UnsafePointer<CChar>) -> AttributeValue? {
        guard let attribute = H5Handle(H5Aopen(location, name, HDF5.defaultPlist)),
              let type = H5Handle(H5Aget_type(attribute.id)),
              let space = H5Handle(H5Aget_space(attribute.id)) else { return nil }
        let points = H5Sget_simple_extent_npoints(space.id)
        guard points > 0, points <= maxElements else { return nil }
        let count = Int(points)

        switch H5Tget_class(type.id) {
        case H5T_INTEGER, H5T_FLOAT:
            var ok = false
            let values = [Double](unsafeUninitializedCapacity: count) { buffer, initialised in
                ok = H5Aread(attribute.id, rv_h5t_native_double(), buffer.baseAddress) >= 0
                initialised = ok ? count : 0
            }
            return ok ? .numbers(values) : nil

        case H5T_STRING:
            if H5Tis_variable_str(type.id) > 0 {
                return readVariableStrings(attribute.id, type.id, space.id, count)
            }
            let size = H5Tget_size(type.id)
            guard size > 0, size <= maxStringBytes, size * count <= maxStringBytes else { return nil }
            let padding = H5Tget_strpad(type.id)
            var ok = false
            let bytes = [UInt8](unsafeUninitializedCapacity: size * count) { buffer, initialised in
                ok = H5Aread(attribute.id, type.id, buffer.baseAddress) >= 0
                initialised = ok ? size * count : 0
            }
            guard ok else { return nil }
            var strings: [String] = []
            strings.reserveCapacity(count)
            for index in 0..<count {
                var slice = bytes[(index * size)..<((index + 1) * size)]
                if let nul = slice.firstIndex(of: 0) { slice = slice[..<nul] }
                if padding == H5T_STR_SPACEPAD {
                    while let last = slice.last, last == 0x20 { slice = slice.dropLast() }
                }
                strings.append(decodeLenient(slice))
            }
            return .strings(strings)

        default:
            return nil
        }
    }

    private static func readVariableStrings(_ attribute: hid_t, _ fileType: hid_t, _ space: hid_t,
                                            _ count: Int) -> AttributeValue? {
        guard let memoryType = H5Handle(H5Tcopy(rv_h5t_c_s1())),
              H5Tset_size(memoryType.id, rv_h5t_variable()) >= 0,
              H5Tset_cset(memoryType.id, H5Tget_cset(fileType)) >= 0 else { return nil }
        var pointers = [UnsafeMutablePointer<CChar>?](repeating: nil, count: count)
        let status = pointers.withUnsafeMutableBufferPointer { H5Aread(attribute, memoryType.id, $0.baseAddress) }
        guard status >= 0 else { return nil }
        let strings = pointers.map { pointer -> String in
            guard let pointer else { return "" }
            let length = strnlen(pointer, maxStringBytes)
            return decodeLenient(UnsafeRawBufferPointer(start: pointer, count: length))
        }
        _ = pointers.withUnsafeMutableBufferPointer { H5Treclaim(memoryType.id, space, HDF5.defaultPlist, $0.baseAddress) }
        return .strings(strings)
    }
}

/// Decodes bytes as UTF-8, falling back to ISO Latin-1 for invalid sequences. Attributes declared
/// ASCII routinely carry raw UTF-8 (`PLC:Kaunispää`), and older files may carry Latin-1.
func decodeLenient<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
    if let utf8 = String(validating: bytes, as: UTF8.self) { return utf8 }
    return String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
}

func formatNumber(_ value: Double) -> String {
    if value.isFinite, value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
    return String(value)
}
