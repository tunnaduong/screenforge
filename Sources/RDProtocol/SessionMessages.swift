import Foundation

/// Message type codes. Ranges are reserved per subsystem so new features never collide:
///
/// | Range       | Subsystem                      |
/// |-------------|--------------------------------|
/// | 0x01–0x0F   | Handshake (plaintext)          |
/// | 0x10–0x1F   | Session control                |
/// | 0x20–0x2F   | Video                          |
/// | 0x30–0x3F   | Input                          |
/// | 0x40–0x4F   | Clipboard                      |
/// | 0x50–0x5F   | File transfer (reserved)       |
/// | 0x60–0x6F   | Audio (reserved)               |
public enum MessageType: UInt8, Sendable {
    case clientHello = 0x01
    case serverHello = 0x02
    case clientAuth = 0x03

    case authResult = 0x10
    case sessionRequest = 0x11
    case sessionStarted = 0x12
    case displayList = 0x13
    case selectDisplay = 0x14
    case resolutionRequest = 0x15
    case qualityFeedback = 0x16
    case ping = 0x17
    case pong = 0x18
    case disconnect = 0x19
    case requestKeyframe = 0x1A
    case sessionNotice = 0x1B

    case videoFrame = 0x20

    case input = 0x30

    case clipboard = 0x40
}

// MARK: - Payload types

public enum AuthStatus: Sendable, Equatable, WireCodable {
    case accepted
    /// The agent is waiting for its user to approve this client.
    case pairingPending
    case rejected(reason: String)

    public func encode(to w: inout BinaryWriter) {
        switch self {
        case .accepted: w.write(UInt8(0))
        case .pairingPending: w.write(UInt8(1))
        case let .rejected(reason): w.write(UInt8(2)); w.write(reason)
        }
    }

    public init(from r: inout BinaryReader) throws {
        switch try r.readUInt8() {
        case 0: self = .accepted
        case 1: self = .pairingPending
        case 2: self = .rejected(reason: try r.readString())
        default: throw ProtocolError.invalidValue(field: "authStatus")
        }
    }
}

public enum SessionMode: UInt8, Sendable, Codable, CaseIterable {
    /// Mirror the physical console (what the remote user sees).
    case shareScreen = 0
    /// Separate session that does not take over the physical display (agent-dependent).
    case privateSession = 1
}

public struct SessionRequest: Sendable, Equatable, WireCodable {
    public var capabilities: Capabilities
    public var preferredCodecs: [VideoCodec]
    /// 0 = main display.
    public var displayID: UInt32
    /// Client viewport in pixels; agent scales capture to fit (0 = native resolution).
    public var viewportWidth: UInt32
    public var viewportHeight: UInt32
    public var maxFPS: UInt8
    public var mode: SessionMode

    public init(
        capabilities: Capabilities,
        preferredCodecs: [VideoCodec],
        displayID: UInt32 = 0,
        viewportWidth: UInt32 = 0,
        viewportHeight: UInt32 = 0,
        maxFPS: UInt8 = 60,
        mode: SessionMode = .shareScreen
    ) {
        self.capabilities = capabilities
        self.preferredCodecs = preferredCodecs
        self.displayID = displayID
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.maxFPS = maxFPS
        self.mode = mode
    }

    public func encode(to w: inout BinaryWriter) {
        capabilities.encode(to: &w)
        w.writeArray(preferredCodecs) { $0.write($1.rawValue) }
        w.write(displayID)
        w.write(viewportWidth)
        w.write(viewportHeight)
        w.write(maxFPS)
        w.write(mode.rawValue)
    }

    public init(from r: inout BinaryReader) throws {
        capabilities = try Capabilities(from: &r)
        // Unknown codecs are skipped rather than rejected (forward compatibility).
        preferredCodecs = try r.readArray(maxCount: 16) { try $0.readUInt8() }.compactMap(VideoCodec.init(rawValue:))
        displayID = try r.readUInt32()
        viewportWidth = try r.readUInt32()
        viewportHeight = try r.readUInt32()
        maxFPS = try r.readUInt8()
        mode = SessionMode(rawValue: try r.readUInt8()) ?? .shareScreen
    }
}

public struct SessionStarted: Sendable, Equatable, WireCodable {
    public var capabilities: Capabilities
    public var codec: VideoCodec
    public var displayID: UInt32
    public var width: UInt32
    public var height: UInt32
    public var mode: SessionMode

    public init(capabilities: Capabilities, codec: VideoCodec, displayID: UInt32, width: UInt32, height: UInt32, mode: SessionMode) {
        self.capabilities = capabilities
        self.codec = codec
        self.displayID = displayID
        self.width = width
        self.height = height
        self.mode = mode
    }

    public func encode(to w: inout BinaryWriter) {
        capabilities.encode(to: &w)
        w.write(codec.rawValue)
        w.write(displayID)
        w.write(width)
        w.write(height)
        w.write(mode.rawValue)
    }

    public init(from r: inout BinaryReader) throws {
        capabilities = try Capabilities(from: &r)
        codec = try r.readEnum(VideoCodec.self, field: "codec")
        displayID = try r.readUInt32()
        width = try r.readUInt32()
        height = try r.readUInt32()
        mode = SessionMode(rawValue: try r.readUInt8()) ?? .shareScreen
    }
}

public struct DisplayInfo: Sendable, Equatable, Hashable, Identifiable, WireCodable {
    public var id: UInt32
    public var name: String
    public var pixelWidth: UInt32
    public var pixelHeight: UInt32
    public var scale: Float
    /// Position in the host's global coordinate space (points).
    public var originX: Int32
    public var originY: Int32
    public var isMain: Bool

    public init(id: UInt32, name: String, pixelWidth: UInt32, pixelHeight: UInt32, scale: Float, originX: Int32, originY: Int32, isMain: Bool) {
        self.id = id
        self.name = name
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.originX = originX
        self.originY = originY
        self.isMain = isMain
    }

    public func encode(to w: inout BinaryWriter) {
        w.write(id); w.write(name); w.write(pixelWidth); w.write(pixelHeight)
        w.write(scale); w.write(originX); w.write(originY); w.write(isMain)
    }

    public init(from r: inout BinaryReader) throws {
        id = try r.readUInt32()
        name = try r.readString()
        pixelWidth = try r.readUInt32()
        pixelHeight = try r.readUInt32()
        scale = try r.readFloat()
        originX = try r.readInt32()
        originY = try r.readInt32()
        isMain = try r.readBool()
    }
}

public struct QualityFeedback: Sendable, Equatable, WireCodable {
    public var rttMs: Float
    public var decodeMs: Float
    public var renderMs: Float
    public var framesReceived: UInt32
    public var framesDropped: UInt32
    public var receiveBitsPerSecond: UInt64

    public init(rttMs: Float, decodeMs: Float, renderMs: Float, framesReceived: UInt32, framesDropped: UInt32, receiveBitsPerSecond: UInt64) {
        self.rttMs = rttMs
        self.decodeMs = decodeMs
        self.renderMs = renderMs
        self.framesReceived = framesReceived
        self.framesDropped = framesDropped
        self.receiveBitsPerSecond = receiveBitsPerSecond
    }

    public func encode(to w: inout BinaryWriter) {
        w.write(rttMs); w.write(decodeMs); w.write(renderMs)
        w.write(framesReceived); w.write(framesDropped); w.write(receiveBitsPerSecond)
    }

    public init(from r: inout BinaryReader) throws {
        rttMs = try r.readFloat()
        decodeMs = try r.readFloat()
        renderMs = try r.readFloat()
        framesReceived = try r.readUInt32()
        framesDropped = try r.readUInt32()
        receiveBitsPerSecond = try r.readUInt64()
    }
}

public enum DisconnectReason: UInt8, Sendable {
    case userInitiated = 0
    case superseded = 1
    case shuttingDown = 2
    case protocolError = 3
    case permissionDenied = 4
    case idleTimeout = 5
}

public enum ClipboardItemType: UInt8, Sendable, CaseIterable {
    case plainText = 0
    case rtf = 1
    case html = 2
    case url = 3
    case png = 4
}

public struct ClipboardItem: Sendable, Equatable {
    public var type: ClipboardItemType
    public var data: Data
    public init(type: ClipboardItemType, data: Data) {
        self.type = type
        self.data = data
    }
}

/// One clipboard snapshot. Multiple representations of the same content (e.g. RTF + plain text).
public struct ClipboardPayload: Sendable, Equatable, WireCodable {
    public static let maxTotalBytes = 16 * 1024 * 1024

    public var sequence: UInt64
    public var items: [ClipboardItem]

    public init(sequence: UInt64, items: [ClipboardItem]) {
        self.sequence = sequence
        self.items = items
    }

    public func encode(to w: inout BinaryWriter) {
        w.write(sequence)
        w.writeArray(items) { w, item in
            w.write(item.type.rawValue)
            w.writeBlob(item.data)
        }
    }

    public init(from r: inout BinaryReader) throws {
        sequence = try r.readUInt64()
        var total = 0
        items = try r.readArray(maxCount: 16) { r in
            let rawType = try r.readUInt8()
            let data = try r.readBlob(maxLength: ClipboardPayload.maxTotalBytes)
            total += data.count
            guard total <= ClipboardPayload.maxTotalBytes else { throw ProtocolError.messageTooLarge(total) }
            return (rawType, data)
        }.compactMap { (raw: UInt8, data: Data) -> ClipboardItem? in
            ClipboardItemType(rawValue: raw).map { ClipboardItem(type: $0, data: data) }
        }
    }
}

// MARK: - Session message

/// Every message exchanged after the secure channel is established.
public enum SessionMessage: Sendable, Equatable {
    case authResult(AuthStatus)
    case sessionRequest(SessionRequest)
    case sessionStarted(SessionStarted)
    case displayList(displays: [DisplayInfo], activeID: UInt32)
    case selectDisplay(id: UInt32)
    case resolutionRequest(width: UInt32, height: UInt32)
    case qualityFeedback(QualityFeedback)
    case ping(id: UInt32, sentAt: UInt64)
    case pong(id: UInt32, sentAt: UInt64)
    case disconnect(reason: DisconnectReason, message: String)
    case requestKeyframe
    /// Human-readable, non-fatal notice from the agent (e.g. "Private session unsupported").
    case sessionNotice(String)
    case videoFrame(RemoteFrame)
    case input(InputEvent)
    case clipboard(ClipboardPayload)
    /// A message from a newer peer that this build does not understand. Ignored.
    case unknown(type: UInt8)

    public var type: MessageType? {
        switch self {
        case .authResult: .authResult
        case .sessionRequest: .sessionRequest
        case .sessionStarted: .sessionStarted
        case .displayList: .displayList
        case .selectDisplay: .selectDisplay
        case .resolutionRequest: .resolutionRequest
        case .qualityFeedback: .qualityFeedback
        case .ping: .ping
        case .pong: .pong
        case .disconnect: .disconnect
        case .requestKeyframe: .requestKeyframe
        case .sessionNotice: .sessionNotice
        case .videoFrame: .videoFrame
        case .input: .input
        case .clipboard: .clipboard
        case .unknown: nil
        }
    }

    /// Serializes as `[u8 type][body]`.
    public func encode() -> Data {
        var w = BinaryWriter(capacity: {
            if case let .videoFrame(f) = self { return f.payload.count + 128 }
            return 64
        }())
        guard let type else { return w.data }
        w.write(type.rawValue)
        switch self {
        case let .authResult(s): s.encode(to: &w)
        case let .sessionRequest(r): r.encode(to: &w)
        case let .sessionStarted(s): s.encode(to: &w)
        case let .displayList(displays, activeID):
            w.writeArray(displays) { d, info in info.encode(to: &d) }
            w.write(activeID)
        case let .selectDisplay(id): w.write(id)
        case let .resolutionRequest(width, height): w.write(width); w.write(height)
        case let .qualityFeedback(q): q.encode(to: &w)
        case let .ping(id, sentAt), let .pong(id, sentAt): w.write(id); w.write(sentAt)
        case let .disconnect(reason, message): w.write(reason.rawValue); w.write(message)
        case .requestKeyframe: break
        case let .sessionNotice(text): w.write(text)
        case let .videoFrame(f): f.encode(to: &w)
        case let .input(e): e.encode(to: &w)
        case let .clipboard(c): c.encode(to: &w)
        case .unknown: break
        }
        return w.data
    }

    public static func decode(_ data: Data) throws -> SessionMessage {
        var r = BinaryReader(data)
        let rawType = try r.readUInt8()
        guard let type = MessageType(rawValue: rawType) else { return .unknown(type: rawType) }
        switch type {
        case .authResult: return .authResult(try AuthStatus(from: &r))
        case .sessionRequest: return .sessionRequest(try SessionRequest(from: &r))
        case .sessionStarted: return .sessionStarted(try SessionStarted(from: &r))
        case .displayList:
            let displays = try r.readArray(maxCount: 64) { try DisplayInfo(from: &$0) }
            return .displayList(displays: displays, activeID: try r.readUInt32())
        case .selectDisplay: return .selectDisplay(id: try r.readUInt32())
        case .resolutionRequest: return .resolutionRequest(width: try r.readUInt32(), height: try r.readUInt32())
        case .qualityFeedback: return .qualityFeedback(try QualityFeedback(from: &r))
        case .ping: return .ping(id: try r.readUInt32(), sentAt: try r.readUInt64())
        case .pong: return .pong(id: try r.readUInt32(), sentAt: try r.readUInt64())
        case .disconnect:
            let reason = DisconnectReason(rawValue: try r.readUInt8()) ?? .protocolError
            return .disconnect(reason: reason, message: try r.readString())
        case .requestKeyframe: return .requestKeyframe
        case .sessionNotice: return .sessionNotice(try r.readString())
        case .videoFrame: return .videoFrame(try RemoteFrame(from: &r))
        case .input: return .input(try InputEvent(from: &r))
        case .clipboard: return .clipboard(try ClipboardPayload(from: &r))
        case .clientHello, .serverHello, .clientAuth:
            // Handshake messages are never valid inside the secure channel.
            throw ProtocolError.invalidValue(field: "handshake message after handshake")
        }
    }
}
