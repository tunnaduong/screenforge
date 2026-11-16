import Foundation
import os

/// Bounded in-memory ring buffer of recent log entries, exportable for bug reports.
public final class DiagnosticsLog: Sendable {
    public struct Entry: Sendable {
        public let date: Date
        public let level: LogLevel
        public let category: String
        public let message: String

        public var formatted: String {
            "\(DiagnosticsLog.timestampFormatter.string(from: date)) [\(level)] \(category): \(message)"
        }
    }

    public static let shared = DiagnosticsLog(capacity: 5_000)

    nonisolated(unsafe) static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private struct Storage {
        var entries: [Entry] = []
        var head = 0
    }

    private let capacity: Int
    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public func append(_ entry: Entry) {
        storage.withLock { s in
            if s.entries.count < capacity {
                s.entries.append(entry)
            } else {
                s.entries[s.head] = entry
                s.head = (s.head + 1) % capacity
            }
        }
    }

    /// Entries in chronological order.
    public func snapshot() -> [Entry] {
        storage.withLock { s in
            Array(s.entries[s.head...] + s.entries[..<s.head])
        }
    }

    public func clear() {
        storage.withLock { $0 = Storage() }
    }

    /// Human-readable report including environment info. Never contains secrets because
    /// secrets are never logged in the first place.
    public func exportReport() -> String {
        let info = ProcessInfo.processInfo
        var lines = [
            "\(Brand.displayName) diagnostics",
            "Version: \(Brand.version)",
            "OS: \(info.operatingSystemVersionString)",
            "Processors: \(info.activeProcessorCount)",
            "Physical memory: \(info.physicalMemory / 1_048_576) MB",
            "Exported: \(DiagnosticsLog.timestampFormatter.string(from: Date()))",
            String(repeating: "-", count: 60),
        ]
        lines.append(contentsOf: snapshot().map(\.formatted))
        return lines.joined(separator: "\n")
    }

    @discardableResult
    public func export(to directory: URL) throws -> URL {
        let name = "\(Brand.displayName)-diagnostics-\(Int(Date().timeIntervalSince1970)).log"
        let url = directory.appendingPathComponent(name)
        try exportReport().write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
