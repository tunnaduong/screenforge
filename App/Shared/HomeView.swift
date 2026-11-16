import RDClient
import RDConnection
import RDCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var library: ConnectionLibrary
    @EnvironmentObject private var discovery: DiscoveryModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var editing: SavedConnection?
    @State private var addingNew = false
    @State private var showSettings = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    QuickConnectCard { url in open(url: url, saved: nil) }

                    section("My Computers") {
                        if library.connections.isEmpty {
                            Text("Computers you connect to appear here. Enter an address above, or add one.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                                ForEach(library.connections) { connection in
                                    ComputerCard(connection: connection) {
                                        open(url: connection.url, saved: connection)
                                    }
                                    .contextMenu {
                                        Button("Edit…", systemImage: "pencil") { editing = connection }
                                        Button("Delete", systemImage: "trash", role: .destructive) { library.remove(id: connection.id) }
                                    }
                                }
                            }
                        }
                        Button {
                            addingNew = true
                        } label: {
                            Label("Add Connection", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .padding(.top, 4)
                    }

                    if !discovery.servers.isEmpty {
                        section("On This Network") {
                            ForEach(discovery.servers) { server in
                                NearbyRow(server: server) { url in open(url: url, saved: nil) } onError: { errorMessage = $0 }
                            }
                        }
                    }

                    TailscaleHint()
                }
                .padding(20)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(Brand.displayName)
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Connection", systemImage: "plus") { addingNew = true }
                }
            }
        }
        .sheet(isPresented: $addingNew) {
            ConnectionEditorView(connection: nil)
        }
        .sheet(item: $editing) { connection in
            ConnectionEditorView(connection: connection)
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView().environmentObject(model.settings) }
        }
        #endif
        .alert("Couldn't connect", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            discovery.start()
            #if DEBUG
            // Development hook for automated UI checks: `-sf-connect vnc://host:port`.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-sf-connect"), i + 1 < args.count, let url = try? ConnectionURL.parse(args[i + 1]) {
                open(url: url, saved: nil)
            }
            #endif
        }
        .onOpenURL { link in
            // Opening a vnc:// link (Safari, Shortcuts, QR codes) connects directly.
            do {
                open(url: try ConnectionURL.parse(link.absoluteString), saved: nil)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold))
            content()
        }
    }

    private func open(url: ConnectionURL, saved: SavedConnection?) {
        guard url.kind.isAvailable else {
            errorMessage = ConnectionError.unsupportedProtocol(url.kind).localizedDescription
            return
        }
        let id = model.startSession(url: url, saved: saved)
        #if os(macOS)
        openWindow(id: "session", value: id)
        #else
        model.presentedSessionID = id
        #endif
    }
}

// MARK: - Quick Connect

struct QuickConnectCard: View {
    var onConnect: (ConnectionURL) -> Void
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quick Connect").font(.title2.weight(.semibold))
            Text("Enter a URL to start a connection.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                TextField("vnc://, screenforge://, rdp://", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .focused($focused)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onSubmit(connect)
                    .accessibilityLabel("Connection address")
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func connect() {
        do {
            let url = try ConnectionURL.parse(text)
            error = nil
            onConnect(url)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Cards

struct ComputerCard: View {
    let connection: SavedConnection
    var onConnect: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: connection.symbolName)
                .font(.system(size: 28))
                .foregroundStyle(.tint)
                .frame(width: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(connection.name).font(.headline).lineLimit(1)
                Text(connection.url.summary)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if connection.url.isTailscaleAddress {
                    Label("Tailscale", systemImage: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Connect", action: onConnect)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                }
                .padding(.top, 6)
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Connect", onConnect)
    }
}

struct NearbyRow: View {
    let server: DiscoveredServer
    var onConnect: (ConnectionURL) -> Void
    var onError: (String) -> Void
    @State private var resolving = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(server.name).font(.body.weight(.medium))
                Text(server.kind == .screenforge ? "ScreenForge agent • H.264/HEVC" : "VNC • Screen Sharing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if resolving { ProgressView().controlSize(.small) }
            Button("Connect") {
                resolving = true
                Task {
                    defer { resolving = false }
                    do {
                        onConnect(try await DiscoveryModel.resolve(server))
                    } catch {
                        onError(error.localizedDescription)
                    }
                }
            }
            .disabled(resolving)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct TailscaleHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Connecting from anywhere", systemImage: "network")
                .font(.headline)
            Text("Install Tailscale on this device and the remote computer, then connect to its 100.x.x.x address — for example vnc://100.64.10.20. \(Brand.displayName) talks to the computer directly; there is no \(Brand.displayName) server or account.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
