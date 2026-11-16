import RDInput
import Foundation
import RDCore
import RDSecurity

/// Interactive pairing approval on the agent's terminal.
/// Requests are serialized (one prompt at a time). Non-interactive agents deny by default.
public actor ConsolePairingApprover: PairingApprover {
    private let log = Log("pairing")

    public init() {}

    public func approve(_ request: PairingRequest) async -> Bool {
        guard isatty(STDIN_FILENO) != 0 else {
            log.warning("Pairing request from \(request.name) denied: agent is not running interactively")
            return false
        }
        let banner = """

        ┌──────────────────────────────────────────────────────────┐
          Pairing request from: \(request.name)
          Verification code:    \(request.code)
          Device fingerprint:   \(request.fingerprint)

          Make sure the same code is shown on the other device.
        └──────────────────────────────────────────────────────────┘
        Allow this device to control this computer? [y/N]:
        """
        FileHandle.standardOutput.write(Data(banner.utf8))
        let answer: String? = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: readLine(strippingNewline: true))
            }
        }
        let approved = ["y", "yes"].contains(answer?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
        log.info("Pairing with \(request.name) \(approved ? "approved" : "denied")")
        return approved
    }
}

#if os(macOS)
import ApplicationServices
import CoreGraphics

/// macOS privacy permissions the agent needs.
public enum AgentPermissions {
    public static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt (once) and returns the current state.
    @discardableResult
    public static func requestScreenRecording() -> Bool { CGRequestScreenCaptureAccess() }

    public static func accessibilityGranted(prompt: Bool) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}
#endif
