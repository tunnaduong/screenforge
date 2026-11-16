import CryptoKit
import Foundation
import RDCore
import RDProtocol
import RDTransport

public enum SecureChannelError: Error, LocalizedError, Equatable {
    case authenticationFailed
    case nonceExhausted
    case malformed

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed: "Message authentication failed (tampered or out-of-order data)."
        case .nonceExhausted: "Session key exhausted; reconnect required."
        case .malformed: "Malformed encrypted message."
        }
    }
}

/// ChaCha20-Poly1305 AEAD with per-direction keys and implicit 64-bit counter nonces.
///
/// Nonce = 4 zero bytes ‖ big-endian counter. Each direction has its own key, so nonces never
/// repeat under the same key. The receiver enforces strict ordering: any replayed, dropped or
/// reordered record fails authentication and tears down the session.
final class SecureChannel: @unchecked Sendable {
    static let tagSize = 16

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { raw in
            for i in 0..<8 { bytes[4 + i] = raw[i] }
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    /// Caller must serialize calls to `seal` with the transport enqueue (see `SecureConnection`).
    func seal(_ plaintext: Data) throws -> Data {
        guard sendCounter < UInt64.max else { throw SecureChannelError.nonceExhausted }
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: try Self.nonce(sendCounter))
        sendCounter += 1
        var out = Data(capacity: box.ciphertext.count + Self.tagSize)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    /// Single-consumer: called only from the receive loop.
    func open(_ record: Data) throws -> Data {
        guard record.count >= Self.tagSize else { throw SecureChannelError.malformed }
        guard receiveCounter < UInt64.max else { throw SecureChannelError.nonceExhausted }
        let split = record.endIndex - Self.tagSize
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: try Self.nonce(receiveCounter),
                ciphertext: record[record.startIndex..<split],
                tag: record[split...]
            )
            let plaintext = try ChaChaPoly.open(box, using: receiveKey)
            receiveCounter += 1
            return plaintext
        } catch {
            throw SecureChannelError.authenticationFailed
        }
    }
}

/// Information about the authenticated remote peer.
public struct PeerInfo: Sendable, Equatable {
    public let deviceID: String
    public let name: String
    public let publicKey: Data
    public let capabilities: Capabilities

    public var fingerprint: String { Fingerprint.format(publicKey: publicKey) }
}

/// An authenticated, encrypted, ordered message connection.
public final class SecureConnection: @unchecked Sendable {
    public let peer: PeerInfo
    /// Short authentication string both sides can compare during pairing.
    public let sas: String
    public let transport: any FrameTransport

    private let channel: SecureChannel
    private let sendLock = NSLock()

    init(transport: any FrameTransport, channel: SecureChannel, peer: PeerInfo, sas: String) {
        self.transport = transport
        self.channel = channel
        self.peer = peer
        self.sas = sas
    }

    /// Encrypts and enqueues a message. Safe to call from any thread; wire order matches call order.
    public func send(_ message: SessionMessage, completion: (@Sendable ((any Error)?) -> Void)? = nil) {
        let plaintext = message.encode()
        sendLock.lock()
        defer { sendLock.unlock() }
        do {
            let sealed = try channel.seal(plaintext)
            transport.enqueue(sealed, completion: completion)
        } catch {
            completion?(error)
        }
    }

    public func send(_ message: SessionMessage) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            send(message) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    /// Receives and decrypts the next message. Single-consumer.
    public func receive() async throws -> SessionMessage {
        let record = try await transport.receive()
        let plaintext = try channel.open(record)
        return try SessionMessage.decode(plaintext)
    }

    public func close() {
        transport.close()
    }
}
