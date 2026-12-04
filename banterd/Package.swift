// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "banterd",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "banterd", targets: ["banterd"]),
        .library(name: "BanterCore", targets: ["BanterCore"]),
    ],
    targets: [
        // On Linux, link the system SQLite. macOS ships it as the SQLite3 module.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "BanterCore",
            dependencies: [.target(name: "CSQLite", condition: .when(platforms: [.linux]))],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "banterd", dependencies: ["BanterCore"]),
        .testTarget(name: "BanterCoreTests", dependencies: ["BanterCore"]),
    ]
)
