import Foundation

/// Every user-visible product identifier lives here so the project can be renamed
/// without touching the architecture.
///
/// Wire-protocol constants (crypto domain-separation labels, message codes) are deliberately
/// **not** defined here — see `RDProtocol.ProtocolConstants`. Renaming the product must never
/// break compatibility between clients and agents.
public enum Brand {
    public static let displayName = "ScreenForge"
    public static let agentDisplayName = "ScreenForge Agent"
    public static let tagline = "Free & Open Source"
    public static let version = "0.1.0"
    public static let bundleIdentifierPrefix = "dev.screenforge"

    /// Bonjour service type advertised by agents and browsed by clients.
    public static let bonjourServiceType = "_screenforge._tcp"
    public static let defaultPort: UInt16 = 7390

    /// Folder name under `~/Library/Application Support`.
    public static let supportDirectoryName = "ScreenForge"

    public static let repositoryURL = URL(string: "https://github.com/screenforge/screenforge")
}

public enum AppPaths {
    /// Returns (and creates, with 0700 permissions) a per-component support directory.
    public static func supportDirectory(component: String) throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let url = base
            .appendingPathComponent(Brand.supportDirectoryName, isDirectory: true)
            .appendingPathComponent(component, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }
}
