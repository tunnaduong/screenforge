import Foundation
import RDConnection
import RDCore

public struct VNCServerInfo: Sendable, Equatable {
    public var protocolVersion: String
    public var securityType: VNCProtocol.SecurityType
    public var width: Int
    public var height: Int
    public var pixelFormat: VNCProtocol.PixelFormat
    public var name: String
}

/// RFB connection setup: version → security → authentication → ClientInit/ServerInit.
struct VNCHandshake {
    enum Version: Equatable {
        case v3_3, v3_7, v3_8

        var string: String {
            switch self {
            case .v3_3: "RFB 003.003\n"
            case .v3_7: "RFB 003.007\n"
            case .v3_8: "RFB 003.008\n"
            }
        }
    }

    let stream: any ByteStream
    let credentials: ConnectionCredentials
    let shared: Bool
    private let log = Log("vnc.handshake")

    init(stream: any ByteStream, credentials: ConnectionCredentials, shared: Bool) {
        self.stream = stream
        self.credentials = credentials
        self.shared = shared
    }

    /// Maps the server's version string to the version this client speaks.
    /// Apple servers announce "003.889", which is RFB 3.8 plus extensions.
    static func negotiate(serverVersion: String) throws -> Version {
        guard serverVersion.count == 12, serverVersion.hasPrefix("RFB "), serverVersion.hasSuffix("\n") else {
            throw VNCError.unsupportedVersion(serverVersion.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let digits = serverVersion.dropFirst(4).dropLast()
        let parts = digits.split(separator: ".")
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]) else {
            throw VNCError.unsupportedVersion(String(digits))
        }
        guard major >= 3 else { throw VNCError.unsupportedVersion(String(digits)) }
        if major > 3 || minor >= 8 { return .v3_8 }
        if minor == 7 { return .v3_7 }
        return .v3_3
    }

    /// Picks a security type the client can complete with the credentials it has.
    static func chooseSecurity(offered: [UInt8], credentials: ConnectionCredentials) throws -> VNCProtocol.SecurityType {
        let hasPassword = !(credentials.password ?? "").isEmpty
        let hasUsername = !(credentials.username ?? "").isEmpty
        let none = VNCProtocol.SecurityType.none.rawValue
        let vnc = VNCProtocol.SecurityType.vncAuthentication.rawValue
        let ard = VNCProtocol.SecurityType.appleRemoteDesktop.rawValue

        if offered.contains(none) { return .none }
        if offered.contains(ard), hasUsername, hasPassword { return .appleRemoteDesktop }
        if offered.contains(vnc), hasPassword { return .vncAuthentication }
        if offered.contains(ard), !offered.contains(vnc) { throw ConnectionError.credentialsRequired(.usernameAndPassword) }
        if offered.contains(vnc) { throw ConnectionError.credentialsRequired(.password) }
        if offered.contains(ard) { throw ConnectionError.credentialsRequired(.usernameAndPassword) }
        let list = offered.map(String.init).joined(separator: ", ")
        throw ConnectionError.unsupportedSecurity(
            "The server requires an authentication method ScreenForge doesn't support yet (types \(list)). Enable VNC password or user authentication on the server."
        )
    }

    func perform() async throws -> VNCServerInfo {
        let versionBytes = try await stream.readBytes(12)
        let serverVersion = String(decoding: versionBytes, as: UTF8.self)
        let version = try Self.negotiate(serverVersion: serverVersion)
        stream.write(Array(version.string.utf8))
        log.info("Server \(serverVersion.trimmingCharacters(in: .newlines)), using \(version.string.trimmingCharacters(in: .newlines))")

        let security = try await negotiateSecurity(version: version)
        try await authenticate(security)
        try await readSecurityResult(version: version, security: security)

        // ClientInit / ServerInit
        stream.write([shared ? 1 : 0])
        let width = Int(try await stream.readUInt16())
        let height = Int(try await stream.readUInt16())
        let format = try VNCProtocol.PixelFormat(bytes: try await stream.readBytes(16))
        let nameLength = Int(try await stream.readUInt32())
        guard nameLength <= 64 * 1024 else { throw VNCError.malformed("desktop name length") }
        let name = String(decoding: try await stream.readBytes(nameLength), as: UTF8.self)
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { throw VNCError.malformed("desktop size") }

        return VNCServerInfo(
            protocolVersion: serverVersion.trimmingCharacters(in: .whitespacesAndNewlines),
            securityType: security,
            width: width,
            height: height,
            pixelFormat: format,
            name: name
        )
    }

    private func negotiateSecurity(version: Version) async throws -> VNCProtocol.SecurityType {
        if version == .v3_3 {
            let type = try await stream.readUInt32()
            if type == 0 { throw ConnectionError.authenticationFailed(try await readReason()) }
            guard let t = VNCProtocol.SecurityType(rawValue: UInt8(truncatingIfNeeded: type)), type <= 255 else {
                throw ConnectionError.unsupportedSecurity("Unsupported security type \(type).")
            }
            _ = try Self.chooseSecurity(offered: [t.rawValue], credentials: credentials)
            return t
        }
        let count = Int(try await stream.readUInt8())
        if count == 0 { throw ConnectionError.connectionFailed(try await readReason()) }
        let offered = try await stream.readBytes(count)
        log.debug("Security types offered: \(offered)")
        let chosen = try Self.chooseSecurity(offered: offered, credentials: credentials)
        stream.write([chosen.rawValue])
        return chosen
    }

    private func authenticate(_ security: VNCProtocol.SecurityType) async throws {
        switch security {
        case .none:
            return
        case .vncAuthentication:
            let challenge = try await stream.readBytes(16)
            stream.write(try VNCAuthenticator.vncResponse(challenge: challenge, password: credentials.password ?? ""))
        case .appleRemoteDesktop:
            let generator = try await stream.readBytes(2)
            let keyLength = Int(try await stream.readUInt16())
            guard keyLength > 0, keyLength <= 1024 else { throw VNCError.malformed("ARD key length") }
            let prime = try await stream.readBytes(keyLength)
            let serverKey = try await stream.readBytes(keyLength)
            let response = try VNCAuthenticator.ardResponse(
                parameters: .init(generator: generator, prime: prime, serverPublicKey: serverKey),
                username: credentials.username ?? "",
                password: credentials.password ?? ""
            )
            stream.write(response)
        default:
            throw ConnectionError.unsupportedSecurity("Unsupported security type \(security.rawValue).")
        }
    }

    private func readSecurityResult(version: Version, security: VNCProtocol.SecurityType) async throws {
        // RFB 3.3/3.7 send no SecurityResult for "None".
        if security == .none, version != .v3_8 { return }
        let result = try await stream.readUInt32()
        guard result != 0 else { return }
        let reason = version == .v3_8 ? (try? await readReason()) ?? "" : ""
        log.warning("Authentication rejected by server")
        throw ConnectionError.authenticationFailed(reason.isEmpty ? "Check the user name and password." : reason)
    }

    private func readReason() async throws -> String {
        let length = Int(try await stream.readUInt32())
        guard length <= 64 * 1024 else { throw VNCError.malformed("reason length") }
        return String(decoding: try await stream.readBytes(length), as: UTF8.self)
    }
}
