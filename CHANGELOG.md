# Changelog

## [Unreleased] — 0.1.0

### ScreenForge agent (H.264/HEVC)
- `screenforge-agent`: ScreenCaptureKit capture → VideoToolbox HEVC/H.264 → encrypted stream, with input
  injection, adaptive bitrate and Bonjour advertising. Restored from the experimental branch.
- `screenforge://` connections in the app: pairing with a 6-digit code confirmed on both sides,
  pinned identities, hardware decode straight into the Metal renderer.
- Agents are discovered automatically next to VNC servers.
- Not yet: clipboard sync and remote pointer shape on the agent path.

### Performance
- Hot path (network buffer, decoders, renderer) is always compiled with optimization, even in Debug.
- ZRLE decoder rewritten on raw pointers with reused inflate buffers, decompressing straight from the
  socket buffer: full 1920×1080 frame in ~6 ms (was ~190 ms per update in Debug).
- Tight encoding with JPEG (~7.5 ms per 1080p frame), plus quality/compression pseudo-encodings and
  a Picture Quality setting.
- Update requests are pipelined (sent when an update arrives, not after decoding it).
- RFB Continuous Updates + Fence: servers that support them push frames without round trips.
- HUD separates network wait from decode CPU time; `vnc-probe` prints the encodings used.

### Input
- Two-finger swipe scrolls in all four directions with momentum and axis locking; it no longer
  conflicts with pinch-to-zoom. Pinch zooms around the fingers; three-finger drag pans when zoomed.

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
