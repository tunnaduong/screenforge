import Foundation

/// Wire-level constants. These are independent of the product brand on purpose: renaming the
/// app must never change cryptographic labels or message codes.
public enum ProtocolConstants {
    public static let version: UInt16 = 1
    /// Upper bound for a single framed message (protects against memory exhaustion).
    public static let maxMessageSize = 32 * 1024 * 1024
    /// Domain-separation label mixed into the handshake transcript hash.
    public static let handshakeLabel = Data("remote-desktop-handshake/v1".utf8)

    /// Bonjour TXT record keys published by agents.
    public enum TXTKey {
        public static let deviceID = "id"
        public static let name = "name"
        public static let os = "os"
        public static let protocolVersion = "pv"
        public static let hostname = "host"
        public static let model = "model"
    }
}

/// Feature negotiation. Both peers advertise what they support; the session uses the intersection.
public struct Capabilities: OptionSet, Sendable, Hashable, WireCodable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let h264 = Capabilities(rawValue: 1 << 0)
    public static let hevc = Capabilities(rawValue: 1 << 1)
    public static let rawVideo = Capabilities(rawValue: 1 << 2)
    public static let clipboard = Capabilities(rawValue: 1 << 3)
    public static let multiDisplay = Capabilities(rawValue: 1 << 4)
    public static let dynamicResolution = Capabilities(rawValue: 1 << 5)
    public static let keyboard = Capabilities(rawValue: 1 << 6)
    public static let pointer = Capabilities(rawValue: 1 << 7)
    public static let textInput = Capabilities(rawValue: 1 << 8)
    // Reserved for later phases — advertised only once implemented.
    public static let fileTransfer = Capabilities(rawValue: 1 << 16)
    public static let audioPlayback = Capabilities(rawValue: 1 << 17)
    public static let microphone = Capabilities(rawValue: 1 << 18)
    public static let privateSession = Capabilities(rawValue: 1 << 19)

    public func encode(to w: inout BinaryWriter) { w.write(rawValue) }
    public init(from r: inout BinaryReader) throws { rawValue = try r.readUInt32() }
}

public enum VideoCodec: UInt8, Sendable, CaseIterable, Codable, CustomStringConvertible {
    case raw = 0
    case h264 = 1
    case hevc = 2
    case av1 = 3 // reserved

    public var description: String {
        switch self {
        case .raw: "Raw"
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .av1: "AV1"
        }
    }

    public var capability: Capabilities {
        switch self {
        case .raw: .rawVideo
        case .h264: .h264
        case .hevc: .hevc
        case .av1: []
        }
    }
}

public enum PixelFormat: UInt8, Sendable {
    /// 8-bit 4:2:0 bi-planar, full range (CoreVideo '420f').
    case yuv420BiPlanarFullRange = 0
    /// 8-bit BGRA, used by the raw debug codec.
    case bgra8 = 1
}
