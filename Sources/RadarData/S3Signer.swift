import CryptoKit
import Foundation

/// AWS Signature Version 4 in the `Authorization` header, as S3 and S3-compatible stores (Ceph RGW, MinIO) accept it.
///
/// RadarView only sends GETs without a body, and signs them with the SHA-256 of the empty payload in
/// `x-amz-content-sha256` (`emptyPayloadHash`): every S3 implementation accepts it, whereas `UNSIGNED-PAYLOAD` is
/// refused by some older gateways. The canonical URI is the request's percent-encoded path as sent (S3 does not
/// normalise or double-encode it); the canonical query re-encodes every name and value as RFC 3986 unreserved text
/// and sorts them. The signature never leaves this enum except in the `Authorization` header; the secret key never.
public enum S3Signer {
    public static let algorithm = "AWS4-HMAC-SHA256"
    /// SHA-256 of an empty body.
    public static let emptyPayloadHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    /// The intermediate texts of one signature (tests compare them with AWS's published examples).
    public struct Signature: Sendable, Hashable {
        public var canonicalRequest: String
        public var stringToSign: String
        public var signature: String
        public var authorization: String
        public var signedHeaders: String
    }

    /// Signs `method url` with `headers` (names in any case; `host` is added from the URL) and `payloadHash`.
    public static func sign(method: String, url: URL, headers: [String: String], payloadHash: String,
                            credential: S3Credential, region: String, service: String = "s3", date: Date) -> Signature {
        let amzDate = timestamp(date)
        let day = String(amzDate.prefix(8))
        var all: [String: String] = [:]
        for (name, value) in headers { all[name.lowercased()] = canonicalHeaderValue(value) }
        all["host"] = hostHeader(url)
        let names = all.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(all[$0] ?? "")\n" }.joined()
        let signedHeaders = names.joined(separator: ";")
        let canonicalRequest = [method, canonicalURI(url), canonicalQuery(url), canonicalHeaders, signedHeaders, payloadHash]
            .joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let stringToSign = [algorithm, amzDate, scope, hex(SHA256.hash(data: Data(canonicalRequest.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data(("AWS4" + credential.secretAccessKey).utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)))
        }
        let signature = hex(HMAC<SHA256>.authenticationCode(for: Data(stringToSign.utf8), using: key))
        let authorization = "\(algorithm) Credential=\(credential.accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        return Signature(canonicalRequest: canonicalRequest, stringToSign: stringToSign, signature: signature,
                         authorization: authorization, signedHeaders: signedHeaders)
    }

    /// Adds `x-amz-date`, `x-amz-content-sha256` (empty payload), `x-amz-security-token` (temporary credentials) and
    /// `Authorization` to a GET request.
    public static func authorize(_ request: inout URLRequest, credential: S3Credential, region: String, date: Date = Date()) {
        guard let url = request.url else { return }
        var headers = ["x-amz-date": timestamp(date), "x-amz-content-sha256": emptyPayloadHash]
        if let token = credential.sessionToken { headers["x-amz-security-token"] = token }
        let signed = sign(method: request.httpMethod ?? "GET", url: url, headers: headers, payloadHash: emptyPayloadHash,
                          credential: credential, region: region, date: date)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(signed.authorization, forHTTPHeaderField: "Authorization")
    }

    // MARK: Canonical parts

    /// `yyyyMMdd'T'HHmmss'Z'` (UTC).
    static func timestamp(_ date: Date) -> String {
        let c = UTC.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// `host` or `host:port` when the port is not the scheme's default (what URLSession sends).
    static func hostHeader(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased()
        guard let port = url.port else { return host }
        let defaultPort = url.scheme?.lowercased() == "http" ? 80 : 443
        return port == defaultPort ? host : "\(host):\(port)"
    }

    static func canonicalURI(_ url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }

    /// Every `name=value` decoded, re-encoded as RFC 3986 unreserved text and sorted (a bare `name` gets `=`).
    static func canonicalQuery(_ url: URL) -> String {
        guard let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery, !query.isEmpty else { return "" }
        let pairs = query.split(separator: "&", omittingEmptySubsequences: true).map { item -> (String, String) in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            return (encode(name), encode(value))
        }
        return pairs.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    /// RFC 3986 unreserved characters kept, everything else `%XX` (upper-case hex), `/` included.
    public static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: RadarHTTP.queryValueAllowed) ?? text
    }

    /// One path segment per `/`, each encoded with `encode` (S3 object keys).
    public static func encodePath(_ key: String) -> String {
        key.split(separator: "/", omittingEmptySubsequences: false).map { encode(String($0)) }.joined(separator: "/")
    }

    /// Trimmed, with runs of spaces collapsed to one.
    static func canonicalHeaderValue(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
