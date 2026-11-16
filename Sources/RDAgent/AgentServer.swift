import RDInput
import Foundation
import os
import RDCore
import RDProtocol
import RDSecurity
import RDTransport

/// Accepts connections, authenticates them, and runs at most one active session.
public final class AgentServer: @unchecked Sendable {
    public let configuration: AgentConfiguration
    public let identity: DeviceIdentity
    private let trustStore: any TrustStore
    private let approver: any PairingApprover
    private let dependencies: AgentDependencies
    private let log = Log("agent")

    private var listener: NetworkListener?
    private var acceptTask: Task<Void, Never>?
    private let sessionLock = NSLock()
    private var activeSession: AgentSession?

    public init(
        configuration: AgentConfiguration,
        identity: DeviceIdentity,
        trustStore: any TrustStore,
        approver: any PairingApprover,
        dependencies: AgentDependencies
    ) {
        self.configuration = configuration
        self.identity = identity
        self.trustStore = trustStore
        self.approver = approver
        self.dependencies = dependencies
    }

    /// Starts listening (and advertising). Returns the bound TCP port.
    @discardableResult
    public func start() async throws -> UInt16 {
        let advertisement: NetworkListener.Advertisement? = configuration.advertise
            ? NetworkListener.Advertisement(serviceName: configuration.serviceName, txt: txtRecord())
            : nil
        let listener = try NetworkListener(port: configuration.port, advertisement: advertisement)
        let port = try await listener.start()
        self.listener = listener
        acceptTask = Task { [weak self] in
            for await transport in listener.connections {
                guard let self else { break }
                Task { await self.handle(transport) }
            }
        }
        log.info("Listening on port \(port)\(configuration.advertise ? " as \"\(configuration.serviceName)\"" : "")")
        return port
    }

    public func stop() {
        acceptTask?.cancel()
        listener?.stop()
        let session = sessionLock.withLock { () -> AgentSession? in
            defer { activeSession = nil }
            return activeSession
        }
        session?.terminate(reason: .shuttingDown, message: "Agent is shutting down")
    }

    private func txtRecord() -> [String: String] {
        var txt: [String: String] = [
            ProtocolConstants.TXTKey.deviceID: identity.deviceID,
            ProtocolConstants.TXTKey.name: identity.name,
            ProtocolConstants.TXTKey.protocolVersion: String(ProtocolConstants.version),
            ProtocolConstants.TXTKey.hostname: ProcessInfo.processInfo.hostName,
        ]
        #if os(macOS)
        txt[ProtocolConstants.TXTKey.os] = "macOS"
        if let model = Self.hardwareModel() { txt[ProtocolConstants.TXTKey.model] = model }
        #elseif os(Linux)
        txt[ProtocolConstants.TXTKey.os] = "Linux"
        #endif
        return txt
    }

    #if os(macOS)
    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
    #endif

    private func handle(_ transport: NetworkFrameTransport) async {
        do {
            try await transport.start(timeout: 10)
            let handshake = ServerHandshake(
                identity: identity,
                trustStore: trustStore,
                capabilities: configuration.capabilities,
                approver: approver
            )
            let connection = try await handshake.perform(over: transport)
            let session = AgentSession(connection: connection, config: configuration, dependencies: dependencies)
            let previous = sessionLock.withLock { () -> AgentSession? in
                defer { activeSession = session }
                return activeSession
            }
            if let previous {
                log.info("New session from \(connection.peer.name) supersedes \(previous.connection.peer.name)")
                previous.terminate(reason: .superseded, message: "Another device connected")
            }
            await session.run()
            sessionLock.withLock {
                if activeSession === session { activeSession = nil }
            }
        } catch {
            log.warning("Connection from \(transport.remoteDescription) failed: \(error.localizedDescription)")
            transport.close()
        }
    }
}
