import RDClient
import RDConnection
import RDRendering
import SwiftUI

/// Add / edit a saved connection. The password goes straight to the Keychain.
struct ConnectionEditorView: View {
    @EnvironmentObject private var library: ConnectionLibrary
    @Environment(\.dismiss) private var dismiss

    let connection: SavedConnection?

    @State private var name = ""
    @State private var kind: RemoteProtocolKind = .vnc
    @State private var host = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var hasStoredPassword = false
    @State private var scaling: ScalingMode = .fit
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("MacBook Pro"))
                    Picker("Protocol", selection: $kind) {
                        ForEach(RemoteProtocolKind.allCases) { k in
                            Text(Self.label(for: k)).tag(k)
                        }
                    }
                    TextField("Host", text: $host, prompt: Text("100.64.12.34"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    TextField("Port", text: $port, prompt: Text(String(kind.defaultPort)))
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
                Section {
                    TextField("User name", text: $username, prompt: Text("Optional"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    SecureField("Password", text: $password, prompt: Text(hasStoredPassword ? "●●●●●● (unchanged)" : "Optional"))
                } header: {
                    Text("Credentials")
                } footer: {
                    Text("Passwords are stored securely in the Keychain, never in the connection list. For a Mac, use your macOS user name and password.")
                }
                Section("Display") {
                    Picker("Scaling", selection: $scaling) {
                        ForEach(ScalingMode.allCases) { Text($0.title).tag($0) }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(connection == nil ? "Add Connection" : "Edit Connection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 460)
        #endif
        .onAppear(perform: load)
    }

    static func label(for kind: RemoteProtocolKind) -> String {
        switch kind {
        case .screenforge: "ScreenForge (H.264/HEVC, needs agent)"
        default: kind.isAvailable ? kind.displayName : "\(kind.displayName) (coming soon)"
        }
    }

    private func load() {
        guard let connection else { return }
        name = connection.name
        kind = connection.url.kind
        host = connection.url.host
        port = connection.url.port == connection.url.kind.defaultPort ? "" : String(connection.url.port)
        username = connection.url.username ?? ""
        hasStoredPassword = connection.credential != nil
        scaling = connection.scalingMode
    }

    private func save() {
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        var portValue: UInt16?
        if !trimmedPort.isEmpty {
            guard let p = UInt16(trimmedPort), p > 0 else {
                error = ConnectionURLError.invalidPort.localizedDescription
                return
            }
            portValue = p
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        // Validate the host through the same parser Quick Connect uses.
        do {
            _ = try ConnectionURL.parse("\(kind.rawValue)://\(trimmedHost.contains(":") ? "[\(trimmedHost)]" : trimmedHost)")
        } catch {
            self.error = error.localizedDescription
            return
        }
        let url = ConnectionURL(
            kind: kind,
            host: trimmedHost,
            port: portValue,
            username: username.isEmpty ? nil : username
        )
        var record = connection ?? SavedConnection(name: "", url: url)
        record.name = name.isEmpty ? trimmedHost : name
        record.url = url
        record.scalingMode = scaling
        library.save(record, password: password.isEmpty ? nil : password)
        dismiss()
    }
}
