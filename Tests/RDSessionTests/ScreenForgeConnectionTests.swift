import CoreVideo
import Foundation
import RDAgent
import RDConnection
import RDInput
import RDProtocol
import RDSecurity
import RDSession
import XCTest

/// End to end over loopback TCP: real agent (synthetic screen, H.264 hardware encoder) ↔ real client
/// (handshake, pairing, VideoToolbox decode, input).
final class ScreenForgeConnectionTests: XCTestCase {
    final class Sink: FrameSink, @unchecked Sendable {
        private let lock = NSLock()
        private var buffers: [CVPixelBuffer] = []
        func present(_ pixelBuffer: CVPixelBuffer, frameID _: UInt64) { lock.withLock { buffers.append(pixelBuffer) } }
        var count: Int { lock.withLock { buffers.count } }
        var last: CVPixelBuffer? { lock.withLock { buffers.last } }
    }

    private func startAgent(injector: RecordingInjector, approver: any PairingApprover = AutoApprover()) async throws -> (AgentServer, UInt16) {
        let configuration = AgentConfiguration(
            port: 0, serviceName: "Test Agent", advertise: false,
            allowedCodecs: [.h264], maxFrameRate: 30, enableInput: true
        )
        let dependencies = AgentDependencies(
            makeFrameSource: { SyntheticFrameSource(width: 320, height: 240) },
            makeInjector: { injector }
        )
        let server = AgentServer(
            configuration: configuration,
            identity: DeviceIdentity(name: "Test Agent"),
            trustStore: MemoryTrustStore(),
            approver: approver,
            dependencies: dependencies
        )
        let port = try await server.start()
        return (server, port)
    }

    private func wait(timeout: TimeInterval = 8, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testPairsStreamsVideoAndForwardsInput() async throws {
        let injector = RecordingInjector()
        let (server, port) = try await startAgent(injector: injector)
        defer { server.stop() }

        let sink = Sink()
        let pairingCodes = PairingCodes()
        let client = ScreenForgeConnection(
            url: ConnectionURL(kind: .screenforge, host: "127.0.0.1", port: port),
            identity: DeviceIdentity(name: "Test Phone"),
            trustStore: MemoryTrustStore(),
            frameSink: sink,
            confirmPairing: { request in
                pairingCodes.add(request.code)
                return true
            }
        )
        try await client.connect()
        XCTAssertEqual(pairingCodes.all.count, 1, "first connection asks the user to confirm the code")

        await wait { sink.count >= 5 }
        XCTAssertGreaterThanOrEqual(sink.count, 5, "decoded H.264 frames reach the renderer")
        let frame = try XCTUnwrap(sink.last)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 320)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 240)
        XCTAssertEqual(client.stats.encoding, "H.264")

        client.sendInput(.pointerMove(x: 0.25, y: 0.5))
        client.sendInput(.key(KeyInput(usage: 0x04, characters: "a", isDown: true, modifiers: .shift)))
        await wait { injector.events.count >= 2 }
        XCTAssertEqual(Array(injector.events.prefix(2)), [
            .mouseMove(x: 0.25, y: 0.5),
            .key(usage: 0x04, isDown: true, modifiers: .shift),
        ])

        client.disconnect()
        var last: RemoteConnectionEvent?
        for await event in client.events { last = event }
        XCTAssertEqual(last, .disconnected(nil))
    }

    func testDeclinedPairingFailsWithoutRetry() async throws {
        let (server, port) = try await startAgent(injector: RecordingInjector())
        defer { server.stop() }
        let client = ScreenForgeConnection(
            url: ConnectionURL(kind: .screenforge, host: "127.0.0.1", port: port),
            identity: DeviceIdentity(name: "Test Phone"),
            trustStore: MemoryTrustStore(),
            frameSink: Sink(),
            confirmPairing: { _ in false }
        )
        do {
            try await client.connect()
            XCTFail("expected pairing to fail")
        } catch let error as ConnectionError {
            XCTAssertEqual(error, .authenticationFailed("The computer declined the pairing request."))
            XCTAssertFalse(error.isRetryable)
        }
    }

    func testAgentRejectionIsReported() async throws {
        let (server, port) = try await startAgent(injector: RecordingInjector(), approver: DenyAllApprover())
        defer { server.stop() }
        let client = ScreenForgeConnection(
            url: ConnectionURL(kind: .screenforge, host: "127.0.0.1", port: port),
            identity: DeviceIdentity(name: "Test Phone"),
            trustStore: MemoryTrustStore(),
            frameSink: Sink(),
            confirmPairing: { _ in true }
        )
        do {
            try await client.connect()
            XCTFail("expected rejection")
        } catch let error as ConnectionError {
            guard case .authenticationFailed = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testInputMapping() {
        XCTAssertEqual(ScreenForgeConnection.map(.scroll(dx: 1, dy: -2, isPrecise: true)), .scroll(dx: 1, dy: -2, isPrecise: true, phase: .none))
        XCTAssertEqual(ScreenForgeConnection.map(.pointerButton(.right, isDown: true, x: 1, y: 0)),
                       .mouseButton(button: .right, isDown: true, x: 1, y: 0, clickCount: 1))
        XCTAssertEqual(ScreenForgeConnection.map(.text("hi")), .text("hi"))
        XCTAssertEqual(ScreenForgeConnection.map(.releaseAll), .releaseAll)
    }
}

final class PairingCodes: @unchecked Sendable {
    private let lock = NSLock()
    private var codes: [String] = []
    func add(_ code: String) { lock.withLock { codes.append(code) } }
    var all: [String] { lock.withLock { codes } }
}
