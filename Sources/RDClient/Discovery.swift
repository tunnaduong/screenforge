import Combine
import Foundation
import Network
import RDConnection
import RDCore

/// A remote-desktop service advertised on the local network: a VNC server (macOS Screen Sharing,
/// many Linux servers) or a ScreenForge agent.
public struct DiscoveredServer: Identifiable, Hashable, Sendable {
    public var id: String { "\(type)/\(name)" }
    public let name: String
    public let type: String
    public let domain: String

    public var kind: RemoteProtocolKind {
        type.hasPrefix(Brand.bonjourServiceType) ? .screenforge : .vnc
    }
}

/// Browses Bonjour for `_rfb._tcp` (VNC) and ScreenForge agents.
@MainActor
public final class DiscoveryModel: ObservableObject {
    public static let serviceTypes = ["_rfb._tcp", Brand.bonjourServiceType]

    @Published public private(set) var servers: [DiscoveredServer] = []
    private var browsers: [NWBrowser] = []
    private var resultsByType: [String: [DiscoveredServer]] = [:]
    private let log = Log("discovery")

    public init() {}

    public func start() {
        guard browsers.isEmpty else { return }
        for serviceType in Self.serviceTypes {
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.compactMap { result -> DiscoveredServer? in
                    guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                    return DiscoveredServer(name: name, type: type, domain: domain)
                }
                Task { @MainActor in self?.update(serviceType, found) }
            }
            browser.stateUpdateHandler = { [log] state in
                if case let .failed(error) = state { log.warning("Bonjour browsing failed: \(error)") }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    private func update(_ serviceType: String, _ found: [DiscoveredServer]) {
        resultsByType[serviceType] = found
        // ScreenForge agents first (faster), then VNC; alphabetical within each.
        servers = resultsByType.values.flatMap { $0 }.sorted {
            if $0.kind != $1.kind { return $0.kind == .screenforge }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public func stop() {
        browsers.forEach { $0.cancel() }
        browsers = []
        resultsByType = [:]
    }

    /// Resolves a Bonjour service to a connectable `vnc://host:port` URL by opening (and closing)
    /// a TCP connection to it — no data is exchanged.
    public static func resolve(_ server: DiscoveredServer) async throws -> ConnectionURL {
        let stream = TCPStream(endpoint: .service(name: server.name, type: server.type, domain: server.domain, interface: nil))
        defer { stream.close() }
        try await stream.open(timeout: 5)
        guard let host = stream.remoteAddress else { throw ConnectionError.connectionFailed("Could not resolve \(server.name)") }
        return ConnectionURL(kind: server.kind, host: host, port: stream.remotePort ?? server.kind.defaultPort)
    }
}
