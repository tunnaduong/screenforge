# Protocols

## Connection URLs

```
<scheme>://[user[:password]@]host[:port][?key=value…]
```

| Scheme | Default port | Status |
|---|---|---|
| `vnc` | 5900 | Implemented |
| `rdp` | 3389 | Planned |
| `ssh` | 22 | Planned |
| `screenforge` | 7390 | Reserved for a future optimized protocol with an optional agent |

- A bare host (`192.168.1.10`, `mac.local:5901`, `fe80::1`) is treated as `vnc://`.
- IPv6 literals use brackets: `vnc://[fd7a:115c:a1e0::1]:5900`.
- A password in the URL is kept in memory only. It is never serialized, saved or shown. Saved connections reference a Keychain item instead.
- Tailscale addresses (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `*.ts.net`) are recognised and the session is marked as encrypted.

## RemoteConnection

```swift
protocol RemoteConnection {
    var events: AsyncStream<RemoteConnectionEvent> { get } // name, resize, screens, clipboard, bell, disconnected
    var stats: ConnectionStats { get }
    var isTransportEncrypted: Bool { get }
    func connect() async throws
    func disconnect()
    func sendInput(_ input: RemoteInput)
    func sendClipboard(_ clipboard: ClipboardData)
}
```

Frames go to a `FrameSink` given at construction (not through `events`) so they never touch the main actor.

`RemoteInput` is protocol neutral:
- Pointer coordinates are normalized (0…1) over the remote desktop.
- Keys carry the USB HID usage (physical key) **and** the produced characters, so symbol-based
  protocols (VNC keysyms) and scancode-based ones (RDP) can both be served.
- Scroll deltas are content-movement deltas with a precise/line flag.

## VNC (RFB) support

| Area | Support |
|---|---|
| Versions | 3.3, 3.7, 3.8. Apple's `003.889` is answered with 3.8 |
| Security | 1 None, 2 VNC Authentication (DES), 30 Apple Remote Desktop (DH + AES-128) |
| Not yet | 18 TLS, 19 VeNCrypt, Apple 33/35/36 (the server still offers 30 alongside them) |
| Pixel format | Requests 32 bpp, depth 24, little-endian, R16 G8 B0 |
| Encodings | ZRLE (16), Hextile (5), Zlib (6), RRE (2), CopyRect (1), Raw (0) |
| Pseudo-encodings | DesktopSize (−223), ExtendedDesktopSize (−308, multi-screen layout), LastRect (−224) |
| Clipboard | Server/ClientCutText (ISO-8859-1 text). Extended Clipboard (UTF-8, images) is planned |
| Input | KeyEvent (X11 keysyms; ⌘ → Super_L, ⌥ → Alt_L), PointerEvent (buttons 1–5, 6–7 horizontal wheel, 8 back) |

### Apple Remote Desktop authentication (type 30)

The server sends `generator(2) · keyLength(2) · prime(keyLength) · serverPublicKey(keyLength)`. The client:
1. picks a random private key and computes `pub = g^priv mod p` and `secret = serverPub^priv mod p`
   (Montgomery modular exponentiation in `BigUInt.swift`);
2. builds a 128-byte block: user name in bytes 0–63 and password in 64–127, each NUL-terminated, with random padding;
3. encrypts the block with AES-128-ECB, key = MD5(secret);
4. sends `ciphertext(128) · pub(keyLength)`.

Only the credentials are protected. The session itself is not encrypted.

### Robustness

All rectangles are bounds-checked before any write. Out-of-range data ends the session with a
protocol error instead of corrupting memory. Message lengths are capped (cut text 16 MB, names 64 KB).
