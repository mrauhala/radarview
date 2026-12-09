import Foundation
import Synchronization

/// The local socket the running app serves MCP sessions on, and the stdio bridge that forwards to it.
///
/// Security model: the socket lives in a directory only the user can enter (0700), is itself 0600, and every
/// accepted connection must come from a process of the same user (`getpeereid`). Nothing listens on a network
/// interface, so there is no port to scan and no browser can reach it (no DNS-rebinding surface).
public enum UnixSocket {
    public enum SocketError: Error, LocalizedError, Sendable, Equatable {
        case pathTooLong(String)
        case inUse(String)
        case system(String, Int32)
        case notRunning(String)

        public var errorDescription: String? {
            switch self {
            case .pathTooLong(let p): "The socket path is too long for a Unix socket: \(p)"
            case .inUse(let p): "Another RadarView is already serving Claude on \(p)"
            case let .system(what, code): "\(what) failed: \(String(cString: strerror(code)))"
            case .notRunning(let p):
                "RadarView is not running with Claude control enabled (no server at \(p)). Open RadarView and turn on "
                    + "RadarView ▸ Allow Claude to Control This Window, or run `RadarView --mcp --headless`."
            }
        }
    }

    /// `~/Library/Application Support/RadarView`, created with mode 0700 (tightened if it was looser).
    public static func supportDirectory() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("RadarView", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir
    }

    /// `RADARVIEW_MCP_SOCKET` when set (tests, or a second app instance), else
    /// `~/Library/Application Support/RadarView/mcp.sock`.
    public static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        if let path = environment["RADARVIEW_MCP_SOCKET"], !path.isEmpty { return path }
        return try supportDirectory().appendingPathComponent("mcp.sock").path
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw SocketError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// Connects to `path`; the connected descriptor, or nil when nobody listens.
    public static func connect(_ path: String) throws -> Int32? {
        var addr = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.system("socket", errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    /// Forwards stdin → socket and socket → `output` (the stdio bridge). Returns when the app closes the socket:
    /// after the client closed stdin (the app then finishes what is in flight and closes), or when the app quits.
    public static func bridge(socket fd: Int32, input: Int32 = STDIN_FILENO, output: Int32) {
        let done = DispatchSemaphore(value: 0)
        func pump(_ from: Int32, _ to: Int32, _ name: String, last: Bool) {
            let thread = Thread {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let n = buffer.withUnsafeMutableBytes { read(from, $0.baseAddress, $0.count) }
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { break }
                    guard FileDescriptorTransport.writeAll(to, Data(buffer[0..<n])) else { break }
                }
                if last { done.signal() } else { shutdown(to, SHUT_WR) }
            }
            thread.name = name
            thread.start()
        }
        pump(input, fd, "RadarMCP.bridge.in", last: false)
        pump(fd, output, "RadarMCP.bridge.out", last: true)
        done.wait()
        Darwin.close(fd)
    }
}

/// Listens on a Unix socket and hands each accepted connection (from the same user) to `onConnection`.
///
/// The accept loop waits in `poll(2)` on the listening socket and a wake pipe: `stop()` (or deinit) writes to the
/// pipe, so the loop always ends (on Darwin, closing or shutting down a listening socket does not reliably wake a
/// thread blocked in `accept(2)`). The loop's thread then closes both descriptors.
public final class UnixSocketServer: @unchecked Sendable {
    public let path: String
    private let stopped = Flag()
    private let wakeFD: Int32
    private let finished = DispatchSemaphore(value: 0)

    /// Binds and listens. A stale socket file from a crashed run is replaced; a live one means another
    /// instance serves (`SocketError.inUse`).
    public init(path: String, onConnection: @escaping @Sendable (Int32) -> Void) throws {
        self.path = path
        var addr = try UnixSocket.address(path)
        var info = stat()
        if lstat(path, &info) == 0 {
            if let fd = try UnixSocket.connect(path) {
                Darwin.close(fd)
                throw UnixSocket.SocketError.inUse(path)
            }
            guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw UnixSocket.SocketError.system("unlink (not a socket)", EEXIST) }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocket.SocketError.system("socket", errno) }
        // No umask(2) around bind: it is process-wide, and any thread creating a file or directory meanwhile (the
        // volume cache, the output folder) would get mode 0600 / no search bit. The socket is made 0600 right
        // after bind; until then the default umask leaves it unwritable (so unconnectable) by others, the default
        // folder is 0700, and every accepted peer's uid is checked anyway.
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw UnixSocket.SocketError.system("bind \(path)", code)
        }
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw UnixSocket.SocketError.system("listen", code)
        }
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw UnixSocket.SocketError.system("pipe", code)
        }
        wakeFD = pipeFDs[1]
        // The loop may have ended (and closed the read end) before stop() writes: no SIGPIPE then.
        _ = fcntl(wakeFD, F_SETNOSIGPIPE, 1)
        let wakeRead = pipeFDs[0]
        let stopped = self.stopped, finished = self.finished
        let thread = Thread {
            defer {
                Darwin.close(fd)
                Darwin.close(wakeRead)
                finished.signal()
            }
            while !stopped.value {
                guard FDWait.readable(fd, wake: wakeRead), !stopped.value else { break }
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == ECONNABORTED { continue }
                    break
                }
                var uid: uid_t = 0, gid: gid_t = 0
                guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                    Darwin.close(client)
                    continue
                }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                onConnection(client)
            }
        }
        thread.name = "RadarMCP.socket.accept"
        thread.start()
    }

    /// Stops accepting and removes the socket file. Sessions already running continue until their client leaves.
    public func stop() {
        guard stopped.set() else { return }
        unlink(path)
        var byte: UInt8 = 1
        _ = write(wakeFD, &byte, 1)
        Darwin.close(wakeFD)
    }

    /// Waits until the accept loop has ended and closed the listening socket (after `stop()`); false on timeout.
    func waitUntilStopped(timeout: TimeInterval) -> Bool {
        guard finished.wait(timeout: .now() + timeout) == .success else { return false }
        finished.signal()
        return true
    }

    deinit { stop() }
}

/// Waiting for a descriptor with a way out.
enum FDWait {
    /// Blocks until `fd` is readable (or at end of file / in error, so the following `read`/`accept` returns at
    /// once); false when `wake` became readable (or closed) first: the caller is asked to stop.
    static func readable(_ fd: Int32, wake: Int32) -> Bool {
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        while true {
            let n = poll(&fds, 2, -1)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if fds[1].revents != 0 { return false }
            if fds[0].revents != 0 { return true }
        }
    }
}
