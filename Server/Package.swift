// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DebrisServer",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        // Sibling checkout during development; pin to a tagged git URL for
        // production deployment.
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
