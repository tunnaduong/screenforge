import CoreVideo
import Foundation
import os
import RDCodec
import RDConnection
import RDCore
import RDInput
import RDProtocol
import RDSecurity
import RDTransport

/// Settings for a ScreenForge session.
public struct ScreenForgeOptions: Sendable {
    /// Largest picture the agent should send; the agent scales the capture down to fit.
    public var viewportWidth: UInt32 = 1920
    public var viewportHeight: UInt32 = 1080
    public var maxFPS: UInt8 = 60
    /// Preferred codecs, best first. The agent picks the first one it supports.
    public var codecs: [VideoCodec] = [.hevc, .h264]

    public init() {}
}

/// Asks the user to compare the pairing code with the one shown on the computer.
public typealias PairingConfirmation = @Sendable (PairingRequest) async -> Bool

/// A live ScreenForge session: mutually authenticated, encrypted H.264/HEVC video from the agent
/// running on the remote computer, with keyboard and pointer input going back.
public final class ScreenForgeConnection: RemoteConnection, @unchecked Sendable {
    public let kind: RemoteProtocolKind = .screenforge
    /// ChaCha20-Poly1305 over the whole session after the signed key exchange.
    public let isTransportEncrypted = true
    public let events: AsyncStream<RemoteConnectionEvent>

    static let clientCapabilities: Capabilities = [.h264, .hevc, .keyboard, .pointer, .textInput, .multiDisplay, .dynamicResolution]

    private let url: ConnectionURL
    private let identity: DeviceIdentity
    private let trustStore: any TrustStore
    private let frameSink: any FrameSink
    private let options: ScreenForgeOptions
    private let confirmPairing: PairingConfirmation
    private let eventContinuation: AsyncStream<RemoteConnectionEvent>.Continuation
    private let log = Log("screenforge.client")

    private struct Shared {
        var connection: SecureConnection?
        var decoder: (any VideoDecoder)?
        var stats = ConnectionStats()
        var rttMs = EWMA(alpha: 0.2)
        var decodeMs = EWMA(alpha: 0.2)
        var framesReceived: UInt32 = 0
        var framesDropped: UInt32 = 0
        var bytes: UInt64 = 0
        var closedByUser = false
        var finished = false
    }

    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    private var receiveTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?

    public init(
        url: ConnectionURL,
        identity: DeviceIdentity,
        trustStore: any TrustStore,
        frameSink: any FrameSink,
        options: ScreenForgeOptions = ScreenForgeOptions(),
        confirmPairing: @escaping PairingConfirmation
    ) {
        self.url = url
        self.identity = identity
        self.trustStore = trustStore
        self.frameSink = frameSink
        self.options = options
        self.confirmPairing = confirmPairing
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public var stats: ConnectionStats {
        shared.withLock { s in
            var result = s.stats
            result.bytesReceived = s.bytes
            result.framesPresented = UInt64(s.framesReceived)
            result.decodeMs = s.decodeMs.value
            return result
        }
    }

    // MARK: Lifecycle

    public func connect() async throws {
        let transport = NetworkFrameTransport(target: .host(url.host, port: url.port))
        let connection: SecureConnection
        do {
            try await transport.start(timeout: 10)
            let handshake = ClientHandshake(identity: identity, trustStore: trustStore, capabilities: Self.clientCapabilities)
            connection = try await handshake.perform(over: transport, confirmPairing: confirmPairing)
        } catch {
            transport.close()
            throw Self.mapError(error)
        }
        shared.withLock { $0.connection = connection }

        let request = SessionRequest(
            capabilities: Self.clientCapabilities,
            preferredCodecs: options.codecs,
            displayID: 0,
            viewportWidth: options.viewportWidth,
            viewportHeight: options.viewportHeight,
            maxFPS: options.maxFPS,
            mode: .shareScreen
        )
        do {
            try await connection.send(.sessionRequest(request))
        } catch {
            connection.close()
            throw Self.mapError(error)
        }
        eventContinuation.yield(.desktopName(connection.peer.name))
        log.info("Connected to \(connection.peer.name) [\(connection.peer.fingerprint)]")
        receiveTask = Task { [weak self] in await self?.receiveLoop(connection) }
        feedbackTask = Task { [weak self] in await self?.feedbackLoop(connection) }
    }

    public func disconnect() {
        let connection = shared.withLock { s -> SecureConnection? in
            s.closedByUser = true
            return s.connection
        }
        connection?.send(.disconnect(reason: .userInitiated, message: "Closed by the user"), completion: nil)
        receiveTask?.cancel()
        feedbackTask?.cancel()
        finish(nil)
    }

    private func finish(_ error: ConnectionError?) {
        let (first, connection) = shared.withLock { s -> (Bool, SecureConnection?) in
            let first = !s.finished
            s.finished = true
            return (first, s.connection)
        }
        connection?.close()
        guard first else { return }
        eventContinuation.yield(.disconnected(error))
        eventContinuation.finish()
    }

    // MARK: Receiving

    private func receiveLoop(_ connection: SecureConnection) async {
        do {
            while true {
                let message = try await connection.receive()
                try await handle(message, on: connection)
            }
        } catch {
            let byUser = shared.withLock { $0.closedByUser }
            if !byUser { log.warning("Session ended: \(error.localizedDescription)") }
            finish(byUser ? nil : Self.mapError(error))
        }
    }

    private func handle(_ message: SessionMessage, on connection: SecureConnection) async throws {
        switch message {
        case let .sessionStarted(started):
            shared.withLock { s in
                s.stats.width = Int(started.width)
                s.stats.height = Int(started.height)
                s.stats.encoding = started.codec.description
            }
            eventContinuation.yield(.desktopResized(width: Int(started.width), height: Int(started.height)))

        case let .displayList(displays, _):
            eventContinuation.yield(.screensChanged(displays.map {
                RemoteScreen(id: $0.id, x: Int($0.originX), y: Int($0.originY), width: Int($0.pixelWidth), height: Int($0.pixelHeight))
            }))

        case let .videoFrame(frame):
            await decodeAndPresent(frame, on: connection)

        case let .ping(id, sentAt):
            connection.send(.pong(id: id, sentAt: sentAt), completion: nil)

        case let .pong(_, sentAt):
            let rtt = Double(MonotonicClock.nowNanos() &- sentAt) / 1_000_000
            shared.withLock { $0.rttMs.add(rtt) }

        case let .disconnect(reason, text):
            switch reason {
            case .shuttingDown, .idleTimeout:
                throw ConnectionError.closed // the agent may come back; reconnect policy decides
            default:
                throw ConnectionError.protocolError(text.isEmpty ? "The computer ended the session." : text)
            }

        case let .sessionNotice(text):
            log.info("Agent: \(text)")

        default:
            break
        }
    }

    private func decodeAndPresent(_ frame: RemoteFrame, on connection: SecureConnection) async {
        shared.withLock { s in
            s.framesReceived &+= 1
            s.bytes &+= UInt64(frame.payload.count)
        }
        let decoder: any VideoDecoder
        do {
            decoder = try currentDecoder(for: frame.codec)
        } catch {
            log.error("No decoder for \(frame.codec): \(error.localizedDescription)")
            connection.send(.requestKeyframe, completion: nil)
            return
        }
        do {
            let decoded = try await decoder.decode(frame)
            shared.withLock { $0.decodeMs.add(decoded.decodeDurationMs) }
            frameSink.present(decoded.pixelBuffer, frameID: decoded.frameID)
        } catch CodecError.awaitingKeyframe {
            connection.send(.requestKeyframe, completion: nil)
        } catch {
            shared.withLock { $0.framesDropped &+= 1 }
            decoder.reset()
            log.warning("Decode failed, requesting a keyframe: \(error.localizedDescription)")
            connection.send(.requestKeyframe, completion: nil)
        }
    }

    private func currentDecoder(for codec: VideoCodec) throws -> any VideoDecoder {
        try shared.withLock { s in
            if let decoder = s.decoder, decoder.codec == codec { return decoder }
            let decoder = try CodecFactory.makeDecoder(for: codec)
            s.decoder = decoder
            return decoder
        }
    }

    /// Once a second: a ping (for round-trip time) and quality feedback the agent uses to adapt.
    private func feedbackLoop(_ connection: SecureConnection) async {
        var id: UInt32 = 0
        var lastBytes: UInt64 = 0
        var lastTick = MonotonicClock.nowNanos()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            id &+= 1
            connection.send(.ping(id: id, sentAt: MonotonicClock.nowNanos()), completion: nil)
            let feedback = shared.withLock { s -> QualityFeedback in
                let now = MonotonicClock.nowNanos()
                let seconds = max(Double(now &- lastTick) / 1_000_000_000, 0.001)
                let bits = UInt64(Double(s.bytes &- lastBytes) * 8 / seconds)
                lastBytes = s.bytes
                lastTick = now
                return QualityFeedback(
                    rttMs: Float(s.rttMs.value ?? 0),
                    decodeMs: Float(s.decodeMs.value ?? 0),
                    renderMs: 0,
                    framesReceived: s.framesReceived,
                    framesDropped: s.framesDropped,
                    receiveBitsPerSecond: bits
                )
            }
            connection.send(.qualityFeedback(feedback), completion: nil)
        }
    }

    // MARK: Input

    public func sendInput(_ input: RemoteInput) {
        guard let connection = shared.withLock({ $0.connection }), let event = Self.map(input) else { return }
        connection.send(.input(event), completion: nil)
    }

    /// Sends this device's clipboard; the agent puts it on the Mac's pasteboard.
    public func sendClipboard(_ data: ClipboardData) {
        guard let connection = shared.withLock({ $0.connection }) else { return }
        let items = data.items.compactMap { item in
            RDProtocol.ClipboardItemType(rawValue: item.type.rawValue).map { RDProtocol.ClipboardItem(type: $0, data: item.data) }
        }
        guard !items.isEmpty else { return }
        let payload = ClipboardPayload(sequence: DispatchTime.now().uptimeNanoseconds, items: items)
        connection.send(.clipboard(payload), completion: nil)
    }

    public static func map(_ input: RemoteInput) -> InputEvent? {
        switch input {
        case let .pointerMove(x, y):
            return .mouseMove(x: Float(x), y: Float(y))
        case let .pointerButton(button, isDown, x, y):
            return .mouseButton(button: button, isDown: isDown, x: Float(x), y: Float(y), clickCount: 1)
        case let .scroll(dx, dy, isPrecise):
            return .scroll(dx: Float(dx), dy: Float(dy), isPrecise: isPrecise, phase: .none)
        case let .key(key):
            return .key(usage: key.usage, isDown: key.isDown, modifiers: key.modifiers)
        case let .text(text):
            return .text(text)
        case .releaseAll:
            return .releaseAll
        }
    }

    // MARK: Errors

    static func mapError(_ error: any Error) -> ConnectionError {
        switch error {
        case let e as ConnectionError:
            return e
        case is TimeoutError:
            return .timedOut
        case let e as TransportError:
            if case .timedOut = e { return .timedOut }
            return .connectionFailed(e.localizedDescription)
        case let e as HandshakeError:
            switch e {
            case .pairingDeclined:
                return .authenticationFailed("The computer declined the pairing request.")
            case .pairingTimedOut:
                return .timedOut
            case let .rejected(reason):
                return .authenticationFailed(reason)
            default:
                // Identity changed, bad signature, version mismatch: never retry automatically.
                return .protocolError(e.localizedDescription)
            }
        case let e as SecureChannelError:
            return .protocolError(e.localizedDescription)
        default:
            return .connectionFailed(error.localizedDescription)
        }
    }
}
