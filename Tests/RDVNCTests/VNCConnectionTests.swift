import RDConnection
import RDInput
@testable import RDVNC
import XCTest

/// End-to-end tests against an in-process RFB server.
final class VNCConnectionTests: XCTestCase {
    let width = 80
    let height = 48

    private func makePair(password: String? = nil, credentials: ConnectionCredentials = .init(), depth: Int = 1) -> (VNCConnection, FakeVNCServer, CapturingSink) {
        let (clientStream, serverStream) = MemoryByteStream.pair()
        let server = FakeVNCServer(stream: serverStream, width: width, height: height, password: password)
        let sink = CapturingSink()
        let url = ConnectionURL(kind: .vnc, host: "fake")
        var options = VNCOptions()
        options.pipelineDepth = depth
        let connection = VNCConnection(url: url, credentials: credentials, frameSink: sink, options: options) { _ in clientStream }
        return (connection, server, sink)
    }

    /// Connects and consumes the client's setup messages.
    private func connect(_ connection: VNCConnection, _ server: FakeVNCServer) async throws {
        async let serverSide: Void = server.handshake()
        try await connection.connect()
        try await serverSide
        guard case let .setPixelFormat(format) = try await server.readMessage() else { return XCTFail("expected SetPixelFormat") }
        XCTAssertEqual(format, VNCProtocol.PixelFormat.bgrx32.bytes)
        guard case let .setEncodings(encodings) = try await server.readMessage() else { return XCTFail("expected SetEncodings") }
        XCTAssertEqual(encodings.first, VNCProtocol.Encoding.tight.rawValue)
        XCTAssertTrue(encodings.contains(VNCProtocol.Encoding.desktopSize.rawValue))
        let request = try await server.readMessage()
        XCTAssertEqual(request, .updateRequest(incremental: false, x: 0, y: 0, w: width, h: height))
    }

    func testFullSessionAllEncodings() async throws {
        let (connection, server, sink) = makePair()
        try await connect(connection, server)
        XCTAssertEqual(connection.serverInfo?.name, "Fake Desktop")

        // 1. Raw full-screen update.
        server.sendUpdate([.init(x: 0, y: 0, w: width, h: height, encoding: 0, payload: FakeVNCServer.rawPixels(count: width * height, color: 0x112233))])
        let gotFirstFrame = await sink.waitForFrames(1)
        XCTAssertTrue(gotFirstFrame)
        XCTAssertEqual(sink.color(x: 0, y: 0), 0x112233)
        XCTAssertEqual(sink.color(x: width - 1, y: height - 1), 0x112233)
        let incremental = try await server.readMessage()
        XCTAssertEqual(incremental, .updateRequest(incremental: true, x: 0, y: 0, w: width, h: height))

        // 2. ZRLE: solid tile, then (same zlib stream) a packed-palette tile and a plain-RLE tile.
        let deflater = Deflater()
        let solid: [UInt8] = [1] + FakeVNCServer.cpixel(0x665544)
        // 2-colour palette, 1 bit per pixel; 4×2 tile: rows 1010 / 0101 (MSB first, row-padded).
        var palette: [UInt8] = [2]
        palette += FakeVNCServer.cpixel(0x0000FF)
        palette += FakeVNCServer.cpixel(0x00FF00)
        palette += [0b1010_0000, 0b0101_0000]
        // Plain RLE: 3 red then 5 blue across a 4×2 tile.
        var rle: [UInt8] = [128]
        rle += FakeVNCServer.cpixel(0xFF0000)
        rle += [2]
        rle += FakeVNCServer.cpixel(0x0000FF)
        rle += [4]
        server.sendUpdate([
            .init(x: 0, y: 0, w: 16, h: 16, encoding: 16, payload: deflater.zrlePayload(solid)),
            .init(x: 20, y: 0, w: 4, h: 2, encoding: 16, payload: deflater.zrlePayload(palette)),
            .init(x: 30, y: 0, w: 4, h: 2, encoding: 16, payload: deflater.zrlePayload(rle)),
        ])
        let gotSecondFrame = await sink.waitForFrames(2)
        XCTAssertTrue(gotSecondFrame)
        XCTAssertEqual(sink.color(x: 15, y: 15), 0x665544)
        XCTAssertEqual(sink.color(x: 16, y: 16), 0x112233, "pixels outside the update are preserved")
        XCTAssertEqual(sink.color(x: 20, y: 0), 0x00FF00)
        XCTAssertEqual(sink.color(x: 21, y: 0), 0x0000FF)
        XCTAssertEqual(sink.color(x: 21, y: 1), 0x00FF00)
        XCTAssertEqual(sink.color(x: 32, y: 0), 0xFF0000)
        XCTAssertEqual(sink.color(x: 33, y: 0), 0x0000FF)
        XCTAssertEqual(sink.color(x: 33, y: 1), 0x0000FF)
        XCTAssertEqual(connection.stats.encoding, "ZRLE")
        _ = try await server.readMessage()

        // 3. Hextile: background + one coloured subrect, then CopyRect of that area.
        var hextile: [UInt8] = [2 | 8 | 16]
        hextile += FakeVNCServer.pixel(0xABCDEF)
        hextile += [1]
        hextile += FakeVNCServer.pixel(0x010203)
        hextile += [0x11, 0x11]
        var copy: [UInt8] = []
        copy.append(be16: 40); copy.append(be16: 16)
        server.sendUpdate([
            .init(x: 40, y: 16, w: 16, h: 16, encoding: 5, payload: hextile),
            .init(x: 60, y: 30, w: 16, h: 16, encoding: 1, payload: copy),
        ])
        let gotThirdFrame = await sink.waitForFrames(3)
        XCTAssertTrue(gotThirdFrame)
        XCTAssertEqual(sink.color(x: 40, y: 16), 0xABCDEF)
        XCTAssertEqual(sink.color(x: 41, y: 17), 0x010203) // subrect at (1,1) 2×2
        XCTAssertEqual(sink.color(x: 63, y: 33), 0xABCDEF)
        XCTAssertEqual(sink.color(x: 61, y: 31), 0x010203, "CopyRect copied the subrect too")
        _ = try await server.readMessage()

        // 4. Input reaches the server as RFB events.
        connection.sendInput(.pointerButton(.left, isDown: true, x: 0.5, y: 0.5))
        let pointer = try await server.readMessage()
        XCTAssertEqual(pointer, .pointer(mask: 1, x: 40, y: 24))
        connection.sendInput(.key(KeyInput(usage: 0x04, characters: "a", isDown: true, modifiers: [])))
        connection.sendInput(.key(KeyInput(usage: 0x04, characters: nil, isDown: false, modifiers: [])))
        let keyDown = try await server.readMessage()
        let keyUp = try await server.readMessage()
        XCTAssertEqual(keyDown, .key(down: true, keysym: 0x61))
        XCTAssertEqual(keyUp, .key(down: false, keysym: 0x61))

        // 5. Clipboard both ways (RFB cut text is Latin-1).
        connection.sendClipboard(ClipboardData(text: "héllo"))
        let cut = try await server.readMessage()
        XCTAssertEqual(cut, .cutText("héllo"))

        var events = connection.events.makeAsyncIterator()
        var collected: [RemoteConnectionEvent] = []
        server.sendCutText("from server")

        // 6. Server-side resize via DesktopSize pseudo-encoding.
        server.sendUpdate([.init(x: 0, y: 0, w: 120, h: 60, encoding: -223, payload: [])])

        while !collected.contains(.desktopResized(width: 120, height: 60)), let e = await events.next() { collected.append(e) }
        XCTAssertTrue(collected.contains(.desktopName("Fake Desktop")))
        XCTAssertTrue(collected.contains(.clipboard(ClipboardData(text: "from server"))))
        XCTAssertTrue(collected.contains(.desktopResized(width: 120, height: 60)))
        // Requests are pipelined (sent when an update header arrives), so a request for the old size
        // may precede the one for the new size.
        var afterResize = try await server.readMessage()
        while afterResize == .updateRequest(incremental: true, x: 0, y: 0, w: width, h: height) {
            afterResize = try await server.readMessage()
        }
        XCTAssertEqual(afterResize, .updateRequest(incremental: true, x: 0, y: 0, w: 120, h: 60))

        // 7. Server disconnect surfaces as a retryable error.
        server.stream.close()
        var ended: RemoteConnectionEvent?
        while let e = await events.next() { ended = e }
        XCTAssertEqual(ended, .disconnected(.closed))
    }

    func testContinuousUpdatesAndFence() async throws {
        let (connection, server, sink) = makePair()
        try await connect(connection, server)
        // Server announces Continuous Updates support.
        server.stream.write([150])
        let enable = try await server.readMessage()
        XCTAssertEqual(enable, .enableContinuous(true, w: width, h: height))

        // Fence request must be echoed with the request bit cleared.
        var fence: [UInt8] = [248, 0, 0, 0]
        fence.append(be32: 0x8000_0003)
        fence += [2, 0xAB, 0xCD]
        server.stream.write(fence)
        let reply = try await server.readMessage()
        XCTAssertEqual(reply, .fence(flags: 0x3, payload: [0xAB, 0xCD]))

        // Pushed updates are rendered without the client sending more requests.
        for color: UInt32 in [0x010101, 0x020202] {
            server.sendUpdate([.init(x: 0, y: 0, w: 1, h: 1, encoding: 0, payload: FakeVNCServer.rawPixels(count: 1, color: color))])
        }
        let gotFrames = await sink.waitForFrames(2)
        XCTAssertTrue(gotFrames)
        XCTAssertEqual(sink.color(x: 0, y: 0), 0x020202)
        connection.sendInput(.pointerMove(x: 0, y: 0))
        let next = try await server.readMessage()
        XCTAssertEqual(next, .pointer(mask: 0, x: 0, y: 0), "no update requests while continuous updates are on")
        connection.disconnect()
    }

    func testTightFillAndPalette() async throws {
        let (connection, server, sink) = makePair()
        try await connect(connection, server)
        // Fill: control 0x80, TPIXEL in R,G,B order.
        var palette: [UInt8] = [0x40, 0x01, 1] // basic, explicit filter=palette, 2 colours
        palette += [0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF] // red, blue
        palette += [0b1000_0000, 0b0100_0000] // 2×2 tile → 1 bpp rows (below 12 bytes: uncompressed)
        server.sendUpdate([
            .init(x: 0, y: 0, w: 8, h: 8, encoding: 7, payload: [0x80, 0x12, 0x34, 0x56]),
            .init(x: 10, y: 10, w: 2, h: 2, encoding: 7, payload: palette),
        ])
        let got = await sink.waitForFrames(1)
        XCTAssertTrue(got)
        XCTAssertEqual(sink.color(x: 3, y: 3), 0x123456)
        XCTAssertEqual(sink.color(x: 10, y: 10), 0x0000FF)
        XCTAssertEqual(sink.color(x: 11, y: 10), 0xFF0000)
        XCTAssertEqual(sink.color(x: 10, y: 11), 0xFF0000)
        XCTAssertEqual(sink.color(x: 11, y: 11), 0x0000FF)
        connection.disconnect()
    }

    func testPipelinedRequestsAreSentUpFront() async throws {
        let (connection, server, sink) = makePair(depth: 3)
        try await connect(connection, server)
        let second = try await server.readMessage()
        XCTAssertEqual(second, .updateRequest(incremental: true, x: 0, y: 0, w: width, h: height))
        let third = try await server.readMessage()
        XCTAssertEqual(third, .updateRequest(incremental: true, x: 0, y: 0, w: width, h: height))

        server.sendUpdate([.init(x: 0, y: 0, w: width, h: height, encoding: 0, payload: FakeVNCServer.rawPixels(count: width * height, color: 0x112233))])
        let got = await sink.waitForFrames(1)
        XCTAssertTrue(got)
        // Each update replaces the request it consumed, so three stay in flight.
        let refill = try await server.readMessage()
        XCTAssertEqual(refill, .updateRequest(incremental: true, x: 0, y: 0, w: width, h: height))
        connection.disconnect()
    }

    func testCursorShapeAndPosition() async throws {
        let (connection, server, _) = makePair()
        try await connect(connection, server)
        var events = connection.events.makeAsyncIterator()

        // 2×2 pointer, hotspot (1, 0): opaque blue at (0,0) and (1,1), transparent elsewhere.
        var payload: [UInt8] = []
        for _ in 0..<4 { payload += FakeVNCServer.pixel(0x0000FF) }
        payload += [0b1000_0000, 0b0100_0000]
        server.sendUpdate([
            .init(x: 1, y: 0, w: 2, h: 2, encoding: -239, payload: payload),
            .init(x: 5, y: 6, w: 0, h: 0, encoding: -232, payload: []),
        ])

        var sawShape = false
        var cursor: RemoteCursor?
        var position: (Int, Int)?
        while !sawShape || position == nil, let e = await events.next() {
            switch e {
            case let .cursorShape(c):
                sawShape = true
                cursor = c
            case let .cursorPosition(x, y):
                position = (x, y)
            default:
                break
            }
        }
        XCTAssertTrue(sawShape)
        XCTAssertEqual(position?.0, 5)
        XCTAssertEqual(position?.1, 6)
        let c = try XCTUnwrap(cursor)
        XCTAssertEqual(c.width, 2)
        XCTAssertEqual(c.hotspotX, 1)
        XCTAssertEqual(c.pixels[0], 0xFF)
        XCTAssertEqual(c.pixels[3], 0xFF, "opaque pixel")
        XCTAssertEqual(c.pixels[4], 0, "transparent pixel")
        XCTAssertEqual(c.pixels[7], 0, "transparent pixel")
        connection.disconnect()
    }

    func testVNCPasswordAuthentication() async throws {
        let (connection, server, _) = makePair(password: "secret", credentials: .init(password: "secret"))
        try await connect(connection, server)
        XCTAssertEqual(connection.serverInfo?.securityType, .vncAuthentication)
        connection.disconnect()
    }

    func testWrongPasswordReportsServerReason() async throws {
        let (connection, server, _) = makePair(password: "secret", credentials: .init(password: "nope"))
        async let serverSide: Void = server.handshake()
        do {
            try await connection.connect()
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .authenticationFailed("Wrong password"))
        }
        try? await serverSide
    }

    func testMissingPasswordAsksForCredentials() async throws {
        let (connection, server, _) = makePair(password: "secret")
        async let serverSide: Void = server.handshake()
        do {
            try await connection.connect()
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? ConnectionError, .credentialsRequired(.password))
        }
        server.stream.close()
        try? await serverSide
    }

    func testOutOfBoundsRectangleIsRejectedNotWritten() async throws {
        let (connection, server, _) = makePair()
        try await connect(connection, server)
        var events = connection.events.makeAsyncIterator()
        server.sendUpdate([.init(x: width - 2, y: 0, w: 16, h: 16, encoding: 0, payload: FakeVNCServer.rawPixels(count: 256, color: 0))])
        var last: RemoteConnectionEvent?
        while let e = await events.next() { last = e }
        guard case let .disconnected(error)? = last, case .protocolError? = error else {
            return XCTFail("expected protocol error, got \(String(describing: last))")
        }
    }

    func testUserDisconnectEndsCleanly() async throws {
        let (connection, server, _) = makePair()
        try await connect(connection, server)
        connection.disconnect()
        var last: RemoteConnectionEvent?
        for await e in connection.events { last = e }
        XCTAssertEqual(last, .disconnected(nil))
    }
}

final class VNCInputTests: XCTestCase {
    func testScrollProducesWheelClicks() {
        var state = VNCInputState()
        var msgs = state.messages(for: .scroll(dx: 0, dy: 2, isPrecise: false), width: 100, height: 100)
        XCTAssertEqual(msgs.count, 4) // two press/release pairs
        XCTAssertEqual(msgs[0][1], 1 << 3)
        XCTAssertEqual(msgs[1][1], 0)
        msgs = state.messages(for: .scroll(dx: 0, dy: -5, isPrecise: true), width: 100, height: 100)
        XCTAssertTrue(msgs.isEmpty, "sub-step trackpad deltas accumulate")
        msgs = state.messages(for: .scroll(dx: 0, dy: -8, isPrecise: true), width: 100, height: 100)
        XCTAssertEqual(msgs.count, 2)
        XCTAssertEqual(msgs[0][1], 1 << 4)
    }

    func testDragKeepsButtonMask() {
        var state = VNCInputState()
        _ = state.messages(for: .pointerButton(.right, isDown: true, x: 0, y: 0), width: 10, height: 10)
        let move = state.messages(for: .pointerMove(x: 1, y: 1), width: 10, height: 10)
        XCTAssertEqual(move, [VNCProtocol.pointerEvent(buttonMask: 4, x: 9, y: 9)])
    }

    func testKeyUpUsesKeysymFromKeyDown() {
        var state = VNCInputState()
        // Shift+2 produces "@" on US layouts; the key-up must release the same keysym.
        _ = state.messages(for: .key(KeyInput(usage: 0x1F, characters: "@", isDown: true, modifiers: .shift)), width: 1, height: 1)
        let up = state.messages(for: .key(KeyInput(usage: 0x1F, characters: "2", isDown: false, modifiers: [])), width: 1, height: 1)
        XCTAssertEqual(up, [VNCProtocol.keyEvent(keysym: 0x40, down: false)])
    }

    func testReleaseAll() {
        var state = VNCInputState()
        _ = state.messages(for: .key(KeyInput(usage: HIDUsage.leftCommand, characters: nil, isDown: true, modifiers: .command)), width: 1, height: 1)
        _ = state.messages(for: .pointerButton(.left, isDown: true, x: 0, y: 0), width: 1, height: 1)
        let out = state.messages(for: .releaseAll, width: 1, height: 1)
        XCTAssertEqual(out, [VNCProtocol.keyEvent(keysym: 0xFFEB, down: false), VNCProtocol.pointerEvent(buttonMask: 0, x: 0, y: 0)])
    }

    func testKeysyms() {
        func sym(_ usage: UInt16, _ chars: String? = nil, _ mods: ModifierFlags = []) -> UInt32? {
            VNCKeysym.keysym(for: KeyInput(usage: usage, characters: chars, isDown: true, modifiers: mods))
        }
        XCTAssertEqual(sym(0x28), 0xFF0D) // Return
        XCTAssertEqual(sym(0x3A), 0xFFBE) // F1
        XCTAssertEqual(sym(0x45), 0xFFC9) // F12
        XCTAssertEqual(sym(0x50), 0xFF51) // Left
        XCTAssertEqual(sym(0xE2), 0xFFE9) // Option → Alt_L
        XCTAssertEqual(sym(0x04, "é"), 0xE9) // Latin-1 direct
        XCTAssertEqual(sym(0x04, "€"), 0x0100_20AC) // Unicode keysym
        XCTAssertEqual(sym(0x04, nil, .shift), 0x41) // US fallback "A"
        XCTAssertEqual(sym(0x1E), 0x31) // "1"
        XCTAssertNil(sym(HIDUsage.function))
    }

    func testTextInput() {
        var state = VNCInputState()
        let out = state.messages(for: .text("a\n"), width: 1, height: 1)
        XCTAssertEqual(out, [
            VNCProtocol.keyEvent(keysym: 0x61, down: true), VNCProtocol.keyEvent(keysym: 0x61, down: false),
            VNCProtocol.keyEvent(keysym: 0xFF0D, down: true), VNCProtocol.keyEvent(keysym: 0xFF0D, down: false),
        ])
    }
}
