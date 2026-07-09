// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Debris",
    platforms: [
        .iOS(.v18),
        // macOS entry exists only so DebrisModels builds for the server; the
        // Debris target itself is compiled for iOS only.
        .macOS(.v15),
    ],
    products: [
        .library(name: "Debris", targets: ["Debris"]),
        .library(name: "DebrisModels", targets: ["DebrisModels"]),
    ],
    targets: [
        .target(name: "DebrisModels"),
        .target(name: "Debris", dependencies: ["DebrisModels"]),
        .testTarget(
            name: "DebrisModelsTests",
            dependencies: ["DebrisModels"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "DebrisTests", dependencies: ["Debris", "DebrisModels"]),
    ]
)
