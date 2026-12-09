import Foundation
import RadarCore
import Synchronization

/// Counts the bytes the environment providers download within a task tree (set with `$current.withValue`), so a
/// fetch can report what it really cost, cached reads excluded.
public final class EnvironmentByteCounter: Sendable {
    private let total = Mutex<Int64>(0)
    public init() {}
    public var bytes: Int64 { total.withLock { $0 } }
    func add(_ n: Int64) { total.withLock { $0 += n } }
    @TaskLocal public static var current: EnvironmentByteCounter?
}

/// HTTP for the environment providers: GET and range-GET with retries on overload and transient network errors,
/// optional pacing, readable errors, cancellation, and a streamed download to a file with progress.
enum EnvironmentHTTP {
    /// Session for Google Cloud Storage (ARCO-ERA5): HTTP/2, so many range requests share a connection; more
    /// connections per host than the shared session for HTTP/1.1 fallbacks.
    static let storageSession: URLSession = {
        let configuration = RadarHTTP.makeConfiguration()
        configuration.httpMaximumConnectionsPerHost = 24
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration)
    }()

    struct Response: Sendable {
        var data: Data
        var status: Int
        var headers: [String: String]
    }

    /// Statuses retried after each of `retryDelays`.
    static let retryStatuses: Set<Int> = [429, 500, 502, 503, 504]

    /// GET `url` (optionally a byte range, end exclusive). 2xx returns the body; 204 returns an empty body; 404
    /// returns status 404 when `allowNotFound`; other statuses throw `RadarDataError.httpStatus` with the service's
    /// error text. Overload statuses and dropped connections are retried after each of `retryDelays`. A range
    /// answer must have exactly the bytes asked for, or fewer when `allowShort` (a range past the object's end).
    static func get(_ url: URL, session: URLSession, range: Range<Int>? = nil, accept: String? = nil, pacer: RequestPacer? = nil,
                    retryDelays: [Duration] = [.seconds(1), .seconds(4)], allowNotFound: Bool = false,
                    allowShort: Bool = false) async throws -> Response {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            if let pacer { try await pacer.acquire() }
            var request = URLRequest(url: url)
            request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
            if let range {
                guard range.lowerBound >= 0, range.upperBound > range.lowerBound else {
                    throw RadarDataError.invalidResponse(url: url, reason: "empty byte range \(range)")
                }
                request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            }
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError where transient(error) && attempt < retryDelays.count {
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
                continue
            }
            EnvironmentByteCounter.current?.add(Int64(data.count))
            guard let http = response as? HTTPURLResponse else {
                throw RadarDataError.invalidResponse(url: url, reason: "not an HTTP response")
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let k = key as? String, let v = value as? String { headers[k.lowercased()] = v }
            }
            switch http.statusCode {
            case 200..<300:
                if let range, http.statusCode == 200 {
                    // The server ignored the range: cut it out of the whole body.
                    let end = allowShort ? min(range.upperBound, data.count) : range.upperBound
                    guard data.count >= end, end > range.lowerBound else {
                        throw RadarDataError.invalidResponse(url: url, reason: "range \(range) beyond the \(data.count)-byte body")
                    }
                    return Response(data: data.subdata(in: (data.startIndex + range.lowerBound)..<(data.startIndex + end)),
                                    status: 206, headers: headers)
                }
                if let range, data.count > range.count || (data.count < range.count && !allowShort) || data.isEmpty {
                    throw RadarDataError.invalidResponse(url: url, reason: "asked for \(range.count) bytes, got \(data.count)")
                }
                return Response(data: data, status: http.statusCode, headers: headers)
            case 404 where allowNotFound:
                return Response(data: Data(), status: 404, headers: headers)
            case let code where retryStatuses.contains(code) && attempt < retryDelays.count:
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
            default:
                throw RadarDataError.httpStatus(code: http.statusCode, url: url, detail: errorText(data))
            }
        }
    }

    /// The readable part of an error body: Open-Meteo's `reason`, FMI's exception text or EDR `detail`, else an
    /// excerpt.
    static func errorText(_ body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let reason = object["reason"] as? String {
            return reason
        }
        return FMIOpenData.errorText(body)
    }

    static func transient(_ error: URLError) -> Bool {
        // Offline and DNS failures are not retried: they fail fast with the system's text.
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed].contains(error.code)
    }

    /// Downloads `url` to `destination` (a URLSession download task: the body goes straight to disk), reporting
    /// bytes as they arrive. Returns the byte count. Cancellable.
    static func download(_ url: URL, to destination: URL, session: URLSession, sourceID: String,
                         progress: EnvironmentProgressHandler?) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let temporary: URL, response: URLResponse
        do {
            (temporary, response) = try await session.download(for: request, delegate: DownloadProgress(sourceID: sourceID, progress: progress))
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw RadarDataError.invalidResponse(url: url, reason: "not an HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let body = (try? FileHandle(forReadingFrom: temporary)).flatMap { try? $0.read(upToCount: 4096) } ?? Data()
            throw RadarDataError.httpStatus(code: http.statusCode, url: url, detail: errorText(body))
        }
        let written = Int64(clamping: ((try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0)
        EnvironmentByteCounter.current?.add(written)
        if http.expectedContentLength > 0 && written != http.expectedContentLength {
            throw RadarDataError.invalidResponse(url: url, reason: "download ended at \(written) of \(http.expectedContentLength) bytes")
        }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw RadarDataError.fileSystem(path: destination.path, reason: error.localizedDescription)
        }
        progress?(EnvironmentProgress(sourceID: sourceID, phase: "download", completed: Int(clamping: written),
                                      total: Int(clamping: written), bytes: written))
        return written
    }
}

/// Reports a download task's progress (called on the session's delegate queue).
private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, Sendable {
    let sourceID: String
    let progress: EnvironmentProgressHandler?

    init(sourceID: String, progress: EnvironmentProgressHandler?) {
        self.sourceID = sourceID
        self.progress = progress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress?(EnvironmentProgress(sourceID: sourceID, phase: "download", completed: Int(clamping: totalBytesWritten),
                                      total: Int(clamping: max(0, totalBytesExpectedToWrite)), bytes: totalBytesWritten))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// Small helpers to read numbers from untyped JSON without force casts or unchecked conversions.
enum JSONNumber {
    static func double(_ any: Any?) -> Double? {
        switch any {
        case let d as Double: return d.isFinite ? d : nil
        case let i as Int: return Double(i)
        case let n as NSNumber: let d = n.doubleValue; return d.isFinite ? d : nil
        case let s as String: return Double(s).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }

    /// An integer only when the value is an exact integer in range.
    static func int(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let d as Double: return Int(exactly: d)
        case let n as NSNumber: return Int(exactly: n.doubleValue)
        case let s as String: return Int(s)
        default: return nil
        }
    }

    static func doubles(_ any: Any?) -> [Double?]? {
        guard let array = any as? [Any] else { return nil }
        return array.map { $0 is NSNull ? nil : double($0) }
    }
}
