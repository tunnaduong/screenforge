import RDClient
import RDCore
import RDRendering
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: ClientSettings
    @State private var exportedLog: URL?
    @State private var exportError: String?

    var body: some View {
        Form {
            Section("General") {
                Toggle("Reconnect automatically", isOn: $settings.autoReconnect)
                Picker("Picture quality", selection: $settings.pictureQuality) {
                    ForEach(PictureQuality.allCases) { Text($0.title).tag($0) }
                }
                Picker("Default scaling", selection: $settings.defaultScalingMode) {
                    ForEach(ScalingMode.allCases) { Text($0.title).tag($0) }
                }
                #if os(iOS)
                Toggle("Auto-hide toolbar", isOn: $settings.autoHideToolbar)
                #endif
            }
            Section {
                #if os(iOS)
                Picker("Touch input", selection: $settings.touchInputMode) {
                    ForEach(TouchInputMode.allCases) { Text($0.title).tag($0) }
                }
                #else
                Toggle("Send ⌘Q, ⌘W, ⌘H, ⌘M and ⌘, to the remote computer", isOn: $settings.forwardAppShortcuts)
                #endif
            } header: {
                Text("Input")
            } footer: {
                #if os(macOS)
                Text("When off, these shortcuts act on \(Brand.displayName) itself. Editing shortcuts such as ⌘C and ⌘V always go to the remote computer.")
                #else
                Text("Touch: tap where you want to click. Trackpad: drag to move the pointer, tap to click. Two fingers scroll; pinch to zoom.")
                #endif
            }
            Section {
                Toggle("Automatically sync clipboard", isOn: $settings.clipboardSync)
            } header: {
                Text("Clipboard")
            } footer: {
                Text("Clipboard contents are sent only to the computer you are connected to and are never logged. VNC servers usually support plain text only.")
            }
            Section("Developer") {
                Toggle("Show performance HUD", isOn: $settings.showPerformanceHUD)
                Toggle("Verbose logging", isOn: $settings.verboseLogging)
                Button("Export Diagnostic Log…", action: exportLog)
                if let exportedLog {
                    #if os(iOS)
                    ShareLink(item: exportedLog) { Label("Share log", systemImage: "square.and.arrow.up") }
                    #else
                    Text(exportedLog.path).font(.caption).textSelection(.enabled)
                    #endif
                }
                if let exportError { Text(exportError).foregroundStyle(.red) }
            }
            Section("About") {
                LabeledContent(Brand.displayName, value: "Version \(Brand.version)")
                Text("\(Brand.tagline). No account, no subscription, no cloud server — connect directly over your LAN or Tailscale.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
    }

    private func exportLog() {
        do {
            let dir = FileManager.default.temporaryDirectory
            exportedLog = try DiagnosticsLog.shared.export(to: dir)
            exportError = nil
            #if os(macOS)
            if let exportedLog { NSWorkspace.shared.activateFileViewerSelecting([exportedLog]) }
            #endif
        } catch {
            exportError = error.localizedDescription
        }
    }
}
