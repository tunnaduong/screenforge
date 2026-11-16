import Combine
import Foundation
import RDCore
import RDTransport

/// Storage backend for saved computers (file today; iCloud key-value/CloudKit later).
public protocol ComputerStorage: Sendable {
    func load() throws -> [ComputerRecord]
    func save(_ computers: [ComputerRecord]) throws
}

public struct FileComputerStorage: ComputerStorage {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> [ComputerRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([ComputerRecord].self, from: Data(contentsOf: url))
    }

    public func save(_ computers: [ComputerRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(computers).write(to: url, options: .atomic)
    }
}

public final class MemoryComputerStorage: ComputerStorage, @unchecked Sendable {
    private var computers: [ComputerRecord]
    public init(_ computers: [ComputerRecord] = []) { self.computers = computers }
    public func load() throws -> [ComputerRecord] { computers }
    public func save(_ computers: [ComputerRecord]) throws { self.computers = computers }
}

/// The user's saved computers.
@MainActor
public final class ComputerLibrary: ObservableObject {
    @Published public private(set) var computers: [ComputerRecord] = []
    private let storage: any ComputerStorage
    private let log = Log("library")

    public init(storage: any ComputerStorage) {
        self.storage = storage
        do {
            computers = try storage.load()
        } catch {
            log.error("Could not load saved computers: \(error.localizedDescription)")
        }
    }

    public var recent: [ComputerRecord] {
        computers.filter { $0.lastConnected != nil }
            .sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
    }

    public func computer(id: UUID) -> ComputerRecord? {
        computers.first { $0.id == id }
    }

    /// Finds the saved record for a Bonjour service (by device ID, then by service name).
    public func computer(matching service: DiscoveredService) -> ComputerRecord? {
        if let id = service.txt["id"], let match = computers.first(where: { $0.deviceID == id }) { return match }
        return computers.first { $0.target == service.target }
    }

    @discardableResult
    public func add(_ computer: ComputerRecord) -> ComputerRecord {
        if let existing = computers.first(where: { ($0.deviceID != nil && $0.deviceID == computer.deviceID) || $0.target == computer.target }) {
            return existing
        }
        computers.append(computer)
        persist()
        return computer
    }

    public func update(_ computer: ComputerRecord) {
        guard let index = computers.firstIndex(where: { $0.id == computer.id }) else { return }
        computers[index] = computer
        persist()
    }

    public func update(id: UUID, _ mutate: (inout ComputerRecord) -> Void) {
        guard let index = computers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&computers[index])
        persist()
    }

    public func remove(id: UUID) {
        computers.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        do {
            try storage.save(computers)
        } catch {
            log.error("Could not save computers: \(error.localizedDescription)")
        }
    }
}
