import Foundation
import os
import RDCore

/// A remote device whose public key has been verified by the user.
public struct TrustedPeer: Codable, Sendable, Equatable, Identifiable {
    public var id: String { deviceID }
    public var deviceID: String
    public var name: String
    public var publicKey: Data
    public var addedAt: Date
    public var lastSeen: Date?

    public init(deviceID: String, name: String, publicKey: Data, addedAt: Date = Date(), lastSeen: Date? = nil) {
        self.deviceID = deviceID
        self.name = name
        self.publicKey = publicKey
        self.addedAt = addedAt
        self.lastSeen = lastSeen
    }

    public var fingerprint: String { Fingerprint.format(publicKey: publicKey) }
}

public protocol TrustStore: Sendable {
    func peer(deviceID: String) -> TrustedPeer?
    func trust(_ peer: TrustedPeer)
    func revoke(deviceID: String)
    func touch(deviceID: String)
    func all() -> [TrustedPeer]
}

/// In-memory trust store (tests).
public final class MemoryTrustStore: TrustStore {
    private let peers = OSAllocatedUnfairLock<[String: TrustedPeer]>(initialState: [:])

    public init(_ initial: [TrustedPeer] = []) {
        peers.withLock { p in for peer in initial { p[peer.deviceID] = peer } }
    }

    public func peer(deviceID: String) -> TrustedPeer? { peers.withLock { $0[deviceID] } }
    public func trust(_ peer: TrustedPeer) { peers.withLock { $0[peer.deviceID] = peer } }
    public func revoke(deviceID: String) { _ = peers.withLock { $0.removeValue(forKey: deviceID) } }
    public func touch(deviceID: String) { peers.withLock { $0[deviceID]?.lastSeen = Date() } }
    public func all() -> [TrustedPeer] { peers.withLock { Array($0.values) }.sorted { $0.name < $1.name } }
}

/// JSON-file-backed trust store. Public keys are not secret; the file is still 0600.
public final class FileTrustStore: TrustStore {
    private let url: URL
    private let memory: MemoryTrustStore
    private let log = Log("trust")
    private let writeLock = NSLock()

    public init(url: URL) {
        self.url = url
        var loaded: [TrustedPeer] = []
        if let data = try? Data(contentsOf: url) {
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                loaded = try decoder.decode([TrustedPeer].self, from: data)
            } catch {
                Log("trust").error("Trust store unreadable; starting empty: \(error.localizedDescription)")
            }
        }
        memory = MemoryTrustStore(loaded)
    }

    public func peer(deviceID: String) -> TrustedPeer? { memory.peer(deviceID: deviceID) }
    public func all() -> [TrustedPeer] { memory.all() }

    public func trust(_ peer: TrustedPeer) {
        memory.trust(peer)
        persist()
        log.info("Trusted device \(peer.name) [\(peer.fingerprint)]")
    }

    public func revoke(deviceID: String) {
        memory.revoke(deviceID: deviceID)
        persist()
        log.info("Revoked device \(deviceID)")
    }

    public func touch(deviceID: String) {
        memory.touch(deviceID: deviceID)
        persist()
    }

    private func persist() {
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(memory.all())
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            log.error("Failed to persist trust store: \(error.localizedDescription)")
        }
    }
}
