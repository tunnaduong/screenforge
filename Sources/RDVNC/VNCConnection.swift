import CoreVideo
import Foundation
import os
import RDConnection
import RDCore
import RDInput

public struct VNCOptions: Sendable {
    /// Let other viewers stay connected (RFB "shared" flag).
    public var shared = true
    public var encodings = VNCProtocol.defaultEncodings
    /// Tight JPEG quality 0–9 (higher = better picture, more bandwidth).
    public var jpegQuality = 7
    /// zlib effort 0–9 (lower = less CPU on the server, faster updates).
    public var compressLevel = 1
    /// Update requests kept in flight. Hides the server round trip between updates.
    public var pipelineDepth = 4
    public var connectTimeout: TimeInterval = 10

    public init() {}

    var wireEncodings: [Int32] {
        encodings.map(\.rawValue) + [VNCProtocol.jpegQuality(jpegQuality), VNCProtocol.compressLevel(compressLevel)]
    }
}

/// VNC (RFB 3.3–3.8) implementation of `RemoteConnection`.
///
/// Threading: one receive task owns the stream reads, the framebuffer and decoder state. Input and
/// clipboard writes may come from any thread; they share only the input state behind a lock.
public final class VNCConnection: RemoteConnection, @unchecked Sendable {
    public let kind: RemoteProtocolKind = .vnc
    public let isTransportEncrypted = false
    public let events: AsyncStream<RemoteConnectionEvent>
    public private(set) var serverInfo: VNCServerInfo?

    private let url: ConnectionURL
    private let credentials: ConnectionCredentials
    private let options: VNCOptions
    private weak var frameSink: (any FrameSink)?
    private let makeStream: @Sendable (ConnectionURL) -> any ByteStream
    private let eventContinuation: AsyncStream<RemoteConnectionEvent>.Continuation
    private let log = Log("vnc")

    private var stream: (any ByteStream)?
    private var receiveTask: Task<Void, Never>?

    private struct Shared {
        var input = VNCInputState()
        var width = 0
        var height = 0
        var stats = ConnectionStats()
        var inputLatency = EWMA(alpha: 0.2)
        var decode = EWMA(alpha: 0.2)
        var network = EWMA(alpha: 0.2)
        var pendingInputAt: UInt64?
        var closedByUser = false
        var finished = false
    }

    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    public init(
        url: ConnectionURL,
        credentials: ConnectionCredentials,
        frameSink: any FrameSink,
        options: VNCOptions = VNCOptions(),
        makeStream: @escaping @Sendable (ConnectionURL) -> any ByteStream = { TCPStream(host: $0.host, port: $0.port) }
    ) {
        self.url = url
        self.credentials = credentials
        self.options = options
        self.frameSink = frameSink
        self.makeStream = makeStream
        (events, eventContinuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public var stats: ConnectionStats {
        let bytes = stream?.bytesReceived ?? 0
        return shared.withLock { s in
            var stats = s.stats
            stats.bytesReceived = bytes
            stats.inputToUpdateMs = s.inputLatency.value
            stats.decodeMs = s.decode.value
            stats.networkMs = s.network.value
            return stats
        }
    }

    // MARK: Lifecycle

    public func connect() async throws {
        let stream = makeStream(url)
        self.stream = stream
        do {
            try await stream.open(timeout: options.connectTimeout)
            let info = try await withTimeout(seconds: 30) { [credentials, options] in
                try await VNCHandshake(stream: stream, credentials: credentials, shared: options.shared).perform()
            }
            serverInfo = info
            log.info("Connected to “\(info.name)” \(info.width)×\(info.height) (\(info.protocolVersion), security \(info.securityType))")

            let framebuffer = try VNCFramebuffer(width: info.width, height: info.height)
            shared.withLock { s in
                s.width = info.width
                s.height = info.height
                s.stats.width = info.width
                s.stats.height = info.height
            }
            stream.write(VNCProtocol.setPixelFormat(.bgrx32))
            stream.write(VNCProtocol.setEncodings(options.wireEncodings))
            stream.write(VNCProtocol.framebufferUpdateRequest(incremental: false, width: UInt16(info.width), height: UInt16(info.height)))
            for _ in 1..<max(options.pipelineDepth, 1) {
                stream.write(VNCProtocol.framebufferUpdateRequest(incremental: true, width: UInt16(info.width), height: UInt16(info.height)))
            }

            eventContinuation.yield(.desktopName(info.name))
            eventContinuation.yield(.desktopResized(width: info.width, height: info.height))

            receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.receiveLoop(stream: stream, framebuffer: framebuffer)
            }
        } catch {
            stream.close()
            throw Self.mapError(error)
        }
    }

    public func disconnect() {
        shared.withLock { $0.closedByUser = true }
        stream?.close()
        receiveTask?.cancel()
        finish(nil)
    }

    private func finish(_ error: ConnectionError?) {
        let first = shared.withLock { s -> Bool in
            defer { s.finished = true }
            return !s.finished
        }
        guard first else { return }
        eventContinuation.yield(.disconnected(error))
        eventContinuation.finish()
    }

    static func mapError(_ error: any Error) -> any Error {
        switch error {
        case is ConnectionError: error
        case is TimeoutError: ConnectionError.timedOut
        case let e as VNCError: ConnectionError.protocolError(e.localizedDescription)
        default: ConnectionError.connectionFailed(error.localizedDescription)
        }
    }

    // MARK: Receiving

    private func receiveLoop(stream: any ByteStream, framebuffer: VNCFramebuffer) async {
        let decoder = VNCDecoder()
        var frameID: UInt64 = 0
        /// Server pushes updates by itself (RFB Continuous Updates extension).
        var continuous = false
        func requestNext() {
            guard !continuous else { return }
            stream.write(VNCProtocol.framebufferUpdateRequest(
                incremental: true, width: UInt16(framebuffer.width), height: UInt16(framebuffer.height)
            ))
        }
        do {
            while !Task.isCancelled {
                let type = try await stream.readUInt8()
                switch VNCProtocol.ServerMessage(rawValue: type) {
                case .framebufferUpdate:
                    noteUpdateArrived()
                    let start = MonotonicClock.nowNanos()
                    let waitBefore = stream.waitNanos
                    // Pipelining: ask for the next update *before* decoding this one, so the server
                    // encodes frame N+1 while we decode frame N instead of idling for a round trip.
                    let sizeBefore = (framebuffer.width, framebuffer.height)
                    requestNext()
                    let encodings = try await readFramebufferUpdate(stream: stream, framebuffer: framebuffer, decoder: decoder)
                    if continuous, sizeBefore != (framebuffer.width, framebuffer.height) {
                        stream.write(VNCProtocol.enableContinuousUpdates(true, width: UInt16(framebuffer.width), height: UInt16(framebuffer.height)))
                    } else if sizeBefore != (framebuffer.width, framebuffer.height) {
                        requestNext()
                    }
                    if let buffer = framebuffer.publish() {
                        frameID += 1
                        frameSink?.present(buffer, frameID: frameID)
                    }
                    let totalNs = MonotonicClock.nowNanos() &- start
                    let waitNs = min(stream.waitNanos &- waitBefore, totalNs)
                    let presented = frameID
                    shared.withLock { s in
                        s.decode.add(Double(totalNs - waitNs) / 1_000_000)
                        s.network.add(Double(waitNs) / 1_000_000)
                        s.stats.framesPresented = presented
                        for (name, count) in encodings { s.stats.encodingHistogram[name, default: 0] += count }
                        if let main = encodings.max(by: { $0.value < $1.value })?.key { s.stats.encoding = main }
                    }

                case .setColourMapEntries:
                    // Only sent for palette formats, which we never request; skip it safely.
                    try await stream.skip(1 + 2)
                    let count = Int(try await stream.readUInt16())
                    try await stream.skip(count * 6)

                case .bell:
                    eventContinuation.yield(.bell)

                case .serverCutText:
                    try await stream.skip(3)
                    let length = Int(try await stream.readUInt32())
                    guard length <= 16 * 1024 * 1024 else { throw VNCError.malformed("cut text length") }
                    let bytes = try await stream.readBytes(length)
                    if let text = String(bytes: bytes, encoding: .isoLatin1), !text.isEmpty {
                        eventContinuation.yield(.clipboard(ClipboardData(text: text)))
                    }

                case .endOfContinuousUpdates:
                    if continuous {
                        // Server stopped pushing; fall back to request/response.
                        continuous = false
                        requestNext()
                    } else {
                        // First one announces support: switch to server push.
                        continuous = true
                        stream.write(VNCProtocol.enableContinuousUpdates(true, width: UInt16(framebuffer.width), height: UInt16(framebuffer.height)))
                        log.info("Continuous updates enabled")
                    }

                case .fence:
                    try await stream.skip(3)
                    let flags = try await stream.readUInt32()
                    let length = Int(try await stream.readUInt8())
                    guard length <= 64 else { throw VNCError.malformed("fence length") }
                    let payload = try await stream.readBytes(length)
                    if flags & (1 << 31) != 0 {
                        // Answer immediately; we have no pending work to synchronise with.
                        stream.write(VNCProtocol.fence(flags: flags & 0x7, payload: payload))
                    }

                case nil:
                    throw VNCError.malformed("message type \(type)")
                }
            }
        } catch {
            let byUser = shared.withLock { $0.closedByUser }
            if !byUser { log.warning("Connection ended: \(error.localizedDescription)") }
            finish(byUser ? nil : (Self.mapError(error) as? ConnectionError) ?? .closed)
        }
        stream.close()
    }

    /// Returns the number of rectangles per pixel encoding in this update.
    private func readFramebufferUpdate(stream: any ByteStream, framebuffer fb: VNCFramebuffer, decoder: VNCDecoder) async throws -> [String: Int] {
        try await stream.skip(1)
        let count = Int(try await stream.readUInt16())
        var encodings: [String: Int] = [:]
        for _ in 0..<count {
            let rect = VNCRect(
                x: Int(try await stream.readUInt16()),
                y: Int(try await stream.readUInt16()),
                width: Int(try await stream.readUInt16()),
                height: Int(try await stream.readUInt16())
            )
            let rawEncoding = try await stream.readInt32()
            guard let encoding = VNCProtocol.Encoding(rawValue: rawEncoding) else {
                throw VNCError.unsupportedEncoding(rawEncoding)
            }
            switch encoding {
            case .lastRect:
                return encodings
            case .desktopSize:
                try resize(fb, width: rect.width, height: rect.height)
            case .extendedDesktopSize:
                let screenCount = Int(try await stream.readUInt8())
                try await stream.skip(3)
                var screens: [RemoteScreen] = []
                for _ in 0..<screenCount {
                    let id = try await stream.readUInt32()
                    let x = Int(try await stream.readUInt16()), y = Int(try await stream.readUInt16())
                    let w = Int(try await stream.readUInt16()), h = Int(try await stream.readUInt16())
                    _ = try await stream.readUInt32() // flags
                    screens.append(RemoteScreen(id: id, x: x, y: y, width: w, height: h))
                }
                // rect.x = reason, rect.y = status; a nonzero status reports a failed client request.
                if rect.y == 0 {
                    try resize(fb, width: rect.width, height: rect.height)
                    eventContinuation.yield(.screensChanged(screens))
                }
            case .cursor:
                guard rect.width >= 0, rect.height >= 0, rect.width <= 256, rect.height <= 256 else {
                    throw VNCError.malformed("cursor size")
                }
                if rect.width == 0 || rect.height == 0 {
                    eventContinuation.yield(.cursorShape(nil))
                } else {
                    let pixels = try await stream.readBytes(rect.width * rect.height * 4)
                    let mask = try await stream.readBytes(((rect.width + 7) / 8) * rect.height)
                    eventContinuation.yield(.cursorShape(RemoteCursor.make(
                        width: rect.width, height: rect.height,
                        hotspotX: rect.x, hotspotY: rect.y, pixels: pixels, mask: mask
                    )))
                }
            case .cursorPosition:
                eventContinuation.yield(.cursorPosition(x: rect.x, y: rect.y))
            case .fence, .continuousUpdates:
                continue
            default:
                try await decoder.decode(encoding, rect: rect, stream: stream, framebuffer: fb)
                encodings[encoding.name, default: 0] += 1
            }
        }
        return encodings
    }

    private func resize(_ fb: VNCFramebuffer, width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { throw VNCError.malformed("desktop size") }
        guard width != fb.width || height != fb.height else { return }
        try fb.resize(width: width, height: height)
        shared.withLock { s in
            s.width = width
            s.height = height
            s.stats.width = width
            s.stats.height = height
        }
        log.info("Remote desktop resized to \(width)×\(height)")
        eventContinuation.yield(.desktopResized(width: width, height: height))
    }

    private func noteUpdateArrived() {
        let now = MonotonicClock.nowNanos()
        shared.withLock { s in
            if let t = s.pendingInputAt {
                s.inputLatency.add(Double(now - t) / 1_000_000)
                s.pendingInputAt = nil
            }
        }
    }

    // MARK: Sending

    public func sendInput(_ input: RemoteInput) {
        guard let stream else { return }
        let messages = shared.withLock { s -> [[UInt8]] in
            if s.pendingInputAt == nil { s.pendingInputAt = MonotonicClock.nowNanos() }
            return s.input.messages(for: input, width: s.width, height: s.height)
        }
        guard !messages.isEmpty else { return }
        // One write keeps a burst (e.g. scroll press/release) contiguous on the wire.
        stream.write(messages.flatMap { $0 })
    }

    public func sendClipboard(_ clipboard: ClipboardData) {
        guard let stream, let text = clipboard.plainText, !text.isEmpty else { return }
        stream.write(VNCProtocol.clientCutText(text))
    }
}
