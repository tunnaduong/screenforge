import CryptoKit
import Foundation
import RDCore
import Security

public enum KeyStoreError: Error, LocalizedError {
    case keychain(OSStatus)
    case corrupt

    public var errorDescription: String? {
        switch self {
        case let .keychain(status): "Keychain error \(status)"
        case .corrupt: "Stored identity is corrupt"
        }
    }
}

/// Persists the device identity (private key never leaves the store except into memory).
public protocol IdentityStore: Sendable {
    func loadOrCreate(defaultName: String) throws -> DeviceIdentity
    func reset() throws
}

private struct StoredIdentity: Codable {
    var deviceID: String
    var name: String
    var privateKey: Data
}

/// Identity stored in a 0600 file — the same model OpenSSH uses for host keys.
/// Used by the agent, which typically runs as an unsigned daemon where Keychain ACL prompts
/// would block unattended startup.
public struct FileIdentityStore: IdentityStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func loadOrCreate(defaultName: String) throws -> DeviceIdentity {
        if let data = try? Data(contentsOf: url) {
            let stored = try JSONDecoder().decode(StoredIdentity.self, from: data)
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored.privateKey) else {
                throw KeyStoreError.corrupt
            }
            return DeviceIdentity(deviceID: stored.deviceID, name: stored.name, signingKey: key)
        }
        let identity = DeviceIdentity(name: defaultName)
        let stored = StoredIdentity(deviceID: identity.deviceID, name: identity.name, privateKey: identity.signingKey.rawRepresentation)
        let data = try JSONEncoder().encode(stored)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Create with restrictive permissions before writing any secret bytes.
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: data)
        try handle.close()
        return identity
    }

    public func reset() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// Identity stored as a generic-password item in the user's Keychain (client app).
public struct KeychainIdentityStore: IdentityStore {
    public let service: String
    public let account: String

    public init(service: String = "\(Brand.bundleIdentifierPrefix).identity", account: String = "device") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func loadOrCreate(defaultName: String) throws -> DeviceIdentity {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let stored = try? JSONDecoder().decode(StoredIdentity.self, from: data),
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored.privateKey)
            else { throw KeyStoreError.corrupt }
            return DeviceIdentity(deviceID: stored.deviceID, name: stored.name, signingKey: key)
        case errSecItemNotFound:
            let identity = DeviceIdentity(name: defaultName)
            let stored = StoredIdentity(deviceID: identity.deviceID, name: identity.name, privateKey: identity.signingKey.rawRepresentation)
            var add = baseQuery
            add[kSecValueData as String] = try JSONEncoder().encode(stored)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "\(Brand.displayName) device identity"
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeyStoreError.keychain(addStatus) }
            return identity
        default:
            throw KeyStoreError.keychain(status)
        }
    }

    public func reset() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError.keychain(status) }
    }
}

/// Tries the Keychain first and falls back to a file store (e.g. unsigned development builds
/// where the Keychain is unavailable). The fallback is logged.
public struct FallbackIdentityStore: IdentityStore {
    let primary: any IdentityStore
    let fallback: any IdentityStore

    public init(primary: any IdentityStore, fallback: any IdentityStore) {
        self.primary = primary
        self.fallback = fallback
    }

    public func loadOrCreate(defaultName: String) throws -> DeviceIdentity {
        do {
            return try primary.loadOrCreate(defaultName: defaultName)
        } catch {
            Log("security").warning("Primary identity store unavailable (\(error.localizedDescription)); using file store")
            return try fallback.loadOrCreate(defaultName: defaultName)
        }
    }

    public func reset() throws {
        try? primary.reset()
        try fallback.reset()
    }
}
