import CoreVideo
import Foundation
import RDInput

// MARK: - Errors

public enum CredentialRequirement: Sendable, Equatable {
    case password
    case usernameAndPassword
}

public enum ConnectionError: Error, LocalizedError, Equatable {
    case connectionFailed(String)
    case closed
    case timedOut
    case protocolError(String)
    /// The server needs credentials the app doesn't have yet — prompt and retry.
    case credentialsRequired(CredentialRequirement)
    case authenticationFailed(String)
    /// The server offers no authentication method this client implements.
    case unsupportedSecurity(String)
    case unsupportedProtocol(RemoteProtocolKind)

    public var errorDescription: String? {
        switch self {
        case let .connectionFailed(reason): "Couldn't connect: \(reason)"
        case .closed: "The remote computer closed the connection."
        case .timedOut: "The connection timed out."
        case let .protocolError(reason): "Protocol error: \(reason)"
        case .credentialsRequired: "This computer requires a password."
        case let .authenticationFailed(reason): reason.isEmpty ? "Authentication failed." : "Authentication failed: \(reason)"
        case let .unsupportedSecurity(reason): reason
        case let .unsupportedProtocol(kind): "\(kind.displayName) connections aren't supported yet."
        }
    }

    /// Whether automatic reconnection makes sense after this error.
    public var isRetryable: Bool {
        switch self {
        case .connectionFailed, .closed, .timedOut: true
        case .protocolError, .credentialsRequired, .authenticationFailed, .unsupportedSecurity, .unsupportedProtocol: false
        }
    }
}

// MARK: - Clipboard

public enum ClipboardItemType: UInt8, Sendable, CaseIterable {
    case plainText, rtf, html, url, png
}

public struct ClipboardItem: Sendable, Equatable {
    public var type: ClipboardItemType
    public var data: Data
    public init(type: ClipboardItemType, data: Data) {
        self.type = type
        self.data = data
    }
}

/// One clipboard snapshot with one or more representations.
public struct ClipboardData: Sendable, Equatable {
    public var items: [ClipboardItem]
    public init(items: [ClipboardItem]) { self.items = items }

    public init(text: String) {
        items = [ClipboardItem(type: .plainText, data: Data(text.utf8))]
    }

    public var plainText: String? {
        items.first { $0.type == .plainText }.flatMap { String(data: $0.data, encoding: .utf8) }
            ?? items.first { $0.type == .url }.flatMap { String(data: $0.data, encoding: .utf8) }
    }
}

// MARK: - Frames

/// Receives complete remote frames. Implemented by the renderer's frame mailbox.
/// Called from the connection's receive thread; implementations must be thread-safe and cheap.
public protocol FrameSink: AnyObject, Sendable {
    func present(_ pixelBuffer: CVPixelBuffer, frameID: UInt64)
}

/// A physical screen within the remote desktop (multi-monitor servers).
public struct RemoteScreen: Sendable, Equatable, Identifiable, Hashable {
    public var id: UInt32
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(id: UInt32, x: Int, y: Int, width: Int, height: Int) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

// MARK: - Connection

public struct ConnectionStats: Sendable, Equatable {
    public var bytesReceived: UInt64 = 0
    public var framesPresented: UInt64 = 0
    /// CPU time spent decoding an update, excluding network waits (ms, smoothed).
    public var decodeMs: Double?
    /// Time spent waiting for update bytes to arrive (ms, smoothed).
    public var networkMs: Double?
    /// Rectangles received per encoding since connecting (diagnostics).
    public var encodingHistogram: [String: Int] = [:]
    /// Time from sending input to receiving the resulting screen update (ms, smoothed).
    public var inputToUpdateMs: Double?
    public var width = 0
    public var height = 0
    /// Human-readable encoding of the last update ("ZRLE", "Raw"…).
    public var encoding = "—"

    public init() {}
}

/// Pointer image sent by the server (RFB Cursor pseudo-encoding).
public struct RemoteCursor: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var hotspotX: Int
    public var hotspotY: Int
    /// BGRA8, premultiplied. Pixels outside the cursor shape are fully transparent.
    public var pixels: Data

    public init(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: Data) {
        self.width = width
        self.height = height
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.pixels = pixels
    }

    /// Builds a cursor from RFB data: pixels in the connection's 32-bit BGRX format plus a 1-bit
    /// opacity mask (rows padded to whole bytes, most significant bit first).
    public static func make(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: [UInt8], mask: [UInt8]) -> RemoteCursor {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let maskStride = (width + 7) / 8
        for y in 0..<height {
            for x in 0..<width {
                let bit = (mask[y * maskStride + x / 8] >> UInt8(7 - x % 8)) & 1
                guard bit == 1 else { continue }
                let o = (y * width + x) * 4
                out[o] = pixels[o]
                out[o + 1] = pixels[o + 1]
                out[o + 2] = pixels[o + 2]
                out[o + 3] = 255
            }
        }
        return RemoteCursor(width: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, pixels: Data(out))
    }
}

public enum RemoteConnectionEvent: Sendable, Equatable {
    case desktopName(String)
    case desktopResized(width: Int, height: Int)
    case screensChanged([RemoteScreen])
    case clipboard(ClipboardData)
    case bell
    /// New pointer image; `nil` means the server hides its pointer.
    case cursorShape(RemoteCursor?)
    /// Server-side pointer position, in remote desktop pixels.
    case cursorPosition(x: Int, y: Int)
    /// The session ended. `nil` = closed by the local user.
    case disconnected(ConnectionError?)
}

/// A live session with a remote computer, independent of the wire protocol.
public protocol RemoteConnection: AnyObject, Sendable {
    var kind: RemoteProtocolKind { get }
    /// Session events, in order. Finishes after `.disconnected`.
    var events: AsyncStream<RemoteConnectionEvent> { get }
    var stats: ConnectionStats { get }
    /// Whether the transport encrypts the session (TLS, SSH). VNC/RFB does not.
    var isTransportEncrypted: Bool { get }

    /// Connects and authenticates. Returns once the remote desktop is being received.
    func connect() async throws
    func disconnect()
    func sendInput(_ input: RemoteInput)
    func sendClipboard(_ clipboard: ClipboardData)
}

/// What a connection needs besides the URL.
public struct ConnectionCredentials: Sendable, Equatable {
    public var username: String?
    public var password: String?

    public init(username: String? = nil, password: String? = nil) {
        self.username = username
        self.password = password
    }
}
