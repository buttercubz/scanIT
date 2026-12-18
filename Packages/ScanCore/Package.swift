// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScanCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "ScanCore", targets: ["ScanCore"]),
    ],
    targets: [
        .target(
            name: "ScanCore",
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalPerformanceShaders"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Network"),
                .linkedFramework("Vision"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .testTarget(
            name: "ScanCoreTests",
            dependencies: ["ScanCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
