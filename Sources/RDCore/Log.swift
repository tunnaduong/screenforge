import Foundation
import os

public enum LogLevel: Int, Comparable, Sendable, CaseIterable, CustomStringConvertible {
    case debug, info, warning, error, critical

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO"
        case .warning: "WARN"
        case .error: "ERROR"
        case .critical: "CRIT"
        }
    }

    var osLogType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .warning: .default
        case .error: .error
        case .critical: .fault
        }
    }
}

/// Process-wide logging configuration.
public enum LogConfiguration {
    private static let state = OSAllocatedUnfairLock(initialState: (minimum: LogLevel.info, mirrorToStderr: false))

    public static var minimumLevel: LogLevel {
        get { state.withLock { $0.minimum } }
        set { state.withLock { $0.minimum = newValue } }
    }

    /// When true, log lines are also written to stderr (useful for the CLI agent).
    public static var mirrorToStderr: Bool {
        get { state.withLock { $0.mirrorToStderr } }
        set { state.withLock { $0.mirrorToStderr = newValue } }
    }
}

/// Thin, leveled logging facade over `os.Logger` that also feeds the diagnostics ring buffer.
///
/// Policy (enforced by review, see SECURITY.md): never log passwords, private keys, session keys,
/// clipboard contents or any authentication secret. Log identifiers and fingerprints instead.
public struct Log: Sendable {
    public static let subsystem = Brand.bundleIdentifierPrefix

    public let category: String
    private let logger: Logger

    public init(_ category: String) {
        self.category = category
        self.logger = Logger(subsystem: Log.subsystem, category: category)
    }

    public func debug(_ message: @autoclosure () -> String) { emit(.debug, message) }
    public func info(_ message: @autoclosure () -> String) { emit(.info, message) }
    public func warning(_ message: @autoclosure () -> String) { emit(.warning, message) }
    public func error(_ message: @autoclosure () -> String) { emit(.error, message) }
    public func critical(_ message: @autoclosure () -> String) { emit(.critical, message) }

    private func emit(_ level: LogLevel, _ message: () -> String) {
        guard level >= LogConfiguration.minimumLevel else { return }
        let text = message()
        logger.log(level: level.osLogType, "\(text, privacy: .public)")
        let entry = DiagnosticsLog.Entry(date: Date(), level: level, category: category, message: text)
        DiagnosticsLog.shared.append(entry)
        if LogConfiguration.mirrorToStderr {
            FileHandle.standardError.write(Data((entry.formatted + "\n").utf8))
        }
    }
}
