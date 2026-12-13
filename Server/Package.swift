// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DebrisServer",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        // The sibling SDK checkout (DebrisModels, the wire contract). Images
        // are built the same way: CI checks the SDK out beside this repo and
        // records its commit in the io.debris.sdk-commit OCI label (see the
        // Dockerfile header).
        .package(path: "../Debris"),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.106.0"),
        .package(url: "https://github.com/vapor/fluent.git", from: "4.9.0"),
        .package(url: "https://github.com/vapor/fluent-postgres-driver.git", from: "2.9.0"),
        .package(url: "https://github.com/vapor/leaf.git", from: "4.3.0"),
    ],
    targets: [
        .executableTarget(
            name: "App",
            dependencies: [
                .product(name: "DebrisModels", package: "Debris"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "Leaf", package: "leaf"),
            ]
        ),
        .testTarget(
            name: "AppTests",
            dependencies: [
                "App",
                .product(name: "XCTVapor", package: "vapor"),
            ],
            resources: [.copy("Fixtures")]
        ),
    ]
)
