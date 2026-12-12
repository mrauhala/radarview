import Foundation
import Synchronization

/// The credential of an S3 custom source, read once and kept for the life of the source (a reload of the
/// configuration, or saving keys in the settings, makes new sources). `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`
/// win when the source allows the environment; otherwise the named Keychain item. None: anonymous requests.
final class S3CredentialProvider: Sendable {
    let name: String?
    let useEnvironment: Bool
    let store: any CredentialStore
    let environment: [String: String]
    private struct Cache {
        var loaded = false
        var credential: S3Credential?
        var problem: String?
    }
    private let cache = Mutex(Cache())

    init(name: String?, useEnvironment: Bool, store: any CredentialStore, environment: [String: String]) {
        self.name = name
        self.useEnvironment = useEnvironment
        self.store = store
        self.environment = useEnvironment ? environment : [:]
    }

    func credential() -> S3Credential? {
        if let hit = cache.withLock({ $0.loaded ? Optional($0.credential) : nil }) { return hit }
        var found: S3Credential?
        var problem: String?
        if useEnvironment, let env = S3Credential.fromEnvironment(environment) {
            found = env
        } else if let name {
            do {
                found = try store.credential(named: name)
            } catch {
                problem = (error as? LocalizedError)?.errorDescription ?? "the Keychain item could not be read"
            }
        }
        cache.withLock { $0 = Cache(loaded: true, credential: found, problem: problem) }
        return found
    }

    /// What to do about a 401/403, for the error message (never the key itself).
    func hint(code: String?) -> String {
        let has = credential() != nil
        if code == "SignatureDoesNotMatch" {
            return "the store rejected the request signature: check the secret key and the source's \"region\""
        }
        if code == "InvalidAccessKeyId" { return "the store does not know the access key of credential \"\(name ?? "")\"" }
        if has {
            let which = useEnvironment && S3Credential.fromEnvironment(environment) != nil ? "AWS_ACCESS_KEY_ID" : "credential \"\(name ?? "")\""
            return "the key of \(which) has no access here (S3 error \(code ?? "AccessDenied")): check its permissions and the region"
        }
        if let problem = cache.withLock({ $0.problem }) { return "this source needs credentials; \(problem)" }
        if let name {
            return "this source needs credentials: enter the access key and secret of \"\(name)\" in Settings ▸ Sources"
                + (useEnvironment ? " (or set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY)" : "")
        }
        if useEnvironment { return "this source needs credentials: set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY" }
        return "this source needs credentials: give it a \"credential\" name in sources.json and enter the keys in Settings ▸ Sources"
    }
}

/// An S3-compatible object store (AWS, Ceph RGW, MinIO…): ListObjectsV2 per day prefix (with continuation), objects
/// by GET; anonymous, or signed with AWS Signature V4 (`S3Signer`). Signed requests go only to the configured endpoint,
/// and redirects of signed requests are refused (the `Authorization` header never reaches another host).
struct S3Archive: ArchiveBackend {
    let sourceName: String
    /// `https://host[:port]` (http only for localhost, checked by the configuration).
    let endpoint: URL
    let bucket: ArchiveTemplate
    let addressing: CustomSourceDefinition.Addressing
    let region: String
    let credentials: S3CredentialProvider
    let session: URLSession
    static let maximumPages = 200

    var listingConcurrency: Int { 4 }
    var narrowsByPrefix: Bool { true }
    var isRemote: Bool { true }
    var transport: (any VolumeTransport)? { S3Transport(archive: self) }
    func close() async {}

    /// `https://host/bucket/` (path style) or `https://bucket.host/` (virtual-hosted) for `day`'s year.
    func bucketBase(day: Date) throws -> String {
        let name = try bucket.expand(ArchiveTemplate.Values(day: day))
        let scheme = endpoint.scheme ?? "https"
        let host = endpoint.host ?? ""
        let port = endpoint.port.map { ":\($0)" } ?? ""
        switch addressing {
        case .path: return "\(scheme)://\(host)\(port)/\(name)/"
        case .virtual: return "\(scheme)://\(name).\(host)\(port)/"
        }
    }

    func fileURL(directory: String, name: String, day: Date) -> URL? {
        guard let base = try? bucketBase(day: day) else { return nil }
        let key = directory.isEmpty ? name : directory + "/" + name
        return URL(string: base + S3Signer.encodePath(key))
    }

    func list(_ directory: String, day: Date, namePrefix: String) async throws -> [ArchiveEntry] {
        let base = try bucketBase(day: day)
        let folder = directory.isEmpty ? "" : directory + "/"
        var entries: [ArchiveEntry] = []
        var token: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            var query = [("delimiter", "/"), ("list-type", "2"), ("prefix", folder + namePrefix)]
            if let token { query.append(("continuation-token", token)) }
            let text = query.sorted { $0.0 < $1.0 }.map { "\(S3Signer.encode($0.0))=\(S3Signer.encode($0.1))" }.joined(separator: "&")
            guard let url = URL(string: base + "?" + text) else {
                throw CustomSourceError.refused(source: sourceName, reason: "a listing URL that is not valid")
            }
            let data: Data
            do {
                data = try await get(url)
            } catch RadarDataError.httpStatus(let code, _, _) where code == 404 {
                return entries   // no bucket for this year, or no such prefix: nothing that day
            }
            let page = try S3ListingParser.parse(data, source: sourceName)
            for object in page.objects where object.key.hasPrefix(folder) {
                let name = String(object.key.dropFirst(folder.count))
                if Self.isPlainName(name) { entries.append(ArchiveEntry(name: name, size: object.size, isDirectory: false)) }
            }
            for prefix in page.commonPrefixes where prefix.hasPrefix(folder) {
                var name = String(prefix.dropFirst(folder.count))
                if name.hasSuffix("/") { name.removeLast() }
                if Self.isPlainName(name) { entries.append(ArchiveEntry(name: name, size: nil, isDirectory: true)) }
            }
            pages += 1
            guard page.isTruncated, let next = page.nextContinuationToken, !next.isEmpty, next != token,
                  pages < Self.maximumPages else { break }
            token = next
        } while true
        return entries
    }

    /// One path component: not empty, no "/", not "." or "..", no control characters.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && name.utf8.count <= 1024
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    }

    // MARK: Requests

    /// True when `url` points at the configured endpoint (any bucket of it).
    func isOwn(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == endpoint.scheme?.lowercased(), url.port == endpoint.port,
              let host = url.host?.lowercased(), let own = endpoint.host?.lowercased() else { return false }
        return addressing == .path ? host == own : host.hasSuffix("." + own)
    }

    /// A GET for `url`, signed when there is a credential.
    func request(_ url: URL) throws -> (URLRequest, signed: Bool) {
        var request = URLRequest(url: url)
        request.setValue(RadarHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        guard let credential = credentials.credential() else { return (request, false) }
        guard isOwn(url) else { throw CustomSourceError.refused(source: sourceName, reason: "to sign a request to \(url.host ?? "another host")") }
        S3Signer.authorize(&request, credential: credential, region: region)
        return (request, true)
    }

    func get(_ url: URL) async throws -> Data {
        let (request, signed) = try request(url)
        let (data, response) = try await session.data(for: request, delegate: signed ? RedirectRefusal.shared : nil)
        do {
            try RadarHTTP.check(response, url: url, body: data)
        } catch RadarDataError.httpStatus(let code, _, _) where code == 401 || code == 403 {
            throw CustomSourceError.accessDenied(source: sourceName, hint: credentials.hint(code: Self.errorCode(data)))
        }
        return data
    }

    /// `<Error><Code>…</Code>` of an S3 error body.
    static func errorCode(_ body: Data?) -> String? {
        guard let body, let text = String(data: body.prefix(4096), encoding: .utf8),
              let match = text.firstMatch(of: /<Code>([A-Za-z0-9.]{1,64})<\/Code>/) else { return nil }
        return String(match.1)
    }
}

/// Refuses every redirect of a signed request: the 3xx answer is returned as it is (and reported as an error).
final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RedirectRefusal()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Object downloads of an S3 custom source: streamed into the cache's temporary file, signed when there is a
/// credential (redirects then refused), 401/403 explained.
struct S3Transport: VolumeTransport {
    let archive: S3Archive

    func download(_ url: URL, to file: URL, expectedBytes: Int?, progress: ProgressFanout) async throws {
        let (request, signed) = try archive.request(url)
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: file)
        } catch {
            throw RadarDataError.fileSystem(path: file.path, reason: error.localizedDescription)
        }
        let transfer = StreamingTransfer(handle: handle, url: url, expectedBytes: expectedBytes, progress: progress,
                                         refusesRedirects: signed)
        do {
            try await transfer.run(session: archive.session, request: request)
            try handle.close()
        } catch RadarDataError.httpStatus(let code, _, let detail) where code == 401 || code == 403 {
            try? handle.close()
            throw CustomSourceError.accessDenied(source: archive.sourceName, hint: archive.credentials.hint(code: Self.code(in: detail)))
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// The S3 error code in an error-body excerpt.
    static func code(in detail: String) -> String? {
        detail.firstMatch(of: /<Code>([A-Za-z0-9.]{1,64})<\/Code>/).map { String($0.1) }
    }
}
