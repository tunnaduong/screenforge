@testable import RDConnection
import XCTest

final class ConnectionURLTests: XCTestCase {
    func testFullVNCURL() throws {
        let url = try ConnectionURL.parse("vnc://tunna@100.64.10.20:5901?quality=high")
        XCTAssertEqual(url.kind, .vnc)
        XCTAssertEqual(url.host, "100.64.10.20")
        XCTAssertEqual(url.port, 5901)
        XCTAssertEqual(url.username, "tunna")
        XCTAssertEqual(url.queryItems["quality"], "high")
        XCTAssertNil(url.transientPassword)
    }

    func testDefaultPorts() throws {
        XCTAssertEqual(try ConnectionURL.parse("vnc://100.64.10.20").port, 5900)
        XCTAssertEqual(try ConnectionURL.parse("rdp://100.64.10.20").port, 3389)
        XCTAssertEqual(try ConnectionURL.parse("ssh://100.64.10.20").port, 22)
    }

    func testBareHostDefaultsToVNC() throws {
        let url = try ConnectionURL.parse("  192.168.1.10  ")
        XCTAssertEqual(url.kind, .vnc)
        XCTAssertEqual(url.host, "192.168.1.10")
        XCTAssertEqual(url.port, 5900)
        XCTAssertEqual(try ConnectionURL.parse("mac.local:5902").port, 5902)
    }

    func testSchemeIsCaseInsensitive() throws {
        XCTAssertEqual(try ConnectionURL.parse("VNC://Host").kind, .vnc)
    }

    func testIPv6() throws {
        let bracketed = try ConnectionURL.parse("vnc://[fd7a:115c:a1e0::1]:5900")
        XCTAssertEqual(bracketed.host, "fd7a:115c:a1e0::1")
        XCTAssertTrue(bracketed.isTailscaleAddress)
        let bare = try ConnectionURL.parse("fe80::1")
        XCTAssertEqual(bare.host, "fe80::1")
        XCTAssertEqual(bare.absoluteString, "vnc://[fe80::1]")
    }

    func testPasswordIsTransientAndNeverSerialized() throws {
        let url = try ConnectionURL.parse("vnc://alice:s3cret@host")
        XCTAssertEqual(url.transientPassword, "s3cret")
        XCTAssertFalse(url.absoluteString.contains("s3cret"))
        let json = String(decoding: try JSONEncoder().encode(url), as: UTF8.self)
        XCTAssertFalse(json.contains("s3cret"))
        let decoded = try JSONDecoder().decode(ConnectionURL.self, from: Data(json.utf8))
        XCTAssertNil(decoded.transientPassword)
        XCTAssertEqual(decoded, url)
    }

    func testPercentEncodedUsername() throws {
        XCTAssertEqual(try ConnectionURL.parse("vnc://john%20doe@host").username, "john doe")
    }

    func testErrors() {
        XCTAssertThrowsError(try ConnectionURL.parse("")) { XCTAssertEqual($0 as? ConnectionURLError, .empty) }
        XCTAssertThrowsError(try ConnectionURL.parse("http://host")) { XCTAssertEqual($0 as? ConnectionURLError, .unsupportedScheme("http")) }
        XCTAssertThrowsError(try ConnectionURL.parse("vnc://")) { XCTAssertEqual($0 as? ConnectionURLError, .missingHost) }
        XCTAssertThrowsError(try ConnectionURL.parse("vnc://host:99999"))
        XCTAssertThrowsError(try ConnectionURL.parse("vnc://host:abc"))
        XCTAssertThrowsError(try ConnectionURL.parse("vnc://ho st"))
    }

    func testAbsoluteStringOmitsDefaultPort() throws {
        XCTAssertEqual(try ConnectionURL.parse("vnc://host:5900").absoluteString, "vnc://host")
        XCTAssertEqual(try ConnectionURL.parse("vnc://bob@host:5901").absoluteString, "vnc://bob@host:5901")
    }

    func testTailscaleDetection() throws {
        XCTAssertTrue(try ConnectionURL.parse("100.64.0.1").isTailscaleAddress)
        XCTAssertTrue(try ConnectionURL.parse("100.127.255.254").isTailscaleAddress)
        XCTAssertFalse(try ConnectionURL.parse("100.128.0.1").isTailscaleAddress)
        XCTAssertFalse(try ConnectionURL.parse("192.168.1.2").isTailscaleAddress)
        XCTAssertTrue(try ConnectionURL.parse("macbook.tail1234.ts.net").isTailscaleAddress)
    }

    func testSummary() throws {
        XCTAssertEqual(try ConnectionURL.parse("vnc://100.64.1.2").summary, "VNC • 100.64.1.2")
        XCTAssertEqual(try ConnectionURL.parse("vnc://100.64.1.2:5901").summary, "VNC • 100.64.1.2:5901")
    }
}

final class CredentialStoreTests: XCTestCase {
    func testMemoryStoreRoundTrip() throws {
        let store = MemoryCredentialStore()
        let ref = CredentialReference()
        XCTAssertNil(try store.password(for: ref))
        try store.setPassword("pw", for: ref, label: "Test")
        XCTAssertEqual(try store.password(for: ref), "pw")
        try store.deletePassword(for: ref)
        XCTAssertNil(try store.password(for: ref))
    }
}

final class ByteStreamTests: XCTestCase {
    func testMemoryStreamReadsAcrossChunks() async throws {
        let (a, b) = MemoryByteStream.pair()
        a.write([0x12])
        a.write([0x34, 0x00, 0x00])
        a.write([0x01, 0x02, 0xFF])
        let v16 = try await b.readUInt16()
        XCTAssertEqual(v16, 0x1234)
        let v32 = try await b.readUInt32()
        XCTAssertEqual(v32, 0x0000_0102)
        let rest = try await b.readBytes(1)
        XCTAssertEqual(rest, [0xFF])
        a.close()
        do {
            _ = try await b.readUInt8()
            XCTFail("expected closed")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .closed)
        }
    }
}
