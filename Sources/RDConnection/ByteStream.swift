import Foundation
import os

/// An ordered, reliable byte stream (TCP in production, in-memory in tests).
/// Reads are single-consumer; writes may come from any thread and keep call order.
public protocol ByteStream: AnyObject, Sendable {
    func open(timeout: TimeInterval) async throws
    func readBytes(_ count: Int) async throws -> [UInt8]
    func withBytes<R>(_ count: Int, _ body: (UnsafeRawBufferPointer) throws -> R) async throws -> R
    func skip(_ count: Int) async throws
    func readUInt8() async throws -> UInt8
    func readUInt16() async throws -> UInt16
    func readUInt32() async throws -> UInt32
    func write(_ bytes: [UInt8])
    func close()
    var bytesReceived: UInt64 { get }
}

extension ByteStream {
    public func readInt32() async throws -> Int32 { Int32(bitPattern: try await readUInt32()) }
}

extension TCPStream: ByteStream {}

/// A connected pair of in-memory streams.
public final class MemoryByteStream: ByteStream, @unchecked Sendable {
    private let inbox: AsyncThrowingStream<[UInt8], any Error>
    private let inboxContinuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private var iterator: AsyncThrowingStream<[UInt8], any Error>.AsyncIterator
    private weak var peer: MemoryByteStream?
    private var buffer: [UInt8] = []
    private var head = 0
    private let closed = OSAllocatedUnfairLock(initialState: false)
    public private(set) var bytesReceived: UInt64 = 0

    private init() {
        let (stream, continuation) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        inbox = stream
        inboxContinuation = continuation
        iterator = stream.makeAsyncIterator()
    }

    public static func pair() -> (MemoryByteStream, MemoryByteStream) {
        let a = MemoryByteStream(), b = MemoryByteStream()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    public func open(timeout _: TimeInterval) async throws {}

    private func fill(_ count: Int) async throws {
        while buffer.count - head < count {
            guard let chunk = try await iterator.next() else { throw ConnectionError.closed }
            if head > 0 {
                buffer.removeSubrange(0..<head)
                head = 0
            }
            buffer.append(contentsOf: chunk)
            bytesReceived += UInt64(chunk.count)
        }
    }

    public func readBytes(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        try await fill(count)
        defer { head += count }
        return Array(buffer[head..<(head + count)])
    }

    public func withBytes<R>(_ count: Int, _ body: (UnsafeRawBufferPointer) throws -> R) async throws -> R {
        try await fill(count)
        defer { head += count }
        return try buffer.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[head..<(head + count)])) }
    }

    public func skip(_ count: Int) async throws {
        try await fill(count)
        head += count
    }

    public func readUInt8() async throws -> UInt8 { try await readBytes(1)[0] }

    public func readUInt16() async throws -> UInt16 {
        let b = try await readBytes(2)
        return UInt16(b[0]) << 8 | UInt16(b[1])
    }

    public func readUInt32() async throws -> UInt32 {
        let b = try await readBytes(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    public func write(_ bytes: [UInt8]) {
        guard !closed.withLock({ $0 }), !bytes.isEmpty else { return }
        peer?.inboxContinuation.yield(bytes)
    }

    public func close() {
        let wasClosed = closed.withLock { c -> Bool in defer { c = true }; return c }
        guard !wasClosed else { return }
        inboxContinuation.finish(throwing: ConnectionError.closed)
        peer?.inboxContinuation.finish(throwing: ConnectionError.closed)
    }
}
