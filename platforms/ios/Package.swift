// swift-tools-version: 5.7

import PackageDescription

let package = Package(
    name: "MotoNavigationCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v12),
    ],
    products: [
        .library(name: "MotoNavigationCore", targets: ["MotoNavigationCore"]),
        .executable(name: "MotoNavigationCoreChecks", targets: ["MotoNavigationCoreChecks"]),
    ],
    targets: [
        .target(name: "MotoNavigationCore"),
        .executableTarget(
            name: "MotoNavigationCoreChecks",
            dependencies: ["MotoNavigationCore"]
        ),
        .testTarget(
            name: "MotoNavigationCoreTests",
            dependencies: ["MotoNavigationCore"]
        ),
    ]
)
