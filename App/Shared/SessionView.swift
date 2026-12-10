import RDClient
import RDConnection
import RDInput
import RDRendering
import SwiftUI

/// Full-screen remote desktop with a minimal, auto-hiding control surface.
struct SessionView: View {
    @ObservedObject var session: SessionController
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: ClientSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var controlsVisible = true
    @State private var showKeyboard = false
    @State private var showInfo = false
    @State private var hideTask: Task<Void, Never>?
    #if os(iOS)
    @State private var desktopFrame = CGRect.zero
    @State private var topBarFrame = CGRect.zero
    @State private var bottomBarsFrame = CGRect.zero
    #endif

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if os(macOS)
            if let renderer = session.renderer {
                desktop(renderer)
            }
            statusOverlay
            performanceHUD
            #else
            iOSLayout
            #endif
        }
        #if os(macOS)
        .navigationTitle(session.title)
        .navigationSubtitle(session.url.summary)
        .toolbar { macToolbar }
        .onDisappear { model.endSession(id: session.id) }
        #else
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(.hidden)
        .onAppear { scheduleHide() }
        #endif
        .sheet(isPresented: credentialsPromptBinding) {
            CredentialsPrompt(session: session)
                .environmentObject(model)
        }
        .sheet(isPresented: $showInfo) {
            ConnectionInfoView(session: session)
        }
        .alert(
            "Pair with \(session.pendingPairing?.name ?? session.title)?",
            isPresented: Binding(
                get: { session.pendingPairing != nil },
                set: { if !$0, session.pendingPairing != nil { session.resolvePairing(false) } }
            )
        ) {
            Button("Cancel", role: .cancel) { session.resolvePairing(false) }
            Button("Codes Match") { session.resolvePairing(true) }
        } message: {
            if let pairing = session.pendingPairing {
                Text("Check that the agent on the computer shows the same code, then approve it there too.\n\n\(pairing.code)\n\nFingerprint \(pairing.fingerprint)")
            }
        }
        .onChange(of: settings.clipboardSync) { _, enabled in session.clipboardSyncEnabled = enabled }
        .alert(
            "Clipboard",
            isPresented: Binding(
                get: { session.clipboardNotice != nil },
                set: { if !$0 { session.clipboardNotice = nil } }
            )
        ) {
            Button("OK", role: .cancel) { session.clipboardNotice = nil }
        } message: {
            Text(session.clipboardNotice ?? "")
        }
    }

    @ViewBuilder
    private var performanceHUD: some View {
        if settings.showPerformanceHUD, session.state == .connected {
            PerformanceHUD(stats: session.stats)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func desktop(_ renderer: MetalRenderer) -> some View {
        #if os(macOS)
        RemoteDesktopView(session: session, renderer: renderer, forwardAppShortcuts: settings.forwardAppShortcuts)
        #else
        RemoteDesktopView(
            session: session,
            renderer: renderer,
            mode: settings.touchInputMode,
            showsKeyboard: showKeyboard,
            obscuredTop: obscuredTop,
            obscuredBottom: obscuredBottom
        )
        #endif
    }

    private var credentialsPromptBinding: Binding<Bool> {
        Binding(
            get: { if case .needsCredentials = session.state { return true } else { return false } },
            set: { presented in
                if !presented, case .needsCredentials = session.state { close() }
            }
        )
    }

    private func close() {
        model.endSession(id: session.id)
        dismiss()
    }

    // MARK: Status

    @ViewBuilder
    private var statusOverlay: some View {
        switch session.state {
        case .idle, .connecting:
            StatusCard(symbol: "network", title: "Connecting to \(session.title)…", detail: session.url.summary, progress: nil) {
                Button("Cancel", action: close)
            }
        case let .reconnecting(attempt, maxAttempts):
            StatusCard(
                symbol: "wifi.exclamationmark",
                title: "Connection interrupted",
                detail: "Reconnecting… (attempt \(attempt) of \(maxAttempts))",
                progress: Double(attempt) / Double(maxAttempts)
            ) {
                Button("Disconnect", action: close)
            }
        case let .failed(message):
            StatusCard(symbol: "exclamationmark.triangle", title: "Couldn't connect", detail: message, progress: nil) {
                HStack {
                    Button("Close", action: close)
                    Button("Try Again") { session.retry() }.buttonStyle(.borderedProminent)
                }
            }
        case .disconnected:
            StatusCard(symbol: "powerplug", title: "Disconnected", detail: nil, progress: nil) {
                HStack {
                    Button("Close", action: close)
                    Button("Reconnect") { session.retry() }.buttonStyle(.borderedProminent)
                }
            }
        case .connected, .needsCredentials:
            EmptyView()
        }
    }

    // MARK: macOS toolbar

    #if os(macOS)
    @ToolbarContentBuilder
    private var macToolbar: some ToolbarContent {
        ToolbarItemGroup {
            EncryptionBadge(encrypted: session.isEncrypted)
            Picker("Scaling", selection: $session.scalingMode) {
                ForEach(ScalingMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .help("Scaling")
            Button("Send Clipboard", systemImage: "doc.on.clipboard") { session.sendClipboardNow() }
                .help("Send this Mac's clipboard to the remote computer")
            Toggle(isOn: $settings.showPerformanceHUD) { Label("Performance", systemImage: "gauge.with.dots.needle.33percent") }
                .help("Show performance statistics")
            Button("Info", systemImage: "info.circle") { showInfo = true }
            Button("Disconnect", systemImage: "xmark.circle") { close() }
                .keyboardShortcut(.escape, modifiers: [.command, .option, .control])
        }
    }
    #endif

    // MARK: iOS controls

    #if os(iOS)
    /// The remote desktop fills the whole screen (keyboard area included) and the bars float on top.
    /// The bars' measured frames tell the desktop how much of its top and bottom is covered, and it fits
    /// and clamps the image to the uncovered part: when zoomed, the bottom of the remote screen can
    /// always be dragged up to sit just above the bars and the keyboard.
    private var iOSLayout: some View {
        ZStack {
            ZStack {
                if let renderer = session.renderer {
                    desktop(renderer)
                }
                statusOverlay
                performanceHUD
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .reportGlobalFrame($desktopFrame)
            .ignoresSafeArea()

            VStack(spacing: 0) {
                if controlsVisible {
                    topBar
                        .reportGlobalFrame($topBarFrame)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    if showKeyboard {
                        ModifierBar(session: session)
                    }
                    if controlsVisible {
                        bottomBar
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    } else {
                        revealButton
                    }
                }
                .reportGlobalFrame($bottomBarsFrame)
            }
            .ignoresSafeArea(edges: controlsVisible ? [] : [.top])
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: controlsVisible)
        .buttonStyle(.plain)
    }

    /// Points of the desktop covered by the top bar.
    private var obscuredTop: CGFloat {
        guard controlsVisible, topBarFrame != .zero, desktopFrame != .zero else { return 0 }
        return max(topBarFrame.maxY - desktopFrame.minY, 0)
    }

    /// Points of the desktop covered by the bottom bars and the keyboard below them.
    private var obscuredBottom: CGFloat {
        guard bottomBarsFrame != .zero, desktopFrame != .zero else { return 0 }
        return max(desktopFrame.maxY - bottomBarsFrame.minY, 0)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { close() } label: {
                Label("Disconnect", systemImage: "chevron.backward")
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(session.title).font(.headline).lineLimit(1)
                Text(session.url.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            EncryptionBadge(encrypted: session.isEncrypted)
            Menu {
                Toggle("Performance HUD", isOn: $settings.showPerformanceHUD)
                Toggle("Sync Clipboard", isOn: $settings.clipboardSync)
                Button("Send Clipboard", systemImage: "doc.on.clipboard") { session.sendClipboardNow() }
                Button("Connection Info", systemImage: "info.circle") { showInfo = true }
                Button("Disconnect", systemImage: "xmark", role: .destructive) { close() }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var revealButton: some View {
        Button { reveal() } label: {
            Image(systemName: "chevron.compact.up")
                .font(.title2.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .accessibilityLabel("Show controls")
        .padding(.bottom, 6)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            barButton(settings.touchInputMode.title, symbol: settings.touchInputMode.symbolName) {
                settings.touchInputMode = settings.touchInputMode == .touch ? .trackpad : .touch
            }
            barButton("Keyboard", symbol: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                showKeyboard.toggle()
            }
            Menu {
                Picker("Scaling", selection: $session.scalingMode) {
                    ForEach(ScalingMode.allCases) { Text($0.title).tag($0) }
                }
                if session.screens.count > 1 {
                    Section("Displays") {
                        ForEach(session.screens) { s in Text("Display \(s.id) — \(s.width)×\(s.height)") }
                    }
                }
            } label: {
                barLabel("Display", symbol: "display")
            }
            .frame(maxWidth: .infinity)
            barButton("Clipboard", symbol: "doc.on.clipboard") { session.sendClipboardNow() }
            barButton("Hide", symbol: "chevron.compact.down") { controlsVisible = false }
        }
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    private func barButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleHide()
        } label: {
            barLabel(title, symbol: symbol)
        }
        .frame(maxWidth: .infinity)
    }

    private func barLabel(_ title: String, symbol: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.title3)
            Text(title).font(.caption2)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func reveal() {
        controlsVisible = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard settings.autoHideToolbar else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled, session.state == .connected, !showKeyboard { controlsVisible = false }
        }
    }
    #endif
}

// MARK: - Components

struct StatusCard<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String?
    let progress: Double?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if let progress {
                ProgressView(value: progress).frame(width: 200)
            } else if detail == nil || title.hasSuffix("…") {
                ProgressView()
            }
            actions().padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

struct EncryptionBadge: View {
    let encrypted: Bool

    var body: some View {
        Label(encrypted ? "Encrypted" : "Not encrypted", systemImage: encrypted ? "lock.fill" : "lock.open")
            .labelStyle(.iconOnly)
            .foregroundStyle(encrypted ? Color.green : Color.orange)
            .help(encrypted ? "Traffic is inside an encrypted tunnel (Tailscale) or local to this device."
                : "VNC does not encrypt the session. Use Tailscale or a VPN on untrusted networks.")
            .accessibilityLabel(encrypted ? "Connection encrypted" : "Connection not encrypted")
    }
}

struct PerformanceHUD: View {
    let stats: SessionStats

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row("FPS", String(format: "%.0f", stats.fps))
            row("Latency", stats.latencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
            row("Bandwidth", String(format: "%.1f Mbps", stats.bandwidthMbps))
            row("Network", stats.networkMs.map { String(format: "%.1f ms", $0) } ?? "—")
            row("Decode", stats.decodeMs.map { String(format: "%.1f ms", $0) } ?? "—")
            row("Metal render", stats.renderMs.map { String(format: "%.2f ms", $0) } ?? "—")
            row("Resolution", "\(stats.width)×\(stats.height)")
            row("Protocol", "\(stats.protocolName) · \(stats.encoding)")
        }
        .font(.caption.monospaced())
        .padding(10)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.white.opacity(0.7))
            Spacer(minLength: 16)
            Text(value)
        }
        .frame(width: 210)
    }
}

#if os(iOS)
/// Sticky modifiers and keys missing from the iOS keyboard.
struct ModifierBar: View {
    @ObservedObject var session: SessionController

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                modifier("⌘", .command, "Command")
                modifier("⌥", .option, "Option")
                modifier("⌃", .control, "Control")
                modifier("⇧", .shift, "Shift")
                key("esc", HIDUsage.escape, "Escape")
                key("tab", HIDUsage.tab, "Tab")
                key("←", 0x50, "Left arrow")
                key("↑", 0x52, "Up arrow")
                key("↓", 0x51, "Down arrow")
                key("→", 0x4F, "Right arrow")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial)
    }

    private func modifier(_ title: String, _ flag: ModifierFlags, _ name: String) -> some View {
        let on = session.latchedModifiers.contains(flag)
        return Button(title) { session.toggleLatchedModifier(flag) }
            .font(.title3)
            .frame(minWidth: 44, minHeight: 36)
            .background(on ? Color.accentColor : Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(on ? .white : .primary)
            .accessibilityLabel(name)
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func key(_ title: String, _ usage: UInt16, _ name: String) -> some View {
        Button(title) { session.tapKey(usage: usage) }
            .font(.body.weight(.medium))
            .frame(minWidth: 44, minHeight: 36)
            .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel(name)
    }
}
#endif

/// Asks for a user name / password when the server requires one.
struct CredentialsPrompt: View {
    @ObservedObject var session: SessionController
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true

    private var requirement: CredentialRequirement {
        if case let .needsCredentials(r, _) = session.state { return r }
        return .password
    }

    private var message: String? {
        if case let .needsCredentials(_, m) = session.state { return m }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if requirement == .usernameAndPassword {
                        TextField("User name", text: $username)
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .onSubmit(submit)
                    Toggle("Remember in Keychain", isOn: $remember)
                } header: {
                    Text("Sign in to \(session.title)")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let message { Text(message).foregroundStyle(.red) }
                        if requirement == .usernameAndPassword {
                            Text("For a Mac, use the user name and password of an account on that Mac.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Authentication")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: submit).disabled(password.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 280)
        #endif
        .onAppear { username = session.url.username ?? "" }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        model.rememberPassword[session.id] = remember
        session.submitCredentials(username: username, password: password)
    }
}

struct ConnectionInfoView: View {
    @ObservedObject var session: SessionController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Computer", value: session.desktopName ?? session.title)
                LabeledContent("Address", value: session.url.absoluteString)
                LabeledContent("Protocol", value: session.url.kind.displayName)
                LabeledContent("Resolution", value: "\(Int(session.desktopSize.width))×\(Int(session.desktopSize.height))")
                LabeledContent("Encoding", value: session.stats.encoding)
                Section("Security") {
                    if session.isEncrypted {
                        Label("Traffic is carried inside an encrypted tunnel.", systemImage: "lock.fill")
                    } else {
                        Label("VNC doesn't encrypt screen contents or keystrokes. Connect through Tailscale or a VPN when you're not on a trusted network.", systemImage: "lock.open")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connection Info")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }
}

extension View {
    /// Writes this view's frame in global (screen) coordinates into `frame` whenever it changes.
    func reportGlobalFrame(_ frame: Binding<CGRect>) -> some View {
        background(
            GeometryReader { proxy in
                let rect = proxy.frame(in: .global)
                Color.clear
                    .onAppear { frame.wrappedValue = rect }
                    .onChange(of: rect) { _, new in frame.wrappedValue = new }
            }
        )
    }
}
