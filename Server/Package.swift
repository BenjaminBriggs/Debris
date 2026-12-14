// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DebrisServer",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        // The SDK package at the repository root, for DebrisModels (the wire
        // contract). Server and SDK are one repository and one version, so
        // every server build uses the contract from the same commit. The
        // explicit name keeps `package: "Debris"` below working when the
        // repository is cloned into a folder with another name (a path
        // dependency's identity is otherwise its folder name).
        .package(name: "Debris", path: ".."),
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
