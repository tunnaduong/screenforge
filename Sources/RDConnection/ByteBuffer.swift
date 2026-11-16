import Foundation

/// Growable FIFO byte buffer backed by raw memory (no per-byte work, even in unoptimized builds).
/// Not thread-safe: owned by a single reader.
final class ByteBuffer {
    private var base: UnsafeMutableRawPointer
    private var capacity: Int
    private var head = 0
    private var tail = 0

    init(capacity: Int = 1 << 20) {
        self.capacity = capacity
        base = .allocate(byteCount: capacity, alignment: 16)
    }

    deinit { base.deallocate() }

    var count: Int { tail - head }

    /// Ensures `n` more bytes fit after `tail`, compacting or growing as needed.
    private func reserve(_ n: Int) {
        if capacity - tail >= n { return }
        if head > 0 {
            if count > 0 { memmove(base, base + head, count) }
            tail = count
            head = 0
            if capacity - tail >= n { return }
        }
        var newCapacity = capacity
        while newCapacity - tail < n { newCapacity *= 2 }
        let newBase = UnsafeMutableRawPointer.allocate(byteCount: newCapacity, alignment: 16)
        if tail > 0 { newBase.copyMemory(from: base, byteCount: tail) }
        base.deallocate()
        base = newBase
        capacity = newCapacity
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        reserve(data.count)
        data.copyBytes(to: (base + tail).assumingMemoryBound(to: UInt8.self), count: data.count)
        tail += data.count
    }

    func append(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        reserve(bytes.count)
        bytes.withUnsafeBytes { src in
            if let p = src.baseAddress { (base + tail).copyMemory(from: p, byteCount: src.count) }
        }
        tail += bytes.count
    }

    /// Caller guarantees `count >= n`.
    func read(_ n: Int) -> [UInt8] {
        let out = [UInt8](unsafeUninitializedCapacity: n) { buf, initialized in
            if let dst = buf.baseAddress { dst.update(from: (base + head).assumingMemoryBound(to: UInt8.self), count: n) }
            initialized = n
        }
        consume(n)
        return out
    }

    func withBytes<R>(_ n: Int, _ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        defer { consume(n) }
        return try body(UnsafeRawBufferPointer(start: base + head, count: n))
    }

    func consume(_ n: Int) {
        head += n
        if head == tail {
            head = 0
            tail = 0
        }
    }

    @inline(__always) func byte(_ i: Int) -> UInt8 { base.load(fromByteOffset: head + i, as: UInt8.self) }

    func u8() -> UInt8 {
        defer { consume(1) }
        return byte(0)
    }

    func u16() -> UInt16 {
        defer { consume(2) }
        return UInt16(byte(0)) << 8 | UInt16(byte(1))
    }

    func u32() -> UInt32 {
        defer { consume(4) }
        return UInt32(byte(0)) << 24 | UInt32(byte(1)) << 16 | UInt32(byte(2)) << 8 | UInt32(byte(3))
    }
}
