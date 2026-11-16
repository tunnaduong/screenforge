import CryptoKit
import Foundation
import RDCore
import RDProtocol
import RDTransport

// MARK: - Errors & pairing types

public enum HandshakeError: Error, LocalizedError, Equatable {
    case unsupportedVersion(UInt16)
    case unexpectedMessage
    case invalidSignature
    case invalidKey
    /// The remote presented a different key than the one pinned at pairing time. Possible MITM.
    case peerKeyChanged(deviceID: String, expected: String, received: String)
    /// Connected to a different device than the saved computer.
    case unexpectedPeer(expected: String, received: String)
    case rejected(String)
    case pairingDeclined
    case pairingTimedOut

    public var errorDescription: String? {
        switch self {
        case let .unsupportedVersion(v): "The remote computer uses an incompatible protocol version (\(v))."
        case .unexpectedMessage: "Unexpected message during handshake."
        case .invalidSignature: "The remote computer failed to prove its identity."
        case .invalidKey: "The remote computer sent an invalid key."
        case let .peerKeyChanged(_, expected, received):
            "Security warning: this computer's identity changed (expected \(expected), got \(received)). Connection refused."
        case .unexpectedPeer: "A different computer answered at this address."
        case let .rejected(reason): "Connection rejected: \(reason)"
        case .pairingDeclined: "Pairing was declined."
        case .pairingTimedOut: "Pairing approval timed out."
        }
    }
}

/// Shown to the user on both sides during first-time pairing.
public struct PairingRequest: Sendable, Equatable {
    public let deviceID: String
    public let name: String
    public let fingerprint: String
    /// 6-digit short authentication string ("123 456"). Matches on both ends iff no MITM.
    public let code: String
}

public protocol PairingApprover: Sendable {
    /// Asks the local user whether to trust the remote device. Return false to deny.
    func approve(_ request: PairingRequest) async -> Bool
}

/// Approves nothing. Safe default for non-interactive agents.
public struct DenyAllApprover: PairingApprover {
    public init() {}
    public func approve(_: PairingRequest) async -> Bool { false }
}

/// TEST/DEVELOPMENT ONLY: approves every pairing request. Never use in production builds.
public struct AutoApprover: PairingApprover {
    public init() {}
    public func approve(_: PairingRequest) async -> Bool { true }
}

// MARK: - Wire messages

struct ClientHello: WireCodable, Equatable {
    var version: UInt16
    var capabilities: Capabilities
    var deviceID: String
    var name: String
    var identityKey: Data // Ed25519, 32 bytes
    var ephemeralKey: Data // X25519, 32 bytes
    var random: Data // 32 bytes

    func encode(to w: inout BinaryWriter) {
        w.write(version); capabilities.encode(to: &w); w.write(deviceID); w.write(name)
        w.writeFixed(identityKey); w.writeFixed(ephemeralKey); w.writeFixed(random)
    }

    init(version: UInt16, capabilities: Capabilities, deviceID: String, name: String, identityKey: Data, ephemeralKey: Data, random: Data) {
        self.version = version
        self.capabilities = capabilities
        self.deviceID = deviceID
        self.name = name
        self.identityKey = identityKey
        self.ephemeralKey = ephemeralKey
        self.random = random
    }

    init(from r: inout BinaryReader) throws {
        version = try r.readUInt16()
        capabilities = try Capabilities(from: &r)
        deviceID = try r.readString()
        name = try r.readString()
        identityKey = try r.readFixed(32)
        ephemeralKey = try r.readFixed(32)
        random = try r.readFixed(32)
    }
}

struct ServerHello: WireCodable, Equatable {
    var version: UInt16
    var capabilities: Capabilities
    var deviceID: String
    var name: String
    var identityKey: Data
    var ephemeralKey: Data
    var random: Data
    var signature: Data // 64 bytes; excluded from the transcript

    func encodeUnsigned(to w: inout BinaryWriter) {
        w.write(version); capabilities.encode(to: &w); w.write(deviceID); w.write(name)
        w.writeFixed(identityKey); w.writeFixed(ephemeralKey); w.writeFixed(random)
    }

    var unsignedBytes: Data {
        var w = BinaryWriter()
        encodeUnsigned(to: &w)
        return w.data
    }

    func encode(to w: inout BinaryWriter) {
        encodeUnsigned(to: &w)
        w.writeFixed(signature)
    }

    init(version: UInt16, capabilities: Capabilities, deviceID: String, name: String, identityKey: Data, ephemeralKey: Data, random: Data, signature: Data) {
        self.version = version
        self.capabilities = capabilities
        self.deviceID = deviceID
        self.name = name
        self.identityKey = identityKey
        self.ephemeralKey = ephemeralKey
        self.random = random
        self.signature = signature
    }

    init(from r: inout BinaryReader) throws {
        version = try r.readUInt16()
        capabilities = try Capabilities(from: &r)
        deviceID = try r.readString()
        name = try r.readString()
        identityKey = try r.readFixed(32)
        ephemeralKey = try r.readFixed(32)
        random = try r.readFixed(32)
        signature = try r.readFixed(64)
    }
}

struct ClientAuth: WireCodable, Equatable {
    var signature: Data
    func encode(to w: inout BinaryWriter) { w.writeFixed(signature) }
    init(signature: Data) { self.signature = signature }
    init(from r: inout BinaryReader) throws { signature = try r.readFixed(64) }
}

enum HandshakeWire {
    static func frame(_ type: MessageType, _ body: some WireCodable) -> Data {
        var w = BinaryWriter()
        w.write(type.rawValue)
        body.encode(to: &w)
        return w.data
    }

    static func expect<T: WireCodable>(_ type: MessageType, _: T.Type, from data: Data) throws -> T {
        var r = BinaryReader(data)
        guard try r.readUInt8() == type.rawValue else { throw HandshakeError.unexpectedMessage }
        return try T(from: &r)
    }
}

// MARK: - Key schedule

struct KeySchedule {
    let transcript: Data
    let clientToServer: SymmetricKey
    let serverToClient: SymmetricKey
    let sas: String

    /// transcript = SHA-256(label ‖ len(CH) ‖ CH ‖ len(SH*) ‖ SH*), where SH* is ServerHello without its signature.
    static func transcript(clientHello: Data, serverHelloUnsigned: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: ProtocolConstants.handshakeLabel)
        for part in [clientHello, serverHelloUnsigned] {
            var len = UInt32(part.count).littleEndian
            hasher.update(data: Data(bytes: &len, count: 4))
            hasher.update(data: part)
        }
        return Data(hasher.finalize())
    }

    init(shared: SharedSecret, transcript: Data) {
        self.transcript = transcript
        clientToServer = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("c2s".utf8), outputByteCount: 32)
        serverToClient = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("s2c".utf8), outputByteCount: 32)
        let sasKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("sas".utf8), outputByteCount: 4)
        let number = sasKey.withUnsafeBytes { raw in
            raw.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        } % 1_000_000
        let digits = String(format: "%06u", number)
        sas = "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    static func signedPayload(role: String, transcript: Data) -> Data {
        Data(role.utf8) + transcript
    }
}

private func randomBytes(_ count: Int) -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
    if status != errSecSuccess {
        // Fall back to CryptoKit's CSPRNG-backed key generation.
        return SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }
    return data
}

// MARK: - Client

/// Client side of the authenticated key exchange (see docs/PROTOCOL.md §3).
public struct ClientHandshake: Sendable {
    public let identity: DeviceIdentity
    /// Pinned agent identities.
    public let trustStore: any TrustStore
    public let capabilities: Capabilities

    public init(identity: DeviceIdentity, trustStore: any TrustStore, capabilities: Capabilities) {
        self.identity = identity
        self.trustStore = trustStore
        self.capabilities = capabilities
    }

    /// - Parameters:
    ///   - expectedDeviceID: if set (saved computer), the agent must present this device ID.
    ///   - confirmPairing: asks the local user to compare the code with the one on the agent.
    ///     Called only when the agent is not yet pinned.
    ///   - awaitingRemoteApproval: notified while the agent's user is being asked to approve.
    public func perform(
        over transport: any FrameTransport,
        expectedDeviceID: String? = nil,
        confirmPairing: @escaping @Sendable (PairingRequest) async -> Bool,
        awaitingRemoteApproval: @escaping @Sendable (PairingRequest) -> Void = { _ in },
        approvalTimeout: TimeInterval = 180
    ) async throws -> SecureConnection {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let hello = ClientHello(
            version: ProtocolConstants.version,
            capabilities: capabilities,
            deviceID: identity.deviceID,
            name: identity.name,
            identityKey: identity.publicKey,
            ephemeralKey: ephemeral.publicKey.rawRepresentation,
            random: randomBytes(32)
        )
        let helloBytes = hello.encoded()
        try await transport.send(HandshakeWire.frame(.clientHello, hello))

        let serverData = try await withTimeout(seconds: 10) { try await transport.receive() }
        let server = try HandshakeWire.expect(.serverHello, ServerHello.self, from: serverData)
        guard server.version == ProtocolConstants.version else { throw HandshakeError.unsupportedVersion(server.version) }

        guard let serverIdentity = try? Curve25519.Signing.PublicKey(rawRepresentation: server.identityKey),
              let serverEphemeral = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: server.ephemeralKey)
        else { throw HandshakeError.invalidKey }

        let transcript = KeySchedule.transcript(clientHello: helloBytes, serverHelloUnsigned: server.unsignedBytes)
        guard serverIdentity.isValidSignature(server.signature, for: KeySchedule.signedPayload(role: "server", transcript: transcript)) else {
            throw HandshakeError.invalidSignature
        }

        if let expectedDeviceID, expectedDeviceID != server.deviceID {
            throw HandshakeError.unexpectedPeer(expected: expectedDeviceID, received: server.deviceID)
        }
        let pinned = trustStore.peer(deviceID: server.deviceID)
        if let pinned, pinned.publicKey != server.identityKey {
            throw HandshakeError.peerKeyChanged(
                deviceID: server.deviceID,
                expected: pinned.fingerprint,
                received: Fingerprint.format(publicKey: server.identityKey)
            )
        }

        let signature = try identity.signingKey.signature(for: KeySchedule.signedPayload(role: "client", transcript: transcript))
        try await transport.send(HandshakeWire.frame(.clientAuth, ClientAuth(signature: signature)))

        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: serverEphemeral)
        let keys = KeySchedule(shared: shared, transcript: transcript)
        let peer = PeerInfo(deviceID: server.deviceID, name: server.name, publicKey: server.identityKey, capabilities: server.capabilities)
        let connection = SecureConnection(
            transport: transport,
            channel: SecureChannel(sendKey: keys.clientToServer, receiveKey: keys.serverToClient),
            peer: peer,
            sas: keys.sas
        )
        let request = PairingRequest(deviceID: peer.deviceID, name: peer.name, fingerprint: peer.fingerprint, code: keys.sas)

        var locallyConfirmed = pinned != nil
        var status = try await receiveAuthStatus(connection, timeout: 15)
        if status == .pairingPending {
            awaitingRemoteApproval(request)
            if !locallyConfirmed {
                guard await confirmPairing(request) else {
                    connection.send(.disconnect(reason: .userInitiated, message: "Pairing declined"), completion: nil)
                    connection.close()
                    throw HandshakeError.pairingDeclined
                }
                locallyConfirmed = true
            }
            do {
                status = try await receiveAuthStatus(connection, timeout: approvalTimeout)
            } catch is TimeoutError {
                connection.close()
                throw HandshakeError.pairingTimedOut
            }
        }

        switch status {
        case .accepted:
            if !locallyConfirmed {
                // The agent already trusts us but we have no pin (e.g. reinstalled client).
                guard await confirmPairing(request) else {
                    connection.send(.disconnect(reason: .userInitiated, message: "Pairing declined"), completion: nil)
                    connection.close()
                    throw HandshakeError.pairingDeclined
                }
            }
            if pinned == nil {
                trustStore.trust(TrustedPeer(deviceID: peer.deviceID, name: peer.name, publicKey: peer.publicKey, lastSeen: Date()))
            } else {
                trustStore.touch(deviceID: peer.deviceID)
            }
            return connection
        case let .rejected(reason):
            connection.close()
            throw HandshakeError.rejected(reason)
        case .pairingPending:
            connection.close()
            throw HandshakeError.unexpectedMessage
        }
    }

    private func receiveAuthStatus(_ connection: SecureConnection, timeout: TimeInterval) async throws -> AuthStatus {
        let message = try await withTimeout(seconds: timeout) { try await connection.receive() }
        switch message {
        case let .authResult(status): return status
        case let .disconnect(_, reason): throw HandshakeError.rejected(reason)
        default: throw HandshakeError.unexpectedMessage
        }
    }
}

// MARK: - Server

/// Agent side of the authenticated key exchange.
public struct ServerHandshake: Sendable {
    public let identity: DeviceIdentity
    /// Trusted client identities.
    public let trustStore: any TrustStore
    public let capabilities: Capabilities
    public let approver: any PairingApprover

    public init(identity: DeviceIdentity, trustStore: any TrustStore, capabilities: Capabilities, approver: any PairingApprover) {
        self.identity = identity
        self.trustStore = trustStore
        self.capabilities = capabilities
        self.approver = approver
    }

    public func perform(over transport: any FrameTransport, approvalTimeout: TimeInterval = 180) async throws -> SecureConnection {
        let log = Log("handshake")
        let helloData = try await withTimeout(seconds: 10) { try await transport.receive() }
        let hello = try HandshakeWire.expect(.clientHello, ClientHello.self, from: helloData)
        guard hello.version == ProtocolConstants.version else { throw HandshakeError.unsupportedVersion(hello.version) }
        guard let clientIdentity = try? Curve25519.Signing.PublicKey(rawRepresentation: hello.identityKey),
              let clientEphemeral = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.ephemeralKey)
        else { throw HandshakeError.invalidKey }

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        var server = ServerHello(
            version: ProtocolConstants.version,
            capabilities: capabilities,
            deviceID: identity.deviceID,
            name: identity.name,
            identityKey: identity.publicKey,
            ephemeralKey: ephemeral.publicKey.rawRepresentation,
            random: randomBytes(32),
            signature: Data()
        )
        // Re-encode the hello exactly as received for the transcript (strip the type byte).
        let transcript = KeySchedule.transcript(clientHello: helloData.dropFirst(), serverHelloUnsigned: server.unsignedBytes)
        server.signature = try identity.signingKey.signature(for: KeySchedule.signedPayload(role: "server", transcript: transcript))
        try await transport.send(HandshakeWire.frame(.serverHello, server))

        let authData = try await withTimeout(seconds: 10) { try await transport.receive() }
        let auth = try HandshakeWire.expect(.clientAuth, ClientAuth.self, from: authData)
        guard clientIdentity.isValidSignature(auth.signature, for: KeySchedule.signedPayload(role: "client", transcript: transcript)) else {
            throw HandshakeError.invalidSignature
        }

        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: clientEphemeral)
        let keys = KeySchedule(shared: shared, transcript: transcript)
        let peer = PeerInfo(deviceID: hello.deviceID, name: hello.name, publicKey: hello.identityKey, capabilities: hello.capabilities)
        let connection = SecureConnection(
            transport: transport,
            channel: SecureChannel(sendKey: keys.serverToClient, receiveKey: keys.clientToServer),
            peer: peer,
            sas: keys.sas
        )

        if let known = trustStore.peer(deviceID: hello.deviceID) {
            guard known.publicKey == hello.identityKey else {
                log.warning("Rejected \(hello.name): identity key changed for device \(hello.deviceID)")
                try? await connection.send(.authResult(.rejected(reason: "Device identity changed. Remove and re-pair this device.")))
                connection.close()
                throw HandshakeError.peerKeyChanged(deviceID: hello.deviceID, expected: known.fingerprint, received: peer.fingerprint)
            }
            trustStore.touch(deviceID: hello.deviceID)
            try await connection.send(.authResult(.accepted))
            log.info("Authenticated trusted device \(hello.name) [\(peer.fingerprint)]")
            return connection
        }

        // Unknown device: ask the local user, showing the same code the client displays.
        try await connection.send(.authResult(.pairingPending))
        let request = PairingRequest(deviceID: hello.deviceID, name: hello.name, fingerprint: peer.fingerprint, code: keys.sas)
        log.info("Pairing requested by \(hello.name) [\(peer.fingerprint)]")
        let approved: Bool
        do {
            approved = try await withTimeout(seconds: approvalTimeout) { [approver] in await approver.approve(request) }
        } catch {
            try? await connection.send(.authResult(.rejected(reason: "Approval timed out")))
            connection.close()
            throw HandshakeError.pairingTimedOut
        }
        guard approved else {
            try? await connection.send(.authResult(.rejected(reason: "The remote user declined the request.")))
            connection.close()
            throw HandshakeError.pairingDeclined
        }
        trustStore.trust(TrustedPeer(deviceID: hello.deviceID, name: hello.name, publicKey: hello.identityKey, lastSeen: Date()))
        try await connection.send(.authResult(.accepted))
        return connection
    }
}
