import CommonCrypto
import CryptoKit
import RDConnection
@testable import RDVNC
import XCTest

final class BigUIntTests: XCTestCase {
    static let modp1024 = hex("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF")

    static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var chars = Array(s)
        if chars.count % 2 == 1 { chars.insert("0", at: 0) }
        for i in stride(from: 0, to: chars.count, by: 2) {
            out.append(UInt8(String(chars[i...i + 1]), radix: 16) ?? 0)
        }
        return out
    }

    func testByteRoundTrip() {
        let bytes: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05]
        XCTAssertEqual(BigUInt(bytes: bytes).bytes(length: 5), bytes)
        XCTAssertEqual(BigUInt(bytes: bytes).bytes(length: 7), [0, 0] + bytes)
        XCTAssertEqual(BigUInt(bytes: [0, 0, 7]).bitWidth, 3)
    }

    func testSmallModPowMatchesNaive() {
        var rng = SystemRandomNumberGenerator()
        func naive(_ b: UInt64, _ e: UInt64, _ m: UInt64) -> UInt64 {
            var result: UInt64 = 1, base = b % m, exp = e
            while exp > 0 {
                if exp & 1 == 1 { result = result * base % m }
                base = base * base % m
                exp >>= 1
            }
            return result
        }
        for _ in 0..<200 {
            let m = UInt64.random(in: 3...(1 << 31), using: &rng) | 1
            let b = UInt64.random(in: 0..<m, using: &rng)
            let e = UInt64.random(in: 0...UInt64(UInt32.max), using: &rng)
            XCTAssertEqual(BigUInt(b).power(BigUInt(e), modulus: BigUInt(m)), BigUInt(naive(b, e, m)), "b=\(b) e=\(e) m=\(m)")
        }
    }

    func testMultiLimbReferenceVectors() {
        // Values computed independently with Python's pow().
        let m = BigUInt(bytes: Self.hex("7fffffffffffffffffffffffffffffff"))
        let r = BigUInt(bytes: Self.hex("1234567890abcdef1234")).power(BigUInt(65537), modulus: m)
        XCTAssertEqual(r, BigUInt(bytes: Self.hex("7df62dbd79144c2169f949a9938dfbbc")))

        let p = BigUInt(bytes: Self.modp1024)
        let big = BigUInt(2).power(BigUInt(bytes: Self.hex("deadbeefcafebabe1234567890")), modulus: p)
        XCTAssertEqual(big?.bytes(length: 128).prefix(19), ArraySlice(Self.hex("8a5d53ee22d8fe7389f812e49aef0b8763e05a")))
    }

    func testDiffieHellmanAgreement() {
        let p = BigUInt(bytes: Self.modp1024)
        let g = BigUInt(2)
        let a = BigUInt(bytes: VNCAuthenticator.secureRandomBytes(128))
        let b = BigUInt(bytes: VNCAuthenticator.secureRandomBytes(128))
        let ga = g.power(a, modulus: p), gb = g.power(b, modulus: p)
        XCTAssertNotNil(ga)
        XCTAssertEqual(gb.flatMap { $0.power(a, modulus: p) }, ga.flatMap { $0.power(b, modulus: p) })
    }

    func testRejectsEvenModulus() {
        XCTAssertNil(BigUInt(3).power(BigUInt(2), modulus: BigUInt(10)))
    }
}

final class VNCAuthTests: XCTestCase {
    func testVNCAuthenticationVector() throws {
        // Reference computed with `openssl enc -des-ecb` using the bit-reversed key.
        let challenge = BigUIntTests.hex("00112233445566778899aabbccddeeff")
        let response = try VNCAuthenticator.vncResponse(challenge: challenge, password: "password")
        XCTAssertEqual(response, BigUIntTests.hex("b7b9c87777661a7a2299733209bfdfce"))
    }

    func testPasswordTruncatedToEightCharacters() throws {
        let c = [UInt8](repeating: 7, count: 16)
        XCTAssertEqual(try VNCAuthenticator.vncResponse(challenge: c, password: "password-and-more"),
                       try VNCAuthenticator.vncResponse(challenge: c, password: "password"))
    }

    func testReverseBits() {
        XCTAssertEqual(VNCAuthenticator.reverseBits(0b0000_0001), 0b1000_0000)
        XCTAssertEqual(VNCAuthenticator.reverseBits(0x70), 0x0E) // 'p'
    }

    /// Plays the server side of Apple Remote Desktop auth and checks the credentials decrypt correctly.
    func testARDResponseDecryptsOnServerSide() throws {
        let prime = BigUIntTests.modp1024
        let p = BigUInt(bytes: prime)
        let serverPrivate = BigUInt(bytes: VNCAuthenticator.secureRandomBytes(128))
        let serverPublic = try XCTUnwrap(BigUInt(2).power(serverPrivate, modulus: p))

        let response = try VNCAuthenticator.ardResponse(
            parameters: .init(generator: [0, 2], prime: prime, serverPublicKey: serverPublic.bytes(length: 128)),
            username: "alice",
            password: "correct horse"
        )
        XCTAssertEqual(response.count, 128 + 128)
        let ciphertext = Array(response[0..<128])
        let clientPublic = BigUInt(bytes: Array(response[128...]))
        let secret = try XCTUnwrap(clientPublic.power(serverPrivate, modulus: p))
        let key = Array(Insecure.MD5.hash(data: secret.bytes(length: 128)))

        var plain = [UInt8](repeating: 0, count: 144)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, ciphertext, ciphertext.count, &plain, plain.count, &moved)
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        XCTAssertEqual(Array(plain[0..<5]), Array("alice".utf8))
        XCTAssertEqual(plain[5], 0)
        XCTAssertEqual(Array(plain[64..<77]), Array("correct horse".utf8))
        XCTAssertEqual(plain[77], 0)
    }

    func testVersionNegotiation() throws {
        XCTAssertEqual(try VNCHandshake.negotiate(serverVersion: "RFB 003.008\n"), .v3_8)
        XCTAssertEqual(try VNCHandshake.negotiate(serverVersion: "RFB 003.889\n"), .v3_8) // Apple
        XCTAssertEqual(try VNCHandshake.negotiate(serverVersion: "RFB 003.007\n"), .v3_7)
        XCTAssertEqual(try VNCHandshake.negotiate(serverVersion: "RFB 003.003\n"), .v3_3)
        XCTAssertEqual(try VNCHandshake.negotiate(serverVersion: "RFB 004.001\n"), .v3_8)
        XCTAssertThrowsError(try VNCHandshake.negotiate(serverVersion: "SSH-2.0-Open"))
        XCTAssertThrowsError(try VNCHandshake.negotiate(serverVersion: "RFB 002.000\n"))
    }

    func testSecuritySelection() throws {
        let none = ConnectionCredentials()
        let pw = ConnectionCredentials(password: "x")
        let full = ConnectionCredentials(username: "u", password: "x")
        XCTAssertEqual(try VNCHandshake.chooseSecurity(offered: [2, 1], credentials: none), .none)
        XCTAssertEqual(try VNCHandshake.chooseSecurity(offered: [30, 2], credentials: full), .appleRemoteDesktop)
        XCTAssertEqual(try VNCHandshake.chooseSecurity(offered: [30, 2], credentials: pw), .vncAuthentication)
        XCTAssertThrowsError(try VNCHandshake.chooseSecurity(offered: [30, 33, 36, 35], credentials: pw)) {
            XCTAssertEqual($0 as? ConnectionError, .credentialsRequired(.usernameAndPassword))
        }
        XCTAssertThrowsError(try VNCHandshake.chooseSecurity(offered: [2], credentials: none)) {
            XCTAssertEqual($0 as? ConnectionError, .credentialsRequired(.password))
        }
        XCTAssertThrowsError(try VNCHandshake.chooseSecurity(offered: [19], credentials: full)) {
            guard case .unsupportedSecurity = $0 as? ConnectionError else { return XCTFail("\($0)") }
        }
    }
}
