import Foundation

/// The one directory tools may write into (images, animations). Tool arguments name files only by a plain
/// file name, which is checked here: no directories, no `..`, no hidden files, only the expected extension,
/// and the resolved path must stay inside the directory (a symlink planted inside cannot lead out).
public struct OutputDirectory: Sendable, Hashable {
    public enum PathError: Error, LocalizedError, Sendable, Hashable {
        case invalidName(String)
        case wrongExtension(String, allowed: [String])
        case outside(String)
        case cannotCreate(String, reason: String)

        public var errorDescription: String? {
            switch self {
            case .invalidName(let name):
                "The file name \"\(name)\" is not allowed: use letters, digits, '-', '_' and '.' only (at most 120 characters, "
                    + "no folders, not starting with '.'). Files are always written to the RadarView output folder."
            case let .wrongExtension(name, allowed):
                "The file name \"\(name)\" must end in \(allowed.map { "." + $0 }.joined(separator: " or "))."
            case .outside(let name):
                "The file \"\(name)\" would resolve outside the RadarView output folder; choose another name."
            case let .cannotCreate(path, reason):
                "The output folder \(path) cannot be created: \(reason)"
            }
        }
    }

    public let root: URL

    /// `root` is standardised and symlinks in it resolved once, so later checks compare real paths.
    public init(root: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// `~/Pictures/RadarView`, the default for images a user will want to keep.
    public static func defaultRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Pictures", isDirectory: true).appendingPathComponent("RadarView", isDirectory: true)
    }

    /// A plain, safe file name: `[A-Za-z0-9._-]`, 1…120 characters, not starting with '.', no `..`.
    public static func isSafeName(_ name: String) -> Bool {
        guard (1...120).contains(name.count), !name.hasPrefix("."), !name.contains("..") else { return false }
        return name.unicodeScalars.allSatisfy { s in
            switch s {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", "-": true
            default: false
            }
        }
    }

    /// Creates the directory (and parents) when missing.
    public func prepare() throws {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw PathError.cannotCreate(root.path, reason: error.localizedDescription)
        }
    }

    /// The URL for `name` (which must carry one of `extensions`), checked to resolve inside the directory.
    public func file(named name: String, extensions: [String]) throws -> URL {
        guard Self.isSafeName(name) else { throw PathError.invalidName(name) }
        let ext = (name as NSString).pathExtension.lowercased()
        guard extensions.contains(ext) else { throw PathError.wrongExtension(name, allowed: extensions) }
        let url = root.appendingPathComponent(name, isDirectory: false)
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw PathError.outside(name) }
        // An existing entry under that name must be a plain file: a symlink (even a dangling one) or a directory
        // could lead the write elsewhere. Writers replace the entry atomically (write + rename), so a hard link
        // to an outside file is never written through either.
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG { throw PathError.outside(name) }
        return url
    }

    /// A unique name from a stem (made safe) and an extension: `stem.ext`, else `stem-2.ext`, …
    public func uniqueFile(stem: String, extension ext: String) throws -> URL {
        let base = Self.safeStem(stem)
        for n in 1...10_000 {
            let name = n == 1 ? "\(base).\(ext)" : "\(base)-\(n).\(ext)"
            let url = try file(named: name, extensions: [ext])
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw PathError.invalidName(base)
    }

    /// `text` reduced to the safe alphabet ("fikuo 14:45 DBZH" → "fikuo-14-45-DBZH"), at most 100 characters.
    public static func safeStem(_ text: String) -> String {
        var out = ""
        var lastDash = false
        for s in text.unicodeScalars {
            switch s {
            case "a"..."z", "A"..."Z", "0"..."9", "_":
                out.unicodeScalars.append(s)
                lastDash = false
            default:
                if !lastDash, !out.isEmpty { out.append("-"); lastDash = true }
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        let stem = String(out.prefix(100))
        return stem.isEmpty ? "radarview" : stem
    }
}
