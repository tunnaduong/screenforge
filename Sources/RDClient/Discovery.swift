import Combine
import Foundation
import Network
import RDConnection
import RDCore

/// A VNC server advertised on the local network (macOS Screen Sharing, many Linux servers).
public struct DiscoveredServer: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public let domain: String
}

/// Browses Bonjour for `_rfb._tcp` services.
@MainActor
public final class DiscoveryModel: ObservableObject {
    public static let serviceType = "_rfb._tcp"

    @Published public private(set) var servers: [DiscoveredServer] = []
    private var browser: NWBrowser?
    private let log = Log("discovery")

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let servers = results.compactMap { result -> DiscoveredServer? in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                return DiscoveredServer(name: name, type: type, domain: domain)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor in self?.servers = servers }
        }
        browser.stateUpdateHandler = { [log] state in
            if case let .failed(error) = state { log.warning("Bonjour browsing failed: \(error)") }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    /// Resolves a Bonjour service to a connectable `vnc://host:port` URL by opening (and closing)
    /// a TCP connection to it — no data is exchanged.
    public static func resolve(_ server: DiscoveredServer) async throws -> ConnectionURL {
        let stream = TCPStream(endpoint: .service(name: server.name, type: server.type, domain: server.domain, interface: nil))
        defer { stream.close() }
        try await stream.open(timeout: 5)
        guard let host = stream.remoteAddress else { throw ConnectionError.connectionFailed("Could not resolve \(server.name)") }
        return ConnectionURL(kind: .vnc, host: host, port: stream.remotePort ?? 5900)
    }
}
