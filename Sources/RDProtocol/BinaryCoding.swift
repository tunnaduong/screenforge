import Foundation

public enum ProtocolError: Error, Equatable, LocalizedError, Sendable {
    case truncated(needed: Int, available: Int)
    case invalidValue(field: String)
    case unknownMessageType(UInt8)
    case messageTooLarge(Int)
    case unsupportedVersion(UInt16)

    public var errorDescription: String? {
        switch self {
        case let .truncated(needed, available): "Truncated message (needed \(needed) bytes, had \(available))"
        case let .invalidValue(field): "Invalid value for \(field)"
        case let .unknownMessageType(t): "Unknown message type 0x\(String(t, radix: 16))"
        case let .messageTooLarge(n): "Message too large (\(n) bytes)"
        case let .unsupportedVersion(v): "Unsupported protocol version \(v)"
        }
    }
}

/// Little-endian binary writer. All multi-byte integers on the wire are little-endian.
public struct BinaryWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 64) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    public mutating func write(_ v: UInt8) { data.append(v) }
    public mutating func write(_ v: Bool) { data.append(v ? 1 : 0) }
    public mutating func write(_ v: UInt16) { appendLE(v) }
    public mutating func write(_ v: UInt32) { appendLE(v) }
    public mutating func write(_ v: UInt64) { appendLE(v) }
    public mutating func write(_ v: Int32) { appendLE(UInt32(bitPattern: v)) }
    public mutating func write(_ v: Float) { appendLE(v.bitPattern) }
    public mutating func write(_ v: Double) { appendLE(v.bitPattern) }

    /// Fixed-size bytes with no length prefix (e.g. 32-byte keys).
    public mutating func writeFixed(_ bytes: Data) { data.append(bytes) }

    /// Length-prefixed (u32) blob.
    public mutating func writeBlob(_ bytes: Data) {
        write(UInt32(bytes.count))
        data.append(bytes)
    }

    /// Length-prefixed (u16) UTF-8 string, truncated to 65535 bytes on a character boundary.
    public mutating func write(_ s: String) {
        var utf8 = Data(s.utf8)
        if utf8.count > Int(UInt16.max) {
            var truncated = s
            while utf8.count > Int(UInt16.max) {
                truncated.removeLast()
                utf8 = Data(truncated.utf8)
            }
        }
        write(UInt16(utf8.count))
        data.append(utf8)
    }

    private mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
    }
}

/// Bounds-checked little-endian reader. Never traps on malformed input.
public struct BinaryReader: Sendable {
    private let data: Data
    private var offset: Int

    public init(_ data: Data) {
        // Normalize indices so offset arithmetic is always zero-based.
        self.data = data.startIndex == 0 ? data : Data(data)
        offset = 0
    }

    public var remaining: Int { data.count - offset }
    public var isAtEnd: Bool { remaining == 0 }

    public mutating func readUInt8() throws -> UInt8 { try readLE(UInt8.self) }
    public mutating func readBool() throws -> Bool { try readUInt8() != 0 }
    public mutating func readUInt16() throws -> UInt16 { try readLE(UInt16.self) }
    public mutating func readUInt32() throws -> UInt32 { try readLE(UInt32.self) }
    public mutating func readUInt64() throws -> UInt64 { try readLE(UInt64.self) }
    public mutating func readInt32() throws -> Int32 { Int32(bitPattern: try readLE(UInt32.self)) }
    public mutating func readFloat() throws -> Float { Float(bitPattern: try readLE(UInt32.self)) }
    public mutating func readDouble() throws -> Double { Double(bitPattern: try readLE(UInt64.self)) }

    public mutating func readFixed(_ count: Int) throws -> Data {
        try require(count)
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    public mutating func readBlob(maxLength: Int = ProtocolConstants.maxMessageSize) throws -> Data {
        let length = Int(try readUInt32())
        guard length <= maxLength else { throw ProtocolError.messageTooLarge(length) }
        return try readFixed(length)
    }

    public mutating func readString() throws -> String {
        let length = Int(try readUInt16())
        let bytes = try readFixed(length)
        guard let s = String(data: bytes, encoding: .utf8) else { throw ProtocolError.invalidValue(field: "string") }
        return s
    }

    /// Remaining bytes.
    public mutating func readRest() -> Data {
        defer { offset = data.count }
        return data.subdata(in: offset..<data.count)
    }

    private mutating func require(_ count: Int) throws {
        guard count >= 0, remaining >= count else {
            throw ProtocolError.truncated(needed: count, available: remaining)
        }
    }

    private mutating func readLE<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        try require(size)
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + size))
        }
        offset += size
        return T(littleEndian: value)
    }
}

/// Types that serialize to the binary wire format.
public protocol WireCodable: Sendable {
    func encode(to writer: inout BinaryWriter)
    init(from reader: inout BinaryReader) throws
}

extension WireCodable {
    public func encoded() -> Data {
        var w = BinaryWriter()
        encode(to: &w)
        return w.data
    }

    public init(decoding data: Data) throws {
        var r = BinaryReader(data)
        try self.init(from: &r)
    }
}

extension BinaryReader {
    /// Reads a `RawRepresentable` enum backed by `UInt8`, failing on unknown values.
    public mutating func readEnum<E: RawRepresentable>(_: E.Type, field: String) throws -> E where E.RawValue == UInt8 {
        guard let v = E(rawValue: try readUInt8()) else { throw ProtocolError.invalidValue(field: field) }
        return v
    }

    public mutating func readArray<T>(maxCount: Int = 4096, _ element: (inout BinaryReader) throws -> T) throws -> [T] {
        let count = Int(try readUInt16())
        guard count <= maxCount else { throw ProtocolError.invalidValue(field: "array count") }
        var out: [T] = []
        out.reserveCapacity(count)
        for _ in 0..<count { out.append(try element(&self)) }
        return out
    }
}

extension BinaryWriter {
    public mutating func writeArray<T>(_ items: [T], _ element: (inout BinaryWriter, T) -> Void) {
        let count = min(items.count, Int(UInt16.max))
        write(UInt16(count))
        for item in items.prefix(count) { element(&self, item) }
    }
}
