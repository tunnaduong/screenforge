import Combine
import Foundation
import RDConnection
import RDCore
import RDRendering

/// A saved computer. Holds only metadata and a reference to the password in the Keychain.
public struct SavedConnection: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var url: ConnectionURL
    public var credential: CredentialReference?
    public var scalingMode: ScalingMode
    public var createdAt: Date
    public var lastConnected: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        url: ConnectionURL,
        credential: CredentialReference? = nil,
        scalingMode: ScalingMode = .fit,
        createdAt: Date = Date(),
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.credential = credential
        self.scalingMode = scalingMode
        self.createdAt = createdAt
        self.lastConnected = lastConnected
    }

    public var symbolName: String {
        switch url.kind {
        case .vnc: "desktopcomputer"
        case .rdp: "pc"
        case .ssh: "terminal"
        case .screenforge: "display"
        }
    }
}

/// Where saved connections are persisted (local file today; iCloud later).
public protocol ConnectionStorage: Sendable {
    func load() throws -> [SavedConnection]
    func save(_ connections: [SavedConnection]) throws
}

public struct FileConnectionStorage: ConnectionStorage {
    public let url: URL
    public init(url: URL) { self.url = url }

    public static func `default`() throws -> FileConnectionStorage {
        FileConnectionStorage(url: try AppPaths.supportDirectory(component: "Client").appendingPathComponent("connections.json"))
    }

    public func load() throws -> [SavedConnection] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([SavedConnection].self, from: Data(contentsOf: url))
    }

    public func save(_ connections: [SavedConnection]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(connections).write(to: url, options: [.atomic, .completeFileProtection])
    }
}

public final class MemoryConnectionStorage: ConnectionStorage, @unchecked Sendable {
    private var items: [SavedConnection]
    public init(_ items: [SavedConnection] = []) { self.items = items }
    public func load() throws -> [SavedConnection] { items }
    public func save(_ connections: [SavedConnection]) throws { items = connections }
}

/// The user's saved computers plus their Keychain-backed passwords.
@MainActor
public final class ConnectionLibrary: ObservableObject {
    @Published public private(set) var connections: [SavedConnection] = []
    public let credentials: any CredentialStore
    private let storage: any ConnectionStorage
    private let log = Log("library")

    public init(storage: any ConnectionStorage, credentials: any CredentialStore) {
        self.storage = storage
        self.credentials = credentials
        do {
            connections = try storage.load()
        } catch {
            log.error("Could not load saved connections: \(error.localizedDescription)")
        }
    }

    public var recent: [SavedConnection] {
        connections.filter { $0.lastConnected != nil }
            .sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
    }

    public func connection(id: UUID) -> SavedConnection? { connections.first { $0.id == id } }

    public func connection(matching url: ConnectionURL) -> SavedConnection? { connections.first { $0.url == url } }

    /// Adds or updates a connection. A non-nil `password` is written to the Keychain;
    /// an empty string removes the stored password.
    @discardableResult
    public func save(_ connection: SavedConnection, password: String? = nil) -> SavedConnection {
        var connection = connection
        if let password {
            do {
                if password.isEmpty {
                    if let ref = connection.credential { try credentials.deletePassword(for: ref) }
                    connection.credential = nil
                } else {
                    let ref = connection.credential ?? CredentialReference()
                    try credentials.setPassword(password, for: ref, label: "\(Brand.displayName): \(connection.name)")
                    connection.credential = ref
                }
            } catch {
                log.error("Keychain update failed: \(error.localizedDescription)")
            }
        }
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        persist()
        return connection
    }

    public func remove(id: UUID) {
        if let ref = connection(id: id)?.credential {
            try? credentials.deletePassword(for: ref)
        }
        connections.removeAll { $0.id == id }
        persist()
    }

    public func markConnected(id: UUID) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].lastConnected = Date()
        persist()
    }

    public func storedCredentials(for connection: SavedConnection) -> ConnectionCredentials {
        let password = connection.credential.flatMap { try? credentials.password(for: $0) }
        return ConnectionCredentials(username: connection.url.username, password: password)
    }

    private func persist() {
        do {
            try storage.save(connections)
        } catch {
            log.error("Could not save connections: \(error.localizedDescription)")
        }
    }
}
