import CoreVideo
import Foundation
import os
import RDClipboard
import RDCodec
import RDCore
import RDProtocol
import RDSecurity
#if os(macOS)
import IOKit.pwr_mgt
#endif

public struct AgentConfiguration: Sendable {
    public var port: UInt16
    public var serviceName: String
    public var advertise: Bool
    /// Codecs the agent is willing to produce. The client's preference order wins among these.
    public var allowedCodecs: [VideoCodec]
    public var maxFrameRate: Int
    public var maxBitrate: Int
    public var enableInput: Bool
    public var enableClipboard: Bool

    public init(
        port: UInt16 = Brand.defaultPort,
        serviceName: String = DeviceIdentity.defaultDeviceName,
        advertise: Bool = true,
        allowedCodecs: [VideoCodec] = [.hevc, .h264],
        maxFrameRate: Int = 60,
        maxBitrate: Int = 40_000_000,
        enableInput: Bool = true,
        enableClipboard: Bool = true
    ) {
        self.port = port
        self.serviceName = serviceName
        self.advertise = advertise
        self.allowedCodecs = allowedCodecs
        self.maxFrameRate = maxFrameRate
        self.maxBitrate = maxBitrate
        self.enableInput = enableInput
        self.enableClipboard = enableClipboard
    }

    public var capabilities: Capabilities {
        var caps: Capabilities = [.multiDisplay, .dynamicResolution]
        for codec in allowedCodecs { caps.insert(codec.capability) }
        if enableInput { caps.formUnion([.keyboard, .pointer, .textInput]) }
        if enableClipboard { caps.insert(.clipboard) }
        return caps
    }
}

/// Factories for platform services, injected so tests can run the full agent without
/// Screen Recording / Accessibility permissions.
public struct AgentDependencies: Sendable {
    public var makeFrameSource: @Sendable () -> any FrameSource
    public var makeInjector: @Sendable () -> (any InputInjector)?
    public var makeClipboard: @Sendable () -> ClipboardSyncService?

    public init(
        makeFrameSource: @escaping @Sendable () -> any FrameSource,
        makeInjector: @escaping @Sendable () -> (any InputInjector)?,
        makeClipboard: @escaping @Sendable () -> ClipboardSyncService?
    ) {
        self.makeFrameSource = makeFrameSource
        self.makeInjector = makeInjector
        self.makeClipboard = makeClipboard
    }

    #if os(macOS)
    /// Real macOS services.
    public static func system(testPattern: Bool = false) -> AgentDependencies {
        AgentDependencies(
            makeFrameSource: { testPattern ? SyntheticFrameSource() as any FrameSource : ScreenCaptureSource() },
            makeInjector: { CGEventInjector() },
            makeClipboard: { ClipboardSyncService(pasteboard: SystemPasteboard()) }
        )
    }
    #endif
}

public enum AgentSessionError: Error, LocalizedError {
    case noSessionRequest
    case noDisplays
    case noCommonCodec

    public var errorDescription: String? {
        switch self {
        case .noSessionRequest: "Client did not request a session."
        case .noDisplays: "No displays available to share."
        case .noCommonCodec: "No video codec supported by both computers."
        }
    }
}

/// One authenticated client session: capture → encode → send, and receive → inject.
final class AgentSession: @unchecked Sendable {
    /// Video frames handed to the transport but not yet written; beyond this we skip captures
    /// instead of queueing (keeps latency bounded when the network is slower than the encoder).
    static let maxPendingVideoFrames = 2

    let connection: SecureConnection
    private let config: AgentConfiguration
    private let source: any FrameSource
    private let injector: (any InputInjector)?
    private let clipboard: ClipboardSyncService?
    private let log = Log("session")

    // Video state — confined to `videoQueue`.
    private let videoQueue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).video", qos: .userInteractive)
    private var encoder: (any VideoEncoder)?
    private var lastFrame: CVPixelBuffer?
    private var forceKeyframe = true
    private var codec: VideoCodec = .h264
    private var bitrate: Int = 12_000_000
    private var frameRate: Int = 60

    // Session state — guarded by `stateLock`.
    private let stateLock = NSLock()
    private var displays: [DisplayInfo] = []
    private var activeDisplay: DisplayInfo?
    private var viewport: (width: Int, height: Int) = (0, 0)
    private var captureConfig: CaptureConfiguration?
    private var abr: AdaptiveBitrateController?

    private let pendingVideoSends = OSAllocatedUnfairLock(initialState: 0)
    private let skippedFrames = OSAllocatedUnfairLock(initialState: 0)
    #if os(macOS)
    private var powerAssertion: IOPMAssertionID = 0
    #endif

    init(connection: SecureConnection, config: AgentConfiguration, dependencies: AgentDependencies) {
        self.connection = connection
        self.config = config
        source = dependencies.makeFrameSource()
        injector = config.enableInput ? dependencies.makeInjector() : nil
        let sharedClipboard = config.enableClipboard && connection.peer.capabilities.contains(.clipboard)
        clipboard = sharedClipboard ? dependencies.makeClipboard() : nil
    }

    // MARK: Lifecycle

    func run() async {
        defer { Task { await self.cleanUp() } }
        do {
            try await startSession()
            try await receiveLoop()
            log.info("Session with \(connection.peer.name) ended")
        } catch {
            log.warning("Session with \(connection.peer.name) ended: \(error.localizedDescription)")
            connection.send(.disconnect(reason: .protocolError, message: error.localizedDescription), completion: nil)
        }
    }

    /// Ends the session from the agent side (e.g. superseded by a newer client).
    func terminate(reason: DisconnectReason, message: String) {
        connection.send(.disconnect(reason: reason, message: message)) { [connection] _ in
            connection.close()
        }
    }

    private func startSession() async throws {
        let first = try await withTimeout(seconds: 15) { [connection] in try await connection.receive() }
        guard case let .sessionRequest(request) = first else { throw AgentSessionError.noSessionRequest }

        let displays = try await source.displays()
        guard let display = displays.first(where: { $0.id == request.displayID })
            ?? displays.first(where: \.isMain)
            ?? displays.first
        else { throw AgentSessionError.noDisplays }

        guard let codec = Self.negotiateCodec(client: request.preferredCodecs, agent: config.allowedCodecs) else {
            throw AgentSessionError.noCommonCodec
        }
        let fps = max(1, min(Int(request.maxFPS == 0 ? 60 : request.maxFPS), config.maxFrameRate))
        let capture = Self.captureConfiguration(display: display, viewport: (Int(request.viewportWidth), Int(request.viewportHeight)), fps: fps)
        let initialBitrate = min(EncoderConfiguration.defaultBitrate(width: capture.width, height: capture.height, codec: codec), config.maxBitrate)

        stateLock.withLock {
            self.displays = displays
            activeDisplay = display
            viewport = (Int(request.viewportWidth), Int(request.viewportHeight))
            captureConfig = capture
            abr = AdaptiveBitrateController(initialBitrate: initialBitrate, maxBitrate: config.maxBitrate, maxFrameRate: fps, minFrameRate: min(30, fps))
        }
        videoQueue.sync {
            self.codec = codec
            bitrate = initialBitrate
            frameRate = fps
        }
        injector?.setTargetDisplay(display)

        try await connection.send(.displayList(displays: displays, activeID: display.id))
        if request.mode == .privateSession {
            connection.send(.sessionNotice("This agent doesn't support private sessions yet — sharing the current screen instead."), completion: nil)
        }

        source.setOnFailure { [weak self] error in
            self?.terminate(reason: .shuttingDown, message: "Screen capture stopped: \(error.localizedDescription)")
        }
        try await source.start(configuration: capture) { [weak self] buffer, timestamp in
            guard let self else { return }
            // Captured surfaces are immutable once delivered; safe to hop to the video queue.
            let frame = UncheckedSendable(buffer)
            videoQueue.async { self.handleCaptured(frame.value, timestamp: timestamp) }
        }
        try await connection.send(.sessionStarted(SessionStarted(
            capabilities: config.capabilities,
            codec: codec,
            displayID: display.id,
            width: UInt32(capture.width),
            height: UInt32(capture.height),
            mode: .shareScreen
        )))

        clipboard?.start { [weak self] payload in
            self?.connection.send(.clipboard(payload), completion: nil)
        }
        preventIdleSleep()
        log.info("Session started with \(connection.peer.name): \(codec) \(capture.width)x\(capture.height)@\(fps) on \(display.name)")
    }

    private func receiveLoop() async throws {
        while true {
            let message = try await connection.receive()
            switch message {
            case let .input(event):
                injector?.inject(event)
            case let .ping(id, sentAt):
                connection.send(.pong(id: id, sentAt: sentAt), completion: nil)
            case .requestKeyframe:
                requestKeyframe()
            case let .resolutionRequest(width, height):
                stateLock.withLock { viewport = (Int(width), Int(height)) }
                try await reconfigureCapture()
            case let .selectDisplay(id):
                try await selectDisplay(id)
            case let .qualityFeedback(feedback):
                adapt(to: feedback)
            case let .clipboard(payload):
                clipboard?.applyRemote(payload)
            case .disconnect:
                return
            case .pong, .sessionRequest, .sessionStarted, .displayList, .authResult, .videoFrame, .sessionNotice, .unknown:
                continue
            }
        }
    }

    private func cleanUp() async {
        await source.stop()
        clipboard?.stop()
        injector?.releaseAll()
        videoQueue.sync {
            encoder?.invalidate()
            encoder = nil
            lastFrame = nil
        }
        allowIdleSleep()
        connection.close()
    }

    // MARK: Negotiation & sizing

    static func negotiateCodec(client: [VideoCodec], agent: [VideoCodec]) -> VideoCodec? {
        client.first { agent.contains($0) && $0 != .av1 }
    }

    static func captureConfiguration(display: DisplayInfo, viewport: (Int, Int), fps: Int) -> CaptureConfiguration {
        let size = CaptureSizing.outputSize(
            nativeWidth: Int(display.pixelWidth),
            nativeHeight: Int(display.pixelHeight),
            viewportWidth: viewport.0,
            viewportHeight: viewport.1
        )
        return CaptureConfiguration(displayID: display.id, width: size.width, height: size.height, frameRate: fps)
    }

    private func reconfigureCapture() async throws {
        let (newConfig, changed): (CaptureConfiguration?, Bool) = stateLock.withLock {
            guard let display = activeDisplay, let current = captureConfig else { return (nil, false) }
            let updated = Self.captureConfiguration(display: display, viewport: viewport, fps: current.frameRate)
            captureConfig = updated
            return (updated, updated != current)
        }
        guard let newConfig, changed else { return }
        try await source.update(configuration: newConfig)
        requestKeyframe()
    }

    private func selectDisplay(_ id: UInt32) async throws {
        let (display, list): (DisplayInfo?, [DisplayInfo]) = stateLock.withLock {
            guard let d = displays.first(where: { $0.id == id }) else { return (nil, displays) }
            activeDisplay = d
            return (d, displays)
        }
        guard let display else {
            connection.send(.sessionNotice("Display \(id) is no longer available."), completion: nil)
            return
        }
        injector?.setTargetDisplay(display)
        try await reconfigureCapture()
        connection.send(.displayList(displays: list, activeID: display.id), completion: nil)
        log.info("Switched to display \(display.name)")
    }

    // MARK: Video pipeline (videoQueue)

    private func handleCaptured(_ buffer: CVPixelBuffer, timestamp: UInt64) {
        lastFrame = buffer
        let pending = pendingVideoSends.withLock { $0 }
        if pending >= Self.maxPendingVideoFrames, !forceKeyframe {
            skippedFrames.withLock { $0 += 1 }
            return
        }
        encode(buffer, timestamp: timestamp)
    }

    private func encode(_ buffer: CVPixelBuffer, timestamp: UInt64) {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        if encoder == nil || encoder?.configuration.width != width || encoder?.configuration.height != height {
            encoder?.invalidate()
            do {
                let configuration = EncoderConfiguration(codec: codec, width: width, height: height, frameRate: frameRate, bitrate: bitrate)
                encoder = try CodecFactory.makeEncoder(configuration: configuration) { [weak self] frame in
                    self?.sendVideo(frame)
                }
                forceKeyframe = true
            } catch {
                log.error("Encoder creation failed: \(error.localizedDescription)")
                encoder = nil
                return
            }
        }
        do {
            try encoder?.encode(buffer, timestamp: timestamp, forceKeyframe: forceKeyframe)
            forceKeyframe = false
        } catch {
            log.error("Encode failed: \(error.localizedDescription); recreating encoder")
            encoder?.invalidate()
            encoder = nil
            forceKeyframe = true
        }
    }

    private func sendVideo(_ frame: RemoteFrame) {
        pendingVideoSends.withLock { $0 += 1 }
        connection.send(.videoFrame(frame)) { [weak self] _ in
            self?.pendingVideoSends.withLock { $0 -= 1 }
        }
    }

    /// Forces the next frame to be a keyframe; re-encodes the last image if the screen is idle
    /// (ScreenCaptureKit emits nothing while nothing changes).
    private func requestKeyframe() {
        videoQueue.async { [self] in
            forceKeyframe = true
            if let lastFrame { encode(lastFrame, timestamp: MonotonicClock.nowNanos()) }
        }
    }

    // MARK: Adaptive quality

    private func adapt(to feedback: QualityFeedback) {
        let skipped = skippedFrames.withLock { v -> Int in defer { v = 0 }; return v }
        let decision: AdaptiveBitrateController.Decision? = stateLock.withLock {
            abr?.update(rttMs: Double(feedback.rttMs), skippedFrames: skipped, clientDroppedFrames: Int(feedback.framesDropped))
        }
        guard let decision else { return }
        log.info("Adaptive quality → \(decision.bitrate / 1000) kbps @ \(decision.frameRate) fps (rtt \(Int(feedback.rttMs)) ms, skipped \(skipped))")
        videoQueue.async { [self] in
            bitrate = decision.bitrate
            encoder?.updateBitrate(decision.bitrate)
            if decision.frameRate != frameRate {
                frameRate = decision.frameRate
                encoder?.updateFrameRate(decision.frameRate)
            }
        }
        let newCapture: CaptureConfiguration? = stateLock.withLock {
            guard var c = captureConfig, c.frameRate != decision.frameRate else { return nil }
            c.frameRate = decision.frameRate
            captureConfig = c
            return c
        }
        if let newCapture {
            Task { try? await source.update(configuration: newCapture) }
        }
    }

    // MARK: Power

    private func preventIdleSleep() {
        #if os(macOS)
        // Wake the display if it was asleep, and keep it awake while someone is connected.
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("\(Brand.displayName) remote session" as CFString, kIOPMUserActiveLocal, &activity)
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "\(Brand.displayName) remote session" as CFString,
            &powerAssertion
        )
        #endif
    }

    private func allowIdleSleep() {
        #if os(macOS)
        if powerAssertion != 0 {
            IOPMAssertionRelease(powerAssertion)
            powerAssertion = 0
        }
        #endif
    }
}
