// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ScanCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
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
