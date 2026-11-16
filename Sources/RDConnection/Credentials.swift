import Foundation
import os
import RDCore
import Security

/// Opaque handle to a secret stored outside the saved-connection metadata.
public struct CredentialReference: Codable, Hashable, Sendable {
    public let id: UUID
    public init(id: UUID = UUID()) { self.id = id }
}

public enum CredentialStoreError: Error, LocalizedError {
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .keychain(status):
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }
}

/// Stores passwords. Saved connections only keep a `CredentialReference`.
public protocol CredentialStore: Sendable {
    func password(for reference: CredentialReference) throws -> String?
    func setPassword(_ password: String, for reference: CredentialReference, label: String) throws
    func deletePassword(for reference: CredentialReference) throws
}

/// Apple Keychain–backed store (generic password items, this-device-only, available after first unlock).
public struct KeychainCredentialStore: CredentialStore {
    public let service: String

    public init(service: String = "\(Brand.bundleIdentifierPrefix).credentials") {
        self.service = service
    }

    private func query(_ reference: CredentialReference) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: reference.id.uuidString,
        ]
    }

    public func password(for reference: CredentialReference) throws -> String? {
        var q = query(reference)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
        case errSecItemNotFound:
            return nil
        default:
            throw CredentialStoreError.keychain(status)
        }
    }

    public func setPassword(_ password: String, for reference: CredentialReference, label: String) throws {
        let data = Data(password.utf8)
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: label]
        var status = SecItemUpdate(query(reference) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(reference)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = label
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
    }

    public func deletePassword(for reference: CredentialReference) throws {
        let status = SecItemDelete(query(reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialStoreError.keychain(status) }
    }
}

/// In-memory store for tests and previews.
public final class MemoryCredentialStore: CredentialStore {
    private let storage = OSAllocatedUnfairLock<[UUID: String]>(initialState: [:])
    public init() {}
    public func password(for reference: CredentialReference) throws -> String? { storage.withLock { $0[reference.id] } }
    public func setPassword(_ password: String, for reference: CredentialReference, label _: String) throws {
        storage.withLock { $0[reference.id] = password }
    }
    public func deletePassword(for reference: CredentialReference) throws { _ = storage.withLock { $0.removeValue(forKey: reference.id) } }
}
