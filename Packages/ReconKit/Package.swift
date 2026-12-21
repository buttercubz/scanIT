// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReconKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ReconEngine", targets: ["ReconEngine"]),
        .library(name: "ReconStudioUI", targets: ["ReconStudioUI"]),
        .executable(name: "scanit", targets: ["scanit"]),
        .executable(name: "reconstudio", targets: ["reconstudio"]),
    ],
    dependencies: [
        .package(path: "../ScanCore"),
    ],
    targets: [
        .target(
            name: "ReconEngine",
            dependencies: [.product(name: "ScanCore", package: "ScanCore")],
            linkerSettings: [.linkedFramework("RealityKit"), .linkedFramework("CoreMotion")]
        ),
        .target(
            name: "ReconStudioUI",
            dependencies: ["ReconEngine", .product(name: "ScanCore", package: "ScanCore")]
        ),
        .executableTarget(name: "scanit", dependencies: ["ReconEngine"]),
        // Development executable: opens ReconStudio without Xcode (`swift run reconstudio`).
        .executableTarget(name: "reconstudio", dependencies: ["ReconStudioUI"]),
        .testTarget(name: "ReconEngineTests", dependencies: ["ReconEngine"]),
        .testTarget(name: "ReconStudioUITests", dependencies: ["ReconStudioUI", "ReconEngine",
                                                               .product(name: "ScanCore", package: "ScanCore")]),
    ]
)
