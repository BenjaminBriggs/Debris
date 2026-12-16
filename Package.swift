// swift-tools-version: 6.0
import PackageDescription

#if os(Linux)
// On Linux (the server's builds in Server/, and the Linux CI job) only the
// platform-agnostic wire package exists: the reporter needs MetricKit and
// `os`, and the symbols CLI needs Apple's developer tools.
let package = Package(
    name: "Debris",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DebrisModels", targets: ["DebrisModels"]),
    ],
    targets: [
        .target(name: "DebrisModels"),
        .testTarget(
            name: "DebrisModelsTests",
            dependencies: ["DebrisModels"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
#else
let package = Package(
    name: "Debris",
    platforms: [
        .iOS("27.0"),
        // The macOS floor stays at 15 so DebrisModels builds and runs on the
        // server (macOS 26 hosts and Linux); the macOS-27-only MetricKit API
        // in the Debris target is gated purely by @available annotations.
        .macOS(.v15),
        // Diagnostics work on visionOS (it inherits the iOS 27 annotations);
        // MetricManager.metricReports is visionOS-unavailable, so the
        // metrics wiring is #if !os(visionOS)-gated in DebrisReporter.
        .visionOS("27.0"),
    ],
    products: [
        .library(name: "Debris", targets: ["Debris"]),
        .library(name: "DebrisModels", targets: ["DebrisModels"]),
        // Debug status UI for host apps' debug menus; separate product so the
        // reporter stays UI-free.
        .library(name: "DebrisDebugUI", targets: ["DebrisDebugUI"]),
        .executable(name: "debris-symbols", targets: ["debris-symbols"]),
    ],
    targets: [
        .target(name: "DebrisModels"),
        .target(name: "Debris", dependencies: ["DebrisModels"]),
        .target(name: "DebrisDebugUI", dependencies: ["Debris"]),
        // Symbol-map extraction for the `debris-symbols` CLI. Parsers are
        // portable pure functions; process spawning is #if os(macOS) only.
        // DebrisModels for `symbolicate`, which reads a crash's wire JSON.
        .target(name: "DebrisSymbolsKit", dependencies: ["DebrisModels"]),
        .executableTarget(name: "debris-symbols", dependencies: ["DebrisSymbolsKit"]),
        .testTarget(
            name: "DebrisModelsTests",
            dependencies: ["DebrisModels"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "DebrisTests",
            dependencies: ["Debris", "DebrisModels"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "DebrisSymbolsKitTests",
            dependencies: ["DebrisSymbolsKit", "DebrisModels"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
#endif
