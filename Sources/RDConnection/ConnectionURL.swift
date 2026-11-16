import Foundation

/// Remote access protocols. Only VNC is implemented in the MVP; the others are part of the
/// abstraction so URLs, saved connections and UI already handle them.
public enum RemoteProtocolKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case vnc
    case rdp
    case ssh
    /// Reserved for a future optimized ScreenForge protocol (optional agent).
    case screenforge

    public var id: String { rawValue }

    public var defaultPort: UInt16 {
        switch self {
        case .vnc: 5900
        case .rdp: 3389
        case .ssh: 22
        case .screenforge: 7390
        }
    }

    public var displayName: String {
        switch self {
        case .vnc: "VNC"
        case .rdp: "RDP"
        case .ssh: "SSH"
        case .screenforge: "ScreenForge"
        }
    }

    /// Whether this build can connect with this protocol.
    public var isAvailable: Bool { self == .vnc || self == .screenforge }
}

public enum ConnectionURLError: Error, LocalizedError, Equatable {
    case empty
    case invalid
    case unsupportedScheme(String)
    case missingHost
    case invalidPort

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter an address such as vnc://192.168.1.10"
        case .invalid: "That doesn't look like a valid address."
        case let .unsupportedScheme(s): "“\(s)://” isn't supported. Use vnc://, rdp:// or ssh://."
        case .missingHost: "The address is missing a host name or IP address."
        case .invalidPort: "The port must be a number between 1 and 65535."
        }
    }
}

/// A parsed connection address such as `vnc://alice@100.64.10.20:5900?quality=high`.
///
/// A password embedded in the URL is kept only in memory (`transientPassword`) and is never part
/// of `Codable` output or `absoluteString` — saved connections store passwords in the Keychain.
public struct ConnectionURL: Hashable, Sendable, Codable {
    public var kind: RemoteProtocolKind
    public var host: String
    public var port: UInt16
    public var username: String?
    public var queryItems: [String: String]
    public var transientPassword: String?

    private enum CodingKeys: String, CodingKey { case kind, host, port, username, queryItems }

    public init(kind: RemoteProtocolKind, host: String, port: UInt16? = nil, username: String? = nil, queryItems: [String: String] = [:], transientPassword: String? = nil) {
        self.kind = kind
        self.host = host
        self.port = port ?? kind.defaultPort
        self.username = username
        self.queryItems = queryItems
        self.transientPassword = transientPassword
    }

    public static func == (lhs: ConnectionURL, rhs: ConnectionURL) -> Bool {
        lhs.kind == rhs.kind && lhs.host.lowercased() == rhs.host.lowercased() && lhs.port == rhs.port
            && lhs.username == rhs.username && lhs.queryItems == rhs.queryItems
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(host.lowercased())
        hasher.combine(port)
        hasher.combine(username)
    }

    /// Parses user input. Accepts full URLs (`vnc://host:5900`), bare hosts (`192.168.1.10`,
    /// `mac.local:5901`) which default to VNC, and bracketed IPv6 (`vnc://[fd7a::1]:5900`).
    public static func parse(_ input: String) throws -> ConnectionURL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ConnectionURLError.empty }
        guard !trimmed.contains(where: \.isWhitespace) else { throw ConnectionURLError.invalid }

        let text: String
        if let schemeEnd = trimmed.range(of: "://") {
            let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
            guard RemoteProtocolKind(rawValue: scheme) != nil else { throw ConnectionURLError.unsupportedScheme(scheme) }
            text = trimmed
        } else if trimmed.contains(":"), !trimmed.hasPrefix("["), trimmed.filter({ $0 == ":" }).count > 1 {
            // Bare IPv6 literal.
            text = "vnc://[\(trimmed)]"
        } else {
            text = "vnc://\(trimmed)"
        }

        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              let kind = RemoteProtocolKind(rawValue: scheme)
        else { throw ConnectionURLError.invalid }

        guard var host = components.percentEncodedHost, !host.isEmpty else { throw ConnectionURLError.missingHost }
        host = host.removingPercentEncoding ?? host
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }

        var port: UInt16?
        if let p = components.port {
            guard (1...65535).contains(p) else { throw ConnectionURLError.invalidPort }
            port = UInt16(p)
        }

        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }

        let user = components.user.flatMap { $0.isEmpty ? nil : $0 }
        let password = components.password.flatMap { $0.isEmpty ? nil : $0 }
        return ConnectionURL(kind: kind, host: host, port: port, username: user, queryItems: query, transientPassword: password)
    }

    /// Canonical URL string without any password.
    public var absoluteString: String {
        var components = URLComponents()
        components.scheme = kind.rawValue
        components.user = username
        components.host = host.contains(":") ? "[\(host)]" : host
        if port != kind.defaultPort { components.port = Int(port) }
        if !queryItems.isEmpty {
            components.queryItems = queryItems.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.string ?? "\(kind.rawValue)://\(host)"
    }

    /// Short display form, e.g. "VNC • 100.64.10.20".
    public var summary: String {
        let hostPart = port == kind.defaultPort ? host : "\(host):\(port)"
        return "\(kind.displayName) • \(hostPart)"
    }

    /// The traffic is carried inside Tailscale's WireGuard tunnel (CGNAT range or MagicDNS name).
    public var isTailscaleAddress: Bool {
        if host.lowercased().hasSuffix(".ts.net") { return true }
        if host.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true } // Tailscale IPv6 ULA
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1]) // 100.64.0.0/10
    }

    public var isLoopback: Bool {
        ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
    }
}
