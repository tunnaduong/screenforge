// swift-tools-version: 6.0
//
// ScreenForge — free, native, Metal-accelerated remote desktop client for Apple platforms.
// No backend, no agent: connects directly to VNC (and later RDP/SSH) servers over LAN or Tailscale.
//
// Module names are brand-neutral ("RD" = Remote Desktop) so the product can be renamed by editing
// `RDCore/Brand.swift`, `project.yml` and the app target only.

import PackageDescription

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .enableUpcomingFeature("ExistentialAny"),
]

/// The pixel pipeline (network buffer → decoders → framebuffer → Metal) runs per pixel per frame.
/// Unoptimized Swift is 10–100× slower there, which makes Debug runs from Xcode unusably laggy,
/// so these modules are always compiled with optimization. Overflow and bounds checks stay on
/// (`-O`, not `-Ounchecked`) because they parse untrusted server data.
let hotPath: [SwiftSetting] = settings + [.unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "ScreenForge",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "RDClient", targets: ["RDClient"]),
        .executable(name: "vnc-probe", targets: ["vnc-probe"]),
    ],
    targets: [
        // System zlib (ships with every Apple SDK) — used by the VNC ZRLE/Zlib decoders.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),

        // Branding, logging, diagnostics, small utilities.
        .target(name: "RDCore", swiftSettings: hotPath),

        // Protocol-neutral input model (keys as USB HID usages, normalized pointer coordinates).
        .target(name: "RDInput", dependencies: ["RDCore"], swiftSettings: settings),

        // Protocol abstraction: connection URLs, `RemoteConnection`, TCP byte streams, credentials.
        .target(name: "RDConnection", dependencies: ["RDCore", "RDInput"], swiftSettings: hotPath),

        // VNC / RFB 3.3–3.8 engine (incl. Apple Remote Desktop auth).
        .target(name: "RDVNC", dependencies: ["RDCore", "RDInput", "RDConnection", "CZlib"], swiftSettings: hotPath),

        // Metal renderer. Shaders ship as resources and are compiled at runtime so `swift build`
        // and Xcode builds behave identically.
        .target(name: "RDRendering", dependencies: ["RDCore", "RDConnection"], resources: [.copy("Shaders")], swiftSettings: hotPath),

        // Clipboard synchronization.
        .target(name: "RDClipboard", dependencies: ["RDCore", "RDConnection"], swiftSettings: settings),

        // App logic shared by the macOS and iOS apps: saved connections, sessions, reconnect,
        // discovery, platform input views.
        .target(
            name: "RDClient",
            dependencies: ["RDCore", "RDInput", "RDConnection", "RDVNC", "RDRendering", "RDClipboard"],
            swiftSettings: settings
        ),

        // CLI: connect to a VNC URL, authenticate, measure throughput, save a screenshot.
        .executableTarget(name: "vnc-probe", dependencies: ["RDVNC", "RDConnection", "RDRendering"], swiftSettings: settings),

        .testTarget(name: "RDConnectionTests", dependencies: ["RDConnection"], swiftSettings: settings),
        .testTarget(name: "RDVNCTests", dependencies: ["RDVNC", "RDConnection", "RDInput", "CZlib"], swiftSettings: settings),
        .testTarget(name: "RDRenderingTests", dependencies: ["RDRendering"], swiftSettings: settings),
        .testTarget(name: "RDClientTests", dependencies: ["RDClient", "RDVNC", "RDInput", "RDConnection"], swiftSettings: settings),
    ]
)
