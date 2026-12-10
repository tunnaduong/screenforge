import Combine
import CoreVideo
import Foundation
import RDClipboard
import RDConnection
import RDCore
import RDInput
import RDRendering
import RDSecurity
import RDSession
import RDVNC

/// Bridges connection frames into the renderer's mailbox.
final class RendererFrameSink: FrameSink, @unchecked Sendable {
    private let frameBuffer: FrameBuffer
    init(_ frameBuffer: FrameBuffer) { self.frameBuffer = frameBuffer }
    func present(_ pixelBuffer: CVPixelBuffer, frameID: UInt64) {
        frameBuffer.push(RenderFrame(pixelBuffer: pixelBuffer, frameID: frameID))
    }
}

/// Creates protocol implementations. New protocols (RDP, SSH, screenforge://) plug in here.
public enum ConnectionFactory {
    public static func make(
        url: ConnectionURL,
        credentials: ConnectionCredentials,
        sink: any FrameSink,
        quality: PictureQuality = .balanced,
        pairing: @escaping PairingConfirmation = { _ in false }
    ) throws -> any RemoteConnection {
        switch url.kind {
        case .vnc:
            var options = VNCOptions()
            options.jpegQuality = quality.jpegQuality
            options.compressLevel = quality.compressLevel
            return VNCConnection(url: url, credentials: credentials, frameSink: sink, options: options)
        case .screenforge:
            let (identity, trust) = try ScreenForgeClientIdentity.current()
            return ScreenForgeConnection(
                url: url, identity: identity, trustStore: trust, frameSink: sink,
                options: ScreenForgeOptions(), confirmPairing: pairing
            )
        case .rdp, .ssh:
            throw ConnectionError.unsupportedProtocol(url.kind)
        }
    }
}

/// What the HUD shows.
public struct SessionStats: Equatable, Sendable {
    public var fps: Double = 0
    public var latencyMs: Double?
    public var bandwidthMbps: Double = 0
    public var decodeMs: Double?
    /// Time spent waiting for update data from the network.
    public var networkMs: Double?
    public var renderMs: Double?
    public var width = 0
    public var height = 0
    public var protocolName = "VNC"
    public var encoding = "—"
}

/// One remote desktop session: connection lifecycle, automatic reconnection, credentials prompt,
/// statistics and clipboard. UI binds to the published properties; all networking and decoding
/// happen off the main thread inside the connection.
@MainActor
public final class SessionController: ObservableObject, Identifiable {
    public enum State: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting(attempt: Int, maxAttempts: Int)
        case needsCredentials(CredentialRequirement, message: String?)
        case failed(String)
        case disconnected
    }

    public static let maxReconnectAttempts = 10

    public let id = UUID()
    public let url: ConnectionURL
    public let title: String
    public let savedConnectionID: UUID?
    public let renderer: MetalRenderer?

    @Published public private(set) var state: State = .idle
    @Published public private(set) var desktopName: String?
    @Published public private(set) var desktopSize: CGSize = .zero
    @Published public private(set) var screens: [RemoteScreen] = []
    /// True while the remote pointer is drawn over the image (the local pointer is then hidden on macOS).
    @Published public private(set) var showsCursorOverlay = true
    /// Set while a ScreenForge computer waits for the user to confirm its pairing code.
    @Published public private(set) var pendingPairing: PairingRequest?
    private var pairingContinuation: CheckedContinuation<Bool, Never>?

    @Published public private(set) var stats = SessionStats()
    @Published public var scalingMode: ScalingMode { didSet { renderer?.scalingMode = scalingMode } }
    @Published public var clipboardSyncEnabled: Bool { didSet { clipboard?.isEnabled = clipboardSyncEnabled } }
    /// Result of a manual clipboard send, shown to the user.
    @Published public var clipboardNotice: String?
    /// Sticky modifiers from the on-screen modifier bar (iOS).
    @Published public private(set) var latchedModifiers: ModifierFlags = []

    public var autoReconnect = true
    /// Applied on the next (re)connection.
    public var pictureQuality: PictureQuality = .balanced
    /// Called after a successful login with credentials the user typed (to offer saving them).
    public var onCredentialsAccepted: ((ConnectionCredentials) -> Void)?
    public var onConnected: (() -> Void)?

    private var credentials: ConnectionCredentials
    private var enteredCredentials = false
    private var connection: (any RemoteConnection)?
    private var runTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var clipboard: ClipboardSyncService?
    private let sink: RendererFrameSink?
    private let log = Log("session")
    private var lastBytes: UInt64 = 0
    private var lastFrames: UInt64 = 0

    public init(
        url: ConnectionURL,
        title: String? = nil,
        credentials: ConnectionCredentials,
        savedConnectionID: UUID? = nil,
        scalingMode: ScalingMode = .fit,
        clipboardSync: Bool = true
    ) {
        self.url = url
        self.title = title ?? url.host
        self.credentials = credentials
        self.savedConnectionID = savedConnectionID
        self.scalingMode = scalingMode
        clipboardSyncEnabled = clipboardSync
        let renderer = try? MetalRenderer()
        self.renderer = renderer
        renderer?.scalingMode = scalingMode
        sink = renderer.map { RendererFrameSink($0.frameBuffer) }
        if url.kind == .screenforge {
            // The agent doesn't send a pointer image yet, so don't draw a stand-in arrow over the video.
            renderer?.setCursor(nil)
            showsCursorOverlay = false
        }
    }

    /// The session is inside an encrypted tunnel (Tailscale) or the protocol encrypts by itself.
    public var isEncrypted: Bool {
        (connection?.isTransportEncrypted ?? false) || url.isTailscaleAddress || url.isLoopback
    }

    public var isActive: Bool {
        switch state {
        case .connecting, .connected, .reconnecting: true
        default: false
        }
    }

    // MARK: Lifecycle

    public func connect() {
        guard runTask == nil else { return }
        guard renderer != nil else {
            state = .failed("Metal is not available on this device.")
            return
        }
        runTask = Task { [weak self] in
            await self?.run()
            self?.runTask = nil
        }
    }

    /// Called by the connection while a new ScreenForge computer waits for approval.
    func confirmPairing(_ request: PairingRequest) async -> Bool {
        await withCheckedContinuation { continuation in
            pairingContinuation?.resume(returning: false)
            pairingContinuation = continuation
            pendingPairing = request
        }
    }

    /// The user's answer to the pairing code.
    public func resolvePairing(_ approved: Bool) {
        pendingPairing = nil
        pairingContinuation?.resume(returning: approved)
        pairingContinuation = nil
    }

    public func disconnect() {
        resolvePairing(false)
        runTask?.cancel()
        runTask = nil
        connection?.sendInput(.releaseAll)
        connection?.disconnect()
        connection = nil
        stopServices()
        state = .disconnected
    }

    /// Retry after a failure or credential prompt.
    public func submitCredentials(username: String?, password: String) {
        credentials.username = (username?.isEmpty ?? true) ? credentials.username : username
        credentials.password = password
        enteredCredentials = true
        state = .idle
        connect()
    }

    public func retry() {
        state = .idle
        connect()
    }

    private func run() async {
        var attempt = 0
        let backoff = ExponentialBackoff(initial: 0.5, multiplier: 2, maximum: 8)
        while !Task.isCancelled {
            state = attempt == 0 ? .connecting : .reconnecting(attempt: attempt, maxAttempts: Self.maxReconnectAttempts)
            let outcome = await runOnce()
            if Task.isCancelled { return }
            switch outcome {
            case .userClosed:
                state = .disconnected
                return
            case let .failed(error):
                if case let .credentialsRequired(requirement) = error {
                    state = .needsCredentials(requirement, message: nil)
                    return
                }
                if url.kind == .vnc, case let .authenticationFailed(reason) = error {
                    state = .needsCredentials(credentials.username == nil ? .password : .usernameAndPassword, message: reason)
                    return
                }
                guard error.isRetryable, autoReconnect, attempt < Self.maxReconnectAttempts else {
                    state = .failed(error.localizedDescription)
                    return
                }
                attempt += 1
                log.info("Reconnecting in a moment (attempt \(attempt)): \(error.localizedDescription)")
                state = .reconnecting(attempt: attempt, maxAttempts: Self.maxReconnectAttempts)
                try? await Task.sleep(nanoseconds: UInt64(backoff.delay(forAttempt: attempt) * 1_000_000_000))
            case .establishedThenLost:
                attempt = 0 // a working session dropped: start a fresh retry budget
            }
        }
    }

    private enum Outcome {
        case userClosed
        case failed(ConnectionError)
        case establishedThenLost
    }

    private func runOnce() async -> Outcome {
        guard let sink else { return .failed(.connectionFailed("No renderer")) }
        let connection: any RemoteConnection
        do {
            connection = try ConnectionFactory.make(url: url, credentials: credentials, sink: sink, quality: pictureQuality) { [weak self] request in
                await self?.confirmPairing(request) ?? false
            }
            self.connection = connection
            try await connection.connect()
        } catch {
            self.connection = nil
            return .failed(error as? ConnectionError ?? .connectionFailed(error.localizedDescription))
        }

        state = .connected
        log.info("Session established with \(url.host)")
        onConnected?()
        if enteredCredentials {
            enteredCredentials = false
            onCredentialsAccepted?(credentials)
        }
        startServices(connection)

        for await event in connection.events {
            switch event {
            case let .desktopName(name):
                desktopName = name
            case let .desktopResized(width, height):
                desktopSize = CGSize(width: width, height: height)
                renderer?.flushTextureCache()
            case let .screensChanged(list):
                screens = list
            case let .clipboard(data):
                clipboard?.applyRemote(data)
            case let .cursorShape(cursor):
                renderer?.setCursor(cursor)
                showsCursorOverlay = cursor != nil
            case let .cursorPosition(x, y):
                if desktopSize.width > 0, desktopSize.height > 0 {
                    renderer?.setCursorPosition(CGPoint(x: CGFloat(x) / desktopSize.width, y: CGFloat(y) / desktopSize.height))
                }
            case .bell:
                break
            case let .disconnected(error):
                stopServices()
                self.connection = nil
                guard let error else { return .userClosed }
                return error.isRetryable ? .establishedThenLost : .failed(error)
            }
        }
        stopServices()
        return Task.isCancelled ? .userClosed : .establishedThenLost
    }

    private func startServices(_ connection: any RemoteConnection) {
        lastBytes = 0
        lastFrames = 0
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.refreshStats()
            }
        }
        let clipboard = ClipboardSyncService(pasteboard: SystemPasteboard())
        clipboard.isEnabled = clipboardSyncEnabled
        clipboard.start { [weak connection] data in connection?.sendClipboard(data) }
        self.clipboard = clipboard
    }

    private func stopServices() {
        statsTask?.cancel()
        statsTask = nil
        clipboard?.stop()
        clipboard = nil
    }

    private func refreshStats() {
        guard let connection else { return }
        let c = connection.stats
        let r = renderer?.stats
        var s = SessionStats()
        s.fps = r?.presentedFPS ?? Double(c.framesPresented - lastFrames)
        s.bandwidthMbps = Double(c.bytesReceived &- lastBytes) * 8 / 1_000_000
        s.latencyMs = c.inputToUpdateMs
        s.decodeMs = c.decodeMs
        s.networkMs = c.networkMs
        s.renderMs = r?.gpuMs
        s.width = c.width
        s.height = c.height
        s.protocolName = url.kind.displayName
        s.encoding = c.encoding
        lastBytes = c.bytesReceived
        lastFrames = c.framesPresented
        stats = s
    }

    // MARK: Input

    public func send(_ input: RemoteInput) {
        guard state == .connected, let connection else { return }
        // Move the pointer overlay right away; the server's own pointer position follows shortly.
        switch input {
        case let .pointerMove(x, y):
            renderer?.setCursorPosition(CGPoint(x: x, y: y))
        case let .pointerButton(_, _, x, y):
            renderer?.setCursorPosition(CGPoint(x: x, y: y))
        default:
            break
        }
        connection.sendInput(input)
    }

    /// Sends typed text, applying latched modifiers (e.g. ⌘ + "c") and then releasing them.
    public func sendText(_ text: String) {
        // The software keyboard's Return and Tab arrive here as "\n" and "\t". Send them as real
        // key presses: a Unicode newline posted as text does not reach macOS as the Return key.
        guard !latchedModifiers.isEmpty else {
            var run = ""
            for ch in text {
                if let usage = Self.controlKeyUsage(for: ch) {
                    if !run.isEmpty { send(.text(run)); run = "" }
                    tapKey(usage: usage)
                } else {
                    run.append(ch)
                }
            }
            if !run.isEmpty { send(.text(run)) }
            return
        }
        for ch in text {
            // With ⌘ latched, a letter must go as its key (⌘V), not as text, or the host drops it.
            if let usage = Self.controlKeyUsage(for: ch) {
                sendKeyPress(usage: usage, characters: nil, modifiers: latchedModifiers)
            } else if let mapped = CharacterKeyMap.usage(for: ch) {
                let modifiers = mapped.shift ? latchedModifiers.union(.shift) : latchedModifiers
                sendKeyPress(usage: mapped.usage, characters: String(ch), modifiers: modifiers)
            } else {
                sendKeyPress(usage: 0, characters: String(ch), modifiers: latchedModifiers)
            }
        }
        releaseLatchedModifiers()
    }

    private func sendKeyPress(usage: UInt16, characters: String?, modifiers: ModifierFlags) {
        send(.key(KeyInput(usage: usage, characters: characters, isDown: true, modifiers: modifiers)))
        send(.key(KeyInput(usage: usage, characters: characters, isDown: false, modifiers: modifiers)))
    }

    /// HID usage for a text character that is really a key press (Return, Tab), or nil for plain text.
    static func controlKeyUsage(for ch: Character) -> UInt16? {
        switch ch {
        case "\n", "\r", "\r\n": HIDUsage.returnKey
        case "\t": HIDUsage.tab
        default: nil
        }
    }

    /// Presses and releases a special key (Esc, Tab, arrows…) honoring latched modifiers.
    public func tapKey(usage: UInt16) {
        send(.key(KeyInput(usage: usage, characters: nil, isDown: true, modifiers: latchedModifiers)))
        send(.key(KeyInput(usage: usage, characters: nil, isDown: false, modifiers: latchedModifiers)))
        releaseLatchedModifiers()
    }

    public func toggleLatchedModifier(_ modifier: ModifierFlags) {
        let usage = Self.usage(for: modifier)
        if latchedModifiers.contains(modifier) {
            latchedModifiers.remove(modifier)
            send(.key(KeyInput(usage: usage, characters: nil, isDown: false, modifiers: latchedModifiers)))
        } else {
            latchedModifiers.insert(modifier)
            send(.key(KeyInput(usage: usage, characters: nil, isDown: true, modifiers: latchedModifiers)))
        }
    }

    private func releaseLatchedModifiers() {
        for modifier in [ModifierFlags.command, .option, .control, .shift] where latchedModifiers.contains(modifier) {
            toggleLatchedModifier(modifier)
        }
    }

    static func usage(for modifier: ModifierFlags) -> UInt16 {
        switch modifier {
        case .command: HIDUsage.leftCommand
        case .option: HIDUsage.leftOption
        case .control: HIDUsage.leftControl
        default: HIDUsage.leftShift
        }
    }

    public func sendClipboardNow() {
        guard let connection else {
            clipboardNotice = "Not connected."
            return
        }
        guard let data = SystemPasteboard().readItems(maxBytes: ClipboardSyncService.maxPayloadBytes).nilIfEmpty else {
            // On iOS, reading another app's copy needs the "Paste from Other Apps" permission. Without it
            // (or when the clipboard is empty) nothing is read, so say so instead of failing silently.
            clipboardNotice = "Could not read the clipboard. If iOS asked for permission to paste from another app, allow it. Otherwise go to Settings > ScreenForge > Paste from Other Apps and choose Allow."
            return
        }
        connection.sendClipboard(ClipboardData(items: data))
        clipboardNotice = "Clipboard sent. Press ⌘V on the Mac to paste it."
    }
}

extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
