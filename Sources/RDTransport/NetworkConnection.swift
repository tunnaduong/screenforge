import Foundation
import Network
import os
import RDCore

/// Where to connect.
public enum ConnectionTarget: Sendable, Hashable, Codable, CustomStringConvertible {
    /// A Bonjour service advertised on the local network.
    case bonjour(name: String, type: String, domain: String)
    /// A hostname or IP address with port.
    case host(String, port: UInt16)

    public var description: String {
        switch self {
        case let .bonjour(name, _, _): name
        case let .host(host, port): port == Brand.defaultPort ? host : "\(host):\(port)"
        }
    }

    var endpoint: NWEndpoint {
        switch self {
        case let .bonjour(name, type, domain):
            return .service(name: name, type: type, domain: domain, interface: nil)
        case let .host(host, port):
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 7390)
        }
    }

    /// Parses "host", "host:port" or "[v6]:port".
    public static func parse(_ text: String, defaultPort: UInt16 = Brand.defaultPort) -> ConnectionTarget? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if rest.isEmpty { return .host(host, port: defaultPort) }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            return .host(host, port: port)
        }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1: return .host(trimmed, port: defaultPort)
        case 2:
            guard !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else { return nil }
            return .host(String(parts[0]), port: port)
        default:
            // Bare IPv6 literal without brackets.
            return .host(trimmed, port: defaultPort)
        }
    }
}

enum NetworkParameters {
    static func tcp() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // input events must not wait for Nagle
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        params.includePeerToPeer = true
        return params
    }
}

/// A length-prefixed message transport on top of `NWConnection` (TCP).
///
/// Confidentiality and authenticity are provided one layer up by `RDSecurity.SecureConnection`,
/// which authenticates both peers with pinned Ed25519 identities.
public final class NetworkFrameTransport: FrameTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let log = Log("transport")
    private let readyOnce = OneShot<Void>()
    private let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

    public var remoteDescription: String {
        if let remote = connection.currentPath?.remoteEndpoint { return "\(remote)" }
        return "\(connection.endpoint)"
    }

    /// The resolved remote IP address, if known.
    public var remoteAddress: String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case let .ipv4(a): return "\(a)"
        case let .ipv6(a): return "\(a)".components(separatedBy: "%").first
        case let .name(n, _): return n
        @unknown default: return nil
        }
    }

    /// Outgoing connection.
    public convenience init(target: ConnectionTarget) {
        self.init(connection: NWConnection(to: target.endpoint, using: NetworkParameters.tcp()))
    }

    /// Wraps an accepted (incoming) connection.
    public init(connection: NWConnection) {
        self.connection = connection
        self.queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).transport", qos: .userInteractive)
    }

    /// Starts the connection and waits until it is ready.
    public func start(timeout: TimeInterval = 10) async throws {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readyOnce.resolve(.success(()))
            case let .waiting(error):
                // Network unreachable etc. Fail fast so the reconnect policy can decide.
                self.log.debug("Connection waiting: \(error)")
                self.readyOnce.resolve(.failure(TransportError.connectionFailed(error.localizedDescription)))
                self.connection.cancel()
            case let .failed(error):
                self.failure.withLock { $0 = error }
                self.readyOnce.resolve(.failure(TransportError.connectionFailed(error.localizedDescription)))
            case .cancelled:
                self.readyOnce.resolve(.failure(TransportError.closed))
            default:
                break
            }
        }
        connection.start(queue: queue)
        do {
            try await withTimeout(seconds: timeout) { [readyOnce] in try await readyOnce.value() }
        } catch {
            connection.cancel()
            if error is TimeoutError { throw TransportError.timedOut }
            throw error
        }
    }

    public func enqueue(_ frame: Data, completion: (@Sendable ((any Error)?) -> Void)?) {
        let header = FrameHeader.encode(length: frame.count)
        connection.batch {
            connection.send(content: header, completion: .idempotent)
            connection.send(content: frame, completion: .contentProcessed { error in
                completion?(error.map { TransportError.connectionFailed($0.localizedDescription) })
            })
        }
    }

    public func receive() async throws -> Data {
        let header = try await receiveExactly(FrameHeader.size)
        let length = FrameHeader.decode(header)
        guard length <= FrameHeader.maxFrameSize else {
            close()
            throw TransportError.frameTooLarge(length)
        }
        if length == 0 { return Data() }
        return try await receiveExactly(length)
    }

    private func receiveExactly(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: TransportError.connectionFailed(error.localizedDescription))
                } else if let data, data.count == count {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(throwing: TransportError.closed)
                } else {
                    cont.resume(throwing: TransportError.connectionFailed("short read"))
                }
            }
        }
    }

    public func close() {
        connection.cancel()
    }
}
