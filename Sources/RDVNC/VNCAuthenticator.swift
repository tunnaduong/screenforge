import CommonCrypto
import CryptoKit
import Foundation
import RDConnection

/// RFB authentication schemes.
///
/// Note: none of these encrypt the *session*; ARD only protects the credentials. The UI warns
/// when the connection is not inside an encrypted tunnel such as Tailscale.
enum VNCAuthenticator {
    // MARK: VNC Authentication (type 2)

    /// DES-encrypts the 16-byte challenge with the password (max 8 chars) as key.
    /// RFB quirk: each key byte has its bits reversed.
    static func vncResponse(challenge: [UInt8], password: String) throws -> [UInt8] {
        guard challenge.count == 16 else { throw VNCError.malformed("challenge") }
        var key = [UInt8](repeating: 0, count: 8)
        for (i, byte) in password.utf8.prefix(8).enumerated() {
            key[i] = reverseBits(byte)
        }
        return try crypt(algorithm: CCAlgorithm(kCCAlgorithmDES), key: key, input: challenge)
    }

    static func reverseBits(_ b: UInt8) -> UInt8 {
        var v = b, r: UInt8 = 0
        for _ in 0..<8 {
            r = (r << 1) | (v & 1)
            v >>= 1
        }
        return r
    }

    // MARK: Apple Remote Desktop (type 30)

    struct ARDParameters {
        let generator: [UInt8]
        let prime: [UInt8]
        let serverPublicKey: [UInt8]
    }

    /// Builds the client response: AES-128-ECB(MD5(sharedSecret), username‖password) followed
    /// by the client's DH public key.
    static func ardResponse(
        parameters p: ARDParameters,
        username: String,
        password: String,
        randomBytes: (Int) -> [UInt8] = secureRandomBytes
    ) throws -> [UInt8] {
        let keyLength = p.prime.count
        guard keyLength > 0, keyLength <= 1024, p.serverPublicKey.count == keyLength else {
            throw VNCError.malformed("ARD key parameters")
        }
        let prime = BigUInt(bytes: p.prime)
        let generator = BigUInt(bytes: p.generator)
        let serverKey = BigUInt(bytes: p.serverPublicKey)
        let privateKey = BigUInt(bytes: randomBytes(keyLength))

        guard let publicKey = generator.power(privateKey, modulus: prime),
              let secret = serverKey.power(privateKey, modulus: prime)
        else { throw ConnectionError.unsupportedSecurity("The server sent invalid Diffie-Hellman parameters.") }

        let aesKey = Array(Insecure.MD5.hash(data: secret.bytes(length: keyLength)))

        // 64 bytes username + 64 bytes password, NUL-terminated, rest random (per Apple's scheme).
        var credentials = randomBytes(128)
        let user = Array(username.utf8.prefix(63))
        let pass = Array(password.utf8.prefix(63))
        credentials.replaceSubrange(0..<user.count, with: user)
        credentials[user.count] = 0
        credentials.replaceSubrange(64..<(64 + pass.count), with: pass)
        credentials[64 + pass.count] = 0

        let ciphertext = try crypt(algorithm: CCAlgorithm(kCCAlgorithmAES128), key: aesKey, input: credentials)
        return ciphertext + publicKey.bytes(length: keyLength)
    }

    // MARK: Helpers

    static func secureRandomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            // SecRandom effectively never fails; fall back to the system CSPRNG via SystemRandomNumberGenerator.
            var rng = SystemRandomNumberGenerator()
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
        }
        return bytes
    }

    /// ECB-mode block encryption without padding (input must be a multiple of the block size).
    static func crypt(algorithm: CCAlgorithm, key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + 16)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), algorithm, CCOptions(kCCOptionECBMode),
            key, key.count, nil,
            input, input.count,
            &output, output.count, &moved
        )
        guard status == kCCSuccess else { throw VNCError.malformed("cipher error \(status)") }
        return Array(output[0..<moved])
    }
}
