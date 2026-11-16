import RDClient
import RDCore
import SwiftUI

@main
struct ScreenForgeApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        #if os(macOS)
        WindowGroup(Brand.displayName, id: "home") {
            HomeView()
                .environmentObject(model)
                .environmentObject(model.library)
                .environmentObject(model.settings)
                .environmentObject(model.discovery)
                .frame(minWidth: 560, minHeight: 480)
        }
        .defaultSize(width: 760, height: 620)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        WindowGroup("Remote Desktop", id: "session", for: UUID.self) { $sessionID in
            if let sessionID, let session = model.session(id: sessionID) {
                SessionView(session: session)
                    .environmentObject(model)
                    .environmentObject(model.settings)
                    .frame(minWidth: 480, minHeight: 320)
            } else {
                ContentUnavailableView("Session ended", systemImage: "display.trianglebadge.exclamationmark")
            }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView()
                .environmentObject(model.settings)
        }
        #else
        WindowGroup {
            HomeView()
                .environmentObject(model)
                .environmentObject(model.library)
                .environmentObject(model.settings)
                .environmentObject(model.discovery)
                .fullScreenCover(isPresented: Binding(
                    get: { model.presentedSessionID != nil },
                    set: { if !$0, let id = model.presentedSessionID { model.endSession(id: id) } }
                )) {
                    if let id = model.presentedSessionID, let session = model.session(id: id) {
                        SessionView(session: session)
                            .environmentObject(model)
                            .environmentObject(model.settings)
                    }
                }
        }
        #endif
    }
}
