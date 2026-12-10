import Foundation

/// Registers the agent as a per-user LaunchAgent: it starts at login, runs in the background and is
/// restarted by launchd if it exits. Used by the Homebrew cask after install.
enum ServiceInstaller {
    static let label = "dev.screenforge.agent"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ScreenForge/agent.log")
    }

    private static var domain: String { "gui/\(getuid())" }

    /// Path of this executable, resolved so the LaunchAgent keeps working however it was invoked.
    static var executablePath: String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    static func install(extraArguments: [String]) throws {
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executablePath] + extraArguments,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": logURL.path,
            "StandardErrorPath": logURL.path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        launchctl(["bootout", "\(domain)/\(label)"]) // ignore "not loaded"
        let status = launchctl(["bootstrap", domain, plistURL.path])
        guard status == 0 else {
            throw NSError(domain: "ScreenForgeAgent", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "launchctl bootstrap failed (\(status)). See \(logURL.path).",
            ])
        }
        print("ScreenForge agent is installed as a background service (\(label)).")
        print("It starts at login and restarts if it stops. Log: \(logURL.path)")
    }

    static func uninstall() {
        launchctl(["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        print("ScreenForge agent background service removed.")
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
