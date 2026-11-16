# Architecture

ScreenForge is a **client only**. No backend, no relay, no agent. It connects straight to a remote
desktop server (VNC today; RDP/SSH later) over whatever network the user already has: LAN or Tailscale.

## Modules

```
App/Shared (SwiftUI, iOS + macOS)          ← views only; no protocol logic
   │
RDClient   SessionController · ConnectionLibrary · ClientSettings · DiscoveryModel
   │       RemoteDesktopNSView (macOS) / RemoteDesktopUIView (iOS) · ConnectionFactory
   ├── RDVNC         RFB engine (handshake, auth, decoders, framebuffer, input, cut text)
   ├── RDRendering   Metal renderer, MTKView, ViewportLayout, shaders
   ├── RDClipboard   pasteboard adapters + loop-free sync service
   ├── RDConnection  RemoteConnection protocol, ConnectionURL, TCPStream/ByteStream, Keychain
   ├── RDInput       RemoteInput, HID key usages, Mac key map, shortcut policy
   └── RDCore        Brand, logging, diagnostics, utilities
CZlib      system zlib (module map only)
vnc-probe  CLI: real-server verification & benchmarks
```

Mapping to the product brief's layout:

| Brief | Module |
|---|---|
| App / SwiftUI / Navigation | `App/Shared` |
| Core / ConnectionManager | `RDClient.SessionController` (lifecycle, reconnect) |
| Core / URLParser | `RDConnection.ConnectionURL` |
| Core / Credentials, Storage / Keychain | `RDConnection.KeychainCredentialStore`, `RDClient.ConnectionLibrary` |
| Protocols / RemoteConnection, VNC, RDP, SSH | `RDConnection.RemoteConnection`, `RDVNC`, `ConnectionFactory` |
| Rendering / Metal | `RDRendering` |
| Input / Mouse, Keyboard, Touch | `RDInput` + platform views in `RDClient` |
| Clipboard | `RDClipboard` |
| Discovery / Bonjour | `RDClient.DiscoveryModel` (`_rfb._tcp`) |

**Renaming the product** means editing `RDCore/Brand.swift`, `project.yml` and the app's display strings. Module names are brand-neutral.

## Frame pipeline (VNC)

```
TCP (NWConnection, TCP_NODELAY)
  → TCPStream buffer                        (receive task, off the main thread)
  → VNCDecoder (ZRLE/Hextile/… via zlib)    writes into CPU master framebuffer (BGRX)
  → VNCFramebuffer.publish()                copies ONLY dirty rects into the next of
                                             3 IOSurface-backed CVPixelBuffers
  → FrameBuffer mailbox (newest wins)
  → MetalRenderer.draw                       CVMetalTextureCache → MTLTexture (zero copy)
                                             one textured quad, GPU scaling/zoom/pan
  → MTKView / CAMetalLayer (vsync, redraw only when a new frame arrives)
```

Design choices:
- **Pixel format.** The client requests 32-bit little-endian `0x00RRGGBB`, which is byte-identical to CoreVideo `32BGRA`. No colour conversion happens on the CPU.
- **Rotating display buffers.** The CPU never writes a surface the GPU may still be sampling. Each buffer tracks which regions it is missing, so a small change costs a small copy.
- **Newest-frame mailbox.** If updates arrive faster than the display refreshes, intermediate frames are skipped instead of queued. This bounds latency.
- **Bounded GPU work.** At most 3 command buffers are in flight. When the GPU is saturated the draw is skipped and the main thread never blocks.
- **Shaders** ship as package resources and compile at runtime, so `swift build` and Xcode behave the same. `Scaling.metal` has the Catmull-Rom bicubic filter used when magnifying. `RemoteDesktop.metal` has the quad and the BGRA / Y′CbCr fragment paths (the Y′CbCr path is ready for future video codecs).

## Threading

| Work | Where |
|---|---|
| Socket reads, decoding, framebuffer | detached receive task per connection |
| Input & clipboard writes | any thread → ordered `NWConnection.send` |
| Rendering | MTKView draw on main (encode only, ~0.1 ms); GPU does the work |
| UI state | `@MainActor` `SessionController`, `ConnectionLibrary`, `ClientSettings` |

The main thread never touches pixels.

## Reconnection

`SessionController` runs a loop: connect → stream events → on a retryable error (`closed`,
`timedOut`, `connectionFailed`), back off exponentially (0.5 s → 8 s, jittered, up to 10 attempts)
and reconnect. A session that was working and then dropped gets a fresh retry budget. Errors that
retrying won't fix (bad password, unsupported auth) stop and ask the user. TCP keepalive
(5 s + 3×2 s) detects dead peers such as a remote machine that went to sleep.

## Adding a protocol

1. Implement `RemoteConnection` in a new module (e.g. `RDRDP`). Deliver frames through `FrameSink`
   as IOSurface-backed `CVPixelBuffer`s and translate `RemoteInput`.
2. Add a case in `ConnectionFactory.make` and set `RemoteProtocolKind.isAvailable`.
3. The UI, reconnect, HUD, clipboard and saved connections work unchanged.
