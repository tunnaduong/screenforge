# ScreenForge

**A free, open-source, native remote desktop client for iPhone, iPad and Mac — with Metal rendering.**

Type `vnc://100.64.10.20` and press **Connect**. No account, no subscription, no cloud server and no agent to install: ScreenForge talks directly to the remote computer over your LAN or [Tailscale](https://tailscale.com).

```
iPhone / iPad / Mac ──► LAN or Tailscale ──► Remote computer (VNC server)
```

> Status: **Phase 1 (VNC core) + parts of Phase 2.** VNC works end to end on macOS and iOS. RDP and SSH are designed into the architecture but not implemented yet.

## Features

| | |
|---|---|
| **Protocols** | VNC / RFB 3.3–3.8 (incl. Apple's 3.889), ScreenForge agent (H.264/HEVC). RDP & SSH: planned |
| **Auth** | None, VNC password, **Apple Remote Desktop** (macOS user name + password) |
| **Encodings** | ZRLE, Hextile, Zlib, RRE, CopyRect, Raw, DesktopSize, ExtendedDesktopSize, LastRect |
| **Rendering** | Metal: zero-copy IOSurface textures, dirty-rectangle updates, GPU scaling (Fit / Fill / 1:1), pinch zoom & pan, bicubic magnification |
| **Input** | Mac: mouse, trackpad scrolling, full keyboard incl. ⌘ shortcuts (configurable). iOS: Touch & Trackpad modes, two-finger scroll, pinch zoom, long-press / two-finger right click, software + hardware keyboard, ⌘⌥⌃⇧/Esc/Tab bar |
| **Clipboard** | Automatic text sync both ways (toggle in Settings) |
| **Connections** | Quick Connect URLs, `vnc://` links, saved computers, passwords in the Keychain, Bonjour discovery of Screen Sharing, automatic reconnect |
| **Developer** | Performance HUD (FPS, latency, bandwidth, decode, Metal render time), diagnostic log export, `vnc-probe` CLI |

## Quick start

### Connect to a Mac
1. On the remote Mac: **System Settings → General → Sharing → Screen Sharing** (on).
2. Install Tailscale on both devices (or be on the same network).
3. In ScreenForge enter `vnc://<user>@<100.x.x.x>` and sign in with that Mac's user name and password.

### Smooth video with the ScreenForge agent (Mac, optional)
VNC sends lossless pixels, which gets slow on full-screen video over Wi-Fi or Tailscale. For Screens-like
smoothness, run the small agent on the Mac. It streams **H.264/HEVC** from the hardware encoder and
adapts bitrate to the network:

```sh
swift run -c release screenforge-agent            # on the Mac you want to control
```

Grant **Screen Recording** and **Accessibility** to the app that runs it (e.g. Terminal), then connect from
ScreenForge to `screenforge://<mac-address>` (port 7390). The first time, the same 6-digit code appears on
both sides: approve it in the agent's terminal and tap **Codes Match** on the device. The session is
mutually authenticated (Ed25519) and encrypted (ChaCha20-Poly1305). Agents also show up under
**On This Network** automatically.

### Windows / Linux / Raspberry Pi
Run any VNC server (TigerVNC, RealVNC Server, x11vnc, wayvnc, Raspberry Pi OS's built-in VNC) and connect with `vnc://host:5900`.

## Building

Requirements: Xcode 16+ (tested with Xcode 26.2), macOS 14+, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
swift build && swift test         # engine + tests (50 tests)
xcodegen                          # generates ScreenForge.xcodeproj
open ScreenForge.xcodeproj        # run ScreenForge-macOS or ScreenForge-iOS
```

To run on an iPhone, set your team in the target's *Signing & Capabilities*.

### Developing without a real server

```sh
python3 scripts/demo_vnc_server.py            # test pattern on vnc://127.0.0.1:5999, no auth
swift run vnc-probe vnc://127.0.0.1:5999 --seconds 10 --png shot.png --metal
```

`vnc-probe` connects with the same engine the app uses and reports update rate, bandwidth, decode time and Metal render time. Against a real Mac: `swift run vnc-probe vnc://you@host` (it prompts for the password and never takes it as an argument).

## Security

VNC doesn't encrypt screen contents or keystrokes (Apple Remote Desktop auth protects only the password). ScreenForge shows an **open-lock badge** when a session isn't inside an encrypted tunnel. Use Tailscale or a VPN on untrusted networks. Passwords are stored only in the Keychain. See [SECURITY.md](SECURITY.md).

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): modules, threading, the frame pipeline
- [docs/PROTOCOL.md](docs/PROTOCOL.md): the `RemoteConnection` abstraction and VNC support details
- [CONTRIBUTING.md](CONTRIBUTING.md) · [CHANGELOG.md](CHANGELOG.md)

## License

MIT, see [LICENSE](LICENSE). No third-party dependencies beyond Apple frameworks and the system zlib.

ScreenForge is an independent project and is not affiliated with Screens, Edovia, Apple or Tailscale.
