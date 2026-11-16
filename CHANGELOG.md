# Changelog

## [Unreleased] — 0.1.0

### Added
- VNC client engine (RFB 3.3–3.8, Apple 3.889) with None, VNC password and Apple Remote Desktop authentication.
- ZRLE, Hextile, Zlib, RRE, CopyRect and Raw encodings; DesktopSize / ExtendedDesktopSize / LastRect.
- Metal renderer: zero-copy IOSurface textures, dirty-rect updates, Fit/Fill/1:1, pinch zoom & pan, bicubic magnification.
- macOS and iOS apps: Quick Connect, `vnc://` links, saved connections with Keychain passwords,
  Bonjour discovery, auto-reconnect, clipboard sync, performance HUD, diagnostic export.
- iOS Touch and Trackpad input modes, hardware keyboard, modifier bar.
- `vnc-probe` CLI and `scripts/demo_vnc_server.py`.
- 50 unit/integration tests, including an end-to-end session against an in-process RFB server.

### Notes
- An earlier agent-based prototype (custom protocol + H.264/HEVC) is kept on the branch
  `experimental/screenforge-protocol` for the future `screenforge://` protocol.
