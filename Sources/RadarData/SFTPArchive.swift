import Darwin
import Foundation
import Synchronization

// MARK: - Subprocess

/// What a finished subprocess wrote and how it ended.
struct ProcessOutput: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: String
    /// Ended by `ProcessRunner` (timeout, stall or cancellation), not by itself.
    var wasTerminated: Bool
}

/// A running subprocess that other tasks may end.
final class RunningProcess: Sendable {
    private let process: Mutex<Process?>
    private let terminated = Mutex(false)

    init(_ process: Process) { self.process = Mutex(process) }

    func terminate() {
        terminated.withLock { $0 = true }
        process.withLock { p in if let p, p.isRunning { p.terminate() } }
    }

    var wasTerminated: Bool { terminated.withLock { $0 } }
    fileprivate func clear() { process.withLock { $0 = nil } }
}

/// Runs a program with an argument vector (never through a shell), feeding `input` on stdin and collecting stdout
/// (up to `outputLimit` bytes) and stderr (the first 64 KB). The program is terminated when `timeout` passes or the
/// calling task is cancelled (then `CancellationError` is thrown). The environment is inherited, so ssh finds the
/// user's agent (`SSH_AUTH_SOCK`).
enum ProcessRunner {
    static func run(_ executable: String, _ arguments: [String], input: Data? = nil, timeout: Duration,
                    outputLimit: Int = 32 << 20, started: (@Sendable (RunningProcess) -> Void)? = nil) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        // A child that exits before reading its input must not kill this process with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let running = RunningProcess(process)
        let collected = Mutex((out: Data(), err: Data()))
        let exitStatus = Mutex<Int32>(-1)
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { finished in
            exitStatus.withLock { $0 = finished.terminationStatus }
            group.leave()
        }
        do {
            try process.run()
        } catch {
            throw CustomSourceError.ssh(source: (executable as NSString).lastPathComponent,
                                        message: "cannot start \(executable): \(error.localizedDescription)")
        }
        started?(running)
        for (pipe, isError) in [(stdout, false), (stderr, true)] {
            group.enter()
            let reader = pipe.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                while let chunk = try? reader.read(upToCount: 65_536), !chunk.isEmpty {
                    collected.withLock { c in
                        if isError {
                            if c.err.count < 65_536 { c.err.append(chunk.prefix(65_536 - c.err.count)) }
                        } else if c.out.count < outputLimit {
                            c.out.append(chunk.prefix(outputLimit - c.out.count))
                        }
                    }
                }
                try? reader.close()
                group.leave()
            }
        }
        let writer = stdin.fileHandleForWriting
        DispatchQueue.global(qos: .utility).async {
            if let input, !input.isEmpty { try? writer.write(contentsOf: input) }
            try? writer.close()
        }
        let timer = DispatchWorkItem { running.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Double(timeout.components.seconds), execute: timer)

        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                group.notify(queue: .global(qos: .utility)) {
                    timer.cancel()
                    continuation.resume(returning: exitStatus.withLock { $0 })
                }
            }
        } onCancel: {
            running.terminate()
        }
        running.clear()
        try Task.checkCancellation()
        let (out, err) = collected.withLock { ($0.out, $0.err) }
        return ProcessOutput(status: status, stdout: out, stderr: String(decoding: err, as: UTF8.self),
                             wasTerminated: running.wasTerminated)
    }
}

// MARK: - SFTP connection

/// One SFTP server reached with the system's OpenSSH (`/usr/bin/sftp`) in batch mode: authentication, host keys and
/// options are whatever the user's ssh configuration, agent and known_hosts provide. RadarView never asks for, stores
/// or passes a password or key, and never relaxes host-key checking.
///
/// Every command runs as `sftp -b -` with the batch on stdin and arguments passed as a vector (no shell). Requests
/// share one SSH connection: OpenSSH connection multiplexing with the control socket in a private (0700) temporary
/// folder and `ControlPersist` of 60 s, so the master ends by itself when idle; `close()` ends it at once. The first
/// request opens the connection while the others wait, so a burst of downloads does not open several.
///
/// Remote paths are checked before use (`quoted(_:)`): letters, digits and `. _ - = + , @ /` only, no `.`/`..`
/// components, no component starting with `-`: a name from a listing can never become an sftp command, an option or a
/// wildcard.
final class SFTPConnection: Sendable {
    static let sftpPath = "/usr/bin/sftp"
    static let sshPath = "/usr/bin/ssh"
    static let listingTimeout: Duration = .seconds(120)
    /// A download that does not grow for this long is ended.
    static let stallSeconds = 90.0
    static let downloadTimeout: Duration = .seconds(3600)

    let host: String
    let user: String?
    let port: Int?
    /// The control socket path, or nil when no private folder could be made (each request then connects anew).
    let controlPath: String?
    private let gate = WarmupGate()

    init(host: String, user: String?, port: Int?, controlDirectory: String? = SFTPConnection.controlDirectory) {
        self.host = host
        self.user = user
        self.port = port
        self.controlPath = controlDirectory.map { $0 + "/" + String(format: "%016llx", VolumeStore.fnv1a(Self.key(host, user, port))) }
    }

    static func key(_ host: String, _ user: String?, _ port: Int?) -> String { "\(user ?? "")@\(host):\(port ?? 22)" }

    private static let pool = Mutex([String: SFTPConnection]())

    /// The connection of this process to `user@host:port`: sources on the same server (several trees of one archive)
    /// share it, its control master and its warm-up gate, so they never sign in once each.
    static func shared(host: String, user: String?, port: Int?) -> SFTPConnection {
        pool.withLock { pool in
            let key = Self.key(host, user, port)
            if let existing = pool[key] { return existing }
            let made = SFTPConnection(host: host, user: user, port: port)
            pool[key] = made
            return made
        }
    }

    /// A private folder for control sockets: `$TMPDIR/rvssh.XXXXXX`, mode 0700, made once per process. Nil when the
    /// path would be too long for a Unix socket or holds characters an ssh option could misread.
    static let controlDirectory: String? = {
        let base = NSTemporaryDirectory()
        var template = Array((base.hasSuffix("/") ? base : base + "/").utf8CString.dropLast()) + Array("rvssh.XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { return nil }
        let path = String(cString: made)
        // sockaddr_un holds 104 bytes; the socket name adds 17.
        guard path.utf8.count + 17 < 100, path.utf8.allSatisfy({ isPathByte($0) }) else {
            rmdir(path)
            return nil
        }
        return path
    }()

    /// The arguments before the batch: options, then `--` and the host (so a host can never be read as an option).
    var arguments: [String] {
        var a = ["-q", "-b", "-", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-o", "ServerAliveInterval=15",
                 "-o", "ServerAliveCountMax=3"]
        if let controlPath {
            a += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(controlPath)", "-o", "ControlPersist=60"]
        }
        if let port { a += ["-P", String(port)] }
        if let user { a += ["-o", "User=\(user)"] }
        return a + ["--", host]
    }

    /// The arguments of `ssh -O exit` for the control master.
    var exitArguments: [String]? {
        guard let controlPath else { return nil }
        var a = ["-o", "BatchMode=yes", "-o", "ControlPath=\(controlPath)", "-O", "exit"]
        if let port { a += ["-p", String(port)] }
        if let user { a += ["-o", "User=\(user)"] }
        return a + ["--", host]
    }

    static func isPathByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
            || "._-=+,@/".utf8.contains(byte)
    }

    /// `path` in double quotes for an sftp batch line, after checking that nothing in it can be read as anything
    /// but a plain path. Throws for anything else.
    static func quoted(_ path: String) throws -> String {
        guard !path.isEmpty, path.utf8.count <= 4096, path.utf8.allSatisfy(isPathByte) else {
            throw CustomSourceError.refused(source: "sftp", reason: "a path with characters other than letters, digits and . _ - = + , @ /")
        }
        for component in path.split(separator: "/", omittingEmptySubsequences: false).dropFirst(path.hasPrefix("/") ? 1 : 0) {
            if component.isEmpty || component == "." || component == ".." || component.hasPrefix("-") {
                throw CustomSourceError.refused(source: "sftp", reason: "the path component \"\(component.prefix(40))\"")
            }
        }
        return "\"" + path + "\""
    }

    /// Runs one batch. `started` sees the process (downloads watch it). Failures become `CustomSourceError.ssh`
    /// with OpenSSH's message and what to check, except that "not found" throws `RadarDataError.httpStatus(404)`.
    func run(_ commands: [String], timeout: Duration, sourceName: String,
             started: (@Sendable (RunningProcess) -> Void)? = nil) async throws -> ProcessOutput {
        let socketExists = controlPath.map { FileManager.default.fileExists(atPath: $0) } ?? true
        let first = await gate.enter(ready: socketExists)
        defer { if first { Task { await gate.leave() } } }
        let input = Data((commands.joined(separator: "\n") + "\n").utf8)
        let output = try await ProcessRunner.run(Self.sftpPath, arguments, input: input, timeout: timeout, started: started)
        if output.status != 0 {
            throw Self.error(output, host: host, sourceName: sourceName)
        }
        return output
    }

    /// OpenSSH's message, explained.
    static func error(_ output: ProcessOutput, host: String, sourceName: String) -> any Error {
        let lines = output.stderr.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let text = lines.suffix(3).joined(separator: " / ")
            .unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }.map(String.init).joined()
        let message = String(text.prefix(400))
        let lower = output.stderr.lowercased()
        if lower.contains("not found") || lower.contains("no such file") {
            return RadarDataError.httpStatus(code: 404, url: URL(fileURLWithPath: "/"), detail: "not found on \(host)")
        }
        if lower.contains("host key verification failed") || lower.contains("remote host identification has changed")
            || lower.contains("host key for") {
            return CustomSourceError.ssh(source: sourceName, message: "the host key of \(host) is not known or has changed (\(message)). "
                + "Connect once with ssh in Terminal to check and accept it; RadarView never accepts host keys itself.")
        }
        if lower.contains("permission denied (") || lower.contains("too many authentication failures") {
            return CustomSourceError.ssh(source: sourceName, message: "SSH sign-in to \(host) failed (\(message)). RadarView uses your own "
                + "ssh setup in batch mode (~/.ssh/config, ssh-agent): check that `ssh \(host)` works in Terminal without a prompt.")
        }
        if lower.contains("permission denied") {
            return CustomSourceError.accessDenied(source: sourceName, hint: "\(host) refused access to the file (\(message))")
        }
        if lower.contains("could not resolve") || lower.contains("connection refused") || lower.contains("timed out")
            || lower.contains("no route to host") || lower.contains("network is unreachable") || lower.contains("connection closed") {
            return CustomSourceError.ssh(source: sourceName, message: "cannot reach \(host): \(message)")
        }
        if output.wasTerminated {
            return CustomSourceError.ssh(source: sourceName, message: "sftp to \(host) did not finish in time and was stopped")
        }
        return CustomSourceError.ssh(source: sourceName, message: "sftp to \(host) failed (exit \(output.status))"
                                     + (message.isEmpty ? "" : ": \(message)"))
    }

    /// Ends the control master, if one runs.
    func close() async {
        guard let controlPath, FileManager.default.fileExists(atPath: controlPath), let exit = exitArguments else { return }
        _ = try? await ProcessRunner.run(Self.sshPath, exit, timeout: .seconds(10))
    }
}

/// Lets the first request open the connection while the others wait for it.
actor WarmupGate {
    private var opening = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// True: the caller opens the connection and must call `leave()`.
    func enter(ready: Bool) async -> Bool {
        if ready { return false }
        if !opening {
            opening = true
            return true
        }
        await withCheckedContinuation { waiters.append($0) }
        return false
    }

    func leave() {
        opening = false
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }
}

// MARK: - SFTP archive

/// A custom source on an SFTP server: one `ls -ln` batch per directory listing, downloads with `get` into a private
/// temporary folder over the shared connection, progress from the growing file.
struct SFTPArchive: ArchiveBackend {
    let sourceName: String
    let connection: SFTPConnection

    var listingConcurrency: Int { 2 }
    var narrowsByPrefix: Bool { false }
    var isRemote: Bool { true }
    var transport: (any VolumeTransport)? { SFTPTransport(archive: self) }
    func close() async { await connection.close() }

    /// The remote path of a directory: absolute, or relative to the login folder ("." for the top).
    static func remotePath(_ directory: String) -> String { directory.isEmpty ? "." : directory }

    func list(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry] {
        let path = try SFTPConnection.quoted(Self.remotePath(directory))
        do {
            let output = try await connection.run(["@ls -ln \(path)"], timeout: SFTPConnection.listingTimeout, sourceName: sourceName)
            return Self.parseListing(String(decoding: output.stdout, as: UTF8.self))
        } catch RadarDataError.httpStatus(let code, _, _) where code == 404 {
            return []
        }
    }

    /// Entries of `ls -ln` output: `perms links uid gid size month day time|year name`; the name may be a whole path
    /// (sftp prints what it was given), only its last component is kept. Symbolic links count as files. Lines that do
    /// not have this shape, and names that are not a plain path component, are skipped.
    static func parseListing(_ text: String) -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
            guard fields.count == 9, let type = fields[0].first, "-dl".contains(type), fields[0].count >= 10,
                  let size = Int(fields[4]) else { continue }
            var path = fields[8].trimmingCharacters(in: .whitespaces)
            if type == "l", let arrow = path.range(of: " -> ") { path = String(path[..<arrow.lowerBound]) }
            if path.hasSuffix("/") { path.removeLast() }
            guard let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init),
                  S3Archive.isPlainName(name), !name.contains(" ") else { continue }
            entries.append(ArchiveEntry(name: name, size: type == "-" ? size : nil, isDirectory: type == "d"))
        }
        return entries
    }

    func fileURL(directory: String, name: String, day: Date) -> URL? {
        var components = URLComponents()
        components.scheme = "sftp"
        components.user = connection.user
        components.host = connection.host
        components.port = connection.port
        let remote = directory.isEmpty ? name : directory + "/" + name
        components.path = remote.hasPrefix("/") ? remote : "/~/" + remote
        return components.url
    }

    /// The remote path a reference URL names, if it belongs to this connection.
    func remotePath(of url: URL) -> String? {
        guard url.scheme == "sftp", url.host == connection.host, url.user == connection.user, url.port == connection.port else { return nil }
        let path = url.path
        if path.hasPrefix("/~/") { return String(path.dropFirst(3)) }
        return path
    }
}

/// Downloads of an SFTP custom source: `get` into a fresh private temporary folder (a path made only of safe
/// characters), then moved over the cache's temporary file. Progress comes from the file's size; a download that
/// stops growing for `SFTPConnection.stallSeconds` is ended.
struct SFTPTransport: VolumeTransport {
    let archive: SFTPArchive

    func download(_ url: URL, to file: URL, expectedBytes: Int?, progress: ProgressFanout) async throws {
        guard let remote = archive.remotePath(of: url) else {
            throw CustomSourceError.refused(source: archive.sourceName, reason: "a download from \(url.host ?? "another host")")
        }
        let source = try SFTPConnection.quoted(remote)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rvsftp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appendingPathComponent("download", isDirectory: false)
        let target = try SFTPConnection.quoted(local.path)

        let watcher = Mutex<Task<Void, Never>?>(nil)
        defer { watcher.withLock { $0?.cancel() } }
        _ = try await archive.connection.run(["@get \(source) \(target)"], timeout: SFTPConnection.downloadTimeout,
                                             sourceName: archive.sourceName) { running in
            let task = Task.detached {
                var last = -1, lastChange = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(400))
                    let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int) ?? 0
                    if size != last {
                        last = size
                        lastChange = Date()
                        if let expectedBytes, expectedBytes > 0 { progress.report(min(0.999, Double(size) / Double(expectedBytes))) }
                    } else if Date().timeIntervalSince(lastChange) > SFTPConnection.stallSeconds {
                        running.terminate()
                        return
                    }
                }
            }
            watcher.withLock { $0 = task }
        }
        guard FileManager.default.fileExists(atPath: local.path) else {
            throw CustomSourceError.ssh(source: archive.sourceName, message: "sftp reported no error but wrote no file for \(url.lastPathComponent)")
        }
        if let expectedBytes, let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size]) as? Int,
           expectedBytes > 0, size != expectedBytes {
            throw RadarDataError.invalidResponse(url: url, reason: "truncated: \(size) of \(expectedBytes) bytes")
        }
        _ = try? FileManager.default.removeItem(at: file)
        do {
            try FileManager.default.moveItem(at: local, to: file)
        } catch {
            throw RadarDataError.fileSystem(path: file.path, reason: error.localizedDescription)
        }
    }
}
