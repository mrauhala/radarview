import Foundation
import Security
import Synchronization

/// An S3 access key pair. Its descriptions never show the secret (or the whole key id), so a stray `print`,
/// string interpolation or `dump` cannot leak it into a log, an error or MCP output.
public struct S3Credential: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var accessKeyID: String
    public var secretAccessKey: String
    /// Temporary credentials (`AWS_SESSION_TOKEN`) only.
    public var sessionToken: String?

    public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
    }

    /// "AKIA…" and nothing of the secret.
    public var description: String { "S3Credential(\(accessKeyID.prefix(4))…, secret hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["accessKeyID": "\(accessKeyID.prefix(4))…", "secret": "hidden"]) }

    /// `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` (and `AWS_SESSION_TOKEN`), when both are set.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> S3Credential? {
        guard let id = environment["AWS_ACCESS_KEY_ID"], !id.isEmpty,
              let secret = environment["AWS_SECRET_ACCESS_KEY"], !secret.isEmpty else { return nil }
        let token = environment["AWS_SESSION_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        return S3Credential(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
    }

    /// Plausible key material: printable ASCII without spaces, of sensible length (what the settings accept).
    public var isWellFormed: Bool {
        func ok(_ text: String, _ range: ClosedRange<Int>) -> Bool {
            range.contains(text.utf8.count) && text.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7f }
        }
        return ok(accessKeyID, 3...128) && ok(secretAccessKey, 8...256) && (sessionToken.map { ok($0, 1...8192) } ?? true)
    }
}

/// Where named S3 credentials are kept. The app uses the macOS Keychain (`KeychainCredentialStore`); tests use
/// `InMemoryCredentialStore`. Names are the `credential` values of the configuration.
public protocol CredentialStore: Sendable {
    func credential(named name: String) throws -> S3Credential?
    func setCredential(_ credential: S3Credential, named name: String) throws
    func removeCredential(named name: String) throws
    /// Whether a credential is stored, without reading its secret.
    func hasCredential(named name: String) -> Bool
}

public enum CredentialStoreError: Error, LocalizedError, Sendable, Equatable {
    case keychain(status: Int32, action: String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case let .keychain(status, action):
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            return "Keychain: cannot \(action) (\(text))"
        case .malformed(let what): return "Keychain: \(what)"
        }
    }
}

/// Generic-password items in the login Keychain, one per credential name: service `net.radarview.s3`, account the
/// name, the key pair as a small JSON value. Only this app (the creator) reads them without asking.
public struct KeychainCredentialStore: CredentialStore {
    public static let service = "net.radarview.s3"
    public let service: String

    public init(service: String = KeychainCredentialStore.service) {
        self.service = service
    }

    private func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: name]
    }

    public func credential(named name: String) throws -> S3Credential? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw CredentialStoreError.keychain(status: status, action: "read \"\(name)\"") }
        return try Self.decode(data)
    }

    public func setCredential(_ credential: S3Credential, named name: String) throws {
        let data = try Self.encode(credential)
        var q = query(name)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "RadarView S3 credential \(name)"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let added = SecItemAdd(q as CFDictionary, nil)
            guard added == errSecSuccess else { throw CredentialStoreError.keychain(status: added, action: "store \"\(name)\"") }
        } else if status != errSecSuccess {
            throw CredentialStoreError.keychain(status: status, action: "update \"\(name)\"")
        }
    }

    public func removeCredential(named name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status: status, action: "remove \"\(name)\"")
        }
    }

    public func hasCredential(named name: String) -> Bool {
        var q = query(name)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess
    }

    static func encode(_ credential: S3Credential) throws -> Data {
        var object = ["accessKeyID": credential.accessKeyID, "secretAccessKey": credential.secretAccessKey]
        if let token = credential.sessionToken { object["sessionToken"] = token }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func decode(_ data: Data) throws -> S3Credential {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let id = object["accessKeyID"], let secret = object["secretAccessKey"] else {
            throw CredentialStoreError.malformed("the stored credential is not readable; enter it again")
        }
        return S3Credential(accessKeyID: id, secretAccessKey: secret, sessionToken: object["sessionToken"])
    }
}

/// A credential store in memory (tests, and a process that must not touch the Keychain).
public final class InMemoryCredentialStore: CredentialStore {
    private let items = Mutex<[String: S3Credential]>([:])
    private let reads = Mutex(0)

    public init(_ initial: [String: S3Credential] = [:]) {
        items.withLock { $0 = initial }
    }

    /// How often a secret was read (tests check that sources cache what they read).
    public var readCount: Int { reads.withLock { $0 } }

    public func credential(named name: String) throws -> S3Credential? {
        reads.withLock { $0 += 1 }
        return items.withLock { $0[name] }
    }

    public func setCredential(_ credential: S3Credential, named name: String) throws {
        items.withLock { $0[name] = credential }
    }

    public func removeCredential(named name: String) throws {
        _ = items.withLock { $0.removeValue(forKey: name) }
    }

    public func hasCredential(named name: String) -> Bool {
        items.withLock { $0[name] != nil }
    }
}
