// swift-tools-version: 6.0
//
// ScreenForge — free, open-source, Metal-accelerated remote desktop for Apple platforms.
//
// Module names are intentionally brand-neutral ("RD" = Remote Desktop) so the product
// can be renamed by editing `RDCore/Brand.swift` and the executable product names only.

import PackageDescription

let swift5: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .enableUpcomingFeature("ExistentialAny"),
]

let package = Package(
    name: "ScreenForge",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .executable(name: "ScreenForge", targets: ["ScreenForge"]),
        .executable(name: "screenforge-agent", targets: ["ScreenForgeAgent"]),
        .executable(name: "rd-bench", targets: ["rd-bench"]),
        .library(name: "RDClient", targets: ["RDClient"]),
        .library(name: "RDAgent", targets: ["RDAgent"]),
    ],
    targets: [
        // Shared foundation: branding, logging, diagnostics, small utilities.
        .target(name: "RDCore", swiftSettings: swift5),

        // Wire protocol: binary coding, message definitions, key maps. Pure Swift, no I/O.
        .target(name: "RDProtocol", dependencies: ["RDCore"], swiftSettings: swift5),

        // Byte-level framed transports (Network.framework TCP, in-memory pipes) and Bonjour.
        .target(name: "RDTransport", dependencies: ["RDCore"], swiftSettings: swift5),

        // Identity, trust store, authenticated key exchange and the encrypted message channel.
        .target(name: "RDSecurity", dependencies: ["RDCore", "RDProtocol", "RDTransport"], swiftSettings: swift5),

        // Video encoder/decoder abstraction + VideoToolbox (H.264/HEVC) and raw implementations.
        .target(name: "RDCodec", dependencies: ["RDCore", "RDProtocol"], swiftSettings: swift5),

        // Metal renderer. Shaders are shipped as resources and compiled at runtime so the
        // package builds identically with `swift build` and Xcode.
        .target(
            name: "RDRendering",
            dependencies: ["RDCore", "RDCodec"],
            resources: [.copy("Shaders")],
            swiftSettings: swift5
        ),

        // Clipboard synchronization (platform pasteboard adapters + sync service).
        .target(name: "RDClipboard", dependencies: ["RDCore", "RDProtocol"], swiftSettings: swift5),

        // Remote agent: capture, encode, input injection, session server.
        .target(
            name: "RDAgent",
            dependencies: ["RDCore", "RDProtocol", "RDTransport", "RDSecurity", "RDCodec", "RDClipboard"],
            swiftSettings: swift5
        ),

        // Client: connection management, decode pipeline, input mapping, persistence.
        .target(
            name: "RDClient",
            dependencies: ["RDCore", "RDProtocol", "RDTransport", "RDSecurity", "RDCodec", "RDRendering", "RDClipboard"],
            swiftSettings: swift5
        ),

        // SwiftUI client application (macOS for Phase 1).
        .executableTarget(name: "ScreenForge", dependencies: ["RDClient"], swiftSettings: swift5),

        // Agent command-line daemon (macOS for Phase 1).
        .executableTarget(name: "ScreenForgeAgent", dependencies: ["RDAgent"], swiftSettings: swift5),

        // Stand-alone benchmarks for the encode → decode → render pipeline.
        .executableTarget(
            name: "rd-bench",
            dependencies: ["RDCodec", "RDRendering", "RDAgent"],
            swiftSettings: swift5
        ),

        .testTarget(name: "RDProtocolTests", dependencies: ["RDProtocol"], swiftSettings: swift5),
        .testTarget(name: "RDSecurityTests", dependencies: ["RDSecurity", "RDTransport"], swiftSettings: swift5),
        .testTarget(name: "RDCodecTests", dependencies: ["RDCodec", "RDAgent"], swiftSettings: swift5),
        .testTarget(name: "RDRenderingTests", dependencies: ["RDRendering", "RDCodec"], swiftSettings: swift5),
        .testTarget(name: "RDClientTests", dependencies: ["RDClient"], swiftSettings: swift5),
        .testTarget(
            name: "IntegrationTests",
            dependencies: ["RDClient", "RDAgent", "RDTransport", "RDSecurity"],
            swiftSettings: swift5
        ),
    ]
)
