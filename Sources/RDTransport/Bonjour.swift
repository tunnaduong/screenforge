import Foundation
import Network
import os
import RDCore

// MARK: - Listener (agent side)

/// Accepts incoming TCP connections and advertises the agent over Bonjour.
public final class NetworkListener: @unchecked Sendable {
    public struct Advertisement: Sendable {
        public var serviceName: String
        public var txt: [String: String]
        public init(serviceName: String, txt: [String: String]) {
            self.serviceName = serviceName
            self.txt = txt
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).listener")
    private let log = Log("listener")
    private let ready = OneShot<UInt16>()

    public let connections: AsyncStream<NetworkFrameTransport>
    private let connectionsContinuation: AsyncStream<NetworkFrameTransport>.Continuation

    /// - Parameters:
    ///   - port: TCP port, or 0 for any free port.
    ///   - advertisement: Bonjour record, or nil to listen without advertising.
    public init(port: UInt16, advertisement: Advertisement?) throws {
        let params = NetworkParameters.tcp()
        params.allowLocalEndpointReuse = true
        if port == 0 {
            listener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw TransportError.connectionFailed("invalid port") }
            listener = try NWListener(using: params, on: nwPort)
        }
        if let advertisement {
            var record = NWTXTRecord()
            for (k, v) in advertisement.txt { record[k] = v }
            listener.service = NWListener.Service(
                name: advertisement.serviceName,
                type: Brand.bonjourServiceType,
                domain: nil,
                txtRecord: record
            )
        }
        (connections, connectionsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    /// Starts listening; returns the bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready.resolve(.success(self.listener.port?.rawValue ?? 0))
            case let .failed(error):
                self.log.error("Listener failed: \(error)")
                self.ready.resolve(.failure(TransportError.connectionFailed(error.localizedDescription)))
                self.connectionsContinuation.finish()
            case .cancelled:
                self.ready.resolve(.failure(TransportError.closed))
                self.connectionsContinuation.finish()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.log.info("Incoming connection from \(connection.endpoint)")
            self.connectionsContinuation.yield(NetworkFrameTransport(connection: connection))
        }
        listener.start(queue: queue)
        return try await ready.value()
    }

    public func stop() {
        listener.cancel()
    }
}

// MARK: - Browser (client side)

public struct DiscoveredService: Sendable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let type: String
    public let domain: String
    public let txt: [String: String]

    public var target: ConnectionTarget { .bonjour(name: name, type: type, domain: domain) }
}

/// Browses the local network for agents.
public final class ServiceBrowser: @unchecked Sendable {
    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).browser")
    private let log = Log("discovery")

    public init(serviceType: String = Brand.bonjourServiceType) {
        let params = NWParameters()
        params.includePeerToPeer = true
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: params)
    }

    /// Starts browsing. `onChange` receives the full current result set on every change.
    public func start(onChange: @escaping @Sendable ([DiscoveredService]) -> Void) {
        browser.stateUpdateHandler = { [log] state in
            if case let .failed(error) = state { log.error("Browser failed: \(error)") }
            if case let .waiting(error) = state { log.warning("Browser waiting: \(error)") }
        }
        browser.browseResultsChangedHandler = { results, _ in
            let services: [DiscoveredService] = results.compactMap { result in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                var txt: [String: String] = [:]
                if case let .bonjour(record) = result.metadata {
                    for (key, entry) in record {
                        if case let .string(value) = entry { txt[key] = value }
                    }
                }
                return DiscoveredService(name: name, type: type, domain: domain, txt: txt)
            }
            onChange(services.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
        }
        browser.start(queue: queue)
    }

    public func stop() {
        browser.cancel()
    }
}
