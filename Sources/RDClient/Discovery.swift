import Combine
import Foundation
import Network
import RDCore
import RDTransport

/// Live list of agents advertised on the local network.
@MainActor
public final class DiscoveryModel: ObservableObject {
    @Published public private(set) var services: [DiscoveredService] = []
    @Published public private(set) var isBrowsing = false
    private var browser: ServiceBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let browser = ServiceBrowser()
        browser.start { [weak self] services in
            Task { @MainActor in self?.services = services }
        }
        self.browser = browser
        isBrowsing = true
    }

    public func stop() {
        browser?.stop()
        browser = nil
        isBrowsing = false
    }

    /// The advertised service for a saved computer, if it is currently on the network.
    public func service(for computer: ComputerRecord) -> DiscoveredService? {
        if let id = computer.deviceID, let match = services.first(where: { $0.txt["id"] == id }) { return match }
        return services.first { $0.target == computer.target }
    }
}

/// Cheap TCP reachability check for manually-added hosts (no handshake, no data sent).
public enum ReachabilityProbe {
    public static func isReachable(_ target: ConnectionTarget, timeout: TimeInterval = 2) async -> Bool {
        let transport = NetworkFrameTransport(target: target)
        defer { transport.close() }
        do {
            try await transport.start(timeout: timeout)
            return true
        } catch {
            return false
        }
    }
}

/// Observes network path changes so reconnection can retry the moment connectivity returns.
final class PathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var generation = 0
    private var satisfied = true

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            lock.withLock {
                let nowSatisfied = path.status == .satisfied
                if nowSatisfied != satisfied || nowSatisfied { generation += 1 }
                satisfied = nowSatisfied
            }
        }
        monitor.start(queue: DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).path"))
    }

    deinit { monitor.cancel() }

    var isSatisfied: Bool { lock.withLock { satisfied } }
    var currentGeneration: Int { lock.withLock { generation } }

    /// Sleeps up to `seconds`, returning early if the network path changes to satisfied.
    func wait(seconds: TimeInterval) async {
        let start = currentGeneration
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if currentGeneration != start, isSatisfied { return }
        }
    }
}
