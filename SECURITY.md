# Security

## Reporting a vulnerability
Please don't open public issues for security problems. Use GitHub's private vulnerability reporting
on this repository. We aim to respond within 7 days.

## Model
- **No backend.** ScreenForge never sends data to its developers. There is no account, telemetry or relay.
- **Credentials** are stored only in the Apple Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
  Saved connections hold an opaque reference. Passwords embedded in URLs are kept in memory only.
- **Transport.** VNC/RFB does not encrypt the session. Apple Remote Desktop auth protects only the credentials,
  and classic VNC auth is a weak DES challenge. The app shows an open-lock badge unless the address is a
  Tailscale address or loopback. Recommended: Tailscale (WireGuard) or another VPN.
- **Untrusted servers.** All server input is bounds-checked: rectangles, run lengths, palette indices,
  message sizes. Malformed data ends the session.
- **Logging** never includes passwords, keys, clipboard contents or keystrokes. Diagnostic export
  contains only what is logged.
- **macOS app** is sandboxed with the outgoing-network entitlement only.
