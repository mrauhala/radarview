import Foundation
import Synchronization

/// A bidirectional stream of newline-delimited JSON-RPC messages (stdio, a Unix socket, or memory in tests).
public protocol MCPTransport: Sendable {
    /// Incoming lines. Finishes when the peer closes its side.
    var incoming: AsyncStream<LineSplitter.Item> { get }
    /// Writes one message followed by a newline. Messages are written whole and in call order.
    func send(_ message: Data) async
    func close()
}

/// A transport over two file descriptors (stdin/stdout, or one socket for both). Reading runs on its own thread,
/// waiting in `poll(2)` on the descriptor and a wake pipe so `close()` always ends it (also for stdin and pipes,
/// where `shutdown(2)` does not apply); writes go through a serial queue so a slow reader never blocks the
/// caller's executor.
public final class FileDescriptorTransport: MCPTransport, @unchecked Sendable {
    public let incoming: AsyncStream<LineSplitter.Item>
    private let continuation: AsyncStream<LineSplitter.Item>.Continuation
    private let readFD: Int32
    private let writeFD: Int32
    private let closesDescriptors: Bool
    private let writeQueue = DispatchQueue(label: "RadarMCP.transport.write")
    private let closed = Flag()
    /// Write end of the reader's wake pipe (-1 if it could not be made: then only end of file ends the reader).
    private let wakeFD: Int32
    private let readerFinished = DispatchSemaphore(value: 0)

    /// `closesDescriptors`: close both descriptors on `close()` (sockets); stdio leaves them open.
    public init(readFD: Int32, writeFD: Int32, closesDescriptors: Bool, maximumLineLength: Int = 16 << 20) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.closesDescriptors = closesDescriptors
        (incoming, continuation) = AsyncStream.makeStream(of: LineSplitter.Item.self, bufferingPolicy: .unbounded)
        var pipeFDs: [Int32] = [-1, -1]
        if pipe(&pipeFDs) != 0 { pipeFDs = [-1, -1] }
        wakeFD = pipeFDs[1]
        // The reader may have ended at end of file (closing the read end) before close() writes: no SIGPIPE then.
        if wakeFD >= 0 { _ = fcntl(wakeFD, F_SETNOSIGPIPE, 1) }
        let wakeRead = pipeFDs[0]
        let continuation = self.continuation, finished = readerFinished
        let fd = readFD
        let thread = Thread {
            var splitter = LineSplitter(maximumLineLength: maximumLineLength)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                if wakeRead >= 0, !FDWait.readable(fd, wake: wakeRead) { break }
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n < 0, errno == EINTR || errno == EAGAIN { continue }
                guard n > 0 else { break }
                for item in splitter.feed(Data(buffer[0..<n])) { continuation.yield(item) }
            }
            continuation.finish()
            if wakeRead >= 0 { Darwin.close(wakeRead) }
            finished.signal()
        }
        thread.name = "RadarMCP.transport.read"
        thread.start()
    }

    /// Waits until the reader thread has ended (after `close()` or end of file); false on timeout.
    func waitUntilReaderEnded(timeout: TimeInterval) -> Bool {
        guard readerFinished.wait(timeout: .now() + timeout) == .success else { return false }
        readerFinished.signal()
        return true
    }

    public func send(_ message: Data) async {
        var line = message
        line.append(0x0A)
        let data = line
        let fd = writeFD
        let closed = self.closed
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writeQueue.async {
                if !closed.value { _ = Self.writeAll(fd, data) }
                done.resume()
            }
        }
    }

    public func close() {
        guard closed.set() else { return }
        continuation.finish()
        // The wake pipe ends the reader's poll(2); shutdown(2) also tells a socket peer at once.
        if wakeFD >= 0 {
            var byte: UInt8 = 1
            _ = write(wakeFD, &byte, 1)
        }
        if closesDescriptors { shutdown(readFD, SHUT_RDWR) }
        let fds = closesDescriptors ? Set([readFD, writeFD]) : []
        let wake = wakeFD, finished = readerFinished
        // Descriptors are closed once the reader has left read(2) (no reuse race) and queued writes are done.
        writeQueue.async {
            _ = finished.wait(timeout: .now() + 5)
            finished.signal()
            for fd in fds { Darwin.close(fd) }
            if wake >= 0 { Darwin.close(wake) }
        }
    }

    /// Writes every byte (retrying partial writes and EINTR); false when the peer is gone.
    @discardableResult
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                left -= n
                p += n
            }
            return true
        }
    }
}

/// A thread-safe flag that is set once.
final class Flag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    /// Sets the flag; true when this call set it (false when it was already set).
    func set() -> Bool {
        state.withLock { v in
            defer { v = true }
            return !v
        }
    }
}

/// In-memory transport for tests and for running a session inside one process.
public final class MemoryTransport: MCPTransport, @unchecked Sendable {
    public let incoming: AsyncStream<LineSplitter.Item>
    private let input: AsyncStream<LineSplitter.Item>.Continuation
    private let output: AsyncStream<Data>.Continuation
    /// What the server wrote, one message per element.
    public let outgoing: AsyncStream<Data>

    public init() {
        (incoming, input) = AsyncStream.makeStream(of: LineSplitter.Item.self, bufferingPolicy: .unbounded)
        (outgoing, output) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
    }

    /// Delivers one client message to the server.
    public func deliver(_ message: JSONValue) {
        if let data = try? message.encoded() { input.yield(.line(data)) }
    }

    public func deliver(raw: Data) {
        input.yield(.line(raw))
    }

    /// Ends the client's side (the server's `run()` returns).
    public func finishInput() {
        input.finish()
    }

    public func send(_ message: Data) async {
        output.yield(message)
    }

    public func close() {
        input.finish()
        output.finish()
    }
}
