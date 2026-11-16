import Combine
import Foundation
import RDClient
import RDConnection
import RDCore

/// App-wide state and the composition root (dependency injection happens here).
@MainActor
final class AppModel: ObservableObject {
    let library: ConnectionLibrary
    let settings: ClientSettings
    let discovery = DiscoveryModel()

    /// Sessions by id (macOS: one window per session; iOS: one full-screen session).
    @Published private(set) var sessions: [UUID: SessionController] = [:]
    @Published var presentedSessionID: UUID?
    /// Per-session choice from the credentials prompt.
    var rememberPassword: [UUID: Bool] = [:]

    init() {
        let storage: any ConnectionStorage
        do {
            storage = try FileConnectionStorage.default()
        } catch {
            Log("app").error("Falling back to in-memory storage: \(error.localizedDescription)")
            storage = MemoryConnectionStorage()
        }
        library = ConnectionLibrary(storage: storage, credentials: KeychainCredentialStore())
        settings = ClientSettings()
    }

    func session(id: UUID) -> SessionController? { sessions[id] }

    /// Starts a session for a saved connection or an ad-hoc URL. Returns its id.
    @discardableResult
    func startSession(url: ConnectionURL, saved: SavedConnection? = nil) -> UUID {
        let saved = saved ?? library.connection(matching: url)
        var credentials = saved.map(library.storedCredentials(for:)) ?? ConnectionCredentials()
        if credentials.username == nil { credentials.username = url.username }
        if let urlPassword = url.transientPassword { credentials.password = urlPassword }

        let session = SessionController(
            url: url,
            title: saved?.name ?? url.host,
            credentials: credentials,
            savedConnectionID: saved?.id,
            scalingMode: saved?.scalingMode ?? settings.defaultScalingMode,
            clipboardSync: settings.clipboardSync
        )
        session.autoReconnect = settings.autoReconnect
        session.pictureQuality = settings.pictureQuality
        let id = session.id
        var savedID = saved?.id

        session.onConnected = { [weak self, weak session] in
            guard let self, let session else { return }
            if let savedID {
                library.markConnected(id: savedID)
            } else {
                // Quick Connect: remember the computer so it appears under My Computers / Recent.
                var record = SavedConnection(name: session.desktopName ?? url.host, url: url, scalingMode: session.scalingMode)
                record.url.transientPassword = nil
                record.lastConnected = Date()
                savedID = library.save(record).id
            }
        }
        session.onCredentialsAccepted = { [weak self] creds in
            guard let self, rememberPassword[id] ?? true, let savedID, var record = library.connection(id: savedID) else { return }
            if let user = creds.username, !user.isEmpty { record.url.username = user }
            library.save(record, password: creds.password ?? "")
        }
        sessions[id] = session
        session.connect()
        return id
    }

    func endSession(id: UUID) {
        sessions[id]?.disconnect()
        sessions[id] = nil
        rememberPassword[id] = nil
        if presentedSessionID == id { presentedSessionID = nil }
    }
}
