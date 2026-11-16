import Foundation
import os

public enum TransportError: Error, LocalizedError, Sendable, Equatable {
    case closed
    case connectionFailed(String)
    case frameTooLarge(Int)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .closed: "The connection was closed."
        case let .connectionFailed(reason): "Connection failed: \(reason)"
        case let .frameTooLarge(n): "Received oversized frame (\(n) bytes)."
        case .timedOut: "The connection timed out."
        }
    }
}

/// A reliable, ordered, message-framed byte transport.
///
/// `enqueue` must be callable from any thread and must preserve call order on the wire —
/// the secure channel relies on this to keep AEAD nonces in sequence.
public protocol FrameTransport: AnyObject, Sendable {
    /// Enqueues one framed message. `completion` fires once the bytes are handed to the OS (or fail).
    func enqueue(_ frame: Data, completion: (@Sendable ((any Error)?) -> Void)?)
    /// Receives the next complete framed message.
    func receive() async throws -> Data
    func close()
    /// Description of the remote endpoint suitable for display/logging (no secrets).
    var remoteDescription: String { get }
}

extension FrameTransport {
    public func send(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            enqueue(frame) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }
}

public enum FrameHeader {
    /// Each frame is prefixed by a u32 little-endian payload length.
    public static let size = 4
    public static let maxFrameSize = 32 * 1024 * 1024 + 1024

    public static func encode(length: Int) -> Data {
        var le = UInt32(length).littleEndian
        return Data(bytes: &le, count: 4)
    }

    public static func decode(_ header: Data) -> Int {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { header.copyBytes(to: $0, count: 4) }
        return Int(UInt32(littleEndian: value))
    }
}

// MARK: - In-memory transport (tests, benchmarks)

/// A connected pair of in-process transports.
public final class InMemoryTransport: FrameTransport, @unchecked Sendable {
    private let inbox: AsyncThrowingStream<Data, any Error>
    private let inboxContinuation: AsyncThrowingStream<Data, any Error>.Continuation
    private var iterator: AsyncThrowingStream<Data, any Error>.AsyncIterator
    private weak var peer: InMemoryTransport?
    private let closed = OSAllocatedUnfairLock(initialState: false)
    public let remoteDescription: String

    private init(name: String) {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        inbox = stream
        inboxContinuation = continuation
        iterator = stream.makeAsyncIterator()
        remoteDescription = name
    }

    public static func pair() -> (InMemoryTransport, InMemoryTransport) {
        let a = InMemoryTransport(name: "memory-b")
        let b = InMemoryTransport(name: "memory-a")
        a.peer = b
        b.peer = a
        return (a, b)
    }

    public func enqueue(_ frame: Data, completion: (@Sendable ((any Error)?) -> Void)?) {
        guard !closed.withLock({ $0 }), let peer else {
            completion?(TransportError.closed)
            return
        }
        peer.inboxContinuation.yield(frame)
        completion?(nil)
    }

    /// Single-consumer: only one task may call `receive` at a time.
    public func receive() async throws -> Data {
        guard let next = try await iterator.next() else { throw TransportError.closed }
        return next
    }

    public func close() {
        let wasClosed = closed.withLock { c -> Bool in defer { c = true }; return c }
        guard !wasClosed else { return }
        inboxContinuation.finish(throwing: TransportError.closed)
        peer?.inboxContinuation.finish(throwing: TransportError.closed)
    }
}
