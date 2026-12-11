import Foundation

/// The one long-lived URLSession used by all sources and the volume store.
///
/// S3 speaks HTTP/1.1, so throughput comes from a keep-alive pool of a few parallel connections per host.
/// Responses are never cached by URLSession: listings must be fresh and volumes are cached by `VolumeStore`.
public enum RadarHTTP {
    /// Generic: the app and its version only, nothing about the user or the machine.
    public static let userAgent = "RadarView/\(RadarViewVersion.current)"

    public static let session: URLSession = URLSession(configuration: makeConfiguration())

    /// The configuration of `session`; tests start from it and add their own protocol classes.
    public static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.timeoutIntervalForRequest = 30        // idle time between packets
        configuration.timeoutIntervalForResource = 15 * 60  // a whole 25 MB volume on a slow link
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return configuration
    }

    /// Characters left unescaped in query values (RFC 3986 unreserved). Notably escapes `+`, `=`, `/` and `:`.
    static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return set
    }()

    /// Builds `base?name=value&...` with every value percent-encoded as an RFC 3986 query value.
    static func url(_ base: String, query: [(String, String)]) throws -> URL {
        let encoded = query.map { name, value in
            let v = value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? value
            return "\(name)=\(v)"
        }.joined(separator: "&")
        let text = query.isEmpty ? base : base + "?" + encoded
        guard let url = URL(string: text) else {
            throw RadarDataError.invalidResponse(url: URL(fileURLWithPath: "/"), reason: "bad request URL \(text)")
        }
        return url
    }

    /// GET returning the body; non-2xx responses throw `RadarDataError.httpStatus`.
    static func get(_ url: URL, session: URLSession, accept: String? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let (data, response) = try await session.data(for: request)
        try check(response, url: url, body: data)
        return data
    }

    /// Throws unless `response` is an HTTP response with a 2xx status.
    static func check(_ response: URLResponse, url: URL, body: Data?) throws {
        guard let http = response as? HTTPURLResponse else {
            throw RadarDataError.invalidResponse(url: url, reason: "not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RadarDataError.httpStatus(code: http.statusCode, url: url, detail: excerpt(body))
        }
    }

    /// A short, single-line excerpt of an error body for messages.
    static func excerpt(_ body: Data?) -> String {
        guard let body, !body.isEmpty else { return "" }
        let text = String(decoding: body.prefix(300), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
