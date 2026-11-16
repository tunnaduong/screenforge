// swift-tools-version: 6.0
//
// ScreenForge — free, native, Metal-accelerated remote desktop client for Apple platforms.
//
// Two ways to connect:
//   • VNC (vnc://)          — works with any VNC server, no install needed (Screen Sharing, TigerVNC…)
//   • ScreenForge (screenforge://) — H.264/HEVC video from a small agent on the remote computer.
//
// Module names are brand-neutral ("RD" = Remote Desktop) so the product can be renamed by editing
// `RDCore/Brand.swift`, `project.yml` and the app target only.

import PackageDescription

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .enableUpcomingFeature("ExistentialAny"),
]

/// The pixel pipeline runs per pixel per frame; unoptimized Swift is far too slow there, so these
/// modules are always compiled with optimization (bounds and overflow checks stay on: input is untrusted).
let hotPath: [SwiftSetting] = settings + [.unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "ScreenForge",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "RDClient", targets: ["RDClient"]),
        .executable(name: "screenforge-agent", targets: ["ScreenForgeAgent"]),
        .executable(name: "vnc-probe", targets: ["vnc-probe"]),
    ],
    targets: [
        // System zlib (ships with every Apple SDK) — used by the VNC ZRLE/Zlib/Tight decoders.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),

        // Branding, logging, diagnostics, small utilities.
        .target(name: "RDCore", swiftSettings: hotPath),

        // Protocol-neutral input model (HID keys, normalized pointer coordinates, shortcut policy).
        .target(name: "RDInput", dependencies: ["RDCore"], swiftSettings: settings),

        // Protocol abstraction: connection URLs, `RemoteConnection`, byte streams, credentials.
        .target(name: "RDConnection", dependencies: ["RDCore", "RDInput"], swiftSettings: hotPath),

        // VNC / RFB 3.3–3.8 engine (incl. Apple Remote Desktop auth).
        .target(name: "RDVNC", dependencies: ["RDCore", "RDInput", "RDConnection", "CZlib"], swiftSettings: hotPath),

        // ScreenForge native protocol: binary messages, framing, transports.
        .target(name: "RDProtocol", dependencies: ["RDCore", "RDInput"], swiftSettings: settings),
        .target(name: "RDTransport", dependencies: ["RDCore"], swiftSettings: settings),

        // Device identity, trust store, authenticated key exchange and encrypted channel.
        .target(name: "RDSecurity", dependencies: ["RDCore", "RDProtocol", "RDTransport"], swiftSettings: settings),

        // H.264 / HEVC hardware encode & decode (VideoToolbox) plus test patterns.
        .target(name: "RDCodec", dependencies: ["RDCore", "RDProtocol"], swiftSettings: hotPath),

        // Client side of the ScreenForge protocol: connects, pairs, decodes video, sends input.
        .target(
            name: "RDSession",
            dependencies: ["RDCore", "RDInput", "RDConnection", "RDProtocol", "RDTransport", "RDSecurity", "RDCodec"],
            swiftSettings: hotPath
        ),

        // Agent that runs on the remote computer: capture, encode, input injection, pairing.
        .target(
            name: "RDAgent",
            dependencies: ["RDCore", "RDInput", "RDProtocol", "RDTransport", "RDSecurity", "RDCodec"],
            swiftSettings: hotPath
        ),

        // Metal renderer. Shaders ship as resources and are compiled at runtime.
        .target(name: "RDRendering", dependencies: ["RDCore", "RDConnection"], resources: [.copy("Shaders")], swiftSettings: hotPath),

        // Clipboard synchronization (VNC path).
        .target(name: "RDClipboard", dependencies: ["RDCore", "RDConnection"], swiftSettings: settings),

        // App logic shared by the macOS and iOS apps.
        .target(
            name: "RDClient",
            dependencies: ["RDCore", "RDInput", "RDConnection", "RDVNC", "RDSession", "RDRendering", "RDClipboard", "RDSecurity", "RDTransport"],
            swiftSettings: settings
        ),

        .executableTarget(name: "ScreenForgeAgent", dependencies: ["RDAgent", "RDCore"], swiftSettings: settings),
        .executableTarget(name: "vnc-probe", dependencies: ["RDVNC", "RDConnection", "RDRendering"], swiftSettings: settings),

        .testTarget(name: "RDConnectionTests", dependencies: ["RDConnection"], swiftSettings: settings),
        .testTarget(name: "RDVNCTests", dependencies: ["RDVNC", "RDConnection", "RDInput", "CZlib"], swiftSettings: settings),
        .testTarget(name: "RDRenderingTests", dependencies: ["RDRendering"], swiftSettings: settings),
        .testTarget(name: "RDClientTests", dependencies: ["RDClient", "RDVNC", "RDInput", "RDConnection"], swiftSettings: settings),
        .testTarget(
            name: "RDSessionTests",
            dependencies: ["RDSession", "RDAgent", "RDConnection", "RDInput", "RDProtocol", "RDRendering", "RDCodec", "RDSecurity", "RDTransport"],
            swiftSettings: settings
        ),
    ]
)
