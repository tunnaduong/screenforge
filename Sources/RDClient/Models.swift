import Foundation
import RDProtocol
import RDRendering
import RDTransport

/// How the remote resolution is chosen.
public enum ResolutionPreference: Codable, Hashable, Sendable {
    /// Match the client window (dynamic resolution).
    case automatic
    /// Stream the remote display at its native resolution.
    case native
    /// Fixed size in pixels.
    case custom(width: Int, height: Int)

    public var title: String {
        switch self {
        case .automatic: "Automatic (match window)"
        case .native: "Native"
        case let .custom(w, h): "\(w) × \(h)"
        }
    }
}

public struct ComputerPreferences: Codable, Hashable, Sendable {
    public var scalingMode: ScalingMode = .fit
    public var resolution: ResolutionPreference = .automatic
    /// nil = use the app-wide default.
    public var preferredCodec: VideoCodec?
    public var sessionMode: SessionMode = .shareScreen

    public init() {}
}

/// A saved remote computer.
public struct ComputerRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var target: ConnectionTarget
    /// Agent device ID, learned at first successful connection. Used to recognize the computer
    /// on the network and to pin its identity.
    public var deviceID: String?
    public var operatingSystem: String?
    public var model: String?
    public var lastAddress: String?
    public var lastConnected: Date?
    public var createdAt: Date
    public var preferences: ComputerPreferences

    public init(
        id: UUID = UUID(),
        name: String,
        target: ConnectionTarget,
        deviceID: String? = nil,
        operatingSystem: String? = nil,
        model: String? = nil,
        lastAddress: String? = nil,
        lastConnected: Date? = nil,
        createdAt: Date = Date(),
        preferences: ComputerPreferences = ComputerPreferences()
    ) {
        self.id = id
        self.name = name
        self.target = target
        self.deviceID = deviceID
        self.operatingSystem = operatingSystem
        self.model = model
        self.lastAddress = lastAddress
        self.lastConnected = lastConnected
        self.createdAt = createdAt
        self.preferences = preferences
    }

    public init(discovered service: DiscoveredService) {
        self.init(
            name: service.txt[ProtocolConstants.TXTKey.name] ?? service.name,
            target: service.target,
            deviceID: service.txt[ProtocolConstants.TXTKey.deviceID],
            operatingSystem: service.txt[ProtocolConstants.TXTKey.os],
            model: service.txt[ProtocolConstants.TXTKey.model]
        )
    }

    /// SF Symbol for the computer's platform.
    public var symbolName: String {
        let model = (model ?? "").lowercased()
        switch operatingSystem?.lowercased() {
        case "macos":
            if model.contains("macbook") { return "laptopcomputer" }
            if model.contains("macmini") || model.contains("mac14,3") { return "macmini" }
            return "desktopcomputer"
        case "windows": return "pc"
        case "linux", "raspberry pi": return "server.rack"
        default: return "display"
        }
    }
}

/// Computer availability as shown on the home screen.
public enum ComputerStatus: Equatable, Sendable {
    case online
    case offline
    case unknown
    case connecting
    case connected
    case reconnecting
    case requiresApproval
    case unreachable

    public var title: String {
        switch self {
        case .online: "Online"
        case .offline: "Offline"
        case .unknown: "Not on this network"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting…"
        case .requiresApproval: "Requires approval"
        case .unreachable: "Unreachable"
        }
    }

    /// Symbol paired with color so status is never conveyed by color alone.
    public var symbolName: String {
        switch self {
        case .online: "checkmark.circle.fill"
        case .connected: "dot.radiowaves.left.and.right"
        case .offline, .unknown: "moon.zzz"
        case .connecting, .reconnecting: "arrow.triangle.2.circlepath"
        case .requiresApproval: "lock.shield"
        case .unreachable: "exclamationmark.triangle.fill"
        }
    }
}
