import Foundation
import RadarModel
import Synchronization
import Testing
@testable import RadarData

// Custom sources on S3-compatible stores and SFTP servers: signing against AWS's published examples, listing and
// downloads through the stubbed transport, sftp argument vectors, quoting and output parsing (no live connection).

private func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s))!
}

@Suite struct S3SignerTests {
    /// AWS Signature V4 test suite, "get-vanilla" and "get-vanilla-query-order-key-case".
    static let suiteCredential = S3Credential(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
    /// The S3 documentation's examples (examplebucket, 24 May 2013).
    static let s3Credential = S3Credential(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")

    @Test func signsTheTestSuiteExamples() throws {
        let date = utc(2015, 8, 30, 12, 36)
        let vanilla = S3Signer.sign(method: "GET", url: URL(string: "https://example.amazonaws.com/")!,
                                    headers: ["X-Amz-Date": "20150830T123600Z"], payloadHash: S3Signer.emptyPayloadHash,
                                    credential: Self.suiteCredential, region: "us-east-1", service: "service", date: date)
        #expect(vanilla.canonicalRequest == """
            GET
            /

            host:example.amazonaws.com
            x-amz-date:20150830T123600Z

            host;x-amz-date
            e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
            """)
        #expect(vanilla.stringToSign == """
            AWS4-HMAC-SHA256
            20150830T123600Z
            20150830/us-east-1/service/aws4_request
            bb579772317eb040ac9ed261061d46c1f17a8133879d6129b6e1c25292927e63
            """)
        #expect(vanilla.signature == "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")
        #expect(vanilla.authorization == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, "
                + "SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31")

        let ordered = S3Signer.sign(method: "GET", url: URL(string: "https://example.amazonaws.com/?Param2=value2&Param1=value1")!,
                                    headers: ["X-Amz-Date": "20150830T123600Z"], payloadHash: S3Signer.emptyPayloadHash,
                                    credential: Self.suiteCredential, region: "us-east-1", service: "service", date: date)
        #expect(ordered.canonicalRequest.split(separator: "\n", omittingEmptySubsequences: false)[2] == "Param1=value1&Param2=value2")
        #expect(ordered.signature == "b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500")
    }

    @Test func signsTheS3Examples() {
        let date = utc(2013, 5, 24)
        let headers = ["x-amz-date": "20130524T000000Z", "x-amz-content-sha256": S3Signer.emptyPayloadHash]
        var withRange = headers
        withRange["Range"] = "bytes=0-9"
        let object = S3Signer.sign(method: "GET", url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!, headers: withRange,
                                   payloadHash: S3Signer.emptyPayloadHash, credential: Self.s3Credential, region: "us-east-1", date: date)
        #expect(object.canonicalRequest == """
            GET
            /test.txt

            host:examplebucket.s3.amazonaws.com
            range:bytes=0-9
            x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
            x-amz-date:20130524T000000Z

            host;range;x-amz-content-sha256;x-amz-date
            e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
            """)
        #expect(object.stringToSign.hasSuffix("\n7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972"))
        #expect(object.signature == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")

        let list = S3Signer.sign(method: "GET", url: URL(string: "https://examplebucket.s3.amazonaws.com/?max-keys=2&prefix=J")!,
                                 headers: headers, payloadHash: S3Signer.emptyPayloadHash, credential: Self.s3Credential,
                                 region: "us-east-1", date: date)
        #expect(list.canonicalRequest.split(separator: "\n", omittingEmptySubsequences: false)[2] == "max-keys=2&prefix=J")
        #expect(list.signature == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")

        let lifecycle = S3Signer.sign(method: "GET", url: URL(string: "https://examplebucket.s3.amazonaws.com/?lifecycle")!,
                                      headers: headers, payloadHash: S3Signer.emptyPayloadHash, credential: Self.s3Credential,
                                      region: "us-east-1", date: date)
        #expect(lifecycle.canonicalRequest.split(separator: "\n", omittingEmptySubsequences: false)[2] == "lifecycle=")
        #expect(lifecycle.signature == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543")
    }

    @Test func encodesQueriesAndKeys() {
        let url = URL(string: "https://objects.example.org/b-2020?prefix=a%2fb%2B%3D&list-type=2&continuation-token=1%2Fx%3D%3D&delimiter=%2F&e=%7E%20")!
        #expect(S3Signer.canonicalQuery(url) == "continuation-token=1%2Fx%3D%3D&delimiter=%2F&e=~%20&list-type=2&prefix=a%2Fb%2B%3D")
        #expect(S3Signer.encode("2020/07/01 a+b=c~") == "2020%2F07%2F01%20a%2Bb%3Dc~")
        #expect(S3Signer.encodePath("2020/07/01/x y+z.h5") == "2020/07/01/x%20y%2Bz.h5")
        #expect(S3Signer.canonicalURI(URL(string: "https://objects.example.org/b-2020/2020/x%2By.h5")!) == "/b-2020/2020/x%2By.h5")
        #expect(S3Signer.hostHeader(URL(string: "https://objects.example.org:443/")!) == "objects.example.org")
        #expect(S3Signer.hostHeader(URL(string: "http://localhost:9000/")!) == "localhost:9000")
    }

    /// GETs carry the SHA-256 of the empty payload (not UNSIGNED-PAYLOAD), and the payload hash is part of the signature.
    @Test func authorizesWithTheEmptyPayloadHash() {
        var request = URLRequest(url: URL(string: "https://objects.example.org/radar-2020/2020/07/01/x.h5")!)
        let credential = S3Credential(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret-key-example", sessionToken: "token-example")
        S3Signer.authorize(&request, credential: credential, region: "us-east-1", date: utc(2020, 7, 1, 12))
        #expect(request.value(forHTTPHeaderField: "x-amz-content-sha256") == S3Signer.emptyPayloadHash)
        #expect(request.value(forHTTPHeaderField: "x-amz-date") == "20200701T120000Z")
        #expect(request.value(forHTTPHeaderField: "x-amz-security-token") == "token-example")
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        #expect(authorization.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20200701/us-east-1/s3/aws4_request, "
                                        + "SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature="))
        #expect(!authorization.contains("secret-key-example"))
        let headers = ["x-amz-date": "20200701T120000Z"]
        let a = S3Signer.sign(method: "GET", url: request.url!, headers: headers, payloadHash: S3Signer.emptyPayloadHash,
                              credential: credential, region: "us-east-1", date: utc(2020, 7, 1, 12))
        let b = S3Signer.sign(method: "GET", url: request.url!, headers: headers, payloadHash: S3Signer.unsignedPayload,
                              credential: credential, region: "us-east-1", date: utc(2020, 7, 1, 12))
        #expect(a.signature != b.signature && b.canonicalRequest.hasSuffix("\nUNSIGNED-PAYLOAD"))
    }
}

@Suite struct S3CustomSourceTests {
    static func page(_ keys: [(String, Int)], prefixes: [String] = [], token: String? = nil) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        xml += "<IsTruncated>\(token != nil)</IsTruncated>"
        if let token { xml += "<NextContinuationToken>\(token)</NextContinuationToken>" }
        for (key, size) in keys { xml += "<Contents><Key>\(key)</Key><Size>\(size)</Size><ETag>&quot;e&quot;</ETag></Contents>" }
        for prefix in prefixes { xml += "<CommonPrefixes><Prefix>\(prefix)</Prefix></CommonPrefixes>" }
        return xml + "</ListBucketResult>"
    }

    static let denied = "<?xml version=\"1.0\"?><Error><Code>AccessDenied</Code><Message></Message></Error>"

    func source(host: String, credential: String? = nil, store: InMemoryCredentialStore = InMemoryCredentialStore(),
                environment: [String: String] = [:], env: Bool = false) throws -> CustomRadarSource {
        var d = CustomSourceDefinition(id: "objects", name: "Objects", kind: .s3, directory: "{yyyy}/{MM}/{dd}/{site}/",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site}_{any}.h5")
        d.endpoint = "https://\(host)"
        d.bucket = "radar-{yyyy}"
        d.credential = credential
        d.environmentCredentials = env ? true : nil
        return CustomRadarSource(try d.resolved(), credentials: store, session: MockURLProtocol.session(), environment: environment)
    }

    @Test func listsADayWithContinuation() async throws {
        let (host, log) = MockURLProtocol.register { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard request.url?.path == "/radar-2020", query["list-type"] == "2", query["delimiter"] == "/",
                  query["prefix"] == "2020/07/01/abcde/20200701" else { return .text("bad request", status: 400) }
            if query["continuation-token"] == nil {
                return .text(Self.page([("2020/07/01/abcde/202007010000_abcde_PVOL.h5", 100),
                                        ("2020/07/01/abcde/202007010005_abcde_PVOL.h5", 200)], token: "tok/en+1="))
            }
            guard query["continuation-token"] == "tok/en+1=" else { return .text("bad token", status: 400) }
            return .text(Self.page([("2020/07/01/abcde/202007010010_abcde_PVOL.h5", 300),
                                    ("2020/07/01/abcde/202007010015_fghij_PVOL.h5", 300),
                                    ("2020/07/01/abcde/notes.txt", 1),
                                    ("2020/07/01/abcde/sub/202007010020_abcde_PVOL.h5", 1)]))
        }
        let source = try source(host: host)
        let site = RadarSite(id: "abcde", name: "abcde", latitude: .nan, longitude: .nan, height: 0)
        let volumes = try await source.volumes(site: site, in: DateInterval(start: utc(2020, 7, 1), end: utc(2020, 7, 1, 23, 59)))
        #expect(volumes.map { $0.url.absoluteString } == [0, 5, 10].map {
            "https://\(host)/radar-2020/2020/07/01/abcde/2020070100\(String(format: "%02d", $0))_abcde_PVOL.h5"
        })
        #expect(volumes.map(\.byteCount) == [100, 200, 300])
        #expect(log.count == 2)
        // The continuation token is sent percent-encoded; requests are anonymous without a credential.
        #expect(log.requests[1].url?.absoluteString.contains("continuation-token=tok%2Fen%2B1%3D") == true)
        #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        #expect(log.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == RadarHTTP.userAgent })
        // A past day is listed once.
        _ = try await source.volumes(site: site, in: DateInterval(start: utc(2020, 7, 1), end: utc(2020, 7, 1, 1)))
        #expect(log.count == 2)
    }

    @Test func discoversSitesFromCommonPrefixes() async throws {
        let (host, log) = MockURLProtocol.register { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard items.contains(where: { $0.name == "prefix" && $0.value == "2020/07/01/" }) else { return .text("", status: 400) }
            return .text(Self.page([], prefixes: ["2020/07/01/abcde/", "2020/07/01/fghij/", "2020/07/01/../", "2020/07/01/a b/",
                                                  "2020/07/01/x/y/"]))
        }
        let source = try source(host: host)
        #expect(try await source.discoverSites(on: utc(2020, 7, 1)) == ["abcde", "fghij"])
        #expect(log.count == 1)
    }

    @Test func explainsAccessDenied() async throws {
        let (host, _) = MockURLProtocol.register { _ in .text(Self.denied, status: 403) }
        let source = try source(host: host, credential: "archive-ro")
        let site = RadarSite(id: "abcde", name: "abcde", latitude: 0, longitude: 0, height: 0)
        do {
            _ = try await source.volumes(site: site, in: DateInterval(start: utc(2021, 7, 1), duration: 3600))
            Issue.record("expected access denied")
        } catch let error as CustomSourceError {
            let text = error.localizedDescription
            #expect(text.contains("access denied: this source needs credentials"))
            #expect(text.contains("\"archive-ro\"") && text.contains("Settings ▸ Sources"))
        }
        // The download through the store says the same.
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("rv-s3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = VolumeStore(cacheDirectory: cache, session: MockURLProtocol.session(), byteLimit: 1 << 30,
                                transports: { $0 == source.id ? source.transport : nil })
        let reference = VolumeReference(sourceID: "objects", siteID: "abcde", nominalTime: utc(2020, 7, 1),
                                        url: URL(string: "https://\(host)/radar-2020/2020/07/01/abcde/202007010000_abcde_PVOL.h5")!)
        await #expect(throws: CustomSourceError.accessDenied(
            source: "Objects", hint: "this source needs credentials: enter the access key and secret of \"archive-ro\" in Settings ▸ Sources")) {
            _ = try await store.localURL(for: reference)
        }
        #expect(!FileManager.default.fileExists(atPath: store.cacheURL(for: reference).path))
    }

    @Test func signsListingsAndDownloadsWithTheStoredKey() async throws {
        let body = Data((0..<5000).map { UInt8($0 % 251) })
        let (host, log) = MockURLProtocol.register { request in
            guard request.value(forHTTPHeaderField: "Authorization") != nil else { return .text(Self.denied, status: 403) }
            if request.url?.query?.contains("list-type") == true {
                return .text(Self.page([("2020/07/01/abcde/202007010000_abcde_PVOL.h5", body.count)]))
            }
            return .body(body)
        }
        let key = S3Credential(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret-key-example")
        let store = InMemoryCredentialStore(["archive-ro": key])
        let source = try source(host: host, credential: "archive-ro", store: store)
        let site = RadarSite(id: "abcde", name: "abcde", latitude: 0, longitude: 0, height: 0)
        let volumes = try await source.volumes(site: site, in: DateInterval(start: utc(2020, 7, 1), duration: 3600))
        #expect(volumes.count == 1)
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("rv-s3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let volumeStore = VolumeStore(cacheDirectory: cache, session: MockURLProtocol.session(), byteLimit: 1 << 30,
                                      transports: { $0 == source.id ? source.transport : nil })
        let local = try await volumeStore.localURL(for: volumes[0])
        #expect(try Data(contentsOf: local) == body)
        #expect(local.path.hasSuffix("/objects/abcde/202007010000_abcde_PVOL.h5"))
        // Every request is signed with the stored key; the secret is read once.
        #expect(log.count == 2 && store.readCount == 1)
        for request in log.requests {
            let date = try #require(request.value(forHTTPHeaderField: "x-amz-date"))
            let time = try #require(Self.parseAmzDate(date))
            let expected = S3Signer.sign(method: "GET", url: request.url!, headers: [
                "x-amz-date": date, "x-amz-content-sha256": S3Signer.emptyPayloadHash,
            ], payloadHash: S3Signer.emptyPayloadHash, credential: key, region: "us-east-1", date: time)
            #expect(request.value(forHTTPHeaderField: "Authorization") == expected.authorization)
        }
    }

    @Test func environmentCredentialsWinWhenAllowed() throws {
        let store = InMemoryCredentialStore(["named": S3Credential(accessKeyID: "STORED", secretAccessKey: "stored-secret")])
        let environment = ["AWS_ACCESS_KEY_ID": "FROMENV", "AWS_SECRET_ACCESS_KEY": "env-secret-value"]
        let allowed = S3CredentialProvider(name: "named", useEnvironment: true, store: store, environment: environment)
        #expect(allowed.credential()?.accessKeyID == "FROMENV" && store.readCount == 0)
        let notAllowed = S3CredentialProvider(name: "named", useEnvironment: false, store: store, environment: environment)
        #expect(notAllowed.credential()?.accessKeyID == "STORED")
        let none = S3CredentialProvider(name: nil, useEnvironment: false, store: store, environment: environment)
        #expect(none.credential() == nil)
        #expect(none.hint(code: "AccessDenied").contains("give it a \"credential\" name"))
        #expect(S3Credential.fromEnvironment(["AWS_ACCESS_KEY_ID": "X"]) == nil)
    }

    @Test func refusesForeignHostsAndRedirects() async throws {
        let store = InMemoryCredentialStore(["k": S3Credential(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret-key-example")])
        let source = try source(host: "objects.example.org", credential: "k", store: store)
        guard let archive = source.backend as? S3Archive else { Issue.record("backend"); return }
        #expect(throws: CustomSourceError.self) { _ = try archive.request(URL(string: "https://elsewhere.example.org/radar-2020/x")!) }
        #expect(throws: CustomSourceError.self) { _ = try archive.request(URL(string: "http://objects.example.org/radar-2020/x")!) }
        let (request, signed) = try archive.request(URL(string: "https://objects.example.org/radar-2020/x")!)
        #expect(signed && request.value(forHTTPHeaderField: "Authorization") != nil)
        // Redirects of signed requests are not followed (the Authorization header never reaches another host).
        let redirect = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil, headerFields: ["Location": "https://elsewhere.example.org/"])!
        let task = URLSession.shared.dataTask(with: request)
        #expect(await RedirectRefusal.shared.urlSession(.shared, task: task, willPerformHTTPRedirection: redirect,
                                                        newRequest: URLRequest(url: URL(string: "https://elsewhere.example.org/")!)) == nil)
        let handle = FileHandle.nullDevice
        let followed = Mutex<URLRequest??>(nil)
        StreamingTransfer(handle: handle, url: request.url!, expectedBytes: nil, progress: ProgressFanout(), refusesRedirects: true)
            .urlSession(.shared, task: task, willPerformHTTPRedirection: redirect, newRequest: request) { next in followed.withLock { $0 = next } }
        #expect(followed.withLock { $0 } == .some(nil))
        task.cancel()
    }

    @Test func credentialsNeverShow() {
        let credential = S3Credential(accessKeyID: "AKIAEXAMPLEKEY123", secretAccessKey: "very-secret-value", sessionToken: "token-value")
        var dumped = ""
        dump(credential, to: &dumped)
        for text in ["\(credential)", String(describing: credential), String(reflecting: credential), dumped] {
            #expect(!text.contains("very-secret-value") && !text.contains("AKIAEXAMPLEKEY123") && !text.contains("token-value"), "\(text)")
        }
        let encoded = try? KeychainCredentialStore.encode(credential)
        #expect(encoded.flatMap { try? KeychainCredentialStore.decode($0) } == credential)
        #expect(credential.isWellFormed && !S3Credential(accessKeyID: "a b", secretAccessKey: "x").isWellFormed)
    }

    static func parseAmzDate(_ text: String) -> Date? {
        let digits = text.filter(\.isNumber)
        guard digits.count == 14, let base = UTC.date(compact: digits.prefix(12)), let seconds = Double(digits.suffix(2)) else { return nil }
        return base.addingTimeInterval(seconds)
    }
}

@Suite struct SFTPSourceTests {
    static let listing = """
    drwxrwsr-x    ? 350      5221     4124252160 Jul  2  2020 /data/radar/2020/07/01/DEF
    -rw-r--r--    ? 350      5221      2562048 Jul  1  2020 /data/radar/2020/07/01/ABC/202007010000_ABC.LOW_A.raw
    -rw-r--r--    ? 350      5221      2476032 Jul  1  2020 /data/radar/2020/07/01/ABC/202007010000_ABC.LOW_B.raw
    -rw-r--r--    1 350      5221       258048 Jul  1 00:05 202007010005_ABC.WIDE.raw
    lrwxrwxrwx    1 0        0              10 Jul  1 00:05 /data/radar/2020/07/01/ABC/latest.raw -> 202007010005_ABC.WIDE.raw
    -rw-r--r--    1 0        0              10 Jul  1 00:05 /data/radar/2020/07/01/ABC/..
    -rw-r--r--    1 0        0              10 Jul  1 00:05 /data/radar/2020/07/01/ABC/name with spaces.raw
    sftp> ls -ln
    Can't ls: "/data/x" not found
    -rw-r--r--    1 0        0              xx Jul  1 00:05 /data/bad-size.raw
    """

    @Test func parsesLongListings() {
        let entries = SFTPArchive.parseListing(Self.listing)
        #expect(entries.map(\.name) == ["DEF", "202007010000_ABC.LOW_A.raw", "202007010000_ABC.LOW_B.raw",
                                        "202007010005_ABC.WIDE.raw", "latest.raw"])
        #expect(entries[0].isDirectory && entries[0].size == nil)
        #expect(entries[1].size == 2_562_048 && !entries[1].isDirectory)
        #expect(entries[4].size == nil && !entries[4].isDirectory)
    }

    @Test func buildsArgumentVectors() {
        let connection = SFTPConnection(host: "archive.example.org", user: "radar", port: 2222, controlDirectory: "/tmp/rvssh.TEST")
        let args = connection.arguments
        #expect(args.first == "-q" && Array(args.suffix(2)) == ["--", "archive.example.org"])
        for option in ["BatchMode=yes", "ControlMaster=auto", "ControlPersist=60", "User=radar"] { #expect(args.contains(option)) }
        #expect(args.contains { $0.hasPrefix("ControlPath=/tmp/rvssh.TEST/") && $0.count == "ControlPath=/tmp/rvssh.TEST/".count + 16 })
        #expect(zip(args, args.dropFirst()).contains { $0 == "-P" && $1 == "2222" })
        #expect(zip(args, args.dropFirst()).contains { $0 == "-b" && $1 == "-" })
        // Host-key checking is left to the user's configuration: nothing here relaxes it.
        #expect(!args.joined(separator: " ").localizedCaseInsensitiveContains("StrictHostKeyChecking"))
        #expect(!args.joined(separator: " ").localizedCaseInsensitiveContains("UserKnownHostsFile"))
        let exit = connection.exitArguments ?? []
        #expect(exit.contains("exit") && Array(exit.suffix(2)) == ["--", "archive.example.org"])
        let plain = SFTPConnection(host: "archive", user: nil, port: nil, controlDirectory: nil)
        #expect(plain.arguments == ["-q", "-b", "-", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-o", "ServerAliveInterval=15",
                                    "-o", "ServerAliveCountMax=3", "--", "archive"])
        #expect(plain.exitArguments == nil)
    }

    @Test func quotesOnlyPlainPaths() throws {
        #expect(try SFTPConnection.quoted("/data/radar/2020/07/01/ABC/202007010000_ABC.LOW_A.raw")
                == "\"/data/radar/2020/07/01/ABC/202007010000_ABC.LOW_A.raw\"")
        #expect(try SFTPConnection.quoted("relative/dir") == "\"relative/dir\"")
        for hostile in ["/data/a b", "/data/x\"; rm -rf /", "/data/*", "/data/../etc", "/data/./x", "/data/-oProxy", "-x", "/data/a\nget /etc",
                        "/data/~root", "/data/a\\b", "/data/$(id)", "/data/a;b", "/data/[ab]", "/data//x", "", "/data/a'b", "/data/{a,b}"] {
            #expect(throws: CustomSourceError.self, "\(hostile)") { try SFTPConnection.quoted(hostile) }
        }
    }

    @Test func explainsOpenSSHFailures() {
        func error(_ stderr: String, status: Int32 = 255, terminated: Bool = false) -> String {
            let output = ProcessOutput(status: status, stdout: Data(), stderr: stderr, wasTerminated: terminated)
            let e = SFTPConnection.error(output, host: "archive.example.org", sourceName: "Raw")
            return (e as? LocalizedError)?.errorDescription ?? "\(e)"
        }
        #expect(error("Host key verification failed.\r\nConnection closed").contains("host key of archive.example.org is not known"))
        #expect(error("radar@archive.example.org: Permission denied (publickey).\nConnection closed").contains("SSH sign-in"))
        #expect(error("ssh: Could not resolve hostname archive.example.org: nodename nor servname provided").contains("cannot reach"))
        #expect(error("remote open(\"/data/x\"): Permission denied", status: 1).contains("access denied"))
        #expect(error("", status: 1, terminated: true).contains("did not finish in time"))
        #expect(error("something odd\u{1b}[31m", status: 1).contains("failed (exit 1): something odd[31m"))
        let missing = SFTPConnection.error(ProcessOutput(status: 1, stdout: Data(), stderr: "File \"/data/x.raw\" not found.", wasTerminated: false),
                                           host: "h", sourceName: "Raw")
        guard case RadarDataError.httpStatus(404, _, _) = missing else { Issue.record("not found is a 404"); return }
    }

    @Test func mapsReferenceURLsBackToPaths() throws {
        var d = CustomSourceDefinition(id: "raw", name: "Raw", kind: .sftp, directory: "/data/radar/{yyyy}/{MM}/{dd}/{site:upper}/",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw")
        d.host = "archive.example.org"
        d.user = "radar"
        let archive = SFTPArchive(sourceName: "Raw", connection: SFTPConnection(host: "archive.example.org", user: "radar", port: nil,
                                                                                 controlDirectory: nil))
        let url = try #require(archive.fileURL(directory: "/data/radar/2020/07/01/ABC", name: "202007010000_ABC.LOW_A.raw", day: utc(2020, 7, 1)))
        #expect(url.absoluteString == "sftp://radar@archive.example.org/data/radar/2020/07/01/ABC/202007010000_ABC.LOW_A.raw")
        #expect(archive.remotePath(of: url) == "/data/radar/2020/07/01/ABC/202007010000_ABC.LOW_A.raw")
        let relative = try #require(archive.fileURL(directory: "radar/ABC", name: "a.raw", day: utc(2020, 7, 1)))
        #expect(archive.remotePath(of: relative) == "radar/ABC/a.raw")
        #expect(archive.remotePath(of: URL(string: "sftp://radar@elsewhere.example.org/data/x")!) == nil)
        #expect(archive.remotePath(of: URL(string: "sftp://other@archive.example.org/data/x")!) == nil)
        _ = try d.resolved()
    }
}

@Suite struct ProcessRunnerTests {
    @Test func feedsInputAndCollectsOutput() async throws {
        let output = try await ProcessRunner.run("/bin/cat", [], input: Data("hello\n".utf8), timeout: .seconds(20))
        #expect(output.status == 0 && String(decoding: output.stdout, as: UTF8.self) == "hello\n" && !output.wasTerminated)
        let failing = try await ProcessRunner.run("/bin/ls", ["/nonexistent-\(UUID().uuidString)"], timeout: .seconds(20))
        #expect(failing.status != 0 && failing.stderr.contains("No such file"))
    }

    @Test func endsOnTimeoutAndCancellation() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let output = try await ProcessRunner.run("/bin/sleep", ["30"], timeout: .seconds(1))
        #expect(output.wasTerminated && clock.now - start < .seconds(20))
        let task = Task { try await ProcessRunner.run("/bin/sleep", ["30"], timeout: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(clock.now - start < .seconds(25))
    }

    /// A child that exits without reading its input does not take the test process down with SIGPIPE.
    @Test func survivesAChildThatIgnoresItsInput() async throws {
        let output = try await ProcessRunner.run("/usr/bin/true", [], input: Data(count: 1 << 20), timeout: .seconds(20))
        #expect(output.status == 0)
    }
}

/// Against real archives, only when `RADARVIEW_LIVE_SOURCES_FILE` names a configuration (never in CI): lists one day
/// (`RADARVIEW_LIVE_SOURCES_DAY`, YYYY-MM-DD, default yesterday) of every source in it and prints what was found.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["RADARVIEW_LIVE_SOURCES_FILE"] != nil)) struct CustomSourceLiveTests {
    /// The configuration alone (no network): every source valid, and the ids its site table or `siteID` rule makes.
    @Test func configurationIsValid() throws {
        let url = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RADARVIEW_LIVE_SOURCES_FILE"]))
        let configuration = try CustomSourceConfiguration.load(from: url)
        #expect(configuration.problems.isEmpty && configuration.unreadableEntries == 0, "\(configuration.problems)")
        for definition in configuration.definitions {
            let spec = try definition.resolved()
            print("[config] \(spec.id): code ABC → id \(spec.siteIDs.id(forCode: "ABC"))")
        }
    }

    @Test func listsOneDayOfEverySource() async throws {
        let environment = ProcessInfo.processInfo.environment
        let url = URL(fileURLWithPath: try #require(environment["RADARVIEW_LIVE_SOURCES_FILE"]))
        let configuration = try CustomSourceConfiguration.load(from: url)
        #expect(configuration.problems.isEmpty, "\(configuration.problems)")
        let day = environment["RADARVIEW_LIVE_SOURCES_DAY"].flatMap(CustomSourceDefinition.parseDay)
            ?? UTC.startOfDay(Date()).addingTimeInterval(-86_400)
        // With RADARVIEW_CACHE_DIR, listings of past days go to its disk cache, and the second listing is read from it.
        let diskCache = environment["RADARVIEW_CACHE_DIR"] != nil ? ListingDiskCache.standard : nil
        for resolved in configuration.resolved {
            let source = CustomRadarSource(resolved, credentials: InMemoryCredentialStore(), diskCache: diskCache)
            let site = environment["RADARVIEW_LIVE_SOURCES_SITE_\(resolved.id.uppercased().replacingOccurrences(of: "-", with: "_"))"]
            do {
                let report = try await source.test(day: day, siteID: site)
                print("[live] \(resolved.id):\n" + report.summary)
                #expect(!report.sites.isEmpty && !report.volumes.isEmpty)
                // The same day again: from memory, or (a new source) from the disk cache.
                let clock = ContinuousClock()
                let start = clock.now
                _ = try await source.test(day: day, siteID: site)
                print("[live] \(resolved.id): second listing \(clock.now - start)")
                if diskCache != nil {
                    let fresh = CustomRadarSource(resolved, credentials: InMemoryCredentialStore(), diskCache: diskCache)
                    let report = try await fresh.test(day: day, siteID: site)
                    print("[live] \(resolved.id): new source, from disk: " + String(format: "%.2f s", report.seconds)
                          + ", \(report.sites.count) sites, \(report.volumes.count) volumes")
                    await fresh.closeConnections()
                }
            } catch {
                Issue.record("\(resolved.id): \(RadarErrorText.describe(error))")
            }
            await source.closeConnections()
        }
    }
}
