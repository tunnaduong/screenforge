import CryptoKit
import Foundation
import RDCore

/// A device's long-term identity: a stable ID plus an Ed25519 signing key pair.
public struct DeviceIdentity: Sendable {
    public let deviceID: String
    public var name: String
    public let signingKey: Curve25519.Signing.PrivateKey

    public init(deviceID: String = UUID().uuidString, name: String, signingKey: Curve25519.Signing.PrivateKey = .init()) {
        self.deviceID = deviceID
        self.name = name
        self.signingKey = signingKey
    }

    public var publicKey: Data { signingKey.publicKey.rawRepresentation }
    public var fingerprint: String { Fingerprint.format(publicKey: publicKey) }
}

public enum Fingerprint {
    /// Human-comparable fingerprint: first 16 bytes of SHA-256(publicKey), hex, grouped by 4.
    public static func format(publicKey: Data) -> String {
        let digest = Data(SHA256.hash(data: publicKey)).prefix(16).hexString.uppercased()
        return stride(from: 0, to: digest.count, by: 4).map { i -> String in
            let start = digest.index(digest.startIndex, offsetBy: i)
            let end = digest.index(start, offsetBy: 4)
            return String(digest[start..<end])
        }.joined(separator: " ")
    }
}

public extension DeviceIdentity {
    /// Default human-readable device name.
    static var defaultDeviceName: String {
        #if os(macOS)
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }
}
