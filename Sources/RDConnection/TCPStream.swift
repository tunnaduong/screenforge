import Foundation
import Network
import os
import RDCore

/// Buffered, ordered TCP byte stream on `NWConnection` for stream-oriented protocols (RFB, SSH…).
///
/// - Reads are single-consumer (one receive loop); they are served from an internal buffer and
///   only suspend when more bytes are needed.
/// - Writes may come from any thread; they are enqueued in call order.
public final class TCPStream: @unchecked Sendable {
    public static let readChunk = 1 << 20

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).tcp", qos: .userInteractive)
    private let log = Log("tcp")
    private let ready = OneShot<Void>()

    // Read buffer — touched only by the single reader.
    private var buffer: [UInt8] = []
    private var head = 0

    public private(set) var bytesReceived: UInt64 = 0

    public init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // input events must not wait for Nagle
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 10
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        connection = NWConnection(to: endpoint, using: params)
    }

    public convenience init(host: String, port: UInt16) {
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 5900))
    }

    /// Resolved remote IP address once connected (useful for Bonjour targets).
    public var remoteAddress: String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case let .ipv4(a): return "\(a)"
        case let .ipv6(a): return "\(a)".components(separatedBy: "%").first
        case let .name(n, _): return n
        @unknown default: return nil
        }
    }

    public var remotePort: UInt16? {
        guard case let .hostPort(_, port)? = connection.currentPath?.remoteEndpoint else { return nil }
        return port.rawValue
    }

    public func open(timeout: TimeInterval = 10) async throws {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                ready.resolve(.success(()))
            case let .waiting(error):
                // e.g. no route (Tailscale down). Fail fast; the reconnect policy decides what next.
                ready.resolve(.failure(ConnectionError.connectionFailed(Self.describe(error))))
                connection.cancel()
            case let .failed(error):
                ready.resolve(.failure(ConnectionError.connectionFailed(Self.describe(error))))
            case .cancelled:
                ready.resolve(.failure(ConnectionError.closed))
            default:
                break
            }
        }
        connection.start(queue: queue)
        do {
            try await withTimeout(seconds: timeout) { [ready] in try await ready.value() }
        } catch is TimeoutError {
            connection.cancel()
            throw ConnectionError.timedOut
        } catch {
            connection.cancel()
            throw error
        }
    }

    static func describe(_ error: NWError) -> String {
        switch error {
        case let .posix(code):
            switch code {
            case .ECONNREFUSED: return "Connection refused. Is the remote server running?"
            case .EHOSTUNREACH, .ENETUNREACH: return "The computer is unreachable. Check the network or Tailscale."
            case .ETIMEDOUT: return "The computer did not respond."
            default: return error.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }

    // MARK: Writing

    public func write(_ bytes: [UInt8]) {
        write(Data(bytes))
    }

    public func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [log] error in
            if let error { log.debug("Write failed: \(error.localizedDescription)") }
        })
    }

    // MARK: Reading

    private var available: Int { buffer.count - head }

    /// Ensures at least `count` bytes are buffered.
    private func fill(_ count: Int) async throws {
        while available < count {
            if head > 0, head >= buffer.count / 2 {
                buffer.removeSubrange(0..<head)
                head = 0
            }
            let want = max(count - available, 64 * 1024)
            let chunk = try await receive(maximum: min(want, Self.readChunk))
            buffer.append(contentsOf: chunk)
            bytesReceived += UInt64(chunk.count)
        }
    }

    private func receive(maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: ConnectionError.connectionFailed(Self.describe(error)))
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(throwing: ConnectionError.closed)
                } else {
                    cont.resume(throwing: ConnectionError.closed)
                }
            }
        }
    }

    public func readBytes(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        try await fill(count)
        defer { head += count }
        return Array(buffer[head..<(head + count)])
    }

    /// Gives temporary access to the next `count` bytes without copying them out of the buffer.
    public func withBytes<R>(_ count: Int, _ body: (UnsafeRawBufferPointer) throws -> R) async throws -> R {
        try await fill(count)
        defer { head += count }
        return try buffer.withUnsafeBytes { raw in
            try body(UnsafeRawBufferPointer(rebasing: raw[head..<(head + count)]))
        }
    }

    public func skip(_ count: Int) async throws {
        guard count > 0 else { return }
        try await fill(count)
        head += count
    }

    public func readUInt8() async throws -> UInt8 {
        try await fill(1)
        defer { head += 1 }
        return buffer[head]
    }

    public func readUInt16() async throws -> UInt16 {
        try await fill(2)
        defer { head += 2 }
        return UInt16(buffer[head]) << 8 | UInt16(buffer[head + 1])
    }

    public func readUInt32() async throws -> UInt32 {
        try await fill(4)
        defer { head += 4 }
        return UInt32(buffer[head]) << 24 | UInt32(buffer[head + 1]) << 16 | UInt32(buffer[head + 2]) << 8 | UInt32(buffer[head + 3])
    }

    public func readInt32() async throws -> Int32 {
        Int32(bitPattern: try await readUInt32())
    }

    public func close() {
        connection.cancel()
    }
}
