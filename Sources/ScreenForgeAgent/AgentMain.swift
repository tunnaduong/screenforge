import Foundation
import RDAgent
import RDCore
import RDSecurity

/// screenforge-agent: runs on the computer you want to control.
///
///     screenforge-agent [--name NAME] [--port 7390] [--fps 60] [--test-pattern] [--trust-new-devices]
///
/// The first time a client connects, a verification code is printed here. Approve only when the code
/// on the client matches. `--trust-new-devices` approves everyone without asking: testing only.
/// `--test-pattern` streams a generated picture instead of the screen (no permissions needed).
@main
struct ScreenForgeAgentMain {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0) // line-buffered even when redirected to a file
        LogConfiguration.mirrorToStderr = true
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") {
            print("""
            screenforge-agent [--name NAME] [--port 7390] [--fps 60] [--test-pattern] [--trust-new-devices]

              --name NAME          name shown to clients (default: this computer's name)
              --port PORT          TCP port to listen on (default: 7390)
              --fps N              maximum frame rate (default: 60)
              --test-pattern       stream a generated picture instead of the screen
              --trust-new-devices  approve every client without asking (testing only)
              --install-service    run in the background at every login (pairing is asked in a dialog)
              --uninstall-service  stop and remove the background service
            """)
            exit(0)
        }
        if arguments.contains("--uninstall-service") {
            ServiceInstaller.uninstall()
            exit(0)
        }
        if arguments.contains("--install-service") {
            do {
                try ServiceInstaller.install(extraArguments: arguments.filter { $0 != "--install-service" })
                exit(0)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }
        // Without a terminal (background service), pairing requests are shown as a dialog.
        let interactive = isatty(STDIN_FILENO) != 0
        // Opening the app (Finder, `open`, Homebrew's install) starts the installed background service
        // instead of running a second copy.
        if !interactive, arguments.isEmpty, ServiceInstaller.isInstalled, !ServiceInstaller.isRunningAsService {
            let status = ServiceInstaller.start()
            print(status == 0 ? "ScreenForge agent service started." : "Could not start the service (launchctl \(status)).")
            exit(status == 0 ? 0 : 1)
        }
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        let name = value("--name") ?? DeviceIdentity.defaultDeviceName
        let port = UInt16(value("--port") ?? "") ?? Brand.defaultPort
        let fps = Int(value("--fps") ?? "") ?? 60
        let testPattern = arguments.contains("--test-pattern")
        let trustNew = arguments.contains("--trust-new-devices")

        do {
            let directory = try AppPaths.supportDirectory(component: "Agent")
            let identity = try FileIdentityStore(url: directory.appendingPathComponent("identity.json"))
                .loadOrCreate(defaultName: name)
            let trust = FileTrustStore(url: directory.appendingPathComponent("trusted-devices.json"))

            if trustNew {
                print("WARNING: --trust-new-devices approves every client without asking. Use for testing only.")
            }
            if !testPattern {
                if !AgentPermissions.screenRecordingGranted {
                    AgentPermissions.requestScreenRecording()
                    print("Allow Screen Recording for this app in System Settings → Privacy & Security, then restart the agent.")
                }
                if !AgentPermissions.accessibilityGranted(prompt: true) {
                    print("Allow Accessibility for this app so the agent can move the pointer and type, then restart the agent.")
                }
                if !interactive { restartWhenPermissionsGranted() }
            }

            let approver: any PairingApprover = if trustNew {
                AutoApprover()
            } else if interactive {
                ConsolePairingApprover()
            } else {
                DialogPairingApprover()
            }
            let configuration = AgentConfiguration(
                port: port,
                serviceName: name,
                advertise: true,
                allowedCodecs: [.hevc, .h264],
                maxFrameRate: fps,
                enableInput: true
            )
            let server = AgentServer(
                configuration: configuration,
                identity: identity,
                trustStore: trust,
                approver: approver,
                dependencies: AgentDependencies.system(testPattern: testPattern)
            )
            let bound = try await server.start()
            print("ScreenForge agent “\(name)” is listening on port \(bound).")
            print("Connect from the app with screenforge://<this-computer-address>:\(bound)")
            print("Computer fingerprint: \(identity.fingerprint)")
            while true {
                try? await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
        } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }
    }

    /// Screen capture only works after a restart once permission is given. As a background service,
    /// exit when it is granted so launchd starts a fresh process that can capture.
    /// As a service, exit as soon as a missing permission is granted so launchd restarts
    /// a process that has it (macOS only applies Screen Recording and Accessibility at launch).
    private static func restartWhenPermissionsGranted() {
        let hadScreen = AgentPermissions.screenRecordingGranted
        let hadInput = AgentPermissions.accessibilityGranted(prompt: false)
        guard !hadScreen || !hadInput else { return }
        Task.detached {
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let screen = AgentPermissions.screenRecordingGranted
                let input = AgentPermissions.accessibilityGranted(prompt: false)
                if (screen && !hadScreen) || (input && !hadInput) {
                    print("Permission granted; restarting the agent.")
                    exit(0)
                }
            }
        }
    }
}
